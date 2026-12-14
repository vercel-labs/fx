const std = @import("std");

const Allocator = std.mem.Allocator;

pub const default_startup_timeout_ms: u32 = 30_000;
/// How long a request may go without an answer or progress. Tools such as
/// browser automation run for minutes without reporting progress.
pub const default_operation_timeout_ms: u32 = 5 * 60_000;
pub const default_elicitation_timeout_ms: u32 = 30 * 60_000;
pub const default_restart_limit: u8 = 1;

test "MCP default startup timeout allows thirty-second cold starts" {
    try std.testing.expectEqual(@as(u32, 30_000), default_startup_timeout_ms);
}

pub const max_profile_config_warning_key_bytes: usize = 128;

pub const ProfileConfigWarningCause = enum {
    ignored_mcp_servers_alias,
    suspicious_server_key,
    suspicious_key_scan_indeterminate,
};

pub const ProfileConfigWarning = struct {
    cause: ProfileConfigWarningCause,
    key_bytes: [max_profile_config_warning_key_bytes]u8 = undefined,
    key_len: u16 = 0,
    additional_matches: usize = 0,

    pub fn init(
        cause: ProfileConfigWarningCause,
        key_value: ?[]const u8,
        additional_matches: usize,
    ) ProfileConfigWarning {
        var result = ProfileConfigWarning{
            .cause = cause,
            .additional_matches = additional_matches,
        };
        if (key_value) |value| {
            const len = @min(value.len, max_profile_config_warning_key_bytes);
            @memcpy(result.key_bytes[0..len], value[0..len]);
            result.key_len = @intCast(len);
        }
        return result;
    }

    pub fn key(self: *const ProfileConfigWarning) ?[]const u8 {
        return if (self.key_len == 0) null else self.key_bytes[0..self.key_len];
    }
};

pub const ProfileConfigDiagnostic = union(enum) {
    clear,
    warning: ProfileConfigWarning,
    failed: anyerror,
};

pub const InspectProfileConfigFn = *const fn (
    Allocator,
) error{OutOfMemory}!ProfileConfigDiagnostic;

pub const McpEnvVar = struct {
    key: []u8,
    value: []u8,
};

pub const McpHttpHeader = struct {
    name: []u8,
    value: []u8,
};

pub const McpHttpHeaderEnv = struct {
    name: []u8,
    env: []u8,
};

pub const McpAuthConfig = struct {
    resource: ?[]u8 = null,
    issuer: ?[]u8 = null,
    client_id: ?[]u8 = null,
    client_secret_env: ?[]u8 = null,
    client_metadata_url: ?[]u8 = null,
    scopes: [][]u8 = &.{},
    scopes_configured: bool = false,
    callback_port: ?u16 = null,

    pub fn deinit(self: *McpAuthConfig, alloc: Allocator) void {
        if (self.resource) |value| alloc.free(value);
        if (self.issuer) |value| alloc.free(value);
        if (self.client_id) |value| alloc.free(value);
        if (self.client_secret_env) |value| alloc.free(value);
        if (self.client_metadata_url) |value| alloc.free(value);
        freeOwnedStrings(alloc, self.scopes);
        self.* = .{};
    }
};

pub const Progress = struct {
    progress: f64,
    total: ?f64 = null,
    message: ?[]const u8 = null,
};

pub const ProgressSink = struct {
    context: *anyopaque,
    callback: *const fn (*anyopaque, Progress) void,
};

pub const McpTransport = enum { stdio, http, sse };

pub const ConfigSource = enum {
    profile,
    acp,
    workspace,
    mod,
};

pub const ConfigScope = enum {
    profile,
    acp_session,
    workspace,
};

pub fn sourceAllowsScope(source: ConfigSource, scope: ConfigScope) bool {
    return switch (source) {
        .profile, .mod => scope == .profile,
        .acp => scope == .acp_session,
        .workspace => scope == .workspace,
    };
}

pub const WorkspaceAdmission = enum {
    pending,
    approved,
    rejected,
};

pub fn sourceAllowsWorkspaceAdmission(
    source: ConfigSource,
    admission: ?WorkspaceAdmission,
) bool {
    return switch (source) {
        .workspace => admission != null,
        .profile, .acp, .mod => admission == null,
    };
}

pub fn validateJsonRpcResponseEnvelope(value: std.json.Value) !void {
    if (value != .object) return error.McpInvalidJson;
    const object = value.object;
    const jsonrpc = object.get("jsonrpc") orelse return error.McpInvalidJson;
    if (jsonrpc != .string or !std.mem.eql(u8, jsonrpc.string, "2.0")) {
        return error.McpInvalidJson;
    }
    if (object.contains("result") == object.contains("error")) {
        return error.McpInvalidJson;
    }
}

/// One configured MCP server. Owns every field; `deinit` releases them.
pub const McpServerConfig = struct {
    name: []const u8,
    source: ConfigSource = .profile,
    scope: ConfigScope = .profile,
    mod_name: ?[]const u8 = null,
    required: bool = false,
    /// Advertise this server's tool schemas on every model turn instead of
    /// offering them through toolbox.
    always_loaded: bool = false,
    /// Host-issued registration for a server the host serves over its own
    /// connection. Such a server speaks modern MCP through the runtime's
    /// message carrier; `url` is only a placeholder.
    acp_server_id: ?[]const u8 = null,
    transport: McpTransport = .stdio,
    command: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    /// Working directory for a stdio server; null inherits fx's own.
    cwd: ?[]const u8 = null,
    url: ?[]const u8 = null,
    env: []McpEnvVar = &.{},
    headers: []McpHttpHeader = &.{},
    header_env: []McpHttpHeaderEnv = &.{},
    bearer_token_env: ?[]u8 = null,
    auth: ?McpAuthConfig = null,
    allow_stored_credentials: bool = false,
    enabled: bool = true,
    /// Run one copy of this stdio server for every fx session whose launch
    /// config matches (`src/core/mcp_host/share_key.zig`); false keeps one
    /// copy per session, as before (`tests/tla/mcp_host/SharedServers.tla`).
    shared: bool = true,
    workspace_admission: ?WorkspaceAdmission = null,
    startup_timeout_ms: u32 = default_startup_timeout_ms,
    operation_timeout_ms: u32 = default_operation_timeout_ms,
    restart_limit: u8 = default_restart_limit,

    pub fn stdioCommand(self: *const McpServerConfig) error{McpInvalidServerConfig}![]const u8 {
        if (self.transport != .stdio) return error.McpInvalidServerConfig;
        const command = self.command orelse return error.McpInvalidServerConfig;
        if (command.len == 0) return error.McpInvalidServerConfig;
        return command;
    }

    pub fn remoteUrl(self: *const McpServerConfig) error{McpInvalidServerConfig}![]const u8 {
        if (self.transport == .stdio) return error.McpInvalidServerConfig;
        const url = self.url orelse return error.McpInvalidServerConfig;
        if (url.len == 0) return error.McpInvalidServerConfig;
        return url;
    }

    pub fn deinit(self: *McpServerConfig, alloc: Allocator) void {
        alloc.free(self.name);
        if (self.mod_name) |mod_name| alloc.free(mod_name);
        if (self.command) |command| alloc.free(command);
        freeOwnedStrings(alloc, self.args);
        if (self.cwd) |cwd| alloc.free(cwd);
        if (self.url) |url| alloc.free(url);
        if (self.acp_server_id) |server_id| alloc.free(server_id);
        freeEnvVars(alloc, self.env);
        freeHttpHeaders(alloc, self.headers);
        freeHttpHeaderEnv(alloc, self.header_env);
        if (self.bearer_token_env) |value| alloc.free(value);
        if (self.auth) |*auth| auth.deinit(alloc);
        self.* = undefined;
    }
};

test "MCP server configuration exposes only the active transport target" {
    const stdio: McpServerConfig = .{ .name = "stdio", .command = "node" };
    try std.testing.expectEqualStrings("node", try stdio.stdioCommand());
    try std.testing.expectError(error.McpInvalidServerConfig, stdio.remoteUrl());

    const remote: McpServerConfig = .{
        .name = "remote",
        .transport = .http,
        .url = "https://example.test/mcp",
    };
    try std.testing.expectEqualStrings("https://example.test/mcp", try remote.remoteUrl());
    try std.testing.expectError(error.McpInvalidServerConfig, remote.stdioCommand());

    const missing_stdio: McpServerConfig = .{ .name = "missing" };
    try std.testing.expectError(error.McpInvalidServerConfig, missing_stdio.stdioCommand());

    const empty_remote: McpServerConfig = .{
        .name = "empty",
        .transport = .sse,
        .url = "",
    };
    try std.testing.expectError(error.McpInvalidServerConfig, empty_remote.remoteUrl());
}

test "profile config warning owns a bounded key inline" {
    const warning = ProfileConfigWarning.init(
        .suspicious_server_key,
        "MCP-Servers",
        2,
    );
    try std.testing.expectEqualStrings("MCP-Servers", warning.key().?);
    try std.testing.expectEqual(@as(usize, 2), warning.additional_matches);
    try std.testing.expect(ProfileConfigWarning.init(
        .suspicious_key_scan_indeterminate,
        null,
        0,
    ).key() == null);
}

test "MCP server configuration deinit owns present empty targets" {
    const alloc = std.testing.allocator;
    var config: McpServerConfig = .{
        .name = try alloc.dupe(u8, "empty-owned-targets"),
        .mod_name = try alloc.dupe(u8, "alpha"),
        .command = try alloc.dupe(u8, ""),
        .url = try alloc.dupe(u8, ""),
    };
    config.deinit(alloc);
}

test "MCP configuration sources admit only their product scope" {
    for ([_]ConfigSource{ .profile, .acp, .workspace, .mod }) |source| {
        for ([_]ConfigScope{ .profile, .acp_session, .workspace }) |scope| {
            const expected = switch (source) {
                .profile, .mod => scope == .profile,
                .acp => scope == .acp_session,
                .workspace => scope == .workspace,
            };
            try std.testing.expectEqual(expected, sourceAllowsScope(source, scope));
        }
    }
}

test "workspace admission is present exactly for workspace source" {
    for ([_]ConfigSource{ .profile, .acp, .workspace, .mod }) |source| {
        for ([_]?WorkspaceAdmission{ null, .pending, .approved, .rejected }) |admission| {
            const expected = if (source == .workspace) admission != null else admission == null;
            try std.testing.expectEqual(
                expected,
                sourceAllowsWorkspaceAdmission(source, admission),
            );
        }
    }
}

pub fn freeOwnedStrings(alloc: Allocator, values: []const []const u8) void {
    if (values.len == 0) return;
    for (values) |value| alloc.free(value);
    alloc.free(values);
}

pub fn freeHttpHeaderEnv(alloc: Allocator, headers: []const McpHttpHeaderEnv) void {
    if (headers.len == 0) return;
    for (headers) |header| {
        alloc.free(header.name);
        alloc.free(header.env);
    }
    alloc.free(headers);
}

/// Frees `vars`. A value can be a credential written in the config, such as
/// an API key, so each goes back wiped (`RULES.md` R4.8).
pub fn freeEnvVars(alloc: Allocator, vars: []const McpEnvVar) void {
    if (vars.len == 0) return;
    for (vars) |entry| {
        alloc.free(entry.key);
        wipeAndFree(alloc, entry.value);
    }
    alloc.free(vars);
}

/// Frees `headers`. A value can be a credential written in the config, such
/// as a bearer token, so each goes back wiped (`RULES.md` R4.8).
pub fn freeHttpHeaders(alloc: Allocator, headers: []const McpHttpHeader) void {
    if (headers.len == 0) return;
    for (headers) |header| {
        alloc.free(header.name);
        wipeAndFree(alloc, header.value);
    }
    alloc.free(headers);
}

/// This module imports only `std`, so it zeroes the block itself, as
/// `secret.zeroAndFree` does.
fn wipeAndFree(alloc: Allocator, value: []u8) void {
    std.crypto.secureZero(u8, @volatileCast(value));
    alloc.free(value);
}

test "a server config gives back wiped every env value and header value, which can hold a credential" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const ReleaseScan = @import("../shared/testing_allocator.zig").ReleaseScan;
    var scan: ReleaseScan = .{ .needle = "SECRET_MARK" };
    const a = scan.allocator();
    const env = try a.alloc(McpEnvVar, 1);
    env[0] = .{ .key = try a.dupe(u8, "API_KEY"), .value = try a.dupe(u8, "SECRET_MARK-env") };
    const headers = try a.alloc(McpHttpHeader, 1);
    headers[0] = .{ .name = try a.dupe(u8, "authorization"), .value = try a.dupe(u8, "Bearer SECRET_MARK-header") };
    var config: McpServerConfig = .{ .name = try a.dupe(u8, "s"), .env = env, .headers = headers };
    config.deinit(a);
    try scan.expectWiped();
}

test "JSON-RPC response envelopes require version 2.0 and one payload member" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        json: []const u8,
        valid: bool,
    }{
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}", .valid = true },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":null}", .valid = true },
        .{ .json = "{\"id\":1,\"result\":null}", .valid = false },
        .{ .json = "{\"jsonrpc\":\"1.0\",\"id\":1,\"result\":null}", .valid = false },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1}", .valid = false },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null,\"error\":null}", .valid = false },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        if (case.valid) {
            try validateJsonRpcResponseEnvelope(parsed.value);
        } else {
            try std.testing.expectError(
                error.McpInvalidJson,
                validateJsonRpcResponseEnvelope(parsed.value),
            );
        }
    }
}
