//! The host fx gives the hooks engine on native builds: real processes, the
//! clock, and debug trace lines.

const std = @import("std");
const hooks = @import("../../hooks/hooks.zig");
const process = @import("process.zig");
const process_group = @import("../shared/process_group.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");

/// Fills `hooks.Host` with fx's process runner, clock, and trace lines.
pub const NativeHost = struct {
    /// The environment hooks start from; null means fx's own. Tests set it.
    base_env: ?*const std.process.Environ.Map = null,
    /// The runtime whose hooks this host runs. `Runtime.init` sets it, and `Runtime.deinit` stops only its groups.
    owner: process_group.Owner = 0,

    pub fn host(self: *NativeHost) hooks.Host {
        return .{
            .ctx = self,
            .run_process = runProcess,
            .now_ms = nowMs,
            .trace = trace,
            .trace_enabled = traceEnabled,
        };
    }

    fn runProcess(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        request: hooks.host.ProcessRequest,
    ) std.mem.Allocator.Error!hooks.host.ProcessResult {
        const self: *NativeHost = @ptrCast(@alignCast(ctx));
        return process.run(alloc, io_mod.getIo(), self.base_env, self.owner, request);
    }

    fn nowMs(ctx: *anyopaque) u64 {
        _ = ctx;
        return @intCast(@max(io_mod.awakeMilliTimestamp(), 0));
    }

    fn trace(ctx: *anyopaque, line: []const u8) void {
        _ = ctx;
        debug_trace.logf("hooks", "{s}", .{line});
    }

    fn traceEnabled(ctx: *anyopaque) bool {
        _ = ctx;
        return debug_trace.isScopeEnabled("hooks");
    }
};

test "NativeHost exposes trace_enabled matching debug_trace hooks scope and awake clock" {
    var native: NativeHost = .{ .owner = process_group.newOwner() };
    const h = native.host();
    try std.testing.expect(h.trace_enabled != null);
    try std.testing.expectEqual(debug_trace.isScopeEnabled("hooks"), h.trace_enabled.?(h.ctx));
    const before: u64 = @intCast(@max(io_mod.awakeMilliTimestamp(), 0));
    const sample = h.now_ms(h.ctx);
    const after: u64 = @intCast(@max(io_mod.awakeMilliTimestamp(), 0));
    try std.testing.expect(sample >= before and sample <= after);
}
