//! The queue of events an agent's worker pushes for the main loop, in push
//! order. A drain takes the whole list and may give back the part it did not
//! handle: that part waits again in place, ahead of the events pushed since,
//! and only those newer events are copied (`tests/tla/worker_queue/WorkerQueue.tla`
//! BoundedCopy, InOrder, NoLoss). It does no locking; its owner does.
//!
//! `on_push`, when set, runs after each event a push adds, so whoever reads
//! the queue can be woken from one place that no push can skip. A give-back
//! is the reader's own and runs it not.

const std = @import("std");

pub fn EventQueue(comptime Event: type, comptime on_push: ?fn () void) type {
    return struct {
        const Queue = @This();

        list: std.ArrayList(Event) = .empty,
        /// The first event that still waits. The ones before it were handled,
        /// and the queue no longer owns them.
        start: usize = 0,

        /// The list a drain takes. Events from `start` on wait; the caller
        /// owns them and the list.
        pub const Taken = struct {
            events: std.ArrayList(Event),
            start: usize,
        };

        pub fn pending(self: *const Queue) []Event {
            return self.list.items[self.start..];
        }

        pub fn append(self: *Queue, alloc: std.mem.Allocator, event: Event) !void {
            try self.list.append(alloc, event);
            if (on_push) |pushed| pushed();
        }

        pub fn ensureUnusedCapacity(self: *Queue, alloc: std.mem.Allocator, count: usize) !void {
            try self.list.ensureUnusedCapacity(alloc, count);
        }

        pub fn appendAssumeCapacity(self: *Queue, event: Event) void {
            self.list.appendAssumeCapacity(event);
            if (on_push) |pushed| pushed();
        }

        /// Frees the list; the caller frees the waiting events first.
        pub fn deinit(self: *Queue, alloc: std.mem.Allocator) void {
            self.list.deinit(alloc);
            self.* = .{};
        }

        /// Hands every waiting event to a drain and leaves the queue empty.
        pub fn take(self: *Queue) Taken {
            defer self.* = .{};
            return .{ .events = self.list, .start = self.start };
        }

        /// Takes back `events`, a list `take` gave, whose events before
        /// `first` were handled. They wait again ahead of the events pushed
        /// since the take, which move after them. `alloc` owns both lists.
        /// Takes ownership of `events` on success; on error nothing changed.
        pub fn giveBack(self: *Queue, alloc: std.mem.Allocator, events: std.ArrayList(Event), first: usize) !void {
            std.debug.assert(first <= events.items.len);
            var list = events;
            const newer = self.pending();
            try list.ensureUnusedCapacity(alloc, newer.len);
            list.appendSliceAssumeCapacity(newer);
            self.list.deinit(alloc);
            self.* = .{ .list = list, .start = first };
            // Moving the waiting events down once more than half the list was
            // handled costs less than the events handled since the last move.
            if (self.start > self.list.items.len / 2) self.moveWaitingToFront();
        }

        /// Takes every waiting event as a list of its own that starts at 0.
        /// The caller owns the list and the events.
        pub fn takeAll(self: *Queue) std.ArrayList(Event) {
            self.moveWaitingToFront();
            return self.take().events;
        }

        fn moveWaitingToFront(self: *Queue) void {
            const waiting = self.list.items.len - self.start;
            @memmove(self.list.items[0..waiting], self.list.items[self.start..]);
            self.list.items.len = waiting;
            self.start = 0;
        }
    };
}

const testing = std.testing;
const TestQueue = EventQueue(u32, null);

fn pushAll(queue: *TestQueue, alloc: std.mem.Allocator, from: u32, to: u32) !void {
    var value = from;
    while (value < to) : (value += 1) try queue.append(alloc, value);
}

test "a give-back keeps handled events out and the rest ahead of newer ones" {
    const alloc = testing.allocator;
    var queue: TestQueue = .{};
    defer queue.deinit(alloc);
    try pushAll(&queue, alloc, 0, 4);
    const taken = queue.take();
    try testing.expectEqual(@as(usize, 0), queue.pending().len);
    try pushAll(&queue, alloc, 4, 6);
    try queue.giveBack(alloc, taken.events, 1);
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4, 5 }, queue.pending());
}

test "a give-back that handled most of the list moves the rest to the front" {
    const alloc = testing.allocator;
    var queue: TestQueue = .{};
    defer queue.deinit(alloc);
    try pushAll(&queue, alloc, 0, 10);
    try queue.giveBack(alloc, queue.take().events, 8);
    try testing.expectEqual(@as(usize, 0), queue.start);
    try testing.expectEqualSlices(u32, &.{ 8, 9 }, queue.pending());
}

test "a take after a give-back hands over the waiting events from their start" {
    const alloc = testing.allocator;
    var queue: TestQueue = .{};
    defer queue.deinit(alloc);
    try pushAll(&queue, alloc, 0, 10);
    try queue.giveBack(alloc, queue.take().events, 3);
    var taken = queue.take();
    defer taken.events.deinit(alloc);
    try testing.expectEqualSlices(u32, &.{ 3, 4, 5, 6, 7, 8, 9 }, taken.events.items[taken.start..]);
}

test "takeAll returns only the waiting events" {
    const alloc = testing.allocator;
    var queue: TestQueue = .{};
    defer queue.deinit(alloc);
    try pushAll(&queue, alloc, 0, 10);
    try queue.giveBack(alloc, queue.take().events, 2);
    try pushAll(&queue, alloc, 10, 11);
    var all = queue.takeAll();
    defer all.deinit(alloc);
    try testing.expectEqualSlices(u32, &.{ 2, 3, 4, 5, 6, 7, 8, 9, 10 }, all.items);
}

test "a give-back that cannot grow the list changes nothing" {
    var buffer: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const alloc = fixed.allocator();
    var queue: TestQueue = .{};
    // A full list, so the give-back must grow it.
    try queue.list.ensureTotalCapacityPrecise(alloc, 4);
    try pushAll(&queue, alloc, 0, 4);
    const taken = queue.take();
    try queue.append(alloc, 4);
    fixed.end_index = buffer.len;
    try testing.expectError(error.OutOfMemory, queue.giveBack(alloc, taken.events, 1));
    try testing.expectEqualSlices(u32, &.{4}, queue.pending());
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, taken.events.items);
}

var test_pushes: u32 = 0;

fn countPush() void {
    test_pushes += 1;
}

test "each push runs the queue's push hook once, and a give-back runs it not" {
    const alloc = std.testing.allocator;
    const Hooked = EventQueue(u32, countPush);
    var queue: Hooked = .{};
    defer queue.deinit(alloc);
    test_pushes = 0;
    try queue.append(alloc, 1);
    try queue.ensureUnusedCapacity(alloc, 2);
    queue.appendAssumeCapacity(2);
    queue.appendAssumeCapacity(3);
    try std.testing.expectEqual(@as(u32, 3), test_pushes);
    const taken = queue.take();
    try queue.giveBack(alloc, taken.events, taken.start + 1);
    try std.testing.expectEqual(@as(u32, 3), test_pushes);
    try std.testing.expectEqual(@as(usize, 2), queue.pending().len);
}
