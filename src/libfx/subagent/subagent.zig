//! The subagent logic's front door: outside code reaches the child's state,
//! authority, delivery, reports and usage only through these names.
pub const approval_registry = @import("approval_registry.zig");
pub const authority = @import("authority.zig");
pub const child_state = @import("child_state.zig");
pub const close_test_controls = @import("close_test_controls.zig");
pub const domain = @import("domain.zig");
pub const end_test_controls = @import("end_test_controls.zig");
pub const execution = @import("execution.zig");
pub const live_metrics = @import("live_metrics.zig");
pub const managed_owner = @import("managed_owner.zig");
pub const model_contract = @import("model_contract.zig");
pub const model_score = @import("model_score.zig");
pub const publish_test_controls = @import("publish_test_controls.zig");
pub const refusal = @import("refusal.zig");
pub const reports = @import("reports.zig");
pub const start_test_controls = @import("start_test_controls.zig");
pub const tool_provider = @import("tool_provider.zig");
pub const usage_ledger = @import("usage_ledger.zig");
