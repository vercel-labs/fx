//! Makes a copy of a PNG image that a model takes: a baseline JPEG at most
//! `Limits.max_side` pixels per side and `Limits.max_bytes` long. fx sends
//! this copy when the original is larger than a provider accepts.
//!
//! Outside code imports only this file, and the module imports only `std`
//! (`scripts/check-image-fit-boundary.sh`).

const std = @import("std");
const png_decode = @import("png_decode.zig");
const jpeg_encode = @import("jpeg_encode.zig");
const RgbImage = @import("rgb_image.zig").RgbImage;
const Allocator = std.mem.Allocator;

pub const Limits = struct {
    max_side: u32,
    max_bytes: usize,
};

pub const Fitted = struct {
    /// Owned by the allocator passed to `fitPng`.
    jpeg: []u8,
    width: u32,
    height: u32,
};

pub const Error = Allocator.Error || error{
    /// The bytes are not a well-formed PNG.
    InvalidPng,
    /// A well-formed PNG this decoder does not read: interlaced, or larger
    /// than 8000 by 8000 pixels.
    UnsupportedPng,
    /// Even a one-pixel copy is longer than `Limits.max_bytes`.
    CannotFit,
};

/// Sharp enough for text in a screenshot, and a fraction of a PNG's size.
const jpeg_quality: u8 = 85;

/// Returns a JPEG copy of `png` within `limits`. It keeps the aspect ratio
/// and is as large as `limits.max_side` allows; when that copy is still too
/// long, each next try halves both sides.
pub fn fitPng(alloc: Allocator, png: []const u8, limits: Limits) Error!Fitted {
    std.debug.assert(limits.max_side > 0);
    var image = try png_decode.decodeScaled(alloc, png, @min(limits.max_side, jpeg_encode.max_side));
    defer image.deinit(alloc);
    while (true) {
        const jpeg = try jpeg_encode.encode(alloc, image, jpeg_quality);
        if (jpeg.len <= limits.max_bytes) return .{ .jpeg = jpeg, .width = image.width, .height = image.height };
        alloc.free(jpeg);
        if (image.width == 1 and image.height == 1) return error.CannotFit;
        const smaller = try image.halved(alloc);
        image.deinit(alloc);
        image = smaller;
    }
}

/// Whether `bytes` start like a PNG, the only format `fitPng` reads.
pub fn isPng(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, png_decode.png_signature);
}

// Tests

const test_jpeg = @import("jpeg_test_decode.zig");

const TestColorType = enum(u8) { gray = 0, rgb = 2, palette = 3, gray_alpha = 4, rgba = 6 };

fn testWriteChunk(writer: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try writer.writeInt(u32, @intCast(data.len), .big);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    try writer.writeInt(u32, crc.final(), .big);
}

/// A PNG of raw scanlines, each already prefixed with its filter byte.
fn testPng(alloc: Allocator, width: u32, height: u32, color_type: TestColorType, bit_depth: u8, scanlines: []const u8, extra_chunks: []const [2][]const u8) ![]u8 {
    var idat = try std.Io.Writer.Allocating.initCapacity(alloc, 1024);
    defer idat.deinit();
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(window);
    const compress = try alloc.create(std.compress.flate.Compress);
    defer alloc.destroy(compress);
    compress.* = try std.compress.flate.Compress.init(&idat.writer, window, .zlib, .fastest);
    try compress.writer.writeAll(scanlines);
    try compress.finish();

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = bit_depth;
    ihdr[9] = @backingInt(color_type);
    @memset(ihdr[10..13], 0);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(png_decode.png_signature);
    try testWriteChunk(&out.writer, "IHDR", &ihdr);
    for (extra_chunks) |chunk| try testWriteChunk(&out.writer, chunk[0][0..4], chunk[1]);
    try testWriteChunk(&out.writer, "IDAT", idat.written());
    try testWriteChunk(&out.writer, "IEND", "");
    return out.toOwnedSlice();
}

/// Unfiltered RGB scanlines whose pixels come from `color(x, y)`.
fn testRgbScanlines(alloc: Allocator, width: u32, height: u32, color: *const fn (u32, u32) [3]u8) ![]u8 {
    const row_len = 1 + @as(usize, width) * 3;
    const scanlines = try alloc.alloc(u8, row_len * height);
    for (0..height) |y| {
        const row = scanlines[y * row_len ..][0..row_len];
        row[0] = 0;
        for (0..width) |x| row[1 + x * 3 ..][0..3].* = color(@intCast(x), @intCast(y));
    }
    return scanlines;
}

fn testGradient(x: u32, y: u32) [3]u8 {
    return .{ @intCast(x * 255 / 639 % 256), @intCast(y * 255 / 479 % 256), @intCast((x + y) % 256) };
}

fn testNoise(x: u32, y: u32) [3]u8 {
    var hash = std.hash.Wyhash.init(0x5eed);
    hash.update(std.mem.asBytes(&x));
    hash.update(std.mem.asBytes(&y));
    const value = hash.final();
    return .{ @truncate(value), @truncate(value >> 8), @truncate(value >> 16) };
}

/// The peak signal-to-noise ratio of `actual` against `expected`, in dB.
fn testPsnr(expected: []const u8, actual: []const u8) f64 {
    var squared: f64 = 0;
    for (expected, actual) |a, b| {
        const difference: f64 = @as(f64, @floatFromInt(a)) - @as(f64, @floatFromInt(b));
        squared += difference * difference;
    }
    const mean = squared / @as(f64, @floatFromInt(expected.len));
    if (mean == 0) return std.math.inf(f64);
    return 10 * std.math.log10(255 * 255 / mean);
}

test "fitPng keeps a small PNG's size and its pixels survive the JPEG" {
    const alloc = std.testing.allocator;
    const scanlines = try testRgbScanlines(alloc, 640, 480, testGradient);
    defer alloc.free(scanlines);
    const png = try testPng(alloc, 640, 480, .rgb, 8, scanlines, &.{});
    defer alloc.free(png);

    const fitted = try fitPng(alloc, png, .{ .max_side = 2000, .max_bytes = 1 << 20 });
    defer alloc.free(fitted.jpeg);
    try std.testing.expectEqual(@as(u32, 640), fitted.width);
    try std.testing.expectEqual(@as(u32, 480), fitted.height);

    const decoded = try test_jpeg.decode(alloc, fitted.jpeg);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 640), decoded.width);
    var expected = try RgbImage.init(alloc, 640, 480);
    defer expected.deinit(alloc);
    for (0..480) |y| for (0..640) |x| {
        expected.pixels[(y * 640 + x) * 3 ..][0..3].* = testGradient(@intCast(x), @intCast(y));
    };
    try std.testing.expect(testPsnr(expected.pixels, decoded.pixels) > 35);
}

test "fitPng scales the longer side to the limit and keeps the aspect ratio" {
    const alloc = std.testing.allocator;
    const scanlines = try testRgbScanlines(alloc, 3420, 2224, testGradient);
    defer alloc.free(scanlines);
    const png = try testPng(alloc, 3420, 2224, .rgb, 8, scanlines, &.{});
    defer alloc.free(png);

    const fitted = try fitPng(alloc, png, .{ .max_side = 2000, .max_bytes = 5 << 20 });
    defer alloc.free(fitted.jpeg);
    try std.testing.expectEqual(@as(u32, 2000), fitted.width);
    try std.testing.expectEqual(@as(u32, 1301), fitted.height);
    const decoded = try test_jpeg.decode(alloc, fitted.jpeg);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 1301), decoded.height);
}

test "fitPng halves a copy until it fits the byte limit" {
    const alloc = std.testing.allocator;
    const scanlines = try testRgbScanlines(alloc, 512, 512, testNoise);
    defer alloc.free(scanlines);
    const png = try testPng(alloc, 512, 512, .rgb, 8, scanlines, &.{});
    defer alloc.free(png);

    const max_bytes = 64 * 1024;
    const fitted = try fitPng(alloc, png, .{ .max_side = 2000, .max_bytes = max_bytes });
    defer alloc.free(fitted.jpeg);
    try std.testing.expect(fitted.jpeg.len <= max_bytes);
    try std.testing.expect(fitted.width < 512);
    try std.testing.expectEqual(fitted.width, fitted.height);

    try std.testing.expectError(error.CannotFit, fitPng(alloc, png, .{ .max_side = 2000, .max_bytes = 16 }));
}

test "fitPng lays transparency over white and reads palette, gray, and 16-bit PNGs" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { png: []const u8, expected: [3]u8 }{
        // RGBA red at alpha 0: white.
        .{ .png = try testPng(alloc, 1, 1, .rgba, 8, &.{ 0, 255, 0, 0, 0 }, &.{}), .expected = .{ 255, 255, 255 } },
        // Gray 0 at alpha 128: mid gray.
        .{ .png = try testPng(alloc, 1, 1, .gray_alpha, 8, &.{ 0, 0, 128 }, &.{}), .expected = .{ 127, 127, 127 } },
        // A 2-bit palette entry 1, opaque green.
        .{ .png = try testPng(alloc, 1, 1, .palette, 2, &.{ 0, 0b01_000000 }, &.{.{ "PLTE", "\xff\x00\x00\x00\xff\x00" }}), .expected = .{ 0, 255, 0 } },
        // 16-bit RGB keeps the high bytes.
        .{ .png = try testPng(alloc, 1, 1, .rgb, 16, &.{ 0, 0x12, 0x34, 0xab, 0xcd, 0xfe, 0xdc }, &.{}), .expected = .{ 0x12, 0xab, 0xfe } },
        // 4-bit gray 15 is white.
        .{ .png = try testPng(alloc, 1, 1, .gray, 4, &.{ 0, 0xf0 }, &.{}), .expected = .{ 255, 255, 255 } },
    };
    defer for (cases) |case| alloc.free(case.png);
    for (cases) |case| {
        const image = try png_decode.decodeScaled(alloc, case.png, 8);
        defer image.deinit(alloc);
        try std.testing.expectEqualSlices(u8, &case.expected, image.pixel(0, 0));
    }
}

test "fitPng refuses malformed and unsupported PNGs" {
    const alloc = std.testing.allocator;
    const png = try testPng(alloc, 4, 1, .gray, 8, &.{ 0, 1, 2, 3, 4 }, &.{});
    defer alloc.free(png);
    const limits: Limits = .{ .max_side = 2000, .max_bytes = 1 << 20 };

    try std.testing.expectError(error.InvalidPng, fitPng(alloc, "not a png", limits));
    try std.testing.expectError(error.InvalidPng, fitPng(alloc, png[0 .. png.len - 13], limits));
    const bad_filter = try testPng(alloc, 4, 1, .gray, 8, &.{ 9, 1, 2, 3, 4 }, &.{});
    defer alloc.free(bad_filter);
    try std.testing.expectError(error.InvalidPng, fitPng(alloc, bad_filter, limits));
    const short_data = try testPng(alloc, 4, 2, .gray, 8, &.{ 0, 1, 2, 3, 4 }, &.{});
    defer alloc.free(short_data);
    try std.testing.expectError(error.InvalidPng, fitPng(alloc, short_data, limits));

    const interlaced = try alloc.dupe(u8, png);
    defer alloc.free(interlaced);
    interlaced[png_decode.png_signature.len + 8 + 12] = 1;
    try std.testing.expectError(error.UnsupportedPng, fitPng(alloc, interlaced, limits));
    const huge = try alloc.dupe(u8, png);
    defer alloc.free(huge);
    std.mem.writeInt(u32, huge[png_decode.png_signature.len + 8 ..][0..4], 9000, .big);
    std.mem.writeInt(u32, huge[png_decode.png_signature.len + 12 ..][0..4], 9000, .big);
    try std.testing.expectError(error.UnsupportedPng, fitPng(alloc, huge, limits));
}

test "fitPng frees every allocation when one fails" {
    const alloc = std.testing.allocator;
    const scanlines = try testRgbScanlines(alloc, 24, 16, testNoise);
    defer alloc.free(scanlines);
    const png = try testPng(alloc, 24, 16, .rgb, 8, scanlines, &.{});
    defer alloc.free(png);
    try std.testing.checkAllAllocationFailures(
        @import("../../shared/testing_allocator.zig").no_resize,
        testFitAndFree,
        .{png},
    );
}

fn testFitAndFree(alloc: Allocator, png: []const u8) !void {
    const fitted = try fitPng(alloc, png, .{ .max_side = 8, .max_bytes = 900 });
    alloc.free(fitted.jpeg);
}

const fuzz_buffer_bytes = 2048;

test "a PNG fit stays bounded on arbitrary bytes and its copy decodes within the limits" {
    try std.testing.fuzz({}, fuzzFit, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            // A 1x1 gray PNG, its IDAT cut short, and a chunk length past the input.
            png_decode.png_signature ++ "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x00\x00\x00\x00\x3a\x7e\x9b\x55" ++
                "\x00\x00\x00\x0aIDAT\x78\x01\x63\x60\x00\x00\x00\x02\x00\x01\x73\x75\x01\x18\x00\x00\x00\x00IEND\xae\x42\x60\x82",
            png_decode.png_signature ++ "\x00\x00\x00\x0dIHDR\x00\x00\x00\x02\x00\x00\x00\x02\x08\x06\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x00\x05IDAT\x78\x01\x63\x60",
            png_decode.png_signature ++ "\xff\xff\xff\xffIHDR",
        }) ++ @import("fuzz_corpus").image_fit_png.*),
    });
}

test "every saved input of the image_fit_png fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").image_fit_png, fuzz_buffer_bytes);
}

fn fuzzFit(_: void, smith: *std.testing.Smith) !void {
    var bytes: [fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&bytes));
    const limits: Limits = .{ .max_side = 4, .max_bytes = 4096 };
    const fitted = fitPng(std.testing.allocator, bytes[0..len], limits) catch |err| switch (err) {
        error.InvalidPng, error.UnsupportedPng, error.CannotFit => return,
        error.OutOfMemory => return err,
    };
    defer std.testing.allocator.free(fitted.jpeg);
    try std.testing.expect(fitted.width <= limits.max_side and fitted.height <= limits.max_side);
    try std.testing.expect(fitted.jpeg.len <= limits.max_bytes);
    const decoded = try test_jpeg.decode(std.testing.allocator, fitted.jpeg);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(fitted.width, decoded.width);
}

test {
    _ = @import("rgb_image.zig");
    _ = @import("jpeg_encode.zig");
}
