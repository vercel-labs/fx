const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Limits = struct {
    max_lexeme_bytes: usize = 4096,
    max_exponent_abs: i64 = 1_000_000,
    max_expanded_digits: usize = 8192,
};

pub const Error = error{
    InvalidNumber,
    NumberLimitExceeded,
} || Allocator.Error;

pub const Number = struct {
    negative: bool,
    digits: []u8,
    exponent: i64,

    pub fn parse(alloc: Allocator, lexeme: []const u8, limits: Limits) Error!Number {
        if (lexeme.len == 0) return error.InvalidNumber;
        if (lexeme.len > limits.max_lexeme_bytes) return error.NumberLimitExceeded;

        var index: usize = 0;
        const negative = lexeme[index] == '-';
        if (negative) {
            index += 1;
            if (index == lexeme.len) return error.InvalidNumber;
        }

        var raw_digits: std.ArrayList(u8) = .empty;
        defer raw_digits.deinit(alloc);
        var fraction_digits: usize = 0;
        if (lexeme[index] == '0') {
            try raw_digits.append(alloc, '0');
            index += 1;
            if (index < lexeme.len and std.ascii.isDigit(lexeme[index])) {
                return error.InvalidNumber;
            }
        } else if (lexeme[index] >= '1' and lexeme[index] <= '9') {
            while (index < lexeme.len and std.ascii.isDigit(lexeme[index])) : (index += 1) {
                try raw_digits.append(alloc, lexeme[index]);
            }
        } else {
            return error.InvalidNumber;
        }

        if (index < lexeme.len and lexeme[index] == '.') {
            index += 1;
            const fraction_start = index;
            while (index < lexeme.len and std.ascii.isDigit(lexeme[index])) : (index += 1) {
                try raw_digits.append(alloc, lexeme[index]);
            }
            if (index == fraction_start) return error.InvalidNumber;
            fraction_digits = index - fraction_start;
        }

        var explicit_exponent: i64 = 0;
        if (index < lexeme.len and (lexeme[index] == 'e' or lexeme[index] == 'E')) {
            index += 1;
            if (index == lexeme.len) return error.InvalidNumber;
            var exponent_negative = false;
            if (lexeme[index] == '+' or lexeme[index] == '-') {
                exponent_negative = lexeme[index] == '-';
                index += 1;
            }
            const exponent_start = index;
            while (index < lexeme.len and std.ascii.isDigit(lexeme[index])) : (index += 1) {
                const digit: i64 = lexeme[index] - '0';
                explicit_exponent = std.math.mul(i64, explicit_exponent, 10) catch
                    return error.NumberLimitExceeded;
                explicit_exponent = std.math.add(i64, explicit_exponent, digit) catch
                    return error.NumberLimitExceeded;
                if (explicit_exponent > limits.max_exponent_abs) {
                    return error.NumberLimitExceeded;
                }
            }
            if (index == exponent_start) return error.InvalidNumber;
            if (exponent_negative) explicit_exponent = -explicit_exponent;
        }
        if (index != lexeme.len) return error.InvalidNumber;
        if (raw_digits.items.len > limits.max_lexeme_bytes) return error.NumberLimitExceeded;

        var first_nonzero: usize = 0;
        while (first_nonzero < raw_digits.items.len and raw_digits.items[first_nonzero] == '0') {
            first_nonzero += 1;
        }
        if (first_nonzero == raw_digits.items.len) {
            return .{
                .negative = false,
                .digits = try alloc.dupe(u8, "0"),
                .exponent = 0,
            };
        }

        var significant_end = raw_digits.items.len;
        while (raw_digits.items[significant_end - 1] == '0') significant_end -= 1;
        const removed_trailing = raw_digits.items.len - significant_end;
        const fractional_exponent = std.math.cast(i64, fraction_digits) orelse
            return error.NumberLimitExceeded;
        const trailing_exponent = std.math.cast(i64, removed_trailing) orelse
            return error.NumberLimitExceeded;
        var exponent = std.math.sub(i64, explicit_exponent, fractional_exponent) catch
            return error.NumberLimitExceeded;
        exponent = std.math.add(i64, exponent, trailing_exponent) catch
            return error.NumberLimitExceeded;
        if (exponent > limits.max_exponent_abs or exponent < -limits.max_exponent_abs) {
            return error.NumberLimitExceeded;
        }
        return .{
            .negative = negative,
            .digits = try alloc.dupe(u8, raw_digits.items[first_nonzero..significant_end]),
            .exponent = exponent,
        };
    }

    pub fn deinit(self: *Number, alloc: Allocator) void {
        alloc.free(self.digits);
        self.* = undefined;
    }

    pub fn isZero(self: Number) bool {
        return self.digits.len == 1 and self.digits[0] == '0';
    }

    pub fn isInteger(self: Number) bool {
        return self.isZero() or self.exponent >= 0;
    }

    pub fn order(left: Number, right: Number) std.math.Order {
        if (left.isZero() and right.isZero()) return .eq;
        if (left.isZero()) return if (right.negative) .gt else .lt;
        if (right.isZero()) return if (left.negative) .lt else .gt;
        if (left.negative != right.negative) return if (left.negative) .lt else .gt;
        const magnitude = magnitudeOrder(left, right);
        return if (left.negative) switch (magnitude) {
            .lt => .gt,
            .eq => .eq,
            .gt => .lt,
        } else magnitude;
    }

    pub fn toNonNegativeUsize(self: Number) ?usize {
        if (self.negative or !self.isInteger()) return null;
        var result: usize = 0;
        for (self.digits) |digit| {
            result = std.math.mul(usize, result, 10) catch return null;
            result = std.math.add(usize, result, digit - '0') catch return null;
        }
        const zero_count = std.math.cast(usize, self.exponent) orelse return null;
        for (0..zero_count) |_| result = std.math.mul(usize, result, 10) catch return null;
        return result;
    }

    pub fn isMultipleOf(
        value: Number,
        alloc: Allocator,
        divisor: Number,
        limits: Limits,
    ) Error!bool {
        if (divisor.isZero()) return error.InvalidNumber;
        if (value.isZero()) return true;
        const delta = std.math.sub(i64, value.exponent, divisor.exponent) catch
            return error.NumberLimitExceeded;
        const numerator_zeros = if (delta > 0)
            std.math.cast(usize, delta) orelse return error.NumberLimitExceeded
        else
            0;
        const denominator_zeros = if (delta < 0)
            std.math.cast(usize, std.math.negate(delta) catch return error.NumberLimitExceeded) orelse
                return error.NumberLimitExceeded
        else
            0;
        const numerator_len = std.math.add(usize, value.digits.len, numerator_zeros) catch
            return error.NumberLimitExceeded;
        const denominator_len = std.math.add(usize, divisor.digits.len, denominator_zeros) catch
            return error.NumberLimitExceeded;
        if (numerator_len > limits.max_expanded_digits or
            denominator_len > limits.max_expanded_digits)
        {
            return error.NumberLimitExceeded;
        }
        if (!isAsciiDigits(value.digits) or !isAsciiDigits(divisor.digits)) {
            return error.InvalidNumber;
        }
        // `Number.parse` strips trailing zeros, so non-zero `value.digits` ends in '1'..'9'
        // and cannot be divisible by `divisor.digits * 10^(-delta)` (which ends in '0').
        if (delta < 0) return false;
        if (numerator_len < denominator_len) return false;
        if (numerator_len <= 38 and denominator_len <= 38) {
            const num = parseDecimalU128(value.digits, numerator_zeros);
            const den = parseDecimalU128(divisor.digits, 0);
            if (den == 0) return error.InvalidNumber;
            return num % den == 0;
        }
        if (divisor.digits.len <= decimal_limb_digits) {
            const den: u64 = @intCast(parseDecimalU128(divisor.digits, 0));
            if (den == 0) return error.InvalidNumber;
            return isDivisibleBySmall(value.digits, numerator_zeros, den);
        }
        return isDivisibleBase1e9(alloc, value.digits, numerator_zeros, divisor.digits);
    }
};

pub fn fromValue(
    alloc: Allocator,
    value: std.json.Value,
    limits: Limits,
) Error!?Number {
    return switch (value) {
        .number_string => |lexeme| try Number.parse(alloc, lexeme, limits),
        .integer => |integer| blk: {
            var buffer: [64]u8 = undefined;
            const lexeme = std.mem.print(&buffer, "{d}", .{integer}) catch
                return error.InvalidNumber;
            break :blk try Number.parse(alloc, lexeme, limits);
        },
        // A float has already lost its source lexeme and may have rounded before
        // reaching the validator. Callers that parse JSON must retain numbers as
        // number_string; integer remains exact for programmatic values.
        .float => return error.InvalidNumber,
        else => null,
    };
}

fn magnitudeOrder(left: Number, right: Number) std.math.Order {
    const left_places = @as(i64, @intCast(left.digits.len)) + left.exponent;
    const right_places = @as(i64, @intCast(right.digits.len)) + right.exponent;
    if (left_places < right_places) return .lt;
    if (left_places > right_places) return .gt;
    const max_digits = @max(left.digits.len, right.digits.len);
    for (0..max_digits) |index| {
        const left_digit = if (index < left.digits.len) left.digits[index] else '0';
        const right_digit = if (index < right.digits.len) right.digits[index] else '0';
        if (left_digit < right_digit) return .lt;
        if (left_digit > right_digit) return .gt;
    }
    return .eq;
}

const decimal_limb_digits: usize = 9;
const decimal_limb_base: u64 = 1_000_000_000;

fn isAsciiDigits(digits: []const u8) bool {
    if (digits.len == 0) return false;
    for (digits) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

fn parseDecimalU128(digits: []const u8, trailing_zeros: usize) u128 {
    var result: u128 = 0;
    for (digits) |ch| {
        result = result * 10 + (ch - '0');
    }
    for (0..trailing_zeros) |_| {
        result *= 10;
    }
    return result;
}

fn isDivisibleBySmall(digits: []const u8, trailing_zeros: usize, divisor: u64) bool {
    var rem: u64 = 0;
    for (digits) |ch| {
        rem = (rem * 10 + (ch - '0')) % divisor;
    }
    if (rem == 0) return true;
    var factor: u64 = 10 % divisor;
    var exp = trailing_zeros;
    while (exp > 0) : (exp >>= 1) {
        if ((exp & 1) != 0) rem = (rem * factor) % divisor;
        factor = (factor * factor) % divisor;
    }
    return rem == 0;
}

fn fillDecimalLimbs(limbs: []u32, digits: []const u8, trailing_zeros: usize) void {
    const total_len = digits.len + trailing_zeros;
    for (digits, 0..) |ch, pos| {
        const idx = (total_len - 1 - pos) / decimal_limb_digits;
        limbs[idx] = limbs[idx] * 10 + (ch - '0');
    }
    var rem_zeros = trailing_zeros % decimal_limb_digits;
    if (rem_zeros > 0) {
        var factor: u32 = 1;
        while (rem_zeros > 0) : (rem_zeros -= 1) factor *= 10;
        limbs[trailing_zeros / decimal_limb_digits] *= factor;
    }
}

fn scaleDecimalLimbs(limbs: []u32, scale: u64) u32 {
    var carry: u64 = 0;
    for (limbs) |*limb| {
        const prod = @as(u64, limb.*) * scale + carry;
        limb.* = @intCast(prod % decimal_limb_base);
        carry = prod / decimal_limb_base;
    }
    return @intCast(carry);
}

fn isDivisibleBase1e9(
    alloc: Allocator,
    numerator_digits: []const u8,
    numerator_zeros: usize,
    divisor_digits: []const u8,
) Error!bool {
    const numerator_len = numerator_digits.len + numerator_zeros;
    const init_n = (numerator_len - 1) / decimal_limb_digits + 1;
    const init_m = (divisor_digits.len - 1) / decimal_limb_digits + 1;
    const total_limbs = std.math.add(usize, init_n + 1, init_m) catch
        return error.NumberLimitExceeded;
    const buffer = try alloc.alloc(u32, total_limbs);
    defer alloc.free(buffer);
    @memset(buffer, 0);

    const u = buffer[0 .. init_n + 1];
    const v = buffer[init_n + 1 ..];
    fillDecimalLimbs(u[0..init_n], numerator_digits, numerator_zeros);
    fillDecimalLimbs(v, divisor_digits, 0);

    var n = init_n;
    while (n > 0 and u[n - 1] == 0) n -= 1;
    var m = init_m;
    while (m > 0 and v[m - 1] == 0) m -= 1;
    if (m == 0) return error.InvalidNumber;
    if (n == 0) return true;
    if (n < m) return false;
    if (m == 1) {
        var rem: u64 = 0;
        var i = n;
        while (i > 0) {
            i -= 1;
            rem = (rem * decimal_limb_base + u[i]) % v[0];
        }
        return rem == 0;
    }

    // Knuth TAOCP Vol. 2 §4.3.1 Algorithm D in base 10^9 (remainder only).
    const scale = decimal_limb_base / (@as(u64, v[m - 1]) + 1);
    if (scale > 1) {
        u[n] = scaleDecimalLimbs(u[0..n], scale);
        const v_carry = scaleDecimalLimbs(v[0..m], scale);
        std.debug.assert(v_carry == 0);
    }

    const v1: u64 = v[m - 1];
    const v0: u64 = v[m - 2];
    var j = n - m + 1;
    while (j > 0) {
        j -= 1;
        const top = @as(u64, u[j + m]) * decimal_limb_base + u[j + m - 1];
        const u_low: u64 = u[j + m - 2];
        var q_hat = top / v1;
        var r_hat = top % v1;
        if (q_hat >= decimal_limb_base) {
            q_hat = decimal_limb_base - 1;
            r_hat = top - q_hat * v1;
        }
        while (r_hat < decimal_limb_base and q_hat * v0 > decimal_limb_base * r_hat + u_low) {
            q_hat -= 1;
            r_hat += v1;
        }

        var mul_carry: u64 = 0;
        var sub_borrow: u64 = 0;
        for (0..m) |i| {
            const prod = q_hat * @as(u64, v[i]) + mul_carry;
            mul_carry = prod / decimal_limb_base;
            const sub = (prod % decimal_limb_base) + sub_borrow;
            const cur: u64 = u[j + i];
            if (cur < sub) {
                u[j + i] = @intCast(cur + decimal_limb_base - sub);
                sub_borrow = 1;
            } else {
                u[j + i] = @intCast(cur - sub);
                sub_borrow = 0;
            }
        }
        const top_sub = mul_carry + sub_borrow;
        if (@as(u64, u[j + m]) < top_sub) {
            var add_carry: u64 = 0;
            for (0..m) |i| {
                const sum = @as(u64, u[j + i]) + @as(u64, v[i]) + add_carry;
                if (sum >= decimal_limb_base) {
                    u[j + i] = @intCast(sum - decimal_limb_base);
                    add_carry = 1;
                } else {
                    u[j + i] = @intCast(sum);
                    add_carry = 0;
                }
            }
            std.debug.assert(@as(u64, u[j + m]) + add_carry == top_sub);
            u[j + m] = 0;
        } else {
            u[j + m] = @intCast(@as(u64, u[j + m]) - top_sub);
            std.debug.assert(u[j + m] == 0);
        }
    }

    for (u[0..m]) |limb| {
        if (limb != 0) return false;
    }
    return true;
}

fn expectEquivalent(left: []const u8, right: []const u8) !void {
    var left_number = try Number.parse(std.testing.allocator, left, .{});
    defer left_number.deinit(std.testing.allocator);
    var right_number = try Number.parse(std.testing.allocator, right, .{});
    defer right_number.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.math.Order.eq, left_number.order(right_number));
}

test "exact JSON numbers normalize signed zero exponents and high precision" {
    try expectEquivalent("0", "-0.0e+999");
    try expectEquivalent("1", "1.000e0");
    try expectEquivalent("9007199254740993", "9.007199254740993e15");
    try expectEquivalent("0.12345678901234567890123456789", "12345678901234567890123456789e-29");

    var lower = try Number.parse(std.testing.allocator, "9007199254740992", .{});
    defer lower.deinit(std.testing.allocator);
    var upper = try Number.parse(std.testing.allocator, "9007199254740993", .{});
    defer upper.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.math.Order.lt, lower.order(upper));
}

test "exact JSON numbers detect integers and multipleOf without floating point" {
    var integer = try Number.parse(std.testing.allocator, "1e3", .{});
    defer integer.deinit(std.testing.allocator);
    var fraction = try Number.parse(std.testing.allocator, "1e-3", .{});
    defer fraction.deinit(std.testing.allocator);
    try std.testing.expect(integer.isInteger());
    try std.testing.expect(!fraction.isInteger());

    var value = try Number.parse(std.testing.allocator, "0.300000000000000000000000000000", .{});
    defer value.deinit(std.testing.allocator);
    var divisor = try Number.parse(std.testing.allocator, "0.1", .{});
    defer divisor.deinit(std.testing.allocator);
    try std.testing.expect(try value.isMultipleOf(std.testing.allocator, divisor, .{}));
    var not_multiple = try Number.parse(std.testing.allocator, "0.300000000000000000000000000001", .{});
    defer not_multiple.deinit(std.testing.allocator);
    try std.testing.expect(!try not_multiple.isMultipleOf(std.testing.allocator, divisor, .{}));
}

test "exact JSON numbers order signed magnitudes around zero" {
    var zero = try Number.parse(std.testing.allocator, "0", .{});
    defer zero.deinit(std.testing.allocator);
    var positive = try Number.parse(std.testing.allocator, "0.0000000000000000000000000001", .{});
    defer positive.deinit(std.testing.allocator);
    var negative = try Number.parse(std.testing.allocator, "-0.0000000000000000000000000001", .{});
    defer negative.deinit(std.testing.allocator);

    try std.testing.expectEqual(std.math.Order.lt, zero.order(positive));
    try std.testing.expectEqual(std.math.Order.gt, zero.order(negative));
    try std.testing.expectEqual(std.math.Order.gt, positive.order(zero));
    try std.testing.expectEqual(std.math.Order.lt, negative.order(zero));
}

fn expectMultipleOf(expected: bool, value_text: []const u8, divisor_text: []const u8) !void {
    const alloc = std.testing.allocator;
    var value = try Number.parse(alloc, value_text, .{});
    defer value.deinit(alloc);
    var divisor = try Number.parse(alloc, divisor_text, .{});
    defer divisor.deinit(alloc);
    try std.testing.expectEqual(expected, try value.isMultipleOf(alloc, divisor, .{}));
}

fn expectMultipleOfError(
    expected_err: Error,
    value_text: []const u8,
    divisor_text: []const u8,
    limits: Limits,
) !void {
    const alloc = std.testing.allocator;
    var value = try Number.parse(alloc, value_text, .{});
    defer value.deinit(alloc);
    var divisor = try Number.parse(alloc, divisor_text, .{});
    defer divisor.deinit(alloc);
    try std.testing.expectError(expected_err, value.isMultipleOf(alloc, divisor, limits));
}

fn mulDecimal(alloc: Allocator, a: []const u8, b: []const u8) ![]u8 {
    const prod = try alloc.alloc(u32, a.len + b.len);
    defer alloc.free(prod);
    @memset(prod, 0);
    var i = a.len;
    while (i > 0) {
        i -= 1;
        const da: u32 = a[i] - '0';
        var carry: u32 = 0;
        var j = b.len;
        while (j > 0) {
            j -= 1;
            const sum = prod[i + j + 1] + da * (b[j] - '0') + carry;
            prod[i + j + 1] = sum % 10;
            carry = sum / 10;
        }
        prod[i] += carry;
    }
    var start: usize = 0;
    while (start + 1 < prod.len and prod[start] == 0) start += 1;
    const out = try alloc.alloc(u8, prod.len - start);
    for (prod[start..], out) |digit, *dst| dst.* = @as(u8, @intCast(digit)) + '0';
    return out;
}

fn addOneDecimal(alloc: Allocator, digits: []const u8) ![]u8 {
    const buf = try alloc.alloc(u8, digits.len + 1);
    errdefer alloc.free(buf);
    var carry: u8 = 1;
    var i = digits.len;
    while (i > 0) {
        i -= 1;
        const sum = (digits[i] - '0') + carry;
        buf[i + 1] = (sum % 10) + '0';
        carry = sum / 10;
    }
    if (carry != 0) {
        buf[0] = '1';
        return buf;
    }
    const out = try alloc.dupe(u8, buf[1..]);
    alloc.free(buf);
    return out;
}

fn repeatPatternDecimal(alloc: Allocator, pattern: []const u8, len: usize) ![]u8 {
    const out = try alloc.alloc(u8, len);
    for (out, 0..) |*dst, idx| dst.* = pattern[idx % pattern.len];
    if (out[0] == '0') out[0] = '7';
    if (out[len - 1] == '0') out[len - 1] = '3';
    return out;
}

test "isMultipleOf handles zero, signs, deltas, small divisors, and ordering" {
    try expectMultipleOfError(error.InvalidNumber, "0", "0", .{});
    try expectMultipleOfError(error.InvalidNumber, "1", "-0.0e5", .{});
    try expectMultipleOfError(error.InvalidNumber, "1e1000000", "0", .{});
    try expectMultipleOf(true, "0", "1");
    try expectMultipleOf(true, "-0.0", "1e1000000");

    // Verify Number.parse strips leading and trailing zeros for delta < 0 reasoning.
    {
        var parsed = try Number.parse(std.testing.allocator, "0.042000e5", .{});
        defer parsed.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("42", parsed.digits);
        try std.testing.expectEqual(@as(i64, 2), parsed.exponent);
    }

    // 0.1 / 0.3, negative values, delta == 0, delta < 0, delta > 0.
    try expectMultipleOf(true, "0.3", "0.1");
    try expectMultipleOf(false, "0.1", "0.3");
    try expectMultipleOf(true, "-0.3", "0.1");
    try expectMultipleOf(true, "0.3", "-0.1");
    try expectMultipleOf(true, "-0.3", "-0.1");
    try expectMultipleOf(false, "0.12", "0.1");
    try expectMultipleOf(false, "1e-5", "1e-4");
    try expectMultipleOf(true, "1e-4", "1e-5");
    try expectMultipleOf(true, "25", "0.5");
    try expectMultipleOf(false, "0.5", "25");

    // Single-digit divisors and m == 1 large exponent / large divisor paths.
    try expectMultipleOf(true, "1e1000", "1");
    try expectMultipleOf(true, "1e1000", "2");
    try expectMultipleOf(false, "1e1000", "3");
    try expectMultipleOf(true, "1e1000", "4");
    try expectMultipleOf(true, "1e1000", "5");
    try expectMultipleOf(false, "1e1000", "6");
    try expectMultipleOf(false, "1e1000", "7");
    try expectMultipleOf(true, "1e1000", "8");
    try expectMultipleOf(false, "1e1000", "9");
    try expectMultipleOf(false, "-1e1000", "7");
    try expectMultipleOf(false, "1e1000", "999999999");

    // 38-digit u128 boundary vs 39-digit general boundary, and divisor > numerator.
    const d38 = "12345678901234567890123456789012345678";
    const d38_plus1 = "12345678901234567890123456789012345679";
    try expectMultipleOf(true, d38, d38);
    try expectMultipleOf(false, d38, d38_plus1);
    try expectMultipleOf(false, d38_plus1, d38);
    const d39 = "123456789012345678901234567890123456789";
    const d39_plus1 = "123456789012345678901234567890123456790";
    try expectMultipleOf(true, d39, d39);
    try expectMultipleOf(true, "-" ++ d39, d39);
    try expectMultipleOf(false, d39, d39_plus1);
    try expectMultipleOf(false, d39_plus1, d39);
    try expectMultipleOf(false, "99999999999999999999999999999999999999", d39);
    try expectMultipleOf(false, "1e39", "10000000000000000000000000000000000000001");

    // delta > 0 crossing base-10^9 limb boundaries with m >= 2 divisors (5^20, 5^40, 5^50).
    try expectMultipleOf(true, "1e40", "95367431640625");
    try expectMultipleOf(true, "1e40", "9094947017729282379150390625");
    try expectMultipleOf(false, "1e39", "9094947017729282379150390625");
    try expectMultipleOf(true, "3e50", "88817841970012523233890533447265625");
    try expectMultipleOf(false, "3e49", "88817841970012523233890533447265625");
    try expectMultipleOf(false, "1e1000", "1000000007");
}

test "isMultipleOf covers Knuth D normalization, q_hat clamp, and add-back" {
    // q_hat > BASE and q_hat == BASE (m = 2, 3, > 38 digits).
    try expectMultipleOf(true, "500000000999999998000000001500000008999999993", "500000000999999999");
    try expectMultipleOf(false, "500000000500000000999999998500000000999999999", "500000000999999999499999999");
    try expectMultipleOf(false, "999999999500000000000000001999999999999999999", "999999999999999998999999999");

    // Double decrement of q_hat in D3 refinement loop.
    try expectMultipleOf(true, "500000000000000001999999998999999782000000098", "500000001999999999");
    try expectMultipleOf(false, "500000000000000001000000000500000000000000001", "500000001999999998000000002499999999");

    // D6 borrow add-back (scale = 1, and maximum scale = BASE / 2).
    try expectMultipleOf(true, "499999999500000000499999998000000000000000001", "500000000000000000999999999");
    try expectMultipleOf(true, "1500000000000000000500000002999999995999999998000000002", "500000000000000000500000000999999999");
    try expectMultipleOf(false, "999999999999999999500000000500000000999999999", "999999999000000000500000000000000001");
    try expectMultipleOf(true, "999999999000000000000000000999999999000000002", "1000000000000000001");
    try expectMultipleOf(false, "999999999000000000000000000999999999000000003", "1000000000000000001");

    // Normalization scale = 2 (v[m - 1] = BASE / 2 - 1).
    try expectMultipleOf(true, "999999999000000000000000011999999974000000008", "499999999000000002999999999");
    try expectMultipleOf(false, "999999999000000000000000011999999974000000009", "499999999000000002999999999");
    try expectMultipleOf(true, "-999999999000000000000000011999999974000000008", "499999999000000002999999999");
}

test "isMultipleOf handles exact 50, 200, and 1000 digit multiples and limits" {
    const alloc = std.testing.allocator;
    const shapes = [_]struct { q_len: usize, d_len: usize }{
        .{ .q_len = 27, .d_len = 23 }, // ~50 digits
        .{ .q_len = 113, .d_len = 87 }, // ~200 digits
        .{ .q_len = 617, .d_len = 383 }, // ~1000 digits
        .{ .q_len = 500, .d_len = 9 }, // m == 1 max limb
    };
    for (shapes) |shape| {
        const q = try repeatPatternDecimal(alloc, "9182736450192837465", shape.q_len);
        defer alloc.free(q);
        const d = try repeatPatternDecimal(alloc, "3719284655019283741", shape.d_len);
        defer alloc.free(d);
        const prod = try mulDecimal(alloc, q, d);
        defer alloc.free(prod);
        const prod_plus1 = try addOneDecimal(alloc, prod);
        defer alloc.free(prod_plus1);

        try expectMultipleOf(true, prod, d);
        try expectMultipleOf(false, prod_plus1, d);
    }

    // Repunit-like 1000 nines divisible by 200 nines and 999999999 (9 does not divide 1000).
    const nines_1000: [1000]u8 = @splat('9');
    const nines_999: [999]u8 = @splat('9');
    const nines_200: [200]u8 = @splat('9');
    const nines_201: [201]u8 = @splat('9');
    try expectMultipleOf(true, &nines_1000, &nines_200);
    try expectMultipleOf(false, &nines_1000, &nines_201);
    try expectMultipleOf(true, &nines_999, "999999999");
    try expectMultipleOf(false, &nines_1000, "999999999");

    // Limits checks at max_expanded_digits and max_expanded_digits + 1 (both signs of delta).
    try expectMultipleOf(true, "1e8191", "1");
    try expectMultipleOfError(error.NumberLimitExceeded, "1e8192", "1", .{});
    try expectMultipleOf(false, "1e-8191", "1");
    try expectMultipleOfError(error.NumberLimitExceeded, "1e-8192", "1", .{});
    try expectMultipleOfError(error.NumberLimitExceeded, "1", "1", .{ .max_expanded_digits = 0 });

    // Custom max_expanded_digits above default 8192.
    {
        var big_val = try Number.parse(alloc, "1e10000", .{});
        defer big_val.deinit(alloc);
        var div = try Number.parse(alloc, "1000000007", .{});
        defer div.deinit(alloc);
        try std.testing.expectError(error.NumberLimitExceeded, big_val.isMultipleOf(alloc, div, .{}));
        try std.testing.expect(!try big_val.isMultipleOf(alloc, div, .{ .max_expanded_digits = 10001 }));
    }

    // Overflow safety when delta == minInt(i64) or subtraction overflows.
    {
        var one_buf = "1".*;
        const min_val: Number = .{ .negative = false, .digits = &one_buf, .exponent = std.math.minInt(i64) };
        const zero_exp: Number = .{ .negative = false, .digits = &one_buf, .exponent = 0 };
        const max_val: Number = .{ .negative = false, .digits = &one_buf, .exponent = std.math.maxInt(i64) };
        try std.testing.expectError(error.NumberLimitExceeded, min_val.isMultipleOf(alloc, zero_exp, .{}));
        try std.testing.expectError(error.NumberLimitExceeded, max_val.isMultipleOf(alloc, min_val, .{}));
    }
}
