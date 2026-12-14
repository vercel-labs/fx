//! Front door for the session's tool bridge: how a command that fx's shell
//! tools run calls back into the running session (now `fx mcp call`) over a
//! per-session Unix socket, under the calling tool's permissions.
//!
//! - `core.zig`: the bridge's state machine, which `tests/tla/mcp_call/` models.
//! - `wire.zig`: the line format of a request and its reply.
//! - `bridge.zig`: the socket server and each command's registration.
//! - `capability.zig`: the handler interface a session hands in.
//! - `edit_blocks.zig`: reads the SEARCH/REPLACE blocks that a program sends to
//!   `fx tool edit PATH` on stdin.
//! - `tool_command.zig`: the `fx tool` command, and `client.zig`, its socket round trip.
//!
//! Outside code imports only this file; `scripts/check-tool-bridge-boundary.sh`
//! enforces that in CI.

pub const core = @import("core.zig");
pub const wire = @import("wire.zig");
pub const bridge = @import("bridge.zig");
pub const supported = bridge.supported;
pub const capability = @import("capability.zig");
pub const edit_blocks = @import("edit_blocks.zig");
pub const client = @import("client.zig");
pub const tool_command = @import("tool_command.zig");

test {
    _ = core;
    _ = wire;
    _ = bridge;
    _ = capability;
    _ = edit_blocks;
    _ = client;
    _ = tool_command;
    _ = @import("sweep.zig");
}
