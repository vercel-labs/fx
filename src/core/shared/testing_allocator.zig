//! Allocators for tests: one with a repeatable allocation sequence, one
//! that counts what code holds, and two that check what code wipes: before
//! it gives a block back, and in the blocks it still holds.

const std = @import("std");

/// Makes `std.testing.allocator` refuse every allocation until `restore`.
/// Code that allocates on it, such as on
/// `tool_dispatch.presentation_scratch_allocator`, then fails, which shows
/// that the leak check after each test covers that code; code on
/// `std.heap.c_allocator`, which no leak check covers, still succeeds.
pub fn refuse() std.heap.SafeAllocator {
    const saved = std.testing.allocator_instance;
    std.testing.allocator_instance = .init(std.testing.failing_allocator, .{});
    return saved;
}

pub fn restore(saved: std.heap.SafeAllocator) void {
    std.testing.allocator_instance = saved;
}

test "refuse makes the testing allocator refuse until restore" {
    const saved = refuse();
    const refused = std.testing.allocator.alloc(u8, 4);
    restore(saved);
    try std.testing.expectError(error.OutOfMemory, refused);
    const memory = try std.testing.allocator.alloc(u8, 4);
    std.testing.allocator.free(memory);
}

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

/// Fails exactly one allocation, the `fail_index`th one, and forwards the rest
/// to `child`. `std.testing.FailingAllocator` fails every allocation from its
/// fail index on, so an out-of-memory error that code swallows is masked by the
/// next allocation, which also fails. Here a swallowed error shows as a success
/// after `induced` is set, so a sweep over every index can catch it.
pub const OneShotFailure = struct {
    child: std.mem.Allocator,
    fail_index: usize,
    /// Allocations asked for so far.
    index: usize = 0,
    /// Whether the allocation at `fail_index` was asked for and refused.
    induced: bool = false,

    pub fn allocator(self: *OneShotFailure) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = oneShotAlloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = oneShotFree,
        } };
    }

    fn oneShotAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *OneShotFailure = @ptrCast(@alignCast(ctx));
        const index = self.index;
        self.index += 1;
        if (index == self.fail_index) {
            self.induced = true;
            return null;
        }
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn oneShotFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *OneShotFailure = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

/// Runs `check`, which takes an allocator first and then `extra_args`, once
/// for each allocation it makes, with that one allocation refused, and
/// expects `error.OutOfMemory` from each run. A run that succeeds after its
/// allocation was refused swallowed the error, so this returns
/// `error.SwallowedOutOfMemoryError`. `std.testing.checkAllAllocationFailures`
/// runs first, for the leaks on each error path.
pub fn expectEachAllocationFailureReturned(comptime check: anytype, extra_args: anytype) !void {
    try std.testing.checkAllAllocationFailures(no_resize, check, extra_args);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var once: OneShotFailure = .{ .child = no_resize, .fail_index = fail_index };
        if (@call(.auto, check, .{once.allocator()} ++ extra_args)) |_| {
            if (once.induced) return error.SwallowedOutOfMemoryError;
            return;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    }
}

fn copyOrFallBack(gpa: std.mem.Allocator, text: []const u8) !void {
    const first = gpa.dupe(u8, text) catch null;
    defer if (first) |copy| gpa.free(copy);
    const second = try gpa.dupe(u8, text);
    gpa.free(second);
}

fn copyTwice(gpa: std.mem.Allocator, text: []const u8) !void {
    const first = try gpa.dupe(u8, text);
    defer gpa.free(first);
    const second = try gpa.dupe(u8, text);
    gpa.free(second);
}

test "expectEachAllocationFailureReturned finds an out of memory that a later allocation would hide" {
    try expectEachAllocationFailureReturned(copyTwice, .{"text"});
    try std.testing.expectError(
        error.SwallowedOutOfMemoryError,
        expectEachAllocationFailureReturned(copyOrFallBack, .{"text"}),
    );
}

test "OneShotFailure refuses its one allocation and forwards the rest" {
    var once: OneShotFailure = .{ .child = std.testing.allocator, .fail_index = 1 };
    const a = once.allocator();
    const first = try a.alloc(u8, 4);
    defer a.free(first);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 4));
    try std.testing.expect(once.induced);
    const third = try a.alloc(u8, 4);
    a.free(third);
}

/// Counts the bytes `child` holds for its user, now and at most, for tests
/// that bound what code keeps while it works and after. Threads that share one
/// allocator can share it; read or reset `live` and `peak` only after they join.
pub const LiveBytes = struct {
    child: std.mem.Allocator,
    lock: std.atomic.Value(bool) = .init(false),
    live: usize = 0,
    peak: usize = 0,

    pub fn allocator(self: *LiveBytes) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{ .alloc = liveAlloc, .resize = liveResize, .remap = liveRemap, .free = liveFree };

    fn change(self: *LiveBytes, from: usize, to: usize) void {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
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

test "LiveBytes counts concurrently allocated and freed bytes without racing" {
    if (comptime @import("builtin").single_threaded) return error.SkipZigTest;
    var counted: LiveBytes = .{ .child = std.testing.allocator };
    var failed: std.atomic.Value(bool) = .init(false);
    const Worker = struct {
        fn run(a: std.mem.Allocator, out_failed: *std.atomic.Value(bool)) void {
            for (0..256) |_| {
                const buf = a.alloc(u8, 64) catch {
                    out_failed.store(true, .release);
                    return;
                };
                a.free(buf);
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    {
        defer for (threads[0..spawned]) |t| t.join();
        for (&threads) |*t| {
            t.* = try std.Thread.spawn(.{}, Worker.run, .{ counted.allocator(), &failed });
            spawned += 1;
        }
    }
    try std.testing.expect(!failed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), counted.live);
    try std.testing.expect(counted.peak >= 64);
}

/// `std.testing.allocator` that looks at each block as it is given back and
/// counts the ones that still hold `needle`, such as a token the code under
/// test must wipe first. It never resizes a block in place, and `remap`
/// moves the block the way libc's realloc can, giving back the old block as
/// it is, so every growth gives back a block for it to look at.
pub const ReleaseScan = struct {
    needle: []const u8,
    /// Blocks given back.
    released: usize = 0,
    /// Blocks given back that still held `needle`.
    holding: usize = 0,

    pub fn allocator(self: *ReleaseScan) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = scanRemap,
            .free = scanFree,
        } };
    }

    /// Fails unless blocks were given back and none of them held `needle`.
    pub fn expectWiped(self: *const ReleaseScan) !void {
        try std.testing.expect(self.released > 0);
        try std.testing.expectEqual(@as(usize, 0), self.holding);
    }

    fn look(self: *ReleaseScan, memory: []const u8) void {
        self.released += 1;
        if (std.mem.find(u8, memory, self.needle) != null) self.holding += 1;
    }

    fn scanRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ReleaseScan = @ptrCast(@alignCast(ctx));
        const moved = std.testing.allocator.rawAlloc(new_len, alignment, ret_addr) orelse return null;
        const kept = @min(memory.len, new_len);
        @memcpy(moved[0..kept], memory[0..kept]);
        self.look(memory);
        std.testing.allocator.rawFree(memory, alignment, ret_addr);
        return moved;
    }

    fn scanFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ReleaseScan = @ptrCast(@alignCast(ctx));
        self.look(memory);
        std.testing.allocator.rawFree(memory, alignment, ret_addr);
    }
};

test "ReleaseScan counts the blocks given back that still hold the needle" {
    var scan: ReleaseScan = .{ .needle = "needle" };
    const a = scan.allocator();
    const kept = try a.dupe(u8, "a needle");
    a.rawFree(kept, .of(u8), @returnAddress());
    const wiped = try a.dupe(u8, "a needle");
    @memset(wiped, 0);
    a.rawFree(wiped, .of(u8), @returnAddress());
    const grown = try a.dupe(u8, "a needle");
    try std.testing.expect(!a.resize(grown, 64));
    const moved = a.remap(grown, 64).?;
    @memset(moved, 0);
    a.rawFree(moved, .of(u8), @returnAddress());
    try std.testing.expectEqual(@as(usize, 4), scan.released);
    try std.testing.expectEqual(@as(usize, 2), scan.holding);
}

/// `std.testing.allocator` that lists the blocks it gave out and has not got
/// back, so a test can count the ones still held that hold `needle`, such as
/// a connection a pool keeps between requests. Threads that share one
/// allocator, as a pool's request threads do, can share it. It never resizes
/// or remaps a block, so every growth gives out a new block it lists.
pub const HeldScan = struct {
    needle: []const u8,
    lock: std.atomic.Value(bool) = .init(false),
    blocks: [max_blocks][]u8 = undefined,
    len: usize = 0,

    /// An allocation past this many held blocks fails, so no block goes unchecked.
    const max_blocks = 64;

    pub fn allocator(self: *HeldScan) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = scanAlloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = scanFree,
        } };
    }

    /// How many blocks still held hold `needle`.
    pub fn holding(self: *HeldScan) usize {
        self.take();
        defer self.give();
        var count: usize = 0;
        for (self.blocks[0..self.len]) |block| {
            if (std.mem.find(u8, block, self.needle) != null) count += 1;
        }
        return count;
    }

    fn take(self: *HeldScan) void {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn give(self: *HeldScan) void {
        self.lock.store(false, .release);
    }

    fn scanAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *HeldScan = @ptrCast(@alignCast(ctx));
        self.take();
        defer self.give();
        if (self.len == max_blocks) return null;
        const memory = std.testing.allocator.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.blocks[self.len] = memory[0..len];
        self.len += 1;
        return memory;
    }

    fn scanFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *HeldScan = @ptrCast(@alignCast(ctx));
        self.take();
        for (self.blocks[0..self.len], 0..) |block, i| {
            if (block.ptr != memory.ptr) continue;
            self.blocks[i] = self.blocks[self.len - 1];
            self.len -= 1;
            break;
        }
        self.give();
        std.testing.allocator.rawFree(memory, alignment, ret_addr);
    }
};

test "HeldScan counts the blocks still held that hold the needle" {
    var scan: HeldScan = .{ .needle = "needle" };
    const a = scan.allocator();
    const kept = try a.dupe(u8, "a needle");
    defer a.free(kept);
    const wiped = try a.dupe(u8, "a needle");
    defer a.free(wiped);
    const given_back = try a.dupe(u8, "a needle");
    try std.testing.expectEqual(@as(usize, 3), scan.holding());
    a.free(given_back);
    @memset(wiped, 0);
    try std.testing.expectEqual(@as(usize, 1), scan.holding());
    try std.testing.expect(!a.resize(kept, 64));
}

/// A turn's arena for a tool call's test. Like the agent loop's, it frees
/// nothing until `deinit`; it also counts the bytes it is asked for, so a test
/// can check that a call left only its result there. Use it from one thread.
pub const TurnArena = struct {
    arena: std.heap.ArenaAllocator,
    requested_bytes: usize = 0,

    pub fn init() TurnArena {
        return .{ .arena = .init(std.testing.allocator) };
    }

    pub fn deinit(self: *TurnArena) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn allocator(self: *TurnArena) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = turnAlloc,
            .resize = turnResize,
            .remap = turnRemap,
            .free = turnFree,
        } };
    }

    fn turnAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TurnArena = @ptrCast(@alignCast(ctx));
        self.requested_bytes += len;
        return self.arena.allocator().rawAlloc(len, alignment, ret_addr);
    }

    fn turnResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TurnArena = @ptrCast(@alignCast(ctx));
        if (!self.arena.allocator().rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.requested_bytes += new_len -| memory.len;
        return true;
    }

    fn turnRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *TurnArena = @ptrCast(@alignCast(ctx));
        const moved = self.arena.allocator().rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.requested_bytes += new_len -| memory.len;
        return moved;
    }

    fn turnFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TurnArena = @ptrCast(@alignCast(ctx));
        self.arena.allocator().rawFree(memory, alignment, ret_addr);
    }
};

test "a turn arena counts what it is asked for and keeps it until deinit" {
    var turn: TurnArena = .init();
    defer turn.deinit();
    const turn_alloc = turn.allocator();
    const first = try turn_alloc.alloc(u8, 100);
    turn_alloc.free(first);
    _ = try turn_alloc.alloc(u8, 28);
    try std.testing.expectEqual(@as(usize, 128), turn.requested_bytes);
}

/// `std.testing.allocator` that counts the bytes it gives out, so a test can
/// see that a call used it, as its `ctx.scratch_allocator`, and still frees
/// everything. Use it from one thread.
pub const Counting = struct {
    requested_bytes: usize = 0,

    pub fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = countAlloc,
            .resize = countResize,
            .remap = countRemap,
            .free = free,
        } };
    }

    fn countAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.requested_bytes += len;
        return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn countResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!std.testing.allocator.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.requested_bytes += new_len -| memory.len;
        return true;
    }

    fn countRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const moved = std.testing.allocator.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.requested_bytes += new_len -| memory.len;
        return moved;
    }
};
