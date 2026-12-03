//! The MCP client protocol's front door: outside code reaches its wire
//! shapes only through these names. Not the `protocol` module of build.zig,
//! whose root is src/protocol/protocol.zig.
pub const elicitation = @import("elicitation.zig");
pub const elicitation_url = @import("elicitation_url.zig");
pub const http_headers = @import("http_headers.zig");
pub const mrtr = @import("mrtr.zig");
pub const sse = @import("sse.zig");
pub const subscriptions = @import("subscriptions.zig");
pub const tools = @import("tools.zig");
pub const wire = @import("wire.zig");
