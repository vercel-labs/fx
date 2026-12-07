//! The MCP engine core's front door: outside code reaches its connections,
//! requests, catalog, and elicitation only through these names.
pub const auth = @import("auth.zig");
pub const catalog = @import("catalog.zig");
pub const elicitation = @import("elicitation.zig");
pub const engine = @import("engine.zig");
pub const era = @import("era.zig");
pub const http_legacy = @import("http_legacy.zig");
pub const http_modern = @import("http_modern.zig");
pub const mrtr = @import("mrtr.zig");
pub const request = @import("request.zig");
pub const stdio_conn = @import("stdio_conn.zig");
pub const subscription = @import("subscription.zig");
/// The format of the core's step trace and its writer, which the core's owner
/// hands in (`tests/tla/drivers/mcp/bridge.ts` reads the trace).
pub const trace = @import("trace.zig");
