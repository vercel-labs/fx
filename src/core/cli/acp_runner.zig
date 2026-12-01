const std = @import("std");
const acp_config = @import("../../acp/config.zig");

const Allocator = std.mem.Allocator;

pub const Config = acp_config.Config;

pub const RunFn = *const fn (?*anyopaque, Allocator, Config) anyerror!void;

pub const Runner = struct {
    context: ?*anyopaque = null,
    run_fn: RunFn,

    pub fn run(self: Runner, alloc: Allocator, cfg: Config) !void {
        return self.run_fn(self.context, alloc, cfg);
    }
};
