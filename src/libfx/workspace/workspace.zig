//! The front door of libfx's workspace socket types: the folders a session
//! may act in (`AccessScope`) and the context contract that a host fills to
//! give the engine its project context and instruction files. Outside code
//! reaches them only through these names, and hosts use `lib.workspace`.

const access_scope = @import("access_scope.zig");

pub const context_contract = @import("context_contract.zig");

pub const AccessScope = access_scope.AccessScope;
pub const Entry = access_scope.Entry;
