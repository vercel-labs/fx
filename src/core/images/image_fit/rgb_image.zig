const std = @import("std");
const Allocator = std.mem.Allocator;

/// 8-bit RGB pixels, row by row, with no padding.
pub const RgbImage = struct {
    width: u32,
    height: u32,
    /// Owned by the allocator that made the image.
    pixels: []u8,

    pub fn init(alloc: Allocator, width: u32, height: u32) Allocator.Error!RgbImage {
        std.debug.assert(width > 0 and height > 0);
        const len = std.math.mul(usize, @as(usize, width) * 3, height) catch return error.OutOfMemory;
        return .{ .width = width, .height = height, .pixels = try alloc.alloc(u8, len) };
    }

    pub fn deinit(self: RgbImage, alloc: Allocator) void {
        alloc.free(self.pixels);
    }

    pub fn pixel(self: RgbImage, x: u32, y: u32) *const [3]u8 {
        const offset = (@as(usize, y) * self.width + x) * 3;
        return self.pixels[offset..][0..3];
    }

    /// A copy at half the width and height, rounded up, each pixel the mean
    /// of the two-by-two square it covers. The caller owns the copy.
    pub fn halved(self: RgbImage, alloc: Allocator) Allocator.Error!RgbImage {
        const out = try init(alloc, @max(1, (self.width + 1) / 2), @max(1, (self.height + 1) / 2));
        for (0..out.height) |out_y| {
            for (0..out.width) |out_x| {
                var sums: [3]u32 = @splat(0);
                var count: u32 = 0;
                for (0..2) |dy| {
                    const y = out_y * 2 + dy;
                    if (y >= self.height) continue;
                    for (0..2) |dx| {
                        const x = out_x * 2 + dx;
                        if (x >= self.width) continue;
                        const source = self.pixel(@intCast(x), @intCast(y));
                        for (&sums, source) |*sum, sample| sum.* += sample;
                        count += 1;
                    }
                }
                const target = out.pixels[(out_y * out.width + out_x) * 3 ..][0..3];
                for (target, sums) |*sample, sum| sample.* = @intCast((sum + count / 2) / count);
            }
        }
        return out;
    }
};

test "halved averages each two-by-two square and keeps an odd edge" {
    const alloc = std.testing.allocator;
    var image = try RgbImage.init(alloc, 3, 1);
    defer image.deinit(alloc);
    @memcpy(image.pixels, &[_]u8{ 0, 10, 20, 100, 110, 120, 7, 8, 9 });

    const half = try image.halved(alloc);
    defer half.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 2), half.width);
    try std.testing.expectEqual(@as(u32, 1), half.height);
    try std.testing.expectEqualSlices(u8, &.{ 50, 60, 70, 7, 8, 9 }, half.pixels);
}
