//! Allocator for tests that depend on a repeatable allocation sequence.

const std = @import("std");

/// `std.testing.allocator` without in-place resizing.
///
/// `std.heap.SafeAllocator` never reuses memory, so whether a small allocation
/// grows in place depends on how full its bucket is, which differs between
/// otherwise identical runs. Refusing every resize makes each growth allocate,
/// copy, and free, so the allocation sequence depends only on the code under
/// test. Use it as the backing allocator for
/// `std.testing.checkAllAllocationFailures` and for allocation-count
/// comparisons.
pub const no_resize: std.mem.Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = alloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = free,
    },
};

fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
}

fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    std.testing.allocator.rawFree(memory, alignment, ret_addr);
}

/// Fails one allocation, the next after `failNext` or the nth after
/// `failAfter`, so a parse can run out of memory while the answer after it is
/// still written. std.testing.FailingAllocator keeps failing once it starts,
/// so that answer would fail too and hide the wrong one.
pub const FailOnce = struct {
    fail_at: ?usize = null,
    count: usize = 0,

    pub fn allocator(self: *FailOnce) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = release,
        } };
    }

    pub fn failNext(self: *FailOnce) void {
        self.failAfter(0);
    }

    /// Lets `n` allocations succeed, then fails the one after them.
    pub fn failAfter(self: *FailOnce, n: usize) void {
        self.fail_at = self.count + n;
    }

    fn allocate(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(raw));
        defer self.count += 1;
        if (self.fail_at == self.count) return null;
        return std.testing.allocator.rawAlloc(len, alignment, ret);
    }

    fn release(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        std.testing.allocator.rawFree(memory, alignment, ret);
    }
};

/// Prints why `result` is not `error.OutOfMemory`, naming it `name`, and
/// returns true when it is not. A result that cannot be an error is never
/// `error.OutOfMemory`.
pub fn notOutOfMemory(name: []const u8, result: anytype) bool {
    if (@typeInfo(@TypeOf(result)) != .error_union) {
        std.debug.print("{s}: expected error.OutOfMemory, found a {s}\n", .{ name, @typeName(@TypeOf(result)) });
        return true;
    }
    if (result) |found| {
        std.debug.print("{s}: expected error.OutOfMemory, found a {s}\n", .{ name, @typeName(@TypeOf(found)) });
        return true;
    } else |err| {
        if (@as(anyerror, err) == error.OutOfMemory) return false;
        std.debug.print("{s}: expected error.OutOfMemory, found error.{s}\n", .{ name, @errorName(err) });
        return true;
    }
}

test "no_resize refuses in-place growth" {
    const memory = try no_resize.alloc(u8, 4);
    defer no_resize.free(memory);
    try std.testing.expect(!no_resize.resize(memory, 8));
    try std.testing.expect(no_resize.remap(memory, 8) == null);
}

test "FailOnce fails only the allocation it was told to fail" {
    var fail_once: FailOnce = .{};
    const failing = fail_once.allocator();
    fail_once.failAfter(1);
    const first = try failing.alloc(u8, 1);
    defer failing.free(first);
    try std.testing.expectError(error.OutOfMemory, failing.alloc(u8, 1));
    const third = try failing.alloc(u8, 1);
    defer failing.free(third);
    fail_once.failNext();
    try std.testing.expectError(error.OutOfMemory, failing.alloc(u8, 1));
}

test "notOutOfMemory accepts only error.OutOfMemory" {
    const Result = error{ OutOfMemory, Other }!bool;
    try std.testing.expect(!notOutOfMemory("oom", @as(Result, error.OutOfMemory)));
    try std.testing.expect(notOutOfMemory("other", @as(Result, error.Other)));
    try std.testing.expect(notOutOfMemory("value", @as(Result, true)));
    try std.testing.expect(notOutOfMemory("no error", false));
}
