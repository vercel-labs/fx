//! What AI Gateway charged for one request, read from the request's stream.
//!
//! Source and unit: the finish frame's `providerMetadata.gateway.gatewayCost`,
//! the amount debited from the Gateway balance for the request, in USD, with
//! every surcharge (such as Zero Data Retention) included, as a decimal
//! string. It is the stream's copy of the generation lookup's `gateway_cost`
//! (https://vercel.com/docs/ai-gateway/sdks-and-apis/rest-api). The same
//! object's `cost` leaves surcharges out, `marketCost` is the list price, and
//! a BYOK request's upstream inference is billed by its own provider, so none
//! of them is the debit and fx never reads one as it. fx never adds
//! `surchargeCost`, which `gatewayCost` already holds.
//!
//! A request with no valid debit and a valid generation id is pending: the
//! generation lookup can confirm it later. One with no id, or whose metadata
//! conflicts, so that its frames may be another request's, has no price. A
//! malformed amount, a JSON number included, is never read as zero; a
//! confirmed `"0"` is a price. Bad cost metadata never fails the stream.
//! `tests/tla/gateway_charge/GatewayCharge.tla` models these rules, and
//! `tests/tla/drivers/gateway_charge/walk.ts` walks the real decoder along it.

const std = @import("std");
const session_usage = @import("../core/session_usage/session_usage.zig");

/// The debit a finish frame names.
pub const Debit = union(enum) {
    absent,
    malformed,
    confirmed: session_usage.Decimal,
};

/// The debit in the finish frame `root`.
pub fn read(root: std.json.Value) Debit {
    if (root != .object) return .absent;
    const metadata = root.object.get("providerMetadata") orelse return .absent;
    if (metadata != .object) return .malformed;
    const gateway = metadata.object.get("gateway") orelse return .absent;
    if (gateway != .object) return .malformed;
    const value = gateway.object.get("gatewayCost") orelse return .absent;
    return switch (value) {
        .null => .absent,
        .string => |text| if (session_usage.parseDecimal(text)) |amount| .{ .confirmed = amount } else |_| .malformed,
        else => .malformed,
    };
}

/// The request's price: its confirmed debit, or pending while a valid
/// generation id can still confirm one.
pub fn price(debit: Debit, has_generation_id: bool, metadata_conflicts: bool) session_usage.Price {
    if (metadata_conflicts) return .unavailable;
    return switch (debit) {
        .confirmed => |amount| .{ .reported = .{ .unit = .usd, .value = amount } },
        .absent, .malformed => if (has_generation_id) .pending else .unavailable,
    };
}

fn readText(text: []const u8) !Debit {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});
    return read(root);
}

fn expectConfirmed(expected: []const u8, debit: Debit) !void {
    const amount = switch (debit) {
        .confirmed => |amount| amount,
        else => return error.TestExpectedConfirmedDebit,
    };
    try std.testing.expectEqual((try session_usage.parseDecimal(expected)).pico, amount.pico);
}

test "a $0.011 base and a $0.001 surcharge give a $0.012 debit, never the base or both added" {
    try expectConfirmed("0.012", try readText(
        \\{"type":"finish","providerMetadata":{"gateway":{"cost":"0.011","marketCost":"0.011","surchargeCost":"0.001","gatewayCost":"0.012","generationId":"gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"}}}
    ));
}

test "a BYOK request counts only the Gateway's own debit" {
    try expectConfirmed("0.001", try readText(
        \\{"type":"finish","providerMetadata":{"gateway":{"cost":"0.011","marketCost":"0.011","upstreamInferenceCost":"0.011","surchargeCost":"0.001","gatewayCost":"0.001"}}}
    ));
}

test "a confirmed zero is a price" {
    try expectConfirmed("0", try readText(
        \\{"providerMetadata":{"gateway":{"gatewayCost":"0"}}}
    ));
    const debit = try readText(
        \\{"providerMetadata":{"gateway":{"gatewayCost":"0.000"}}}
    );
    try std.testing.expectEqual(session_usage.Price{ .reported = .{ .unit = .usd, .value = .{} } }, price(debit, false, false));
}

test "cost, marketCost, and surchargeCost alone are never the debit" {
    const debit = try readText(
        \\{"providerMetadata":{"gateway":{"cost":"0.011","marketCost":"0.011","surchargeCost":"0.001"}}}
    );
    try std.testing.expectEqual(Debit.absent, debit);
    try std.testing.expectEqual(session_usage.Price.pending, price(debit, true, false));
    try std.testing.expectEqual(session_usage.Price.unavailable, price(debit, false, false));
}

test "a malformed debit never becomes a price, zero included" {
    const cases = [_][]const u8{
        \\{"providerMetadata":{"gateway":{"gatewayCost":0.012}}}
        ,
        \\{"providerMetadata":{"gateway":{"gatewayCost":0}}}
        ,
        \\{"providerMetadata":{"gateway":{"gatewayCost":"-0.012"}}}
        ,
        \\{"providerMetadata":{"gateway":{"gatewayCost":"1e-3"}}}
        ,
        \\{"providerMetadata":{"gateway":{"gatewayCost":""}}}
        ,
        \\{"providerMetadata":{"gateway":{"gatewayCost":"NaN"}}}
        ,
        \\{"providerMetadata":{"gateway":{"gatewayCost":" 0.012"}}}
        ,
        \\{"providerMetadata":{"gateway":{"gatewayCost":{"amount":"0.012"}}}}
        ,
        \\{"providerMetadata":{"gateway":{"gatewayCost":"0.0000000000000000000000000000000000000000000000000000000000000012"}}}
        ,
        \\{"providerMetadata":{"gateway":"0.012"}}
        ,
        \\{"providerMetadata":["gateway"]}
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case});
        const debit = try readText(case);
        try std.testing.expectEqual(Debit.malformed, debit);
        try std.testing.expectEqual(session_usage.Price.pending, price(debit, true, false));
        try std.testing.expectEqual(session_usage.Price.unavailable, price(debit, false, false));
    }
}

test "an absent or null debit with a valid generation id stays pending" {
    for ([_][]const u8{
        \\{"type":"finish"}
        ,
        \\{"providerMetadata":{"openai":{"gatewayCost":"0.012"}}}
        ,
        \\{"providerMetadata":{"gateway":{"gatewayCost":null}}}
        ,
        \\"finish"
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case});
        try std.testing.expectEqual(Debit.absent, try readText(case));
        try std.testing.expectEqual(session_usage.Price.pending, price(try readText(case), true, false));
    }
}

test "metadata that conflicts gives no price, even with a debit" {
    const debit = try readText(
        \\{"providerMetadata":{"gateway":{"gatewayCost":"0.012"}}}
    );
    try std.testing.expectEqual(session_usage.Price.unavailable, price(debit, true, true));
    try std.testing.expectEqual(session_usage.Price.unavailable, price(.absent, true, true));
}

const fuzz_frame_bytes = 1024;

/// The frame's `gatewayCost` when it is a string inside the two objects.
fn gatewayCostText(root: std.json.Value) ?[]const u8 {
    if (root != .object) return null;
    const metadata = root.object.get("providerMetadata") orelse return null;
    if (metadata != .object) return null;
    const gateway = metadata.object.get("gateway") orelse return null;
    if (gateway != .object) return null;
    const value = gateway.object.get("gatewayCost") orelse return null;
    return if (value == .string) value.string else null;
}

fn fuzzRead(_: void, smith: *std.testing.Smith) !void {
    var buffer: [fuzz_frame_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), raw, .{}) catch return;
    const debit = read(root);
    // A confirmed debit is the frame's own gatewayCost, exactly; any other
    // gatewayCost string is not a decimal fx reads.
    const text = gatewayCostText(root);
    switch (debit) {
        .confirmed => |amount| try std.testing.expectEqual((try session_usage.parseDecimal(text.?)).pico, amount.pico),
        .absent, .malformed => if (text) |cost| try std.testing.expectError(error.InvalidDecimal, session_usage.parseDecimal(cost)),
    }
    for ([_]bool{ false, true }) |has_id| for ([_]bool{ false, true }) |conflicts| {
        const priced = price(debit, has_id, conflicts);
        if (priced == .reported) try std.testing.expect(debit == .confirmed and !conflicts);
        if (priced == .pending) try std.testing.expect(has_id and !conflicts and debit != .confirmed);
    };
}

test "a finish frame's debit reads or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzRead, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"providerMetadata\":{\"gateway\":{\"gatewayCost\":\"0.012\"}}}",
            "{\"providerMetadata\":{\"gateway\":{\"gatewayCost\":0}}}",
        }) ++ @import("fuzz_corpus").gateway_charge.*),
    });
}

test "every saved input of the gateway_charge fuzz target fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").gateway_charge, fuzz_frame_bytes);
}
