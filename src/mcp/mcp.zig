//! MCPv2 module root and public API.
//!
//! Files under `src/mcp/` import only `std` and each other. The host passes in
//! `std.Io` and everything else through `host.zig`.

const std = @import("std");

/// JSON-RPC message decoding and encoding.
pub const wire = @import("../libfx/mcp/protocol/protocol.zig").wire;

/// Tool list pages, the per-server tool store, and tool calls.
pub const tools = @import("../libfx/mcp/protocol/protocol.zig").tools;

/// Multi round-trip requests: input_required rounds and retries.
pub const mrtr = @import("../libfx/mcp/protocol/protocol.zig").mrtr;

/// Subscriptions: the listen request and what comes back on it.
pub const subscriptions = @import("../libfx/mcp/protocol/protocol.zig").subscriptions;
pub const elicitation = @import("../libfx/mcp/protocol/protocol.zig").elicitation;
/// The one rule for the URL of an elicitation, which the host shares (`protocol/elicitation_url.zig`).
pub const elicitation_url = @import("../libfx/mcp/protocol/protocol.zig").elicitation_url;

/// OAuth: discovery and the authorization code flow (pure), and the
/// client `server` uses for one HTTP server.
pub const auth = struct {
    pub const discovery = @import("auth/discovery.zig");
    pub const oauth = @import("auth/oauth.zig");
    pub const client = @import("auth/client.zig");
};

/// Streamable HTTP request headers and x-mcp-header checks.
pub const http_headers = @import("../libfx/mcp/protocol/protocol.zig").http_headers;

/// Runs one stdio server process.
pub const stdio = @import("io/process.zig");

/// Bounds the engine and the host agree on, such as the largest message
/// either reads.
pub const limits = @import("io/limits.zig");

/// Streamable HTTP (2026) POSTs over std.http.Client.
pub const http = @import("io/http.zig");

/// One server, over stdio or Streamable HTTP, as the client sees it.
pub const server = @import("server.zig");

/// Every configured server behind one API: lazy starts, the host's
/// permission before each call, status, and one event stream.
pub const engine = @import("engine.zig");

/// What the host gives the engine.
pub const Host = @import("host.zig").Host;

/// Step trace format shared by the I/O layer, the dev tools, and the Bun bridge.
pub const trace = @import("../libfx/mcp/core/core.zig").trace;

/// Pure protocol machines, one per unit. Public so the dev labs and the
/// Bun driver can exercise them directly; fx itself uses the engine API.
pub const core = struct {
    pub const request = @import("../libfx/mcp/core/core.zig").request;
    pub const stdio_conn = @import("../libfx/mcp/core/core.zig").stdio_conn;
    pub const era = @import("../libfx/mcp/core/core.zig").era;
    pub const catalog = @import("../libfx/mcp/core/core.zig").catalog;
    pub const http_modern = @import("../libfx/mcp/core/core.zig").http_modern;
    pub const http_legacy = @import("../libfx/mcp/core/core.zig").http_legacy;
    pub const mrtr = @import("../libfx/mcp/core/core.zig").mrtr;
    pub const auth = @import("../libfx/mcp/core/core.zig").auth;
    pub const subscription = @import("../libfx/mcp/core/core.zig").subscription;
    pub const elicitation = @import("../libfx/mcp/core/core.zig").elicitation;
    pub const engine = @import("../libfx/mcp/core/core.zig").engine;
};

test {
    // Reference every file in the module here so `zig test src/mcp/mcp.zig`
    // runs all of their inline tests.
    _ = wire;
    _ = tools;
    _ = mrtr;
    _ = subscriptions;
    _ = elicitation;
    _ = elicitation_url;
    _ = auth.discovery;
    _ = auth.oauth;
    _ = auth.client;
    _ = http_headers;
    _ = @import("../libfx/mcp/protocol/protocol.zig").sse;
    _ = trace;
    _ = stdio;
    _ = http;
    _ = server;
    _ = engine;
    _ = @import("io/lines.zig");
    _ = @import("io/bell.zig");
    _ = @import("io/budget.zig");
    _ = core.request;
    _ = core.stdio_conn;
    _ = core.era;
    _ = core.catalog;
    _ = core.http_modern;
    _ = core.http_legacy;
    _ = core.mrtr;
    _ = core.auth;
    _ = core.subscription;
    _ = core.elicitation;
    _ = core.engine;
}
