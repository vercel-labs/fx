//! An exact amount of money or credits, kept as a whole number of
//! trillionths of its unit, so sums never pick up the error of binary
//! fractions: two charges of 0.004 add to exactly 0.008. Amounts read from
//! and write to decimal strings, never JSON numbers.

const std = @import("std");

/// Digits kept after the decimal point. A charge finer than this is rounded
/// half up when read.
pub const fraction_digits = 12;
const scale: u128 = std.math.pow(u128, 10, fraction_digits);

/// The longest decimal string read, so a hostile value cannot make the
/// reader loop over megabytes of digits.
pub const max_text_bytes = 64;

pub const Decimal = struct {
    /// Trillionths of the unit.
    pico: u128 = 0,

    /// The sum, or the largest amount when it would overflow, which no
    /// session reaches.
    pub fn plus(self: Decimal, other: Decimal) Decimal {
        return .{ .pico = self.pico +| other.pico };
    }

    pub fn jsonStringify(self: Decimal, writer: anytype) !void {
        var buffer: [max_text_bytes]u8 = undefined;
        try writer.write(format(&buffer, self));
    }

    /// Reads only a JSON string, as `parse` takes it.
    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Decimal {
        return switch (try source.nextAllocMax(alloc, options.allocate.?, options.max_value_len.?)) {
            inline .string, .allocated_string => |text| parse(text) catch error.UnexpectedToken,
            else => error.UnexpectedToken,
        };
    }
};

pub const ParseError = error{InvalidDecimal};

/// A nonnegative decimal such as `0.004` or `12`, with no sign, exponent,
/// or spaces. Digits past `fraction_digits` round half up.
pub fn parse(text: []const u8) ParseError!Decimal {
    if (text.len == 0 or text.len > max_text_bytes) return error.InvalidDecimal;
    const point = std.mem.findScalar(u8, text, '.');
    const whole = text[0 .. point orelse text.len];
    const fraction = if (point) |at| text[at + 1 ..] else "";
    if (whole.len == 0 and fraction.len == 0) return error.InvalidDecimal;
    if (point != null and fraction.len == 0) return error.InvalidDecimal;

    var pico: u128 = 0;
    for (whole) |char| {
        const digit = digitOf(char) orelse return error.InvalidDecimal;
        pico = std.math.mul(u128, pico, 10) catch return error.InvalidDecimal;
        pico = std.math.add(u128, pico, digit) catch return error.InvalidDecimal;
    }
    pico = std.math.mul(u128, pico, scale) catch return error.InvalidDecimal;

    var place = scale;
    var round_up = false;
    for (fraction, 0..) |char, index| {
        const digit = digitOf(char) orelse return error.InvalidDecimal;
        if (index < fraction_digits) {
            place /= 10;
            pico = std.math.add(u128, pico, digit * place) catch return error.InvalidDecimal;
        } else if (index == fraction_digits) {
            round_up = digit >= 5;
        }
    }
    if (round_up) pico = std.math.add(u128, pico, 1) catch return error.InvalidDecimal;
    return .{ .pico = pico };
}

fn digitOf(char: u8) ?u128 {
    return if (char >= '0' and char <= '9') char - '0' else null;
}

/// The shortest decimal string for `amount`: no trailing zeros after the
/// point, and no point for a whole amount. Borrows `buffer`.
pub fn format(buffer: *[max_text_bytes]u8, amount: Decimal) []const u8 {
    const whole = amount.pico / scale;
    var fraction = amount.pico % scale;
    var writer: std.Io.Writer = .fixed(buffer);
    // 39 whole digits and 13 more for the point and fraction fit the buffer.
    writer.print("{d}", .{whole}) catch unreachable;
    if (fraction == 0) return writer.buffered();
    var digits: usize = fraction_digits;
    while (fraction % 10 == 0) {
        fraction /= 10;
        digits -= 1;
    }
    writer.print(".{d:0>[1]}", .{ fraction, digits }) catch unreachable;
    return writer.buffered();
}

fn expectFormat(expected: []const u8, amount: Decimal) !void {
    var buffer: [max_text_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(expected, format(&buffer, amount));
}

test "two charges of 0.004 add to exactly 0.008 before any rounding for display" {
    const charge = try parse("0.004");
    try expectFormat("0.008", charge.plus(charge));
    try std.testing.expectEqual(@as(u128, 8_000_000_000), charge.plus(charge).pico);
}

test "a decimal reads and writes back the same shortest text" {
    for ([_][]const u8{ "0", "1", "12.5", "0.000000000001", "1.24", "18.6", "340282366920938463463374607" }) |text| {
        try expectFormat(text, try parse(text));
    }
    try expectFormat("1.5", try parse("1.500"));
    try expectFormat("0", try parse("0.000"));
    try expectFormat("7", try parse("007"));
    try expectFormat("0.5", try parse(".5"));
}

test "digits past a trillionth round half up" {
    try expectFormat("0.000000000001", try parse("0.0000000000005"));
    try expectFormat("0", try parse("0.0000000000004999"));
    try expectFormat("0.123456789012", try parse("0.1234567890123"));
}

test "a decimal refuses signs, exponents, spaces, empty parts, and overflow" {
    for ([_][]const u8{ "", ".", "1.", "-1", "+1", "1e3", " 1", "1 ", "1,5", "0x10", "1..2", "NaN" }) |text| {
        try std.testing.expectError(error.InvalidDecimal, parse(text));
    }
    const too_many: [max_text_bytes + 1]u8 = @splat('9');
    try std.testing.expectError(error.InvalidDecimal, parse(&too_many));
    try std.testing.expectError(error.InvalidDecimal, parse("340282366920938463463374607432"));
}

test "the largest amount writes within the buffer" {
    try expectFormat("340282366920938463463374607.431768211455", .{ .pico = std.math.maxInt(u128) });
    try expectFormat("340282366920938463463374607.431768211455", (Decimal{ .pico = std.math.maxInt(u128) }).plus(.{ .pico = 1 }));
}

test "a decimal in JSON is a string, never a number" {
    const alloc = std.testing.allocator;
    const Holder = struct { amount: Decimal };
    const written = try std.json.Stringify.valueAlloc(alloc, Holder{ .amount = try parse("0.29") }, .{});
    defer alloc.free(written);
    try std.testing.expectEqualStrings("{\"amount\":\"0.29\"}", written);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const read = try std.json.parseFromSliceLeaky(Holder, arena.allocator(), written, .{});
    try std.testing.expectEqual((try parse("0.29")).pico, read.amount.pico);
    try std.testing.expectError(error.UnexpectedToken, std.json.parseFromSliceLeaky(Holder, arena.allocator(), "{\"amount\":0.29}", .{}));
    try std.testing.expectError(error.UnexpectedToken, std.json.parseFromSliceLeaky(Holder, arena.allocator(), "{\"amount\":\"-1\"}", .{}));
}
