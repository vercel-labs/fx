//! The URL and header rules for a configured HTTP MCP server, checked when
//! fx reads the config.

const std = @import("std");
const mcp_contract = @import("mcp_contract.zig");
const url_authority = @import("../shared/url_authority.zig");

/// Why `validateEndpoint` refuses a URL. Every caller refuses on any of them;
/// the config reader names the reason in its skip note (`project_config.zig`).
pub const EndpointError = error{
    /// It can't be parsed, or its host can't be read.
    InvalidEndpoint,
    /// Plain http to a host other than localhost, 127.0.0.1 and [::1].
    InsecureEndpoint,
    /// A user name or password in the URL.
    EndpointHasCredentials,
    EndpointHasFragment,
    /// A space or an ASCII control character, a byte up to 0x20 or 0x7f.
    EndpointHasSpaceOrControl,
    EndpointNoHost,
    /// Neither https nor http.
    EndpointScheme,
};

pub const HeaderError = error{
    InvalidHeaderName,
    InvalidHeaderValue,
    DuplicateHeader,
    ReservedHeader,
};

pub fn validateEndpoint(url: []const u8) EndpointError!void {
    try validateEndpointParts(url);
    // `std.Uri.parse` takes some bracketed hosts that are no IPv6 literal; they come last, so a URL that was refused
    // for another reason keeps that reason.
    if (url_authority.bracketedAuthorityIsBad(url) or url_authority.authorityPortIsBad(url)) return error.InvalidEndpoint;
}

fn validateEndpointParts(url: []const u8) EndpointError!void {
    const uri = std.Uri.parse(url) catch return error.InvalidEndpoint;
    // This reason comes before the others: a URL with a space or control character may read as a host or a path it does
    // not name.
    if (url_authority.hasSpaceOrControl(url)) return error.EndpointHasSpaceOrControl;
    if (uri.user != null or uri.password != null) return error.EndpointHasCredentials;
    if (uri.fragment != null) return error.EndpointHasFragment;
    const host_component = uri.host orelse return error.EndpointNoHost;

    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.EndpointScheme;

    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = host_component.toRaw(&host_buf) catch return error.InvalidEndpoint;
    if (!(std.mem.eql(u8, host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "[::1]")))
    {
        return error.InsecureEndpoint;
    }
}

/// An `oauth.resource`: an endpoint `validateEndpoint` takes, whose host and
/// path fit fx's buffers.
pub fn validateOAuthResource(url: []const u8) error{InvalidOAuthResource}!void {
    validateEndpoint(url) catch return error.InvalidOAuthResource;
    const uri = std.Uri.parse(url) catch return error.InvalidOAuthResource;
    const host_component = uri.host orelse return error.InvalidOAuthResource;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    _ = host_component.toRaw(&host_buf) catch return error.InvalidOAuthResource;
    var path_buf: [4096]u8 = undefined;
    _ = uri.path.toRaw(&path_buf) catch return error.InvalidOAuthResource;
}

/// An `oauth.client_metadata_url`: an HTTPS document with a path, and no
/// credentials, fragment, space or control character. fx sends it as its
/// `client_id`, and the authorization server fetches it.
pub fn validateClientMetadataUrl(url: []const u8) error{InvalidClientMetadataUrl}!void {
    if (url_authority.hasSpaceOrControl(url)) return error.InvalidClientMetadataUrl;
    if (url_authority.bracketedAuthorityIsBad(url) or url_authority.authorityPortIsBad(url)) return error.InvalidClientMetadataUrl;
    const uri = std.Uri.parse(url) catch return error.InvalidClientMetadataUrl;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.host == null or
        uri.user != null or uri.password != null or uri.fragment != null)
    {
        return error.InvalidClientMetadataUrl;
    }
    var path_buffer: [4096]u8 = undefined;
    const path = uri.path.toRaw(&path_buffer) catch
        return error.InvalidClientMetadataUrl;
    if (std.mem.trim(u8, path, "/").len == 0) {
        return error.InvalidClientMetadataUrl;
    }
}

pub fn validateStaticHeaders(headers: []const mcp_contract.McpHttpHeader) HeaderError!void {
    for (headers, 0..) |header, index| {
        if (!isHttpToken(header.name)) return error.InvalidHeaderName;
        if (!isValidHeaderValue(header.value)) return error.InvalidHeaderValue;
        if (isReservedHeader(header.name)) return error.ReservedHeader;

        for (headers[0..index]) |previous| {
            if (std.ascii.eqlIgnoreCase(previous.name, header.name)) {
                return error.DuplicateHeader;
            }
        }
    }
}

fn isHttpToken(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        switch (byte) {
            '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => {},
            else => return false,
        }
    }
    return true;
}

fn isValidHeaderValue(value: []const u8) bool {
    for (value) |byte| {
        if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return false;
    }
    return true;
}

fn isReservedHeader(name: []const u8) bool {
    const reserved = [_][]const u8{
        "accept",
        "accept-encoding",
        "connection",
        "content-length",
        "content-type",
        "host",
        "last-event-id",
        "mcp-method",
        "mcp-name",
        "mcp-protocol-version",
        "mcp-session-id",
        "transfer-encoding",
    };
    for (reserved) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return true;
    }
    const prefix = "mcp-param-";
    return name.len >= prefix.len and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix);
}

test "MCP endpoint policy accepts HTTPS and loopback HTTP, with or without a port" {
    try validateEndpoint("https://mcp.example.com/rpc?workspace=one");
    try validateEndpoint("http://localhost:4321/mcp");
    try validateEndpoint("http://127.0.0.1:4321/mcp");
    try validateEndpoint("http://[::1]:4321/mcp");
    try validateEndpoint("http://localhost/mcp");
    try validateEndpoint("http://127.0.0.1/mcp");
    try validateEndpoint("http://[::1]/mcp");

    try std.testing.expectError(error.InsecureEndpoint, validateEndpoint("http://example.com/mcp"));
    try std.testing.expectError(error.EndpointHasCredentials, validateEndpoint("https://user@example.com/mcp"));
    try std.testing.expectError(error.EndpointHasFragment, validateEndpoint("https://example.com/mcp#fragment"));
}

test "plain http to a public host is InsecureEndpoint, with or without a port" {
    try std.testing.expectError(error.InsecureEndpoint, validateEndpoint("http://example.com/mcp"));
    try std.testing.expectError(error.InsecureEndpoint, validateEndpoint("http://example.com:80/mcp"));
    try std.testing.expectError(error.InsecureEndpoint, validateEndpoint("http://192.168.1.10/mcp"));
}

test "MCP endpoint policy names why it refuses a URL, and accepts what it did" {
    const refused = [_]struct { url: []const u8, why: EndpointError }{
        .{ .url = "http://example.com/mcp", .why = error.InsecureEndpoint },
        .{ .url = "http://example.com:8080/mcp", .why = error.InsecureEndpoint },
        .{ .url = "http://localhost.:8080/mcp", .why = error.InsecureEndpoint },
        .{ .url = "http://127.0.0.2:8080/mcp", .why = error.InsecureEndpoint },
        .{ .url = "https://u:p@x.example/mcp", .why = error.EndpointHasCredentials },
        .{ .url = "https://x.example/mcp#part", .why = error.EndpointHasFragment },
        .{ .url = "https:///mcp", .why = error.EndpointNoHost },
        .{ .url = "ftp://x.example/mcp", .why = error.EndpointScheme },
        .{ .url = "https://", .why = error.InvalidEndpoint },
        .{ .url = "https://x.example:99999/mcp", .why = error.InvalidEndpoint },
        .{ .url = "https://x y/mcp", .why = error.EndpointHasSpaceOrControl },
    };
    for (refused) |c| try std.testing.expectError(c.why, validateEndpoint(c.url));
    // The scheme is not case-sensitive here (add's own prefix check is).
    for ([_][]const u8{ "HTTPS://x.example/mcp", "HTTP://LOCALHOST:8080/mcp", "http://127.0.0.1:80/" }) |url| try validateEndpoint(url);
}

test "an endpoint with a space or control character is refused for that, before the other reasons a URL can have, so no request line holds it" {
    var bytes: [0x22]u8 = undefined;
    for (bytes[0..0x21], 0..) |*byte, b| byte.* = @intCast(b);
    bytes[0x21] = 0x7f;
    for (bytes) |byte| {
        // In the path, in the host, at the end, and in a URL with another fault.
        const forms = [_][2][]const u8{
            .{ "http://[::1]:4321/mcp", "X-Injected:1" },
            .{ "https://x", "y.example/mcp" },
            .{ "https://x.example/mcp", "" },
            .{ "http://example.com/mcp", "#part" },
        };
        for (forms) |form| {
            var buffer: [64]u8 = undefined;
            const url = try std.mem.print(&buffer, "{s}{c}{s}", .{ form[0], byte, form[1] });
            try std.testing.expectError(error.EndpointHasSpaceOrControl, validateEndpoint(url));
            try std.testing.expectError(error.InvalidOAuthResource, validateOAuthResource(url));
        }
    }
    try std.testing.expectError(error.EndpointHasSpaceOrControl, validateEndpoint("http://[::1]:4321/mcp\r\nX-Injected:1"));
    // A string that is no URL at all keeps the words for that.
    try std.testing.expectError(error.InvalidEndpoint, validateEndpoint("not a url"));
    // Every other byte is left to the other rules.
    try validateEndpoint("https://x.example/mcp~!$&'()*+,;=:@");
    try validateEndpoint("https://x.example/\xc3\xa9");
}

test "an OAuth resource and client metadata URL follow fx's URL rules" {
    try validateOAuthResource("https://api.example.com/mcp?tenant=one");
    try validateOAuthResource("http://localhost:9876/mcp");
    try std.testing.expectError(error.InvalidOAuthResource, validateOAuthResource("http://api.example.com/mcp"));
    try validateOAuthResource("http://localhost/mcp");
    try std.testing.expectError(error.InvalidOAuthResource, validateOAuthResource("https://user@api.example.com/mcp"));
    try std.testing.expectError(error.InvalidOAuthResource, validateOAuthResource("https://api.example.com/mcp#part"));

    try validateClientMetadataUrl("https://fx.example.com/client.json");
    try std.testing.expectError(error.InvalidClientMetadataUrl, validateClientMetadataUrl("http://fx.example.com/client.json"));
    try std.testing.expectError(error.InvalidClientMetadataUrl, validateClientMetadataUrl("https://fx.example.com/"));
    try std.testing.expectError(error.InvalidClientMetadataUrl, validateClientMetadataUrl("https://fx.example.com/client.json#part"));
}

test "a client metadata URL with a space in it is refused" {
    try std.testing.expectError(error.InvalidClientMetadataUrl, validateClientMetadataUrl("https://fx.example.com/my client.json"));
}

test "a client metadata URL with a CR in it is refused" {
    try std.testing.expectError(error.InvalidClientMetadataUrl, validateClientMetadataUrl("https://fx.example.com/client.json\rX-Injected:1"));
}

test "a client metadata URL with an LF in it is refused" {
    try std.testing.expectError(error.InvalidClientMetadataUrl, validateClientMetadataUrl("https://fx.example.com/client.json\nX-Injected:1"));
}

test "a client metadata URL with a DEL in it is refused" {
    try std.testing.expectError(error.InvalidClientMetadataUrl, validateClientMetadataUrl("https://fx.example.com/client\x7f.json"));
}

test "a client metadata URL with any byte up to 0x20 or 0x7f is refused wherever it is, and one without such a byte is taken as before" {
    var bytes: [0x22]u8 = undefined;
    for (bytes[0..0x21], 0..) |*byte, b| byte.* = @intCast(b);
    bytes[0x21] = 0x7f;
    for (bytes) |byte| {
        // In the host, in the path, at the end, and before a header of the URL's own.
        const forms = [_][2][]const u8{
            .{ "https://fx", ".example.com/client.json" },
            .{ "https://fx.example.com/client", ".json" },
            .{ "https://fx.example.com/client.json", "" },
            .{ "https://fx.example.com/client.json", "\nX-Injected:1" },
        };
        for (forms) |form| {
            var buffer: [64]u8 = undefined;
            const url = try std.mem.print(&buffer, "{s}{c}{s}", .{ form[0], byte, form[1] });
            std.testing.expectError(error.InvalidClientMetadataUrl, validateClientMetadataUrl(url)) catch |err| {
                std.debug.print("byte 0x{x:0>2} in {s}{s}\n", .{ byte, form[0], form[1] });
                return err;
            };
        }
    }
    try std.testing.expectError(error.InvalidClientMetadataUrl, validateClientMetadataUrl("https://fx.example.com/client.json\r\nX-Injected:1"));
    // Percent escapes and bytes past 0x7f are left to the other rules.
    for ([_][]const u8{ "https://fx.example.com/client.json", "https://fx.example.com/my%20client.json", "https://fx.example.com/client%0A.json", "https://fx.example.com/\xc3\xa9.json" }) |url| {
        try validateClientMetadataUrl(url);
    }
}

test "an endpoint, an OAuth resource and a client metadata URL refuse a bracketed host that is no IPv6 literal and a port" {
    // `std.Uri.parse` takes each of these but the last two: it finds the last `]` and the last `:`, and reads `http://[::1]evil.test:8080/mcp`
    // as host `[::1]` and port 8080. It refuses the last two itself, an empty port and one past 65535.
    const refused = [_][]const u8{
        "https://[]/mcp",                 "https://[]:443/mcp",    "https://[::1]:foo]/mcp",
        "https://[::1]::1]/mcp",          "https://[::1]]/mcp",    "https://[::1]:80]/mcp",
        "http://[::1]evil.test:8080/mcp", "https://[]:80/mcp",     "https://[::1]]:80/mcp",
        "https://[::1]evil.test/mcp",     "https://[::1]:/mcp",    "https://[::1]:65536/mcp",
        "https://[::1]:+80/mcp",          "https://[::1]:8_0/mcp", "https://example.test:+80/mcp",
        "https://example.test:8_0/mcp",
    };
    for (refused) |url| {
        std.testing.expectError(error.InvalidEndpoint, validateEndpoint(url)) catch |err| {
            std.debug.print("url {s}\n", .{url});
            return err;
        };
        try std.testing.expectError(error.InvalidOAuthResource, validateOAuthResource(url));
    }
    for ([_][]const u8{ "https://[]/client.json", "https://[::1]:foo]/client.json", "https://[::1]evil.test/client.json", "https://[::1]::1]/client.json" }) |url| {
        try std.testing.expectError(error.InvalidClientMetadataUrl, validateClientMetadataUrl(url));
    }
    // A bracketed host with a port of digits that fit stays as it was; a sign or a separator is no port.
    for ([_][]const u8{ "https://[::1]/mcp", "https://[fe80::1]:443/mcp", "http://[::1]:8080/mcp", "http://[::1]/mcp" }) |url| {
        try validateEndpoint(url);
        try validateOAuthResource(url);
    }
    try validateClientMetadataUrl("https://[::1]:8443/client.json");
}

test "MCP static headers reject malformed duplicate and protocol-owned names" {
    const valid = [_]mcp_contract.McpHttpHeader{
        .{ .name = @constCast("Authorization"), .value = @constCast("Bearer redacted") },
        .{ .name = @constCast("X-Workspace"), .value = @constCast("one") },
    };
    try validateStaticHeaders(&valid);

    const duplicate = [_]mcp_contract.McpHttpHeader{
        .{ .name = @constCast("X-Workspace"), .value = @constCast("one") },
        .{ .name = @constCast("x-workspace"), .value = @constCast("two") },
    };
    try std.testing.expectError(error.DuplicateHeader, validateStaticHeaders(&duplicate));

    const invalid_name = [_]mcp_contract.McpHttpHeader{
        .{ .name = @constCast("Bad Header"), .value = @constCast("value") },
    };
    try std.testing.expectError(error.InvalidHeaderName, validateStaticHeaders(&invalid_name));

    const injected = [_]mcp_contract.McpHttpHeader{
        .{ .name = @constCast("X-Test"), .value = @constCast("one\r\ntwo") },
    };
    try std.testing.expectError(error.InvalidHeaderValue, validateStaticHeaders(&injected));

    const reserved = [_]mcp_contract.McpHttpHeader{
        .{ .name = @constCast("Mcp-Param-Region"), .value = @constCast("override") },
    };
    try std.testing.expectError(error.ReservedHeader, validateStaticHeaders(&reserved));

    const legacy_reserved = [_]mcp_contract.McpHttpHeader{
        .{ .name = @constCast("MCP-Session-Id"), .value = @constCast("override") },
    };
    try std.testing.expectError(error.ReservedHeader, validateStaticHeaders(&legacy_reserved));
}
