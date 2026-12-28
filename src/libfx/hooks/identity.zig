//! The bytes whose SHA-256 is the approval hash of one hook.

const std = @import("std");
const types = @import("types.zig");

/// Writes the exact bytes whose SHA-256 is the approval hash of `hook`.
/// The values go in this order, each with an 8-byte big-endian length first
/// (and numbers as 8-byte big-endian values): the event's file name, the id,
/// the tool list with its count plus one (zero for no tool list, n + 1 for n
/// names) followed by each name, the args list count followed by each
/// argument, the timeout in seconds, and the if_broken name. The bytes depend
/// only on the hook's values, never on the order or spacing of its file.
/// The caller owns the writer; `hook` is borrowed. Implementation in slice 4.
pub fn hashInput(hook: types.Hook, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    _ = hook;
    _ = writer;
    @panic("built in slice 4");
}
