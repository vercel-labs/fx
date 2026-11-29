//! The one rule for the URL of an elicitation. The engine reads a URL question with it (`elicitation.parse`) and the host
//! reads the same question with it (`core/mcp/elicitation.zig`), so the two never differ. It is not the rule for an OAuth
//! redirect or discovery URL: those follow RFC 8252 (`auth/discovery.zig` `secureOrLoopback`). Pure; nothing allocates.

const std = @import("std");

/// What fx makes of the URL a server asked the user to open.
pub const Verdict = enum {
    /// `https`, or `http` to `localhost`, `127.0.0.1` or `[::1]`: fx may show it.
    ok,
    /// A URL fx read and will not open: `http` to any other host (other `127.x` and `*.localhost` too), `ftp`, and every
    /// other scheme. fx declines the question and says why.
    unsafe,
    /// A string fx cannot read as a URL: no parse, userinfo, no host, or whitespace around it. The question is refused.
    unreadable,
};

/// Whitespace that makes a URL unreadable when it is at either end.
const edge_whitespace = " \t\r\n";

pub fn classify(url: []const u8) Verdict {
    if (url.len == 0) return .unreadable;
    if (!std.mem.eql(u8, url, std.mem.trim(u8, url, edge_whitespace))) return .unreadable;
    const uri = std.Uri.parse(url) catch return .unreadable;
    if (uri.user != null or uri.password != null) return .unreadable;
    var buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = hostOf(uri, &buffer) orelse return .unreadable;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return .ok;
    return if (isLoopbackHttp(uri, host)) .ok else .unsafe;
}

/// The host of `url` as it is shown to the person, null when `url` has none. For a URL `classify` calls `ok`. The
/// bytes are `buffer`'s or `url`'s.
pub fn hostOf(uri: std.Uri, buffer: *[std.Io.net.HostName.max_len]u8) ?[]const u8 {
    const component = uri.host orelse return null;
    const host = component.toRaw(buffer) catch return null;
    return if (host.len == 0) null else host;
}

fn isLoopbackHttp(uri: std.Uri, host: []const u8) bool {
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "[::1]");
}

test "the verdict of every class of URL, as core read them before the engine shared the rule" {
    const cases = [_]struct { url: []const u8, want: Verdict }{
        .{ .url = "https://example.test/x", .want = .ok },
        .{ .url = "http://localhost:1/x", .want = .ok },
        .{ .url = "http://127.0.0.1/x", .want = .ok },
        .{ .url = "http://[::1]/x", .want = .ok },
        .{ .url = "http://127.0.0.2/x", .want = .unsafe },
        .{ .url = "http://a.localhost/x", .want = .unsafe },
        .{ .url = "https://u@example.test/x", .want = .unreadable },
        .{ .url = "https://example.test/x ", .want = .unreadable },
        .{ .url = " https://example.test/x", .want = .unreadable },
        .{ .url = "http://example.test/x", .want = .unsafe },
        .{ .url = "ftp://example.test/x", .want = .unsafe },
        .{ .url = "not a url", .want = .unreadable },
        .{ .url = "HTTPS://EXAMPLE.TEST/x", .want = .ok },
        .{ .url = "HTTP://LOCALHOST/x", .want = .ok },
        .{ .url = "http://127.1/x", .want = .unsafe },
        .{ .url = "http://127.0.0.1.example.test/x", .want = .unsafe },
        .{ .url = "https://exa mple.test/x", .want = .ok },
        .{ .url = "https://example.test/x y", .want = .ok },
        .{ .url = "https://example.test/x\n", .want = .unreadable },
        .{ .url = "https://example.test:99999/x", .want = .unreadable },
        .{ .url = "https://example.test:/x", .want = .unreadable },
        .{ .url = "http://[::1]:8080/x", .want = .ok },
        .{ .url = "http://[::2]/x", .want = .unsafe },
        .{ .url = "https://[::1/x", .want = .unreadable },
        .{ .url = "https:///x", .want = .unreadable },
        .{ .url = "https://:80/x", .want = .unreadable },
        .{ .url = "http://localhost./x", .want = .unsafe },
        .{ .url = "https://example.test/x#frag", .want = .ok },
        .{ .url = "https://user:pw@example.test/x", .want = .unreadable },
        .{ .url = "http://127.0.0.1@example.test/x", .want = .unreadable },
        .{ .url = "http://0.0.0.0/x", .want = .unsafe },
        .{ .url = "http://[::ffff:127.0.0.1]/x", .want = .unsafe },
        .{ .url = "https://example.test", .want = .ok },
        .{ .url = "http://LocalHost:80/x", .want = .ok },
        .{ .url = "http://127.255.255.254/x", .want = .unsafe },
        .{ .url = "https://\xc3\xa9.test/x", .want = .ok },
    };
    for (cases) |case| {
        std.testing.expectEqual(case.want, classify(case.url)) catch |err| {
            std.debug.print("url {s}\n", .{case.url});
            return err;
        };
    }
}

test "an empty string, whitespace alone and a missing host are unreadable, and every edge whitespace byte makes a URL so" {
    for ([_][]const u8{ "", " ", "\t", "https://", "http://:1/x" }) |url| {
        try std.testing.expectEqual(Verdict.unreadable, classify(url));
    }
    for ([_]u8{ ' ', '\t', '\r', '\n' }) |byte| {
        var before: [32]u8 = undefined;
        const lead = try std.mem.print(&before, "{c}https://example.test/x", .{byte});
        try std.testing.expectEqual(Verdict.unreadable, classify(lead));
        var after: [32]u8 = undefined;
        const trail = try std.mem.print(&after, "https://example.test/x{c}", .{byte});
        try std.testing.expectEqual(Verdict.unreadable, classify(trail));
    }
}

test "the host a person is shown is the one the verdict read" {
    var buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const uri = try std.Uri.parse("http://[::1]:4321/callback");
    try std.testing.expectEqualStrings("[::1]", hostOf(uri, &buffer).?);
    const named = try std.Uri.parse("https://Example.test/x");
    try std.testing.expectEqualStrings("Example.test", hostOf(named, &buffer).?);
}
