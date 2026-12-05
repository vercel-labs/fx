//! The model tables: which providers and models fx knows, what each model can
//! do, its context limits, how images reach it, custom model connections, the
//! agent's step budget and where each built-in tool is offered. They read no
//! file, no environment and no terminal. Outside code imports only this door.

pub const agent_steps = @import("agent_steps.zig");
pub const configured_provider = @import("configured_provider.zig");
pub const context_limits = @import("context_limits.zig");
pub const image_route = @import("image_route.zig");
pub const model_capabilities = @import("model_capabilities.zig");
pub const model_provider = @import("model_provider.zig");
pub const request_fragment = @import("request_fragment.zig");
pub const served_model = @import("served_model.zig");
pub const tool_placement = @import("tool_placement.zig");
