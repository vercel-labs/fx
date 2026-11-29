const std = @import("std");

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
