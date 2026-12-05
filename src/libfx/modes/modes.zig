//! The modes' front door: outside code reaches the mode contract and the mode
//! registry only through these names.
pub const mode_contract = @import("mode_contract.zig");
pub const mode_registry = @import("mode_registry.zig");
