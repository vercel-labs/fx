//! Drives the worker event queue (`src/core/agent/event_queue.zig`) for the
//! TLA+ walk in this folder. It reads one JSON operation per line from the
//! file named by its first argument and writes one JSON result per operation
//! to the file named by its second.
//!
//! The lab plays the worker and one drain, as `drainEvents` does: a push
//! appends the next event id, a take hands the list to the drain, and a
//! handle takes the first `k` events of the batch and gives back the rest,
//! or frees the list when nothing is left.
const std = @import("std");
const event_queue = @import("event_queue");

const Queue = event_queue.EventQueue(u32, null);

const Op = struct {
    op: []const u8,
    k: usize = 0,
};

const Result = struct {
    waiting: []const u32,
    batch: []const u32,
    done: []const u32,
    /// The last give-back moved the backlog to another buffer though the
    /// taken list had room for the newer events.
    moved_backlog: bool = false,
    @"error": ?[]const u8 = null,
};

const Lab = struct {
    alloc: std.mem.Allocator,
    queue: Queue = .{},
    batch: ?Queue.Taken = null,
    done: std.ArrayList(u32) = .empty,
    next_id: u32 = 1,

    fn deinit(self: *Lab) void {
        if (self.batch) |*taken| taken.events.deinit(self.alloc);
        self.queue.deinit(self.alloc);
        self.done.deinit(self.alloc);
    }

    fn batchEvents(self: *const Lab) []const u32 {
        const taken = self.batch orelse return &.{};
        return taken.events.items[taken.start..];
    }

    fn run(self: *Lab, op: Op, result: *Result) !void {
        if (std.mem.eql(u8, op.op, "push")) {
            try self.queue.append(self.alloc, self.next_id);
            self.next_id += 1;
        } else if (std.mem.eql(u8, op.op, "take")) {
            if (self.batch != null) {
                result.@"error" = "a batch is already taken";
                return;
            }
            self.batch = self.queue.take();
        } else if (std.mem.eql(u8, op.op, "handle")) {
            var taken = self.batch orelse {
                result.@"error" = "no batch is taken";
                return;
            };
            const waiting = taken.events.items[taken.start..];
            if (op.k == 0 or op.k > waiting.len) {
                result.@"error" = "handle count out of range";
                return;
            }
            try self.done.appendSlice(self.alloc, waiting[0..op.k]);
            self.batch = null;
            const first = taken.start + op.k;
            if (first == taken.events.items.len) {
                taken.events.deinit(self.alloc);
                return;
            }
            const buffer = taken.events.items.ptr;
            const room = taken.events.capacity - taken.events.items.len >= self.queue.pending().len;
            try self.queue.giveBack(self.alloc, taken.events, first);
            result.moved_backlog = room and self.queue.list.items.ptr != buffer;
        } else {
            result.@"error" = "unknown op";
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    // walk.ts always passes the operations file and the results file.
    if (args.len != 3) return error.ExpectedOpsAndResultsPaths;
    const input = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(1 << 30));
    var file = try std.Io.Dir.cwd().createFile(io, args[2], .{});
    defer file.close(io);
    var buffer: [1 << 16]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    const out = &file_writer.interface;

    var lab: Lab = .{ .alloc = init.gpa };
    defer lab.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        _ = scratch.reset(.retain_capacity);
        const op = try std.json.parseFromSliceLeaky(Op, scratch.allocator(), line, .{ .ignore_unknown_fields = true });
        var result: Result = .{ .waiting = &.{}, .batch = &.{}, .done = &.{} };
        try lab.run(op, &result);
        result.waiting = lab.queue.pending();
        result.batch = lab.batchEvents();
        result.done = lab.done.items;
        try std.json.Stringify.value(result, .{}, out);
        try out.writeByte('\n');
    }
    try out.flush();
}
