//! What `FX_GATEWAY_BASE_URL` means: unset, accepted, or refused with a reason. Every reader of the variable asks
//! `decide`. The startup warning names the value and the reason through `warningText`. Pure: `decide` allocates
//! nothing, and `warningText` allocates only the text it returns.

const std = @import("std");
const fmt_rt = @import("fmt_rt.zig");
const text_utils = @import("text_utils.zig");
const url_authority = @import("url_authority.zig");
const url_reader = @import("url_reader.zig");

const Allocator = std.mem.Allocator;

pub const env_name = "FX_GATEWAY_BASE_URL";

/// The most bytes of the value the warning shows before `…`.
const max_shown_bytes = 200;

pub const Refusal = enum {
    invalid_url,
    not_http,
    has_credentials,
    no_port,
    host_not_loopback,

    fn reason(self: Refusal) []const u8 {
        return switch (self) {
            .invalid_url => "it is not a valid URL",
            .not_http => "it is not an http:// address",
            .has_credentials => "it has a user name or password",
            .no_port => "it has no port",
            .host_not_loopback => "its host is not a loopback address",
        };
    }
};

pub const Decision = union(enum) {
    unset,
    accepted: []const u8,
    refused: Refusal,
};

/// An empty or all-space value is unset. An accepted value is returned exactly as given, never trimmed.
pub fn decide(value: ?[]const u8) Decision {
    const raw = value orelse return .unset;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return .unset;
    if (refusalOf(raw)) |refusal| return .{ .refused = refusal };
    return .{ .accepted = raw };
}

/// Whether `url` is a lowercase loopback `http://` URL with a non-zero port, no
/// credentials, no query or fragment, and an optional path (for endpoint
/// overrides such as `/v4/ai/language-model` or `/v1/models`).
pub fn isLoopbackHttpEndpoint(url: []const u8) bool {
    return refusalOfWithPath(url, true, false) == null;
}

/// Like `isLoopbackHttpEndpoint`, also permitting a query string (still no
/// credentials or fragment), matching `sdk/engine.js` `validateGatewayChatUrl`
/// for `FX_GATEWAY_CHAT_URL` overrides such as `/stream?chunks=1&bytes=1`.
pub fn isLoopbackHttpEndpointWithQuery(url: []const u8) bool {
    return refusalOfWithPath(url, true, true) == null;
}

/// The first rule `url` breaks, or null when it is a loopback `http://` base
/// URL with a non-zero port, no credentials, no query or fragment, and at most
/// a single trailing `/`. The gateway client trusts a base URL only when this
/// is null, because the base URL carries the bearer token.
fn refusalOf(url: []const u8) ?Refusal {
    return refusalOfWithPath(url, false, false);
}

fn refusalOfWithPath(url: []const u8, allow_path: bool, allow_query: bool) ?Refusal {
    // std.http writes the path into the request line as it is, so a CR or LF there would start a header.
    if (url_authority.hasSpaceOrControl(url)) return .invalid_url;
    if (url_authority.bracketedAuthorityIsBad(url) or url_authority.authorityPortIsBad(url)) return .invalid_url;
    const uri = std.Uri.parse(url) catch return .invalid_url;
    if (!std.mem.eql(u8, uri.scheme, "http")) return .not_http;
    if (uri.user != null or uri.password != null) return .has_credentials;
    const port = uri.port orelse return .no_port;
    if (port == 0) return .invalid_url;
    const host_component = uri.host orelse return .invalid_url;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = host_component.toRaw(&host_buf) catch return .invalid_url;
    if (!isLoopbackHost(host)) return .host_not_loopback;
    if ((!allow_query and uri.query != null) or uri.fragment != null) return .invalid_url;
    if (!allow_path) {
        const path = switch (uri.path) {
            .raw => |raw| raw,
            .percent_encoded => |encoded| encoded,
        };
        if (path.len != 0 and !std.mem.eql(u8, path, "/")) return .invalid_url;
    }
    return null;
}

fn isLoopbackHost(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "[::1]");
}

fn originOnly(displayed: []const u8) []const u8 {
    const sep = std.mem.find(u8, displayed, "://") orelse return displayed;
    const after_scheme = sep + "://".len;
    const end = std.mem.findAnyPos(u8, displayed, after_scheme, "/?#") orelse return displayed;
    return displayed[0..end];
}

/// The one-line warning for a refused value. The value is shown as `url_reader.writeDisplay` shows it, reduced to
/// `scheme://authority` (dropping any path, query, or fragment), with its control and invalid bytes escaped, and at
/// most `max_shown_bytes` bytes. Caller owns the result.
pub fn warningText(alloc: Allocator, value: []const u8, refusal: Refusal) error{OutOfMemory}![]u8 {
    const displayed = try url_reader.displayAlloc(alloc, value);
    defer alloc.free(displayed);

    const origin = originOnly(displayed);
    const shown = try alloc.print("{f}", .{text_utils.terminalSafeTextLine(origin)});
    defer alloc.free(shown);

    // `shown` is valid UTF-8, because `terminalSafeTextLine` escapes every invalid byte.
    const cut = text_utils.utf8BackwardBoundary(shown, max_shown_bytes);
    const ellipsis: []const u8 = if (cut < shown.len) "…" else "";
    return fmt_rt.allocPrint(
        alloc,
        "{s}={s}{s} is ignored: {s}. fx uses the default gateway; this variable takes only a loopback http:// address with a port, such as http://127.0.0.1:8080.",
        .{ env_name, shown[0..cut], ellipsis, refusal.reason() },
    );
}

fn tagOf(decision: Decision) std.meta.Tag(Decision) {
    return std.meta.activeTag(decision);
}

test "decide refuses a loopback value whose port is not all digits" {
    for ([_][]const u8{ "http://127.0.0.1:+8080", "http://127.0.0.1:80_80", "http://localhost:8080a", "http://127.0.0.1:-1" }) |value| {
        const decision = decide(value);
        try std.testing.expectEqual(std.meta.Tag(Decision).refused, tagOf(decision));
        try std.testing.expectEqual(Refusal.invalid_url, decision.refused);
    }
    try std.testing.expectEqual(std.meta.Tag(Decision).accepted, tagOf(decide("http://127.0.0.1:8080")));
}

test "decide refuses a loopback value with a space or a control byte, which std.http would write into the request line" {
    for ([_][]const u8{
        "http://127.0.0.1:8080/v1\r\nX-Injected: 1",
        "http://127.0.0.1:8080/v1\nX-Injected: 1",
        "http://127.0.0.1:8080/my path",
        "http://localhost:8080/v1\x7f",
        "http://[::1]:8080/\x00",
    }) |value| {
        const decision = decide(value);
        try std.testing.expectEqual(std.meta.Tag(Decision).refused, tagOf(decision));
        try std.testing.expectEqual(Refusal.invalid_url, decision.refused);
    }
    try std.testing.expectEqual(std.meta.Tag(Decision).accepted, tagOf(decide("http://127.0.0.1:8080/")));
    try std.testing.expectEqual(std.meta.Tag(Decision).refused, tagOf(decide("http://127.0.0.1:8080/my%20path")));
    try std.testing.expect(isLoopbackHttpEndpoint("http://127.0.0.1:8080/my%20path"));
}

test "decide treats a missing, empty, or blank value as unset" {
    try std.testing.expectEqual(std.meta.Tag(Decision).unset, tagOf(decide(null)));
    try std.testing.expectEqual(std.meta.Tag(Decision).unset, tagOf(decide("")));
    try std.testing.expectEqual(std.meta.Tag(Decision).unset, tagOf(decide(" \t\r\n")));
}

test "decide accepts a loopback http URL with a port, unchanged" {
    for ([_][]const u8{ "http://127.0.0.1:8080", "http://localhost:9", "http://[::1]:9" }) |url| {
        switch (decide(url)) {
            .accepted => |accepted| try std.testing.expectEqualStrings(url, accepted),
            else => return error.TestExpectedAccepted,
        }
    }
}

test "decide names the reason for each refused value" {
    const cases = [_]struct { value: []const u8, refusal: Refusal }{
        .{ .value = "not a url", .refusal = .invalid_url },
        .{ .value = "https://example.com/v1", .refusal = .not_http },
        .{ .value = "http://user:pw@127.0.0.1:8080", .refusal = .has_credentials },
        .{ .value = "http://127.0.0.1/v1", .refusal = .no_port },
        .{ .value = "http://example.com:8080", .refusal = .host_not_loopback },
    };
    for (cases) |case| {
        switch (decide(case.value)) {
            .refused => |refusal| try std.testing.expectEqual(case.refusal, refusal),
            else => return error.TestExpectedRefused,
        }
    }
}

test "decide keeps localhost and single trailing slash while rejecting port 0, uppercase scheme, and extra path/query/fragment" {
    for ([_][]const u8{
        "http://localhost:8080",
        "http://localhost:8080/",
        "http://127.0.0.1:8080/",
        "http://[::1]:8080/",
    }) |allowed| {
        switch (decide(allowed)) {
            .accepted => |value| try std.testing.expectEqualStrings(allowed, value),
            else => return error.TestExpectedAccepted,
        }
    }

    const not_http = [_][]const u8{
        "HTTP://127.0.0.1:8080",
        "Http://localhost:8080",
        "HTTPS://127.0.0.1:8080",
        "https://example.com:0",
    };
    for (not_http) |value| {
        try std.testing.expectEqual(Refusal.not_http, decide(value).refused);
    }

    const invalid = [_][]const u8{
        "http://127.0.0.1:0",
        "http://127.0.0.1:00",
        "http://127.0.0.1:000",
        "http://127.0.0.1:65536",
        "http://[::1]:0",
        "http://localhost:0",
        "http://127.0.0.1:8080/v1",
        "http://127.0.0.1:8080//",
        "http://localhost:8080/api",
        "http://127.0.0.1:8080?token=abc",
        "http://127.0.0.1:8080/?",
        "http://127.0.0.1:8080#frag",
        "http://127.0.0.1:8080/#",
    };
    for (invalid) |value| {
        const decision = decide(value);
        try std.testing.expectEqual(std.meta.Tag(Decision).refused, tagOf(decision));
        try std.testing.expectEqual(Refusal.invalid_url, decision.refused);
    }

    for ([_][]const u8{
        "http://127.0.0.1:43123/v4/ai/language-model",
        "http://[::1]:43123/v1/models",
        "http://localhost:8080/v1",
        "http://127.0.0.1:8080/",
        "http://127.0.0.1:8080",
    }) |endpoint| {
        try std.testing.expect(isLoopbackHttpEndpoint(endpoint));
    }
    for ([_][]const u8{
        "",
        "HTTP://127.0.0.1:8080/v1",
        "http://127.0.0.1:0/v1",
        "http://127.0.0.1:8080/v1?a=1",
        "http://127.0.0.1:8080/v1#f",
        "http://user:pw@127.0.0.1:8080/v1",
        "http://example.com:8080/v1",
    }) |bad| {
        try std.testing.expect(!isLoopbackHttpEndpoint(bad));
    }
    try std.testing.expect(isLoopbackHttpEndpointWithQuery("http://127.0.0.1:8080/stream?chunks=1&bytes=1"));
    try std.testing.expect(!isLoopbackHttpEndpointWithQuery("http://127.0.0.1:8080/stream?chunks=1#frag"));
    try std.testing.expect(!isLoopbackHttpEndpointWithQuery("http://user:pw@127.0.0.1:8080/stream?chunks=1"));
    try std.testing.expect(!isLoopbackHttpEndpointWithQuery("http://example.com:8080/stream?chunks=1"));
}

test "decide names the credentials, not a bad URL, for a user and password before a host with no port" {
    const cases = [_]struct { value: []const u8, refusal: Refusal }{
        .{ .value = "http://user:pw@127.0.0.1", .refusal = .has_credentials },
        .{ .value = "https://user:pw@example.com/v1", .refusal = .not_http },
        .{ .value = "http://user:pw@[::1]", .refusal = .has_credentials },
    };
    for (cases) |case| {
        switch (decide(case.value)) {
            .refused => |refusal| std.testing.expectEqual(case.refusal, refusal) catch |err| {
                std.debug.print("value {s} refused as {t}\n", .{ case.value, refusal });
                return err;
            },
            else => return error.TestExpectedRefused,
        }
    }
}

// The warning shows only `scheme://authority` from `url_reader.writeDisplay`: user info is hidden, any path, query,
// or fragment is stripped, and a value no URL reader reads the same way shows as `[redacted URL]`.
test "warningText hides credentials and strips path, query, and fragment" {
    const alloc = std.testing.allocator;
    const text = try warningText(alloc, "http://user:pa@ss@127.0.0.1:8080/v1?token=abc&page=2#frag", .has_credentials);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "FX_GATEWAY_BASE_URL=http://[redacted]@127.0.0.1:8080 is ignored: it has a user name or password. fx uses the default gateway; this variable takes only a loopback http:// address with a port, such as http://127.0.0.1:8080.",
        text,
    );

    try expectWarning(
        "http://127.0.0.1:8080/p/tok_path?token=tok_query#tok_fragment",
        .invalid_url,
        "FX_GATEWAY_BASE_URL=http://127.0.0.1:8080 is ignored: it is not a valid URL." ++ warning_tail,
        &.{ "tok_path", "tok_query", "tok_fragment" },
    );

    const plain = try warningText(alloc, "user:secret@host?x", .invalid_url);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "secret") == null);
    try std.testing.expect(std.mem.find(u8, plain, "=[redacted URL] is ignored") != null);
}

const warning_tail = " fx uses the default gateway; this variable takes only a loopback http:// address with a port, such as http://127.0.0.1:8080.";

fn expectWarning(value: []const u8, refusal: Refusal, expected: []const u8, secrets: []const []const u8) !void {
    const alloc = std.testing.allocator;
    const text = try warningText(alloc, value, refusal);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected, text);
    for (secrets) |secret| try std.testing.expect(std.mem.find(u8, text, secret) == null);
}

test "warningText redacts a user name or password that holds a slash" {
    try expectWarning(
        "http://user:pa/ss@127.0.0.1:8080",
        .has_credentials,
        // The '/' ends the authority, so "pa" reads as a port that is not a number.
        "FX_GATEWAY_BASE_URL=[redacted URL] is ignored: it has a user name or password." ++ warning_tail,
        &.{ "user:pa", "pa/ss", "/ss", "ss@" },
    );
}

test "warningText reads the text before a question mark as the host, as every URL reader does" {
    // The '?' ends the authority, so "user" is the host and the query after it is stripped.
    try expectWarning(
        "http://user?x@127.0.0.1:8080",
        .host_not_loopback,
        "FX_GATEWAY_BASE_URL=http://user is ignored: its host is not a loopback address." ++ warning_tail,
        &.{ "x@", "user?x", "x@127.0.0.1" },
    );
    // Known token shapes placed after '?' and before '@' are stripped too.
    const alloc = std.testing.allocator;
    const text = try warningText(alloc, "http://user?vcr_CANARY1234567890abcd@127.0.0.1:9", .host_not_loopback);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "vcr_CANARY") == null);
}

test "warningText redacts up to the last at sign" {
    try expectWarning(
        "http://a@b@127.0.0.1:8080",
        .has_credentials,
        "FX_GATEWAY_BASE_URL=http://[redacted]@127.0.0.1:8080 is ignored: it has a user name or password." ++ warning_tail,
        &.{ "a@b", "a@", "b@" },
    );
}

test "warningText redacts a password that holds a fragment mark, and the query after the host" {
    try expectWarning(
        "https://user:p#w@example.com/v1?key=1",
        .not_http,
        // The '#' ends the authority, so "p" reads as a port that is not a number.
        "FX_GATEWAY_BASE_URL=[redacted URL] is ignored: it is not an http:// address." ++ warning_tail,
        &.{ "user:p", "p#w", "#w", "key=1" },
    );
}

test "warningText shows only the origin for a value with no at sign" {
    try expectWarning(
        "https://example.com/v1?token=abc&q=zig#frag",
        .not_http,
        "FX_GATEWAY_BASE_URL=https://example.com is ignored: it is not an http:// address." ++ warning_tail,
        &.{ "abc", "/v1", "zig", "frag" },
    );
}

test "warningText hides credentials and a query before a later ://, when no scheme starts the value" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { value: []const u8, shown: []const u8 }{
        .{ .value = "user:SECRET_ALPHA@example.com/v1?cb=https://other.com", .shown = "[redacted URL]" },
        .{ .value = "https:/example.com/v1?token=SECRET_BETA&next=https://other.com", .shown = "[redacted URL]" },
        .{ .value = "user:SECRET_GAMMA://ss@127.0.0.1:8080", .shown = "[redacted URL]" },
    };
    for (cases) |case| {
        const refusal = switch (decide(case.value)) {
            .refused => |refusal| refusal,
            else => return error.TestExpectedRefused,
        };
        const text = try warningText(alloc, case.value, refusal);
        defer alloc.free(text);
        std.testing.expect(std.mem.find(u8, text, "SECRET_") == null) catch |err| {
            std.debug.print("value {s} shown as {s}\n", .{ case.value, text });
            return err;
        };
        const prefix = try alloc.print("{s}={s} is ignored: ", .{ env_name, case.shown });
        defer alloc.free(prefix);
        try std.testing.expect(std.mem.startsWith(u8, text, prefix));
    }
}

test "warningText shows none of a value with another scheme" {
    try expectWarning(
        "Svn+SSH.v-2://user:pw@example.com/x?k=1",
        .not_http,
        "FX_GATEWAY_BASE_URL=[redacted URL] is ignored: it is not an http:// address." ++ warning_tail,
        &.{ "user:pw", "k=1" },
    );
}

test "warningText escapes control and invalid bytes, and stays on one line" {
    const alloc = std.testing.allocator;
    const text = try warningText(alloc, "https://example.com/\x1b[31m\nx\xff", .not_http);
    defer alloc.free(text);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, text, '\n') == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    // A control byte makes the value unreadable, so none of it shows.
    try std.testing.expect(std.mem.find(u8, text, "=[redacted URL] is ignored") != null);
}

test "warningText caps a long origin at 200 bytes on a character boundary" {
    const alloc = std.testing.allocator;
    var value: std.ArrayList(u8) = .empty;
    defer value.deinit(alloc);
    try value.appendSlice(alloc, "http://");
    for (0..250) |_| try value.append(alloc, 'a');
    try value.appendSlice(alloc, ".example.com:8080/secret-path");

    const text = try warningText(alloc, value.items, .host_not_loopback);
    defer alloc.free(text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.find(u8, text, "secret-path") == null);
    const start = "FX_GATEWAY_BASE_URL=".len;
    const end = std.mem.find(u8, text, " is ignored:") orelse return error.TestExpectedReason;
    const shown = text[start..end];
    try std.testing.expectEqual(@as(usize, max_shown_bytes + "…".len), shown.len);
    try std.testing.expect(std.mem.endsWith(u8, shown, "…"));
}

test "decide and warningText keep their rules on fuzzed bytes" {
    // The target reads one value and nothing after it.
    const seeds = @import("fuzz_seed").slices(.{
        "",
        "http://127.0.0.1:8080",
        "http://user:pw@127.0.0.1",
        "http://user:pw@127.0.0.1:8080",
        "user:pw@host?next=https://x",
        "https:/example.com/v1?token=abc&next=https://other.com",
        "http://127.0.0.1:8080/v1\r\nX-Injected: 1",
        "Svn+SSH.v-2://u@h/x?k#f",
    });
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzGatewayBaseUrl, &seeds);
    try std.testing.fuzz({}, fuzzGatewayBaseUrl, .{ .corpus = &(seeds ++ @import("fuzz_corpus").gateway_base_url.*) });
}

test "every saved input of the gateway_base_url fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").gateway_base_url, gateway_base_url_buffer_bytes);
}

/// The most bytes of an input that `fuzzGatewayBaseUrl` reads. A saved input past it
/// reads as empty.
const gateway_base_url_buffer_bytes = 256;

fn fuzzGatewayBaseUrl(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [gateway_base_url_buffer_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];

    switch (decide(raw)) {
        // The gateway client trusts an accepted value with the bearer token, so it is a loopback http URL that
        // std.http can write into a request line as it is.
        .accepted => |value| {
            try std.testing.expectEqualStrings(raw, value);
            try std.testing.expect(!url_authority.hasSpaceOrControl(value));
            try std.testing.expect(std.mem.startsWith(u8, value, "http://"));
            const uri = try std.Uri.parse(value);
            try std.testing.expect(uri.user == null);
            try std.testing.expect(uri.password == null);
            try std.testing.expect(uri.port != null and uri.port.? != 0);
            try std.testing.expect(uri.query == null and uri.fragment == null);
            const path = switch (uri.path) {
                .raw => |p| p,
                .percent_encoded => |p| p,
            };
            try std.testing.expect(path.len == 0 or std.mem.eql(u8, path, "/"));
            var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
            const host = try (uri.host orelse return error.TestUnexpectedResult).toRaw(&host_buf);
            try std.testing.expect(isLoopbackHost(host));
        },
        .refused => |refusal| {
            const text = try warningText(alloc, raw, refusal);
            defer alloc.free(text);
            try expectOneSafeLine(text);
        },
        .unset => {},
    }

    // The warning names the origin (`scheme://authority`) of `url_reader.writeDisplay`, so the one URL rule hides its
    // secrets and no path, query, or fragment is echoed; the `url_reader` fuzz target checks that rule.
    const text = try warningText(alloc, raw, .invalid_url);
    defer alloc.free(text);
    try expectOneSafeLine(text);
    const displayed = try url_reader.displayAlloc(alloc, raw);
    defer alloc.free(displayed);
    const origin = originOnly(displayed);
    if (std.mem.find(u8, origin, "://")) |sep| {
        try std.testing.expect(std.mem.findAnyPos(u8, origin, sep + "://".len, "/?#") == null);
    }
    const shown = try alloc.print("{f}", .{text_utils.terminalSafeTextLine(origin)});
    defer alloc.free(shown);
    const prefix = env_name ++ "=";
    try std.testing.expect(std.mem.startsWith(u8, text, prefix));
    const cut = text_utils.utf8BackwardBoundary(shown, max_shown_bytes);
    try std.testing.expect(std.mem.startsWith(u8, text[prefix.len..], shown[0..cut]));
}

fn expectOneSafeLine(text: []const u8) !void {
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    for (text) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
}
