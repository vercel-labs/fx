//! Builds the JSON object that fx writes to a hook's stdin.

const std = @import("std");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

/// Encodes the stdin JSON object for one event from its payload, the main
/// session's ID, and the working folder. The top-level fields are
/// `hook_event_name`, `session_id`, `cwd`, and then the event's own fields:
/// `tool_use_id`, `tool_name`, `tool_input` (raw JSON, not a string) for tool
/// events, plus `tool_result` for PostToolUse; `prompt`; `continuation_active`;
/// or `notification_type` and `message`.
/// The caller masks secrets in `payload` before calling; this function masks
/// nothing. Returns bytes allocated in `arena`; the caller owns them until
/// `arena` is freed. Implementation in slice 5.
pub fn encodeInput(
    arena: Allocator,
    comptime tag: types.Tag,
    payload: types.Payload(tag),
    session_id: []const u8,
    cwd: []const u8,
) Allocator.Error![]u8 {
    _ = arena;
    _ = payload;
    _ = session_id;
    _ = cwd;
    @panic("built in slice 5");
}
