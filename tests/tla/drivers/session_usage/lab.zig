//! Runs the real session usage record (src/core/session_usage/session_usage.zig)
//! for walk.ts, one operation per stdin line, the way the session writer
//! uses it (`Session.recordUsage` in src/core/session/session_adapter.zig):
//!
//!   deliver <digit> <id|-> <pending|reported>  record a reply and save it
//!   crash                                       drop the running state
//!   resume                                      read the saved value back
//!   reset                                       a new session
//!
//! A reply of request `digit` has 8^digit input tokens, so each base-8 digit
//! of a total says how often it counts that request. After each operation
//! the lab prints one JSON line: whether it runs, and the saved and running
//! views, each the per-request counts in the providers record and in the
//! D92 totals, and the open requests in order.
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
    fn deliver(self: *Lab, digit: u6, id: ?[]const u8, price: su.Price) !void {
        const running = &(self.running orelse return error.NotRunning);
        var next = running.*;
        const usage: su.Usage = .{ .input_tokens = std.math.pow(u64, 8, digit) };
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

const View = struct {
    counted: [digits]u64,
    totals: [digits]u64,
    open: []const [2][]const u8,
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
    var open: std.ArrayList([2][]const u8) = .empty;
    for (ledger.openRequests()) |entry| {
        try open.append(alloc, .{ try alloc.dupe(u8, entry.requestId()), @tagName(entry.price) });
    }
    return .{
        .counted = digitsOf(if (ledger.rows().len == 0) null else ledger.total(0).usage.input_tokens),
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
            try lab.deliver(digit, if (std.mem.eql(u8, id_word, "-")) null else id_word, price);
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
