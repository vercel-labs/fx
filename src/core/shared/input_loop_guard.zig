//! Marks the thread that runs the TUI input loop. Work on that thread that
//! waits on something outside it, a network request, a child process, or
//! another thread, freezes typing and drawing until that answers (RULES.md
//! R2.1), so the doors such work goes through report it: the request door,
//! the process door, the MCP host's waits for its owner thread, and the
//! condition waits. With `FX_TEST_INPUT_LOOP_NETWORK_GUARD=1`, which the
//! terminal tests set, the report is a panic, so any test that reaches such
//! work fails.

const std = @import("std");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");

const strict_env = "FX_TEST_INPUT_LOOP_NETWORK_GUARD";

threadlocal var on_input_loop: bool = false;

/// Marks the calling thread as the input loop until `leave`.
pub fn enter() void {
    on_input_loop = true;
}

pub fn leave() void {
    on_input_loop = false;
}

/// Reports work that is about to wait on something outside the calling
/// thread, such as a server, a child process, or another thread. `kind` names
/// the door it goes through. Work on any other thread passes silently.
pub fn noteBlockingWork(kind: []const u8) void {
    if (!on_input_loop) return;
    debug_trace.logf("input_loop", "blocking work on input loop kind={s}", .{kind});
    if (strict()) std.debug.panic("blocking work on the input loop: {s}", .{kind});
}

fn strict() bool {
    const value = io_mod.getenv(strict_env) orelse return false;
    return std.mem.eql(u8, value, "1");
}

test "input loop guard marks only the thread that entered" {
    try std.testing.expect(!on_input_loop);
    enter();
    defer leave();
    try std.testing.expect(on_input_loop);

    const Probe = struct {
        fn run(seen: *bool) void {
            seen.* = on_input_loop;
        }
    };
    var worker_seen = true;
    const thread = try std.Thread.spawn(.{}, Probe.run, .{&worker_seen});
    thread.join();
    try std.testing.expect(!worker_seen);
}

test "input loop guard passes work done off the input loop" {
    try std.testing.expect(!on_input_loop);
    noteBlockingWork("test");
}
