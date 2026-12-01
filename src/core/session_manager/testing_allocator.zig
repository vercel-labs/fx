const std = @import("std");

/// `std.testing.allocator` without in-place resizing.
///
/// `std.heap.SafeAllocator` never reuses memory, so whether a small allocation
/// grows in place depends on how full its bucket is, which differs between
/// otherwise identical runs. Refusing every resize makes each growth allocate,
/// copy, and free, so the allocation sequence depends only on the code under
/// test. Use it as the backing allocator for
/// `std.testing.checkAllAllocationFailures`. The session manager is its own
/// module, so it keeps its own copy of `src/core/shared/testing_allocator.zig`'s
/// `no_resize`.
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

/// An allocator that refuses only allocation number `fail_index` and passes
/// every other one to `backing`, without resizing in place.
///
/// `std.testing.FailingAllocator` refuses every allocation from its index on,
/// so code that drops `error.OutOfMemory` and then allocates again still
/// returns it from the later `try`, and a sweep cannot see the loss. Here the
/// later allocations succeed, so the loss shows as another error or a wrong result.
pub const FailOnce = struct {
    backing: std.mem.Allocator,
    fail_index: usize,
    next_index: usize = 0,
    /// Whether the allocation at `fail_index` was asked for, and refused.
    failed: bool = false,

    pub fn allocator(self: *FailOnce) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = failOnceAlloc,
                .resize = std.mem.Allocator.noResize,
                .remap = std.mem.Allocator.noRemap,
                .free = failOnceFree,
            },
        };
    }
};

fn failOnceAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    const self: *FailOnce = @ptrCast(@alignCast(ctx));
    const index = self.next_index;
    self.next_index += 1;
    if (index == self.fail_index) {
        self.failed = true;
        return null;
    }
    return self.backing.rawAlloc(len, alignment, ret_addr);
}

fn failOnceFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    const self: *FailOnce = @ptrCast(@alignCast(ctx));
    self.backing.rawFree(memory, alignment, ret_addr);
}

/// Calls `run(allocator, args...)` once for each allocation it makes, with
/// only that allocation refused. Each of those calls must end in
/// `error.OutOfMemory` or succeed, and `run` checks that a success is still
/// the right result: code may absorb a refusal with nothing lost, as
/// `ArenaAllocator.reset` does, but never turn it into another error or a
/// wrong result. The call in which nothing is refused must succeed. Back it
/// with `no_resize`, or with an arena over it for code that leaves its
/// allocations to an arena.
pub fn expectOutOfMemoryNotLost(backing: std.mem.Allocator, comptime run: anytype, args: anytype) !void {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: FailOnce = .{ .backing = backing, .fail_index = fail_index };
        const result = @call(.auto, run, .{failing.allocator()} ++ args);
        if (!failing.failed) {
            _ = try result;
            return;
        }
        if (result) |_| {} else |err| {
            if (err != error.OutOfMemory) return err;
        }
    }
}

test "a sweep that refuses one allocation at a time sees an error dropped before a later allocation" {
    const Case = struct {
        /// Drops the error, keeps one item fewer, then allocates again.
        fn dropsIt(gpa: std.mem.Allocator) error{ OutOfMemory, LostItem }!void {
            var kept: usize = 0;
            if (gpa.alloc(u8, 8)) |bytes| {
                gpa.free(bytes);
                kept += 1;
            } else |_| {}
            gpa.free(try gpa.alloc(u8, 8));
            if (kept != 1) return error.LostItem;
        }
        fn renamesIt(gpa: std.mem.Allocator) error{ OutOfMemory, Corrupt }!void {
            const first = gpa.alloc(u8, 8) catch return error.Corrupt;
            defer gpa.free(first);
            gpa.free(try gpa.alloc(u8, 8));
        }
        /// Absorbs a refusal with nothing lost.
        fn absorbsIt(gpa: std.mem.Allocator) error{OutOfMemory}!void {
            if (gpa.alloc(u8, 64)) |spare| gpa.free(spare) else |_| {}
            gpa.free(try gpa.alloc(u8, 8));
        }
        fn reportsIt(gpa: std.mem.Allocator) error{OutOfMemory}!void {
            const first = try gpa.alloc(u8, 8);
            defer gpa.free(first);
            gpa.free(try gpa.alloc(u8, 8));
        }
    };
    try std.testing.expectError(error.LostItem, expectOutOfMemoryNotLost(no_resize, Case.dropsIt, .{}));
    try std.testing.expectError(error.Corrupt, expectOutOfMemoryNotLost(no_resize, Case.renamesIt, .{}));
    try expectOutOfMemoryNotLost(no_resize, Case.absorbsIt, .{});
    try expectOutOfMemoryNotLost(no_resize, Case.reportsIt, .{});
}
