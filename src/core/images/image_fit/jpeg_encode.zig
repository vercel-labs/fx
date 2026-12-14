//! Encodes an RGB image as a baseline JPEG: YCbCr with no chroma subsampling,
//! so colored text stays sharp, and the example tables of the JPEG standard
//! (ITU-T T.81 Annex K) scaled by quality the way libjpeg scales them.

const std = @import("std");
const RgbImage = @import("rgb_image.zig").RgbImage;
const Allocator = std.mem.Allocator;

/// The natural index of each coefficient in zigzag order.
pub const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

const luminance_quant = [64]u8{
    16, 11, 10, 16, 24,  40,  51,  61,
    12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,
    14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,
    24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101,
    72, 92, 95, 98, 112, 100, 103, 99,
};

const chrominance_quant = [64]u8{
    17, 18, 24, 47, 99, 99, 99, 99,
    18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99,
    47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
};

/// A Huffman table as the DHT segment stores it: the number of codes of each
/// length from 1 to 16 bits, then the symbols in code order.
const HuffmanSpec = struct {
    class_and_id: u8,
    counts: [16]u8,
    symbols: []const u8,
};

const dc_symbols = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };

const dc_luminance: HuffmanSpec = .{
    .class_and_id = 0x00,
    .counts = .{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 },
    .symbols = &dc_symbols,
};

const dc_chrominance: HuffmanSpec = .{
    .class_and_id = 0x01,
    .counts = .{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 },
    .symbols = &dc_symbols,
};

const ac_luminance: HuffmanSpec = .{
    .class_and_id = 0x10,
    .counts = .{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d },
    .symbols = &.{
        0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
        0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
        0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
        0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
        0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
        0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
        0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
        0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
        0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
        0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
        0xf9, 0xfa,
    },
};

const ac_chrominance: HuffmanSpec = .{
    .class_and_id = 0x11,
    .counts = .{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77 },
    .symbols = &.{
        0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
        0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
        0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
        0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
        0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
        0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
        0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
        0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
        0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
        0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
        0xf9, 0xfa,
    },
};

comptime {
    for ([_]HuffmanSpec{ dc_luminance, dc_chrominance, ac_luminance, ac_chrominance }) |spec| {
        var total: usize = 0;
        for (spec.counts) |count| total += count;
        std.debug.assert(total == spec.symbols.len);
    }
}

/// Each symbol's code and code length, built from a `HuffmanSpec`.
const HuffmanCodes = struct {
    codes: [256]u16 = @splat(0),
    lengths: [256]u8 = @splat(0),

    fn of(spec: HuffmanSpec) HuffmanCodes {
        @setEvalBranchQuota(10_000);
        var table: HuffmanCodes = .{};
        var code: u16 = 0;
        var next: usize = 0;
        for (spec.counts, 1..) |count, length| {
            for (0..count) |_| {
                const symbol = spec.symbols[next];
                table.codes[symbol] = code;
                table.lengths[symbol] = @intCast(length);
                code += 1;
                next += 1;
            }
            code <<= 1;
        }
        return table;
    }
};

const luminance_codes = .{ HuffmanCodes.of(dc_luminance), HuffmanCodes.of(ac_luminance) };
const chrominance_codes = .{ HuffmanCodes.of(dc_chrominance), HuffmanCodes.of(ac_chrominance) };

/// `base` scaled for `quality` from 1 to 100, as libjpeg's
/// `jpeg_quality_scaling` and `jpeg_add_quant_table` do.
fn scaledTable(base: [64]u8, quality: u8) [64]u8 {
    const q: u32 = std.math.clamp(quality, 1, 100);
    const scale: u32 = if (q < 50) 5000 / q else 200 - 2 * q;
    var table: [64]u8 = undefined;
    for (&table, base) |*entry, value| {
        entry.* = @intCast(std.math.clamp((@as(u32, value) * scale + 50) / 100, 1, 255));
    }
    return table;
}

/// `cosines[u][x]` is the DCT basis with its normalization folded in, so one
/// pass over rows and one over columns give the forward DCT of T.81 A.3.3.
const cosines: [8][8]f32 = blk: {
    @setEvalBranchQuota(10_000);
    var table: [8][8]f32 = undefined;
    for (0..8) |u| {
        const scale: f32 = if (u == 0) 0.5 / @sqrt(2.0) else 0.5;
        for (0..8) |x| {
            const angle: f32 = @as(f32, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0;
            table[u][x] = scale * @cos(angle);
        }
    }
    break :blk table;
};

fn forwardDct(block: *const [64]f32, out: *[64]f32) void {
    var rows: [64]f32 = undefined;
    for (0..8) |y| {
        for (0..8) |u| {
            var sum: f32 = 0;
            for (0..8) |x| sum += cosines[u][x] * block[y * 8 + x];
            rows[y * 8 + u] = sum;
        }
    }
    for (0..8) |u| {
        for (0..8) |v| {
            var sum: f32 = 0;
            for (0..8) |y| sum += cosines[v][y] * rows[y * 8 + u];
            out[v * 8 + u] = sum;
        }
    }
}

/// Writes entropy-coded bits most significant first, with a zero byte after
/// each 0xFF as T.81 F.1.2.3 requires.
const BitWriter = struct {
    out: *std.Io.Writer.Allocating,
    bits: u32 = 0,
    count: u5 = 0,

    fn write(self: *BitWriter, value: u16, length: u8) Allocator.Error!void {
        var remaining = length;
        while (remaining > 0) {
            remaining -= 1;
            const bit: u32 = (value >> @intCast(remaining)) & 1;
            self.bits = (self.bits << 1) | bit;
            self.count += 1;
            if (self.count == 8) try self.flushByte();
        }
    }

    fn flushByte(self: *BitWriter) Allocator.Error!void {
        const byte: u8 = @intCast(self.bits & 0xff);
        self.out.writer.writeByte(byte) catch return error.OutOfMemory;
        if (byte == 0xff) self.out.writer.writeByte(0) catch return error.OutOfMemory;
        self.bits = 0;
        self.count = 0;
    }

    /// Pads the last byte with one bits.
    fn finish(self: *BitWriter) Allocator.Error!void {
        while (self.count != 0) try self.write(1, 1);
    }
};

/// The magnitude category of `value` and its extra bits (T.81 F.1.2.1).
fn category(value: i32) struct { size: u8, bits: u16 } {
    const magnitude: u32 = @abs(value);
    const size: u8 = if (magnitude == 0) 0 else @intCast(32 - @clz(magnitude));
    const bits: u32 = if (value >= 0) @intCast(value) else @as(u32, @bitCast(value + (@as(i32, 1) << @intCast(size)) - 1));
    return .{ .size = size, .bits = @intCast(bits & 0xffff) };
}

/// The largest coefficient magnitude the tables code: AC symbols go up to
/// size 10, and a DC difference of two such values fits size 11.
const max_coefficient: f32 = 1023;

const Component = struct {
    quant: [64]u8,
    dc: HuffmanCodes,
    ac: HuffmanCodes,
    previous_dc: i32 = 0,

    fn encodeBlock(self: *Component, writer: *BitWriter, samples: *const [64]f32) Allocator.Error!void {
        var coefficients: [64]f32 = undefined;
        forwardDct(samples, &coefficients);
        var quantized: [64]i32 = undefined;
        for (&quantized, zigzag) |*value, natural| {
            const scaled = @round(coefficients[natural] / @as(f32, @floatFromInt(self.quant[natural])));
            value.* = @intFromFloat(std.math.clamp(scaled, -max_coefficient, max_coefficient));
        }

        const dc = category(quantized[0] - self.previous_dc);
        self.previous_dc = quantized[0];
        try writer.write(self.dc.codes[dc.size], self.dc.lengths[dc.size]);
        try writer.write(dc.bits, dc.size);

        var zero_run: u8 = 0;
        for (quantized[1..]) |value| {
            if (value == 0) {
                zero_run += 1;
                continue;
            }
            while (zero_run > 15) : (zero_run -= 16) {
                try writer.write(self.ac.codes[0xf0], self.ac.lengths[0xf0]);
            }
            const ac = category(value);
            const symbol = (zero_run << 4) | ac.size;
            try writer.write(self.ac.codes[symbol], self.ac.lengths[symbol]);
            try writer.write(ac.bits, ac.size);
            zero_run = 0;
        }
        if (zero_run > 0) try writer.write(self.ac.codes[0], self.ac.lengths[0]);
    }
};

fn writeMarker(writer: *std.Io.Writer, marker: u8, payload: []const []const u8) std.Io.Writer.Error!void {
    var length: usize = 2;
    for (payload) |part| length += part.len;
    try writer.writeAll(&.{ 0xff, marker });
    try writer.writeInt(u16, @intCast(length), .big);
    for (payload) |part| try writer.writeAll(part);
}

fn zigzagOrder(table: [64]u8) [64]u8 {
    var ordered: [64]u8 = undefined;
    for (&ordered, zigzag) |*entry, natural| entry.* = table[natural];
    return ordered;
}

fn writeHeaders(writer: *std.Io.Writer, image: RgbImage, luminance: [64]u8, chrominance: [64]u8) std.Io.Writer.Error!void {
    try writer.writeAll(&.{ 0xff, 0xd8 });
    try writeMarker(writer, 0xe0, &.{"JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00"});
    try writeMarker(writer, 0xdb, &.{ "\x00", &zigzagOrder(luminance), "\x01", &zigzagOrder(chrominance) });
    var size: [4]u8 = undefined;
    std.mem.writeInt(u16, size[0..2], @intCast(image.height), .big);
    std.mem.writeInt(u16, size[2..4], @intCast(image.width), .big);
    try writeMarker(writer, 0xc0, &.{ "\x08", &size, "\x03\x01\x11\x00\x02\x11\x01\x03\x11\x01" });
    for ([_]HuffmanSpec{ dc_luminance, ac_luminance, dc_chrominance, ac_chrominance }) |spec| {
        try writeMarker(writer, 0xc4, &.{ &.{spec.class_and_id}, &spec.counts, spec.symbols });
    }
    try writeMarker(writer, 0xda, &.{"\x03\x01\x00\x02\x11\x03\x11\x00\x3f\x00"});
}

/// The largest side a baseline JPEG frame header can store.
pub const max_side: u32 = std.math.maxInt(u16);

/// Encodes `image`, whose sides are at most `max_side`, at `quality` from 1
/// to 100. The caller owns the returned bytes.
pub fn encode(alloc: Allocator, image: RgbImage, quality: u8) Allocator.Error![]u8 {
    std.debug.assert(image.width <= max_side and image.height <= max_side);
    var out = try std.Io.Writer.Allocating.initCapacity(alloc, image.pixels.len / 8 + 1024);
    errdefer out.deinit();
    const luminance = scaledTable(luminance_quant, quality);
    const chrominance = scaledTable(chrominance_quant, quality);
    writeHeaders(&out.writer, image, luminance, chrominance) catch return error.OutOfMemory;

    var components = [3]Component{
        .{ .quant = luminance, .dc = luminance_codes[0], .ac = luminance_codes[1] },
        .{ .quant = chrominance, .dc = chrominance_codes[0], .ac = chrominance_codes[1] },
        .{ .quant = chrominance, .dc = chrominance_codes[0], .ac = chrominance_codes[1] },
    };
    var bits: BitWriter = .{ .out = &out };
    var blocks: [3][64]f32 = undefined;
    var block_y: u32 = 0;
    while (block_y < image.height) : (block_y += 8) {
        var block_x: u32 = 0;
        while (block_x < image.width) : (block_x += 8) {
            loadBlocks(image, block_x, block_y, &blocks);
            for (&components, &blocks) |*component, *samples| try component.encodeBlock(&bits, samples);
        }
    }
    try bits.finish();
    out.writer.writeAll(&.{ 0xff, 0xd9 }) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Fills the Y, Cb, and Cr blocks at (`left`, `top`), level-shifted to
/// center on zero. Pixels past an edge repeat the last row or column.
fn loadBlocks(image: RgbImage, left: u32, top: u32, blocks: *[3][64]f32) void {
    for (0..8) |dy| {
        const y = @min(top + @as(u32, @intCast(dy)), image.height - 1);
        for (0..8) |dx| {
            const x = @min(left + @as(u32, @intCast(dx)), image.width - 1);
            const rgb = image.pixel(x, y);
            const r: f32 = @floatFromInt(rgb[0]);
            const g: f32 = @floatFromInt(rgb[1]);
            const b: f32 = @floatFromInt(rgb[2]);
            const index = dy * 8 + dx;
            blocks[0][index] = 0.299 * r + 0.587 * g + 0.114 * b - 128.0;
            blocks[1][index] = -0.168736 * r - 0.331264 * g + 0.5 * b;
            blocks[2][index] = 0.5 * r - 0.418688 * g - 0.081312 * b;
        }
    }
}

test "category gives the magnitude size and its extra bits" {
    try std.testing.expectEqual(@as(u8, 0), category(0).size);
    try std.testing.expectEqual(@as(u8, 1), category(1).size);
    try std.testing.expectEqual(@as(u16, 1), category(1).bits);
    try std.testing.expectEqual(@as(u8, 1), category(-1).size);
    try std.testing.expectEqual(@as(u16, 0), category(-1).bits);
    try std.testing.expectEqual(@as(u8, 3), category(-5).size);
    try std.testing.expectEqual(@as(u16, 2), category(-5).bits);
    try std.testing.expectEqual(@as(u8, 11), category(1024).size);
}

test "scaledTable matches libjpeg at quality 50 and clamps at quality 100" {
    try std.testing.expectEqualSlices(u8, &luminance_quant, &scaledTable(luminance_quant, 50));
    const best = scaledTable(luminance_quant, 100);
    for (best) |entry| try std.testing.expectEqual(@as(u8, 1), entry);
}
