//! Runs the real session usage record (src/core/session_usage/session_usage.zig)
//! for walk.ts, one operation per stdin line, the way the session writer
//! uses it (`Session.recordUsage` in src/core/session/session_adapter.zig):
//!
//!   deliver <digit> <id|-> <pending|reported> <none|one|two>
//!                record a reply and save it
//!   crash        drop the running state
//!   resume       read the saved value back
//!   reset        a new session
//!
//! A reply of request `digit` has 8^digit output tokens, so each base-8
//! digit of a sum's output says how often it counts that request, and one
//! or two times 8^digit input tokens, or none, so each digit of its input
//! says how many tokens of that request it holds. After each operation the
//! lab prints one JSON line: whether it runs, and the saved and running
//! views, each how often the providers record counts each request, the
//! tokens it and the D92 totals hold of each, and the open requests in
//! order with their evidence.
const std = @import("std");
const su = @import("session_usage");

const provider = "gateway";
const digits = 4;

const Running = struct {
    totals: su.Usage,
    saved: su.Saved,
};

const Lab = struct {
    arena: std.heap.ArenaAllocator,
    /// The newest `set usage` value, as the log holds it.
    value: ?[]const u8 = null,
    running: ?Running = .{ .totals = .{}, .saved = .{ .ledger = .{} } },

    fn a(self: *Lab) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// `Session.recordUsage`: changed on a copy, saved in one write, then kept.
    fn deliver(self: *Lab, digit: u6, id: ?[]const u8, price: su.Price, count: Count) !void {
        const running = &(self.running orelse return error.NotRunning);
        var next = running.*;
        const unit = std.math.pow(u64, 8, digit);
        const usage: su.Usage = .{ .output_tokens = unit, .input_tokens = if (count.tokens()) |tokens| tokens * unit else null };
        _ = su.recordReply(&next.totals, &next.saved, .{ .usage = usage, .source = .{ .provider = provider, .billing = .metered, .request_id = id, .price = price } });
        self.value = try su.encode(self.a(), next.totals, &next.saved);
        running.* = next;
    }

    /// `Session.savedUsage` and `Session.savedProviders`: a value with no
    /// record starts an empty ledger.
    fn resumed(self: *Lab) !void {
        var running: Running = .{ .totals = .{}, .saved = .{ .ledger = .{} } };
        if (self.value) |raw| {
            running.totals = try std.json.parseFromSliceLeaky(su.Usage, self.a(), raw, .{ .ignore_unknown_fields = true });
            const read = try su.decode(self.a(), raw);
            if (read != .absent) running.saved = read;
        }
        self.running = running;
    }
};

/// The model's `Counts`: the tokens one delivery reports, in units.
const Count = enum {
    none,
    one,
    two,

    fn tokens(self: Count) ?u64 {
        return switch (self) {
            .none => null,
            .one => 1,
            .two => 2,
        };
    }

    fn of(usage: su.Usage) !Count {
        const input = usage.input_tokens orelse return .none;
        const unit = usage.output_tokens orelse return error.NoUnit;
        return switch (input / unit) {
            1 => .one,
            2 => .two,
            else => error.UnknownCount,
        };
    }
};

const View = struct {
    counted: [digits]u64,
    tokens: [digits]u64,
    totals: [digits]u64,
    open: []const [3][]const u8,
};

fn digitsOf(total: ?u64) [digits]u64 {
    var out: [digits]u64 = @splat(0);
    var rest = total orelse 0;
    for (&out) |*digit| {
        digit.* = rest % 8;
        rest /= 8;
    }
    return out;
}

fn viewOf(alloc: std.mem.Allocator, running: Running) !View {
    const ledger = switch (running.saved) {
        .ledger => |*ledger| ledger,
        else => return error.NoLedger,
    };
    var open: std.ArrayList([3][]const u8) = .empty;
    for (ledger.openRequests()) |entry| {
        try open.append(alloc, .{ try alloc.dupe(u8, entry.requestId()), @tagName(entry.price), @tagName(try Count.of(entry.usage)) });
    }
    const sum: su.Usage = if (ledger.rows().len == 0) .{} else ledger.total(0).usage;
    return .{
        .counted = digitsOf(sum.output_tokens),
        .tokens = digitsOf(sum.input_tokens),
        .totals = digitsOf(running.totals.input_tokens),
        .open = open.items,
    };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var lab: Lab = .{ .arena = .init(std.heap.page_allocator) };
    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [65536]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &in_buffer);
    var stdout = std.Io.File.stdout().writer(io, &out_buffer);
    const out = &stdout.interface;
    while (try stdin.interface.takeDelimiter('\n')) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const op = words.next() orelse continue;
        if (std.mem.eql(u8, op, "deliver")) {
            const digit = try std.fmt.parseInt(u6, words.next().?, 10);
            const id_word = words.next().?;
            const price_word = words.next().?;
            const price: su.Price = if (std.mem.eql(u8, price_word, "reported")) .{ .reported = .{ .unit = .usd, .value = try su.parseDecimal("1") } } else .pending;
            const count = std.meta.stringToEnum(Count, words.next().?) orelse return error.UnknownCount;
            try lab.deliver(digit, if (std.mem.eql(u8, id_word, "-")) null else id_word, price, count);
        } else if (std.mem.eql(u8, op, "crash")) {
            lab.running = null;
        } else if (std.mem.eql(u8, op, "resume")) {
            try lab.resumed();
        } else if (std.mem.eql(u8, op, "reset")) {
            lab.arena.deinit();
            lab = .{ .arena = .init(std.heap.page_allocator) };
        } else return error.UnknownOperation;

        var saved_view: ?View = null;
        if (lab.value) |raw| {
            var reread: Running = .{ .totals = try std.json.parseFromSliceLeaky(su.Usage, lab.a(), raw, .{ .ignore_unknown_fields = true }), .saved = try su.decode(lab.a(), raw) };
            if (reread.saved == .absent) reread.saved = .{ .ledger = .{} };
            saved_view = try viewOf(lab.a(), reread);
        }
        const running_view: ?View = if (lab.running) |running| try viewOf(lab.a(), running) else null;
        try std.json.Stringify.value(.{ .up = lab.running != null, .saved = saved_view, .running = running_view }, .{}, out);
        try out.writeByte('\n');
        try out.flush();
    }
}
