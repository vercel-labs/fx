//! The connection `FX_BASE_URL` names. One variable points fx at a server that
//! speaks one of fx's protocols, so a run needs no `providers` entry in
//! settings.json: the URL's path picks the protocol when it names one,
//! `FX_PROTOCOL` picks it when the path does not, and `FX_API_KEY` supplies the
//! bearer token when the server wants one. The connection is named `env` on
//! every surface that names a provider, and it wins over a connection of that
//! name in a settings file, as a flag wins over the settings
//! (`fx-cli-shape`, precedence).
//!
//! A refused variable fails the run instead of falling back to the settings'
//! provider: the variable names where prompts go, and sending them anywhere
//! else would ignore what the person asked for (`RULES.md` R4.7).

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const configured_provider = @import("configured_provider.zig");
const model_provider = @import("model_provider.zig");

const Allocator = std.mem.Allocator;

pub const base_url_env = "FX_BASE_URL";
pub const protocol_env = "FX_PROTOCOL";
pub const api_key_env = "FX_API_KEY";

/// The connection's name wherever fx names a provider: `--provider env`,
/// `fx provider`, a saved session, and the model picker.
pub const id = "env";

/// Why the variables are refused. Each is also how the failure travels to the
/// surfaces that print it (`config_runtime.configuredProviderMessage`).
pub const Refusal = error{
    /// `FX_BASE_URL` is not a URL a connection may hold.
    EnvConnectionUrl,
    /// `FX_BASE_URL` is plain http to a host that is not loopback.
    EnvConnectionInsecure,
    /// `FX_BASE_URL` is longer than a connection's base URL may be.
    EnvConnectionLength,
    /// `FX_PROTOCOL` is not one of the three protocols.
    EnvConnectionProtocol,
    /// The URL's path names no protocol and `FX_PROTOCOL` does not say.
    EnvConnectionEndpoint,
    /// `FX_PROTOCOL` is set with no `FX_BASE_URL`.
    EnvConnectionWithoutBaseUrl,
    /// Every connection fx supports already exists, so the env one has no slot.
    EnvConnectionLimit,
};

/// What `FX_BASE_URL` asks for, borrowed from the value it was read from.
pub const Spec = struct {
    /// The base URL requests go to, without the protocol's own request path.
    base_url: []const u8,
    protocol: configured_provider.Protocol,
    /// Whether `FX_API_KEY` holds a key, which fx sends as a bearer token.
    key: bool,
};

/// Whether `FX_BASE_URL` names a connection this process reads. A blank value
/// names nothing, as every `FX_*` override treats it.
pub fn requested() bool {
    return io_mod.envOverrideText(base_url_env) != null;
}

/// The provider a connection from the environment is named, for
/// `settings.provider` and the sessions saved on it.
pub fn providerId() model_provider.ProviderId {
    return model_provider.parse(id).?;
}

/// The connection the environment names, or null when `FX_BASE_URL` is unset
/// or blank. Reads the process environment; `spec` holds the rules.
pub fn read() Refusal!?Spec {
    const base = io_mod.envOverrideText(base_url_env);
    const protocol_text = io_mod.envOverrideText(protocol_env);
    const key = io_mod.envOverrideText(api_key_env) != null;
    if (base == null) {
        // FX_PROTOCOL alone names no endpoint, so fx refuses it rather than
        // ignore a variable that says what the person meant to do. FX_API_KEY
        // alone says nothing about fx: other tools read that name for their
        // own keys, so it stays theirs until an endpoint asks for it.
        if (protocol_text != null) return error.EnvConnectionWithoutBaseUrl;
        return null;
    }
    return try spec(base.?, protocol_text, key);
}

/// `Spec` for a `FX_BASE_URL` value, or the reason it is refused. Pure: the
/// result borrows `base_value`.
pub fn spec(base_value: []const u8, protocol_value: ?[]const u8, key: bool) Refusal!Spec {
    // Only http and https reach a connection. `baseUrl` reports any other
    // scheme as an insecure address, which reads as plain http to a host.
    if (!hasHttpScheme(base_value)) return error.EnvConnectionUrl;
    const normalized = configured_provider.baseUrl(base_value) catch |err| return switch (err) {
        error.InvalidBaseUrl => error.EnvConnectionUrl,
        error.InsecureBaseUrl => error.EnvConnectionInsecure,
        error.LimitExceeded => error.EnvConnectionLength,
    };
    const named = if (protocol_value) |name|
        std.meta.stringToEnum(configured_provider.Protocol, name) orelse return error.EnvConnectionProtocol
    else
        null;
    const protocol = named orelse inferProtocol(normalized) orelse return error.EnvConnectionEndpoint;
    return .{
        .base_url = endpointPrefix(normalized, protocol),
        .protocol = protocol,
        .key = key,
    };
}

/// Whether `url` starts with an http or https scheme, the only kinds a
/// connection sends to.
fn hasHttpScheme(url: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(url, "https://") or std.ascii.startsWithIgnoreCase(url, "http://");
}

/// The protocol `url`'s path names, or null when the path could be more than
/// one. A URL may hold the endpoint a server's docs show (`/v1/messages`), and
/// then its path names the protocol; `/v1` alone is the prefix every
/// OpenAI-compatible server serves, so it is the safe guess.
fn inferProtocol(url: []const u8) ?configured_provider.Protocol {
    const uri = std.Uri.parse(url) catch return null;
    const path = uri.path.percent_encoded;
    // A path that ends a protocol's request path names that protocol:
    // `/v1/messages` is Anthropic's endpoint, not OpenAI's.
    for ([_]configured_provider.Protocol{ .@"anthropic-messages", .@"openai-responses", .@"openai-chat-completions" }) |protocol| {
        if (std.mem.endsWith(u8, path, protocol.request_path())) return protocol;
    }
    if (path.len == 0 or std.mem.eql(u8, path, "/") or std.mem.endsWith(u8, path, "/v1")) return .@"openai-chat-completions";
    return null;
}

/// `url` without the protocol's request path at its end, so `FX_BASE_URL` takes
/// the endpoint a person copied from a server's docs as well as its prefix.
fn endpointPrefix(url: []const u8, protocol: configured_provider.Protocol) []const u8 {
    const request_path = protocol.request_path();
    if (url.len > request_path.len and std.mem.endsWith(u8, url, request_path)) return url[0 .. url.len - request_path.len];
    return url;
}

/// The connection `spec` describes, for a registry's arena.
fn build(owned: Allocator, spec_value: Spec) Allocator.Error!configured_provider.Definition {
    return .{
        .id = id,
        .protocol = spec_value.protocol,
        .base_url = try owned.dupe(u8, spec_value.base_url),
        .auth = if (spec_value.key) .{ .bearer = api_key_env } else .none,
        // A server that speaks one of these protocols takes fx's tools, and a
        // connection from the environment has no settings to say otherwise.
        // Its context window stays unknown, as fx does not guess one.
        .model_defaults = .{ .id = "", .supports_tool_use = true },
    };
}

/// Adds the connection `FX_BASE_URL` names to `registry`, first in its list and
/// in place of a connection with the same name. Consumes `registry` on success
/// and leaves nothing owned on error. A registry with no arena is empty, so the
/// result's arena owns every definition (`RULES.md` R1.8).
pub fn withConnection(alloc: Allocator, registry: ?configured_provider.Registry) (Refusal || Allocator.Error)!?configured_provider.Registry {
    const spec_value = (try read()) orelse return registry;
    var base: configured_provider.Registry = registry orelse .{};
    var fresh_arena: ?*std.heap.ArenaAllocator = null;
    errdefer if (fresh_arena) |arena| {
        arena.deinit();
        alloc.destroy(arena);
    };
    if (base.arena == null) {
        // A view borrows another registry's definitions; adding to it would
        // point at memory that registry frees.
        std.debug.assert(base.definitions.len == 0);
        const arena = try alloc.create(std.heap.ArenaAllocator);
        arena.* = .init(alloc);
        fresh_arena = arena;
        base = .{ .arena = arena, .definitions = &.{}, .warnings = base.warnings };
    }
    const owned = base.arena.?.allocator();
    const replaced = base.get(id) != null;
    if (!replaced and base.definitions.len >= configured_provider.max_providers) return error.EnvConnectionLimit;
    const definition = try build(owned, spec_value);
    const definitions = try owned.alloc(configured_provider.Definition, base.definitions.len + 1 - @intFromBool(replaced));
    definitions[0] = definition;
    var index: usize = 1;
    for (base.definitions) |existing| {
        if (std.mem.eql(u8, existing.id, id)) continue;
        definitions[index] = existing;
        index += 1;
    }
    return .{ .definitions = definitions, .warnings = base.warnings, .arena = base.arena };
}

/// fx's words for a refused variable, or null for any other error.
pub fn failureText(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.EnvConnectionUrl => base_url_env ++ " is not an http or https URL, or has a user, query, or fragment; give the server's API URL, such as http://127.0.0.1:4010/v1",
        error.EnvConnectionInsecure => base_url_env ++ " uses http to a host that is not localhost; use https, or http only for localhost, 127.0.0.1, or [::1]",
        error.EnvConnectionLength => base_url_env ++ " is longer than fx accepts; give the server's API URL",
        error.EnvConnectionProtocol => protocol_env ++ " is not openai-chat-completions, openai-responses, or anthropic-messages",
        error.EnvConnectionEndpoint => "the path in " ++ base_url_env ++ " names no protocol; set " ++ protocol_env ++ " to openai-chat-completions, openai-responses, or anthropic-messages",
        error.EnvConnectionWithoutBaseUrl => protocol_env ++ " is read only with " ++ base_url_env ++ "; set it to the server's API URL, or unset " ++ protocol_env,
        error.EnvConnectionLimit => "fx already holds every connection it supports, so " ++ base_url_env ++ " has no slot",
        else => null,
    };
}

test "a URL that names an endpoint picks its protocol and keeps the prefix" {
    const cases = [_]struct { url: []const u8, base: []const u8, protocol: configured_provider.Protocol }{
        .{ .url = "http://127.0.0.1:4010/v1/chat/completions", .base = "http://127.0.0.1:4010/v1", .protocol = .@"openai-chat-completions" },
        .{ .url = "http://127.0.0.1:4010/v1/responses", .base = "http://127.0.0.1:4010/v1", .protocol = .@"openai-responses" },
        .{ .url = "https://api.anthropic.com/v1/messages", .base = "https://api.anthropic.com/v1", .protocol = .@"anthropic-messages" },
        .{ .url = "https://api.example.com/messages", .base = "https://api.example.com", .protocol = .@"anthropic-messages" },
        // A trailing slash is dropped before the endpoint's own path is.
        .{ .url = "https://api.anthropic.com/v1/messages/", .base = "https://api.anthropic.com/v1", .protocol = .@"anthropic-messages" },
    };
    for (cases) |case| {
        const built = try spec(case.url, null, false);
        try std.testing.expectEqualStrings(case.base, built.base_url);
        try std.testing.expectEqual(case.protocol, built.protocol);
    }
}

test "a bare v1 prefix is OpenAI's, and any other path asks for FX_PROTOCOL" {
    for ([_][]const u8{ "http://127.0.0.1:4010/v1", "https://api.example.com/v1", "https://api.example.com/api/v1", "https://api.example.com" }) |url| {
        const built = try spec(url, null, false);
        try std.testing.expectEqual(configured_provider.Protocol.@"openai-chat-completions", built.protocol);
    }
    for ([_][]const u8{ "https://api.example.com/v1beta", "https://api.example.com/openai", "https://api.example.com/v2" }) |url| {
        try std.testing.expectError(error.EnvConnectionEndpoint, spec(url, null, false));
    }
}

test "FX_PROTOCOL picks the protocol and the URL still loses the endpoint path" {
    const built = try spec("https://api.example.com/v1/responses", "openai-responses", false);
    try std.testing.expectEqual(configured_provider.Protocol.@"openai-responses", built.protocol);
    try std.testing.expectEqualStrings("https://api.example.com/v1", built.base_url);
    // A URL that ends another protocol's endpoint keeps it: only the chosen
    // protocol's own request path is an endpoint path.
    const messages = try spec("https://api.example.com/v1/messages", "openai-responses", false);
    try std.testing.expectEqualStrings("https://api.example.com/v1/messages", messages.base_url);
    try std.testing.expectError(error.EnvConnectionProtocol, spec("https://api.example.com/v1", "openai", false));
    try std.testing.expectError(error.EnvConnectionProtocol, spec("https://api.example.com/v1", "", false));
}

test "a refused URL keeps the rules a connection's base_url has" {
    try std.testing.expectError(error.EnvConnectionUrl, spec("ftp://example.com/v1", null, false));
    try std.testing.expectError(error.EnvConnectionUrl, spec("https://example.com/v1?key=1", null, false));
    try std.testing.expectError(error.EnvConnectionUrl, spec("not a url", null, false));
    try std.testing.expectError(error.EnvConnectionInsecure, spec("http://example.com/v1", null, false));
    const loopback = try spec("http://localhost:11434/v1", null, false);
    try std.testing.expectEqualStrings("http://localhost:11434/v1", loopback.base_url);
}

test "a protocol with no base URL is refused, a key alone is ignored, and a set key means a bearer token" {
    var env = try @import("../../gateway/raw_answer_testing.zig").Env.install(std.testing.allocator, &.{
        .{ protocol_env, "openai-responses" },
    });
    defer env.deinit();
    try std.testing.expectError(error.EnvConnectionWithoutBaseUrl, read());

    // Other tools keep their own key under this name, so a key with no
    // endpoint names no connection and is left alone.
    var key_only = try @import("../../gateway/raw_answer_testing.zig").Env.install(std.testing.allocator, &.{
        .{ api_key_env, "sk-other-tool" },
    });
    defer key_only.deinit();
    if (try read()) |_| return error.TestUnexpectedResult;

    var keyed = try @import("../../gateway/raw_answer_testing.zig").Env.install(std.testing.allocator, &.{
        .{ base_url_env, "http://127.0.0.1:4010/v1" },
        .{ api_key_env, "sk-test" },
    });
    defer keyed.deinit();
    const built = (try read()).?;
    try std.testing.expect(built.key);
    try std.testing.expectEqual(configured_provider.Protocol.@"openai-chat-completions", built.protocol);
}

test "withConnection puts the env connection first, replaces one of its name, and keeps the others" {
    const alloc = std.testing.allocator;
    var env = try @import("../../gateway/raw_answer_testing.zig").Env.install(alloc, &.{
        .{ base_url_env, "http://127.0.0.1:4010/v1" },
        .{ api_key_env, "sk-test" },
    });
    defer env.deinit();

    // No registry at all: the result owns the one definition.
    var registry = (try withConnection(alloc, null)).?;
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.definitions.len);
    const definition = registry.get(id).?;
    try std.testing.expectEqualStrings("http://127.0.0.1:4010/v1", definition.base_url);
    try std.testing.expectEqual(configured_provider.Protocol.@"openai-chat-completions", definition.protocol);
    try std.testing.expectEqual(configured_provider.Auth{ .bearer = api_key_env }, definition.auth);
    try std.testing.expectEqual(true, definition.model_defaults.?.supports_tool_use.?);
    // The connection a run picks for this environment is the same one.
    try std.testing.expectEqualStrings(definition.id, providerId().label());

    // A settings connection named env loses to the environment's, and the
    // other connections stay.
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"env":{"protocol":"openai-chat-completions","base_url":"https://settings.example.com/v1","auth":{"type":"none"}},
        \\ "local":{"protocol":"openai-responses","base_url":"https://local.example.com/v1","auth":{"type":"none"}}}
    , .{});
    defer parsed.deinit();
    const settings_registry = try configured_provider.Registry.parse(alloc, parsed.value);
    var merged = (try withConnection(alloc, settings_registry)).?;
    defer merged.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), merged.definitions.len);
    try std.testing.expectEqualStrings(id, merged.definitions[0].id);
    try std.testing.expectEqualStrings("http://127.0.0.1:4010/v1", merged.definitions[0].base_url);
    try std.testing.expect(merged.get("local") != null);
}

test "an unset base URL changes no registry" {
    const alloc = std.testing.allocator;
    var env = try @import("../../gateway/raw_answer_testing.zig").Env.install(alloc, &.{});
    defer env.deinit();
    try std.testing.expect(!requested());
    if (try withConnection(alloc, null)) |_| return error.TestUnexpectedResult;
    // A blank value names no connection either.
    var blank = try @import("../../gateway/raw_answer_testing.zig").Env.install(alloc, &.{.{ base_url_env, "   " }});
    defer blank.deinit();
    try std.testing.expect(!requested());
    if (try withConnection(alloc, null)) |_| return error.TestUnexpectedResult;
}

test "every refusal has fx's words" {
    for ([_]Refusal{
        error.EnvConnectionUrl,
        error.EnvConnectionInsecure,
        error.EnvConnectionLength,
        error.EnvConnectionProtocol,
        error.EnvConnectionEndpoint,
        error.EnvConnectionWithoutBaseUrl,
        error.EnvConnectionLimit,
    }) |err| try std.testing.expect(failureText(err) != null);
}
