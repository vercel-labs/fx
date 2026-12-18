//! The front door of the `protocol` module, fx's wire protocol, which imports only std and builtin.

/// The pinned copy of ACP's version 1 schema (`spec/README.md`).
pub const acp_v1_schema_json = @embedFile("spec/acp/v1/schema.json");
pub const jsonrpc_codec = @import("jsonrpc_codec.zig");

test {
    _ = @import("spec/schemas.zig");
    _ = @import("jsonrpc_codec.zig");
}
