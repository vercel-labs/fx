//! Decodes a PNG straight into a smaller RGB image. Rows stream one at a time
//! through a box filter, so working memory stays proportional to the source
//! width; only the smaller image is held whole. Transparent pixels are laid
//! over white, since a JPEG has no alpha.

const std = @import("std");
const RgbImage = @import("rgb_image.zig").RgbImage;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

/// Largest accepted source side. Bounds row buffers.
const max_source_side: u32 = 16384;
/// Largest accepted source pixel count, 8000 by 8000. Bounds the decode work
/// of an input that claims huge dimensions.
const max_source_pixels: u64 = 8000 * 8000;

pub const png_signature = "\x89PNG\r\n\x1a\n";

pub const Error = Allocator.Error || error{ InvalidPng, UnsupportedPng };

/// Decodes `png` scaled down, keeping its aspect ratio, so neither side
/// exceeds `max_side`. A smaller image keeps its size. Malformed input
/// returns `error.InvalidPng`; interlaced or oversized input returns
/// `error.UnsupportedPng`. The caller owns the image.
pub fn decodeScaled(alloc: Allocator, png: []const u8, max_side: u32) Error!RgbImage {
    std.debug.assert(max_side > 0);
    const parsed = try parse(alloc, png);
    defer alloc.free(parsed.idat);
    const target = targetSize(parsed.header.width, parsed.header.height, max_side);
    const image = try RgbImage.init(alloc, target.width, target.height);
    errdefer image.deinit(alloc);
    try decodeInto(alloc, parsed, image);
    return image;
}

const ColorType = enum(u8) {
    gray = 0,
    rgb = 2,
    palette = 3,
    gray_alpha = 4,
    rgba = 6,
};

const Header = struct {
    width: u32,
    height: u32,
    bit_depth: u8,
    color_type: ColorType,
};

const Parsed = struct {
    header: Header,
    /// Borrowed from the input PNG.
    palette: []const u8,
    /// Borrowed from the input PNG.
    transparency: []const u8,
    /// Concatenated IDAT payload, owned by the `decodeScaled` allocator.
    idat: []u8,
};

const Size = struct { width: u32, height: u32 };

fn parse(alloc: Allocator, png: []const u8) Error!Parsed {
    if (png.len < png_signature.len or !std.mem.eql(u8, png[0..png_signature.len], png_signature)) return error.InvalidPng;
    var offset: usize = png_signature.len;
    var header: ?Header = null;
    var palette: []const u8 = &.{};
    var transparency: []const u8 = &.{};
    var idat: std.ArrayList(u8) = .empty;
    errdefer idat.deinit(alloc);
    while (true) {
        // Length, type, and CRC framing need 12 bytes around the payload.
        if (png.len - offset < 12) return error.InvalidPng;
        const length = std.mem.readInt(u32, png[offset..][0..4], .big);
        const kind = png[offset + 4 ..][0..4];
        const data_start = offset + 8;
        if (length > png.len - data_start - 4) return error.InvalidPng;
        const data = png[data_start..][0..length];
        offset = data_start + length + 4;

        if (header == null) {
            if (!std.mem.eql(u8, kind, "IHDR")) return error.InvalidPng;
            header = try parseHeader(data);
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            palette = data;
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            transparency = data;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(alloc, data);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        }
    }
    const parsed_header = header.?;
    if (parsed_header.color_type == .palette) {
        if (palette.len == 0 or palette.len % 3 != 0) return error.InvalidPng;
    } else {
        // tRNS only carries per-entry alpha for palette images; a single
        // transparent color key for gray or RGB is drawn opaque.
        transparency = &.{};
    }
    if (idat.items.len == 0) return error.InvalidPng;
    return .{
        .header = parsed_header,
        .palette = palette,
        .transparency = transparency,
        .idat = try idat.toOwnedSlice(alloc),
    };
}

fn parseHeader(data: []const u8) Error!Header {
    if (data.len != 13) return error.InvalidPng;
    const width = std.mem.readInt(u32, data[0..4], .big);
    const height = std.mem.readInt(u32, data[4..8], .big);
    const bit_depth = data[8];
    const color_type = std.enums.fromInt(ColorType, data[9]) orelse return error.InvalidPng;
    if (width == 0 or height == 0) return error.InvalidPng;
    if (data[10] != 0 or data[11] != 0) return error.InvalidPng;
    switch (data[12]) {
        0 => {},
        1 => return error.UnsupportedPng,
        else => return error.InvalidPng,
    }
    if (width > max_source_side or height > max_source_side) return error.UnsupportedPng;
    if (@as(u64, width) * height > max_source_pixels) return error.UnsupportedPng;
    const depth_valid = switch (color_type) {
        .gray => bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8 or bit_depth == 16,
        .palette => bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8,
        .rgb, .gray_alpha, .rgba => bit_depth == 8 or bit_depth == 16,
    };
    if (!depth_valid) return error.InvalidPng;
    return .{ .width = width, .height = height, .bit_depth = bit_depth, .color_type = color_type };
}

fn samplesPerPixel(color_type: ColorType) u32 {
    return switch (color_type) {
        .gray, .palette => 1,
        .gray_alpha => 2,
        .rgb => 3,
        .rgba => 4,
    };
}

/// Scales the longer side to `max_side` and rounds the shorter side, keeping
/// at least one pixel. Sizes already within the limit are unchanged.
fn targetSize(width: u32, height: u32, max_side: u32) Size {
    if (width <= max_side and height <= max_side) return .{ .width = width, .height = height };
    if (width >= height) {
        const scaled = (@as(u64, height) * max_side + width / 2) / width;
        return .{ .width = max_side, .height = @intCast(@max(1, scaled)) };
    }
    const scaled = (@as(u64, width) * max_side + height / 2) / height;
    return .{ .width = @intCast(@max(1, scaled)), .height = max_side };
}

fn decodeInto(alloc: Allocator, parsed: Parsed, image: RgbImage) Error!void {
    const header = parsed.header;
    const bits_per_pixel = samplesPerPixel(header.color_type) * header.bit_depth;
    const row_bytes: usize = @intCast((@as(u64, header.width) * bits_per_pixel + 7) / 8);
    const filter_stride: usize = @max(1, bits_per_pixel / 8);

    var current = try alloc.alloc(u8, row_bytes);
    defer alloc.free(current);
    var previous = try alloc.alloc(u8, row_bytes);
    defer alloc.free(previous);
    @memset(previous, 0);
    const pixels = try alloc.alloc(u8, @as(usize, header.width) * 3);
    defer alloc.free(pixels);
    const column_map = try alloc.alloc(u32, header.width);
    defer alloc.free(column_map);
    for (column_map, 0..) |*column, x| column.* = @intCast(@as(u64, x) * image.width / header.width);
    // A box can cover the whole source, so sums need more than 32 bits.
    const sums = try alloc.alloc(u64, @as(usize, image.width) * 3);
    defer alloc.free(sums);
    @memset(sums, 0);
    const counts = try alloc.alloc(u32, image.width);
    defer alloc.free(counts);
    @memset(counts, 0);

    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    var input: std.Io.Reader = .fixed(parsed.idat);
    const decompress = try alloc.create(flate.Decompress);
    defer alloc.destroy(decompress);
    decompress.* = .init(&input, .zlib, window);

    var target_row: u32 = 0;
    for (0..header.height) |y| {
        const filter = decompress.reader.takeByte() catch return error.InvalidPng;
        decompress.reader.readSliceAll(current) catch return error.InvalidPng;
        try unfilter(filter, current, previous, filter_stride);
        expandRow(parsed, current, pixels);

        const row: u32 = @intCast(@as(u64, y) * image.height / header.height);
        if (row != target_row) {
            writeAveragedRow(image, target_row, sums, counts);
            target_row = row;
        }
        for (column_map, 0..) |column, x| {
            counts[column] += 1;
            for (0..3) |channel| sums[column * 3 + channel] += pixels[x * 3 + channel];
        }
        std.mem.swap([]u8, &current, &previous);
    }
    writeAveragedRow(image, target_row, sums, counts);
}

/// Writes the averaged row `row` of `image`, then clears the accumulators.
fn writeAveragedRow(image: RgbImage, row: u32, sums: []u64, counts: []u32) void {
    const out = image.pixels[@as(usize, row) * image.width * 3 ..][0 .. @as(usize, image.width) * 3];
    for (counts, 0..) |count, column| {
        for (0..3) |channel| {
            const index = column * 3 + channel;
            out[index] = if (count == 0) 0 else @intCast((sums[index] + count / 2) / count);
        }
    }
    @memset(sums, 0);
    @memset(counts, 0);
}

fn paeth(left: u8, above: u8, upper_left: u8) u8 {
    const estimate = @as(i16, left) + above - upper_left;
    const to_left = @abs(estimate - left);
    const to_above = @abs(estimate - above);
    const to_upper_left = @abs(estimate - upper_left);
    if (to_left <= to_above and to_left <= to_upper_left) return left;
    if (to_above <= to_upper_left) return above;
    return upper_left;
}

fn unfilter(filter: u8, row: []u8, previous: []const u8, stride: usize) Error!void {
    switch (filter) {
        0 => {},
        1 => for (stride..row.len) |i| {
            row[i] +%= row[i - stride];
        },
        2 => for (row, previous) |*byte, above| {
            byte.* +%= above;
        },
        3 => for (row, 0..) |*byte, i| {
            const left: u16 = if (i >= stride) row[i - stride] else 0;
            byte.* +%= @intCast((left + previous[i]) / 2);
        },
        4 => for (row, 0..) |*byte, i| {
            const left = if (i >= stride) row[i - stride] else 0;
            const upper_left = if (i >= stride) previous[i - stride] else 0;
            byte.* +%= paeth(left, previous[i], upper_left);
        },
        else => return error.InvalidPng,
    }
}

/// Reads sample `index` of a row packed at `bit_depth` bits per sample.
fn packedSample(row: []const u8, index: usize, bit_depth: u8) u8 {
    const bit = index * bit_depth;
    const shift: u3 = @intCast(8 - bit_depth - bit % 8);
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bit_depth)) - 1);
    return (row[bit / 8] >> shift) & mask;
}

/// Sample `index` of an 8-bit or 16-bit row, as its most significant byte.
fn wideSample(row: []const u8, index: usize, bit_depth: u8) u8 {
    return if (bit_depth == 16) row[index * 2] else row[index];
}

/// `value` drawn with `alpha` over white.
fn overWhite(value: u8, alpha: u8) u8 {
    const covered = @as(u32, value) * alpha + @as(u32, 255) * (255 - alpha);
    return @intCast((covered + 127) / 255);
}

fn writeGray(pixels: []u8, x: usize, value: u8) void {
    @memset(pixels[x * 3 ..][0..3], value);
}

/// Expands one unfiltered row to 8-bit RGB.
fn expandRow(parsed: Parsed, row: []const u8, pixels: []u8) void {
    const header = parsed.header;
    const depth = header.bit_depth;
    for (0..header.width) |x| {
        const out = pixels[x * 3 ..][0..3];
        switch (header.color_type) {
            .palette => {
                const index: usize = if (depth == 8) row[x] else packedSample(row, x, depth);
                if (index * 3 + 2 < parsed.palette.len) {
                    @memcpy(out, parsed.palette[index * 3 ..][0..3]);
                } else {
                    @memset(out, 0);
                }
                if (index < parsed.transparency.len) {
                    for (out) |*sample| sample.* = overWhite(sample.*, parsed.transparency[index]);
                }
            },
            .gray => if (depth < 8) {
                const max_value: u16 = (@as(u16, 1) << @intCast(depth)) - 1;
                writeGray(pixels, x, @intCast(@as(u16, packedSample(row, x, depth)) * 255 / max_value));
            } else {
                writeGray(pixels, x, wideSample(row, x, depth));
            },
            .gray_alpha => writeGray(pixels, x, overWhite(wideSample(row, x * 2, depth), wideSample(row, x * 2 + 1, depth))),
            .rgb => for (out, 0..) |*sample, channel| {
                sample.* = wideSample(row, x * 3 + channel, depth);
            },
            .rgba => for (out, 0..) |*sample, channel| {
                sample.* = overWhite(wideSample(row, x * 4 + channel, depth), wideSample(row, x * 4 + 3, depth));
            },
        }
    }
}
