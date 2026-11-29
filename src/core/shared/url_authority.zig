//! The one check of a bracketed URL authority for the places in core and the gateway that read a URL with
//! `std.Uri.parse`. That parser finds the last `]` and the last `:` of an authority that starts with `[`, so it takes
//! `https://[]/x` and `https://[::1]:foo]/x`, and reads `http://[::1]evil.test:8080/x` as host `[::1]` and port 8080,
//! dropping `evil.test`. The MCP engine imports only `std` and its own files, so `src/mcp/protocol/elicitation_url.zig`
//! keeps its own copy of this rule; a test in `src/core/mcp_host/wire_tests.zig` holds the two together. Pure; nothing
//! allocates.

const std = @import("std");

/// Whether the authority of `url` starts with `[` and is not an IPv6 literal that only a port follows: no `]`, an empty
/// `[]`, or after the first `]` anything but a port, which is `:` and then a number that fits 16 bits (the way
/// `discovery.parseUrl` reads one, so a signed port and `_` between digits stay as `std.Uri` takes them). A URL with
/// another kind of authority is not bad here.
pub fn bracketedAuthorityIsBad(url: []const u8) bool {
    const separator = std.mem.find(u8, url, "://") orelse return false;
    const after = url[separator + 3 ..];
    const authority = after[0 .. std.mem.findAny(u8, after, "/?#") orelse after.len];
    if (authority.len == 0 or authority[0] != '[') return false;
    const close = std.mem.findScalar(u8, authority, ']') orelse return true;
    if (close == 1) return true;
    const tail = authority[close + 1 ..];
    if (tail.len == 0) return false;
    return tail[0] != ':' or !isPort(tail[1..]);
}

fn isPort(digits: []const u8) bool {
    _ = std.fmt.parseInt(u16, digits, 10) catch return false;
    return true;
}

/// Forms the rule refuses, and forms it leaves alone. The engine's copy answers the same on every row
/// (`src/core/mcp_host/wire_tests.zig`).
pub const bad_forms = [_][]const u8{
    "https://[]/x",                "https://[]:443/x",      "https://[]:0/x",            "https://[]?a=1",
    "https://[]#a",                "https://[]",            "https://[]:]",              "https://[::1]:foo]",
    "https://[::1]:80]",           "https://[::1]:80]/x",   "http://[]/x",               "http://[::1]:80]/x",
    "http://[]",                   "https://[::1]:/x",      "http://[::1]:/x",           "https://[::1]:65536/x",
    "https://[::1]:99999999999/x", "https://[::1]:-1/x",    "https://[::1]:0x50/x",      "https://[::1]:\xd9\xa8/x",
    "https://[::1]]/x",            "https://[::1]]:80/x",   "https://[[::1]]/x",         "https://[",
    "https://[/x",                 "https://[::1",          "https://[::1:80/x",         "https://[::1]x/x",
    "https://[::1]:80x/x",         "https://[::1]:80:80/x", "https://[]]/x",             "http://[::1]evil.test:8080/x",
    "http://[::1]\xc2\xa0:8080/x", "https://[::1]::1]",     "https://[::1]@evil.test/x",
};

pub const good_forms = [_][]const u8{
    "https://[::1]/x",              "https://[::1]:443/x",    "https://[::1]:0/x",       "https://[::1]:65535/x",
    "https://[::1]",                "https://[::1]?a=1",      "https://[::1]#a",         "http://[::1]:80/x",
    "https://[fe80::1]:1/x",        "https://[::2]/x",        "http://[::1]:4321/mcp",   "https://[::1]:+80/x",
    "https://[::1]:8_0/x",          "https://example.test/x", "http://localhost:8080/x", "http://127.0.0.1:1234/token",
    "https://example.test:99999/x", "not a url",              "",                        "https://u@example.test/x",
    "https://example.test:443]/x",  "https:///x",             "http://:80/x",            "https://exa]mple.test/x",
};

test "the rule refuses a bracketed authority that is no IPv6 literal with at most a port, and nothing else" {
    for (bad_forms) |url| {
        std.testing.expect(bracketedAuthorityIsBad(url)) catch |err| {
            std.debug.print("url {s}\n", .{url});
            return err;
        };
    }
    for (good_forms) |url| {
        std.testing.expect(!bracketedAuthorityIsBad(url)) catch |err| {
            std.debug.print("url {s}\n", .{url});
            return err;
        };
    }
}
