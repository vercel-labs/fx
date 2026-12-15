//! Runs the real AI Gateway stream decoder (`consumeGatewaySseStream` in
//! src/gateway/client.zig, with src/gateway/gateway_charge.zig), the stop
//! path (`keepStoppedReceipt`), and the session's usage record
//! (src/core/session_usage/session_usage.zig) for walk.ts, one operation per
//! stdin line, along tests/tla/gateway_charge/GatewayCharge.tla:
//!
//!   send <r> <none|valid> <0|1 conflict> <absent|malformed|zero|amount> <0|1 byok> <variant>
//!                  choose request r's receipt
//!   finish <r>     decode r's stream up to its finish frame
//!   second <r>     decode r's stream again with a second finish frame after
//!                  the first, which names another debit
//!   record <r>     record r as the orchestrator does (`recordReply`)
//!   stop <r>       a stop: keep r's receipt as the native transport does,
//!                  and record it as the orchestrator does
//!                  (`recordStoppedReply`) when the transport kept one
//!   replay <r>     record r's receipt again
//!   reset          a new session
//!
//! `r` is a digit. Each request is recorded under its own provider name, so
//! the record's rows tell the requests apart; the rows and their rules are
//! the ones every provider shares. After each operation the lab prints one
//! JSON line: each request's decoded price, whether its reply arrived whole,
//! its entries in the record, and the price the record holds for it.
//! Amounts are thousandths of a dollar, as in the model.
//!
//! walk.ts copies this file into a staged copy of `src/` as
//! `gateway_charge_lab_root.zig` and builds it with build.zig's
//! `gateway-charge-lab` step, so its imports are relative to `src/`.

const std = @import("std");
const io_mod = @import("core/shared/io.zig");
const client = @import("gateway/client.zig");
const types = @import("core/shared/types.zig");
const su = @import("core/session_usage/session_usage.zig");

const max_requests = 4;
const generation_ids = [max_requests][]const u8{
    "gen_01ARZ3NDEKTSV4RRFFQ69G5FA1",
    "gen_01ARZ3NDEKTSV4RRFFQ69G5FA2",
    "gen_01ARZ3NDEKTSV4RRFFQ69G5FA3",
    "gen_01ARZ3NDEKTSV4RRFFQ69G5FA4",
};
const other_generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FZZ";
const provider_names = [max_requests][]const u8{ "r1", "r2", "r3", "r4" };
const reply_text = "pnpm 10";

/// Malformed `gatewayCost` values, one per variant.
const malformed_values = [_][]const u8{ "\"twelve\"", "0.012", "\"-0.012\"", "\"1e-3\"", "{\"amount\":\"0.012\"}", "\"\"", "0" };

const Debit = enum { absent, malformed, zero, amount };

const ReceiptCase = struct {
    id: bool = false,
    conflict: bool = false,
    debit: Debit = .absent,
    byok: bool = false,
    variant: usize = 0,
};

const Request = struct {
    case: ReceiptCase = .{},
    completion: ?types.ModelCompletion = null,
    reply_whole: bool = false,
};

const Lab = struct {
    arena: std.heap.ArenaAllocator,
    requests: [max_requests]Request = @splat(.{}),
    totals: su.Usage = .{},
    saved: su.Saved = .{ .ledger = .{} },

    fn a(self: *Lab) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// The stream the Gateway sends for request `index`: a text start that
    /// names its generation, when it has one, the reply text, and the finish
    /// frame with the receipt's cost fields; `second` adds another finish.
    fn stream(self: *Lab, index: usize, second: bool) ![]const u8 {
        const case = self.requests[index].case;
        var out: std.Io.Writer.Allocating = .init(self.a());
        const w = &out.writer;
        if (case.id) {
            try w.print("data: {{\"type\":\"text-start\",\"id\":\"t\",\"providerMetadata\":{{\"gateway\":{{\"generationId\":\"{s}\"}}}}}}\n\n", .{generation_ids[index]});
        } else {
            try w.writeAll("data: {\"type\":\"text-start\",\"id\":\"t\"}\n\n");
        }
        try w.print("data: {{\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"{s}\"}}\n\n", .{reply_text});
        try w.writeAll("data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":3},\"outputTokens\":{\"total\":2}},\"providerMetadata\":{\"gateway\":{");
        if (case.conflict) try w.print("\"generationId\":\"{s}\",", .{other_generation_id});
        const zero = case.debit == .zero;
        if (case.byok) {
            try w.writeAll(if (zero) "\"cost\":\"0\",\"upstreamInferenceCost\":\"0\",\"surchargeCost\":\"0\"" else "\"cost\":\"0.011\",\"marketCost\":\"0.011\",\"upstreamInferenceCost\":\"0.011\",\"surchargeCost\":\"0.001\"");
        } else {
            try w.writeAll(if (zero) "\"cost\":\"0\",\"marketCost\":\"0\",\"surchargeCost\":\"0\"" else "\"cost\":\"0.011\",\"marketCost\":\"0.011\",\"surchargeCost\":\"0.001\"");
        }
        switch (case.debit) {
            .absent => {},
            .malformed => try w.print(",\"gatewayCost\":{s}", .{malformed_values[case.variant % malformed_values.len]}),
            .zero => try w.writeAll(",\"gatewayCost\":\"0\""),
            // A frame whose generation conflicts may be another request's,
            // so it names a debit that is not this request's.
            .amount => try w.writeAll(if (case.conflict) ",\"gatewayCost\":\"0.099\"" else if (case.byok) ",\"gatewayCost\":\"0.001\"" else ",\"gatewayCost\":\"0.012\""),
        }
        try w.writeAll("}}}\n\n");
        if (second) try w.writeAll("data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"providerMetadata\":{\"gateway\":{\"gatewayCost\":\"0.5\"}}}\n\n");
        try w.writeAll("data: [DONE]\n\n");
        return out.written();
    }

    fn decode(self: *Lab, index: usize, second: bool) !void {
        const Sink = struct {
            fn chunk(ctx: *anyopaque, text: []const u8) void {
                const buffer: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx));
                // A chunk lost to memory shows as a reply that is not whole,
                // which the walk reports as a mismatch.
                buffer.appendSlice(std.heap.page_allocator, text) catch {};
            }
        };
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(std.heap.page_allocator);
        var reader = std.Io.Reader.fixed(try self.stream(index, second));
        var cancel_flag = std.atomic.Value(bool).init(false);
        const completion = try client.consumeGatewaySseStream(self.a(), &reader, &text, Sink.chunk, null, null, null, null, &cancel_flag, null, .{}, null, null);
        self.requests[index].completion = completion;
        self.requests[index].reply_whole = std.mem.eql(u8, text.items, reply_text) and
            std.mem.eql(u8, completion.content orelse "", reply_text);
    }

    /// `recordReply` in src/core/agent/runtime/orchestrator.zig.
    fn recordReceipt(self: *Lab, index: usize, receipt: *const su.Receipt) void {
        _ = su.recordReply(&self.totals, &self.saved, receipt.reply(provider_names[index], .metered));
    }

    fn record(self: *Lab, index: usize) !void {
        const completion = &(self.requests[index].completion orelse return error.NotFinished);
        self.recordReceipt(index, &.init(completion.usage, completion.price, completion.generation_id));
    }

    /// The native transport's stop (`keepStoppedReceipt`), then the
    /// orchestrator's `recordStoppedReply` with the experiment on.
    fn stop(self: *Lab, index: usize) void {
        const completion = &(self.requests[index].completion orelse return);
        var kept: ?su.Receipt = null;
        client.keepStoppedReceipt(&kept, completion);
        if (kept) |*receipt| self.recordReceipt(index, receipt);
    }

    fn write(self: *Lab, out: *std.Io.Writer, count: usize) !void {
        try out.writeAll("{\"decoded\":[");
        for (self.requests[0..count], 0..) |request, index| {
            if (index > 0) try out.writeByte(',');
            if (request.completion) |completion| try writePrice(out, completion.price) else try out.writeAll("[\"none\",0]");
        }
        try out.writeAll("],\"reply\":[");
        for (self.requests[0..count], 0..) |request, index| {
            if (index > 0) try out.writeByte(',');
            try out.writeAll(if (request.reply_whole) "true" else "false");
        }
        try out.writeAll("],\"entries\":[");
        for (0..count) |index| {
            if (index > 0) try out.writeByte(',');
            const tally = self.rowTotal(index);
            try out.print("{d}", .{if (tally) |sum| sum.requests else 0});
        }
        try out.writeAll("],\"price\":[");
        for (0..count) |index| {
            if (index > 0) try out.writeByte(',');
            if (self.rowTotal(index)) |sum| try writeTally(out, sum) else try out.writeAll("[\"none\",0]");
        }
        try out.writeAll("]}\n");
    }

    fn rowTotal(self: *Lab, index: usize) ?su.Tally {
        const ledger = &self.saved.ledger;
        for (ledger.rows(), 0..) |*row, at| {
            if (std.mem.eql(u8, row.provider(), provider_names[index])) return ledger.total(at);
        }
        return null;
    }
};

fn thousandths(amount: su.Decimal) u128 {
    return amount.pico / 1_000_000_000;
}

fn writePrice(out: *std.Io.Writer, price: su.Price) !void {
    switch (price) {
        .reported => |amount| try out.print("[\"reported\",{d}]", .{thousandths(amount.value)}),
        .pending => try out.writeAll("[\"pending\",0]"),
        .unavailable => try out.writeAll("[\"unavailable\",0]"),
        .estimated, .partial => try out.writeAll("[\"other\",0]"),
    }
}

/// The price a row holds for its one request, in the model's words.
fn writeTally(out: *std.Io.Writer, sum: su.Tally) !void {
    switch (sum.costStatus()) {
        .reported => try out.print("[\"reported\",{d}]", .{thousandths(sum.usd orelse su.Decimal{})}),
        .pending => try out.writeAll("[\"pending\",0]"),
        .unavailable => try out.writeAll("[\"unavailable\",0]"),
        .estimated, .partial => try out.writeAll("[\"other\",0]"),
    }
}

fn digit(word: ?[]const u8) !usize {
    const text = word orelse return error.MissingArgument;
    const value = try std.fmt.parseInt(usize, text, 10);
    if (value >= max_requests) return error.RequestOutOfRange;
    return value;
}

pub fn main(init: std.process.Init) !void {
    io_mod.setIo(init.io);
    io_mod.setEnvironMap(init.environ_map);
    var lab: Lab = .{ .arena = .init(std.heap.page_allocator) };
    const count: usize = 2;

    var in_buffer: [4096]u8 = undefined;
    var in = std.Io.File.stdin().reader(init.io, &in_buffer);
    var out_buffer: [64 * 1024]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buffer);
    while (try in.interface.takeDelimiter('\n')) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const op = words.next() orelse continue;
        if (std.mem.eql(u8, op, "reset")) {
            lab.arena.deinit();
            lab = .{ .arena = .init(std.heap.page_allocator) };
        } else if (std.mem.eql(u8, op, "send")) {
            const index = try digit(words.next());
            lab.requests[index].case = .{
                .id = std.mem.eql(u8, words.next() orelse "", "valid"),
                .conflict = std.mem.eql(u8, words.next() orelse "", "1"),
                .debit = std.meta.stringToEnum(Debit, words.next() orelse "") orelse return error.UnknownDebit,
                .byok = std.mem.eql(u8, words.next() orelse "", "1"),
                .variant = try std.fmt.parseInt(usize, words.next() orelse "0", 10),
            };
        } else if (std.mem.eql(u8, op, "finish")) {
            try lab.decode(try digit(words.next()), false);
        } else if (std.mem.eql(u8, op, "second")) {
            try lab.decode(try digit(words.next()), true);
        } else if (std.mem.eql(u8, op, "record") or std.mem.eql(u8, op, "replay")) {
            try lab.record(try digit(words.next()));
        } else if (std.mem.eql(u8, op, "stop")) {
            lab.stop(try digit(words.next()));
        } else {
            return error.UnknownOperation;
        }
        try lab.write(&out.interface, count);
    }
    try out.interface.flush();
}
