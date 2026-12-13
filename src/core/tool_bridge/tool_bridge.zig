//! Front door for the session's tool bridge: how a command that fx's shell
//! tools run calls back into the running session (now `fx mcp call`) over a
//! per-session Unix socket, under the calling tool's permissions.
//!
//! - `core.zig`: the bridge's state machine, which `tests/tla/mcp_call/` models.
//! - `wire.zig`: the line format of a request and its reply.
//! - `bridge.zig`: the socket server and each command's registration.
//! - `capability.zig`: the handler interface a session hands in.
//!
//! Outside code imports only this file; `scripts/check-tool-bridge-boundary.sh`
//! enforces that in CI.

pub const core = @import("core.zig");
pub const wire = @import("wire.zig");
pub const bridge = @import("bridge.zig");
pub const capability = @import("capability.zig");

test {
    _ = core;
    _ = wire;
    _ = bridge;
    _ = capability;
    _ = @import("sweep.zig");
}
