//! A Codex-compatible endpoint the user names in place of ChatGPT's: its base
//! URL and API key from the environment. Both must be set. While they are,
//! the Codex provider sends its Responses and model catalog requests there
//! with the key, and no request carries the key to OpenAI.

const std = @import("std");
const io_mod = @import("../shared/io.zig");

pub const base_url_env = "FX_CODEX_BASE_URL";
pub const api_key_env = "FX_CODEX_API_KEY";

/// The account ID a credential for the endpoint carries inside fx. It is
/// never sent.
pub const placeholder_account_id = "custom-codex-endpoint";

pub const Endpoint = struct {
    /// Without a trailing slash. Borrowed from the environment.
    base_url: []const u8,
    /// Borrowed from the environment.
    api_key: []const u8,
};

/// The configured endpoint, or null when either variable is unset, empty, or
/// unusable.
pub fn configured() ?Endpoint {
    const base = normalizedBase(io_mod.getenv(base_url_env) orelse return null) orelse return null;
    const key = std.mem.trim(u8, io_mod.getenv(api_key_env) orelse return null, " \t\r\n");
    if (!usableKey(key)) return null;
    return .{ .base_url = base, .api_key = key };
}

pub fn active() bool {
    return configured() != null;
}

fn normalizedBase(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r\n"), "/");
    const rest = if (std.mem.startsWith(u8, trimmed, "https://"))
        trimmed["https://".len..]
    else if (std.mem.startsWith(u8, trimmed, "http://"))
        trimmed["http://".len..]
    else
        return null;
    if (rest.len == 0 or trimmed.len > 2048) return null;
    for (trimmed) |byte| if (byte < 0x21 or byte > 0x7e or byte == '?' or byte == '#') return null;
    return trimmed;
}

fn usableKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 4096) return false;
    for (key) |byte| if (byte < 0x21 or byte > 0x7e) return false;
    return true;
}

test "a custom Codex endpoint base URL loses its trailing slash and refuses other schemes" {
    try std.testing.expectEqualStrings("https://example.com/v1", normalizedBase(" https://example.com/v1/ ").?);
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", normalizedBase("http://127.0.0.1:8080").?);
    for ([_][]const u8{ "", "example.com/v1", "ftp://example.com", "https://", "https://example.com/v1?x=1", "https://exa mple.com" }) |bad| {
        try std.testing.expect(normalizedBase(bad) == null);
    }
    try std.testing.expect(usableKey("sk-abc") and !usableKey("") and !usableKey("a b"));
}
