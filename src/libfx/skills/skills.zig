//! The skills' front door: outside code reaches the skill catalog, its
//! contract, loading, invocation, and commands only through these names.
pub const skill_commands = @import("skill_commands.zig");
pub const skill_contract = @import("skill_contract.zig");
pub const skill_invocation = @import("skill_invocation.zig");
pub const skill_loading = @import("skill_loading.zig");
pub const skill_runtime = @import("skill_runtime.zig");
