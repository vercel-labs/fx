const std = @import("std");

const Allocator = std.mem.Allocator;

pub const CheckStatus = enum {
    ok,
    warn,
    fail,
};

pub const Check = struct {
    name: []const u8,
    status: CheckStatus,
    detail: []const u8,
    owned_detail: ?[]u8 = null,
    /// What to run or change, for a check that found a problem.
    fix: ?[]const u8 = null,
    owned_fix: ?[]u8 = null,

    pub fn deinit(self: *Check, alloc: Allocator) void {
        if (self.owned_detail) |detail| alloc.free(detail);
        if (self.owned_fix) |fix| alloc.free(fix);
        self.* = undefined;
    }
};

test "a check frees the detail and fix it owns" {
    const alloc = std.testing.allocator;
    const detail = try alloc.dupe(u8, "the detail");
    const fix = try alloc.dupe(u8, "the fix");
    var check: Check = .{
        .name = "fixture",
        .status = .fail,
        .detail = detail,
        .owned_detail = detail,
        .fix = fix,
        .owned_fix = fix,
    };
    check.deinit(alloc);
}
