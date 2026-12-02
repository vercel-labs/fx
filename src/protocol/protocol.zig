//! fx's wire protocol: ACP v1 messages, the `sh.fx` names fx adds to them,
//! and the JSON-RPC 2.0 codec they travel in. Clients in other repositories
//! use it as the `protocol` module of fx's build.zig, without the rest of fx,
//! so every file under `src/protocol/` imports only std, builtin, and each
//! other (`scripts/check-protocol-boundary.sh`).

pub const acp = @import("acp/types.zig");
pub const fx = @import("fx/sh_fx.zig");
pub const jsonrpc = @import("jsonrpc.zig");

test {
    _ = acp;
    _ = fx;
    _ = jsonrpc;
}
