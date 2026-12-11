//! Tests only: decodes the baseline JPEGs `jpeg_encode` writes, three
//! components with no subsampling, so tests can compare pixels.

const std = @import("std");
const RgbImage = @import("rgb_image.zig").RgbImage;
const zigzag = @import("jpeg_encode.zig").zigzag;
const Allocator = std.mem.Allocator;

const HuffmanTable = struct {
    first_code: [17]i32 = @splat(0),
    counts: [17]u16 = @splat(0),
    offsets: [17]u16 = @splat(0),
    symbols: [256]u8 = @splat(0),

    fn init(counts: []const u8, symbols: []const u8) HuffmanTable {
        var table: HuffmanTable = .{};
        @memcpy(table.symbols[0..symbols.len], symbols);
        var code: i32 = 0;
        var offset: u16 = 0;
        for (counts, 1..) |count, length| {
            table.first_code[length] = code;
            table.counts[length] = count;
            table.offsets[length] = offset;
            code = (code + count) << 1;
            offset += count;
        }
        return table;
    }
};

const BitReader = struct {
    bytes: []const u8,
    position: usize,
    bits: u32 = 0,
    count: u5 = 0,

    fn bit(self: *BitReader) !u1 {
        if (self.count == 0) {
            if (self.position >= self.bytes.len) return error.TruncatedJpeg;
            var byte = self.bytes[self.position];
            self.position += 1;
            if (byte == 0xff) {
                if (self.position >= self.bytes.len) return error.TruncatedJpeg;
                const stuffed = self.bytes[self.position];
                self.position += 1;
                if (stuffed != 0) return error.UnexpectedMarker;
                byte = 0xff;
            }
            self.bits = byte;
            self.count = 8;
        }
        self.count -= 1;
        return @intCast((self.bits >> self.count) & 1);
    }

    fn receive(self: *BitReader, size: u8) !i32 {
        var value: i32 = 0;
        for (0..size) |_| value = (value << 1) | try self.bit();
        if (size > 0 and value < (@as(i32, 1) << @intCast(size - 1))) value -= (@as(i32, 1) << @intCast(size)) - 1;
        return value;
    }

    fn symbol(self: *BitReader, table: *const HuffmanTable) !u8 {
        var code: i32 = 0;
        for (1..17) |length| {
            code = (code << 1) | try self.bit();
            const index = code - table.first_code[length];
            if (index >= 0 and index < table.counts[length]) {
                return table.symbols[table.offsets[length] + @as(u16, @intCast(index))];
            }
        }
        return error.InvalidHuffmanCode;
    }
};

fn inverseDct(coefficients: *const [64]f32, out: *[64]f32) void {
    var basis: [8][8]f32 = undefined;
    for (0..8) |u| {
        const scale: f32 = if (u == 0) 0.5 / @sqrt(2.0) else 0.5;
        for (0..8) |x| basis[u][x] = scale * @cos(@as(f32, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0);
    }
    var rows: [64]f32 = undefined;
    for (0..8) |v| {
        for (0..8) |x| {
            var sum: f32 = 0;
            for (0..8) |u| sum += basis[u][x] * coefficients[v * 8 + u];
            rows[v * 8 + x] = sum;
        }
    }
    for (0..8) |y| {
        for (0..8) |x| {
            var sum: f32 = 0;
            for (0..8) |v| sum += basis[v][y] * rows[v * 8 + x];
            out[y * 8 + x] = sum;
        }
    }
}

fn clampSample(value: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(value), 0, 255));
}

/// The caller owns the returned image.
pub fn decode(alloc: Allocator, jpeg: []const u8) !RgbImage {
    if (jpeg.len < 4 or jpeg[0] != 0xff or jpeg[1] != 0xd8) return error.NotJpeg;
    var quant: [2][64]f32 = undefined;
    var dc_tables: [2]HuffmanTable = undefined;
    var ac_tables: [2]HuffmanTable = undefined;
    var width: u32 = 0;
    var height: u32 = 0;
    var quant_ids: [3]u8 = undefined;
    var position: usize = 2;
    while (true) {
        if (position + 4 > jpeg.len or jpeg[position] != 0xff) return error.TruncatedJpeg;
        const marker = jpeg[position + 1];
        const length = std.mem.readInt(u16, jpeg[position + 2 ..][0..2], .big);
        const segment = jpeg[position + 4 .. position + 2 + length];
        position += 2 + length;
        switch (marker) {
            0xdb => {
                var at: usize = 0;
                while (at < segment.len) : (at += 65) {
                    for (zigzag, 0..) |natural, k| quant[segment[at] & 0x0f][natural] = @floatFromInt(segment[at + 1 + k]);
                }
            },
            0xc0 => {
                height = std.mem.readInt(u16, segment[1..3], .big);
                width = std.mem.readInt(u16, segment[3..5], .big);
                if (segment[5] != 3) return error.UnsupportedJpeg;
                for (0..3) |c| {
                    if (segment[6 + c * 3 + 1] != 0x11) return error.UnsupportedJpeg;
                    quant_ids[c] = segment[6 + c * 3 + 2];
                }
            },
            0xc4 => {
                var at: usize = 0;
                while (at < segment.len) {
                    const class_and_id = segment[at];
                    const counts = segment[at + 1 ..][0..16];
                    var total: usize = 0;
                    for (counts) |count| total += count;
                    const table = HuffmanTable.init(counts, segment[at + 17 ..][0..total]);
                    if (class_and_id >> 4 == 0) dc_tables[class_and_id & 1] = table else ac_tables[class_and_id & 1] = table;
                    at += 17 + total;
                }
            },
            0xda => break,
            else => {},
        }
    }
    const scan = jpeg[position - 10 ..][0..10];
    var selectors: [3]u8 = undefined;
    for (0..3) |c| selectors[c] = scan[2 + c * 2];

    var image = try RgbImage.init(alloc, width, height);
    errdefer image.deinit(alloc);
    var reader: BitReader = .{ .bytes = jpeg, .position = position };
    var predictions: [3]i32 = @splat(0);
    var block_y: u32 = 0;
    while (block_y < height) : (block_y += 8) {
        var block_x: u32 = 0;
        while (block_x < width) : (block_x += 8) {
            var planes: [3][64]f32 = undefined;
            for (0..3) |c| {
                var coefficients: [64]f32 = @splat(0);
                const dc_size = try reader.symbol(&dc_tables[selectors[c] >> 4]);
                predictions[c] += try reader.receive(dc_size);
                coefficients[0] = @floatFromInt(predictions[c]);
                var k: usize = 1;
                while (k < 64) {
                    const run_size = try reader.symbol(&ac_tables[selectors[c] & 0x0f]);
                    const run = run_size >> 4;
                    const size = run_size & 0x0f;
                    if (size == 0) {
                        if (run != 15) break;
                        k += 16;
                        continue;
                    }
                    k += run;
                    if (k >= 64) return error.InvalidCoefficient;
                    coefficients[zigzag[k]] = @floatFromInt(try reader.receive(size));
                    k += 1;
                }
                for (&coefficients, quant[quant_ids[c]]) |*value, step| value.* *= step;
                inverseDct(&coefficients, &planes[c]);
            }
            for (0..8) |dy| {
                const y = block_y + @as(u32, @intCast(dy));
                if (y >= height) break;
                for (0..8) |dx| {
                    const x = block_x + @as(u32, @intCast(dx));
                    if (x >= width) break;
                    const index = dy * 8 + dx;
                    const luma = planes[0][index] + 128.0;
                    const blue = planes[1][index];
                    const red = planes[2][index];
                    const out = image.pixels[(@as(usize, y) * width + x) * 3 ..][0..3];
                    out[0] = clampSample(luma + 1.402 * red);
                    out[1] = clampSample(luma - 0.344136 * blue - 0.714136 * red);
                    out[2] = clampSample(luma + 1.772 * blue);
                }
            }
        }
    }
    return image;
}
