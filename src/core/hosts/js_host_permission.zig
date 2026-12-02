//! The WebAssembly core asks its host for a permission decision during a
//! turn. The turn runs on the only thread, so the client's answer cannot
//! arrive as a message: the host answers through this synchronous import, as
//! it does for host tools. The answer is the JSON `result` a client sends for
//! `session/request_permission`.
const std = @import("std");
const Allocator = std.mem.Allocator;

const max_answer_bytes: usize = 4 * 1024;

extern "fx" fn fx_permission_ask(params_ptr: [*]const u8, params_len: usize, out_ptr: [*]u8, out_cap: usize) i32;

/// The host's answer to one question, or null when the host gave none.
/// The host returns -1 when the turn was cancelled while the question waited.
/// The caller frees the returned bytes.
pub fn ask(alloc: Allocator, params_json: []const u8) (Allocator.Error || error{Cancelled})!?[]u8 {
    const out = try alloc.alloc(u8, max_answer_bytes);
    defer alloc.free(out);
    const written = fx_permission_ask(params_json.ptr, params_json.len, out.ptr, out.len);
    if (written == -1) return error.Cancelled;
    if (written <= 0 or @as(usize, @intCast(written)) > out.len) return null;
    return try alloc.dupe(u8, out[0..@intCast(written)]);
}
