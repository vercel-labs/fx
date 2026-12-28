//! Chooses the hooks that fit one event.

const types = @import("types.zig");

/// True when `hook` listens for `tag` and, for a tool event, `tool_name` fits
/// its tool names. A hook with no tool names fits every tool; a name ending in
/// `*` fits every tool that starts with the text before the `*`; any other
/// name fits only that exact tool. Events that have no tool name ignore the
/// hook's tool names. `hook` and `tool_name` are borrowed. Implementation in
/// slice 4.
pub fn fits(hook: types.Hook, tag: types.Tag, tool_name: ?[]const u8) bool {
    _ = hook;
    _ = tag;
    _ = tool_name;
    @panic("built in slice 4");
}
