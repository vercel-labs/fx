//! Allocators for tests: one with a repeatable allocation sequence, and
//! one that counts what code holds.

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

/// Counts the bytes `child` holds for its user, now and at most, for tests
/// that bound what code keeps while it works and after.
pub const LiveBytes = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    pub fn allocator(self: *LiveBytes) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{ .alloc = liveAlloc, .resize = liveResize, .remap = liveRemap, .free = liveFree };

    fn change(self: *LiveBytes, from: usize, to: usize) void {
        self.live = self.live - from + to;
        self.peak = @max(self.peak, self.live);
    }

    fn liveAlloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *LiveBytes = @ptrCast(@alignCast(context));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.change(0, len);
        return memory;
    }

    fn liveResize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *LiveBytes = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.change(memory.len, new_len);
        return true;
    }

    fn liveRemap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *LiveBytes = @ptrCast(@alignCast(context));
        const moved = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.change(memory.len, new_len);
        return moved;
    }

    fn liveFree(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *LiveBytes = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret_addr);
        self.change(memory.len, 0);
    }
};

test "no_resize refuses in-place growth" {
    const memory = try no_resize.alloc(u8, 4);
    defer no_resize.free(memory);
    try std.testing.expect(!no_resize.resize(memory, 8));
    try std.testing.expect(no_resize.remap(memory, 8) == null);
}

test "LiveBytes counts what its child holds now and at most" {
    var counted: LiveBytes = .{ .child = std.testing.allocator };
    const counting = counted.allocator();
    const first = try counting.alloc(u8, 10);
    const second = try counting.alloc(u8, 30);
    counting.free(first);
    try std.testing.expectEqual(@as(usize, 30), counted.live);
    try std.testing.expectEqual(@as(usize, 40), counted.peak);
    counting.free(second);
    try std.testing.expectEqual(@as(usize, 0), counted.live);
}
