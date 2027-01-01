//! Cuts the first frame out of an animated GIF, PNG (APNG), or WebP without
//! decoding pixels, so an image fx sends a model is always a still image.
//! Some providers refuse an image with more than one frame, and every later
//! request in the conversation carries it again.
//!
//! Each cut copies the container's own blocks: the header, the first frame's
//! blocks, and an end marker. It reads only as far as it needs, so a file
//! that a read limit cut short still gives its first frame.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Still = union(enum) {
    /// The image has one frame: send its bytes as they are.
    already_still,
    /// A copy that holds only the first frame. Owned by the caller.
    first_frame: []u8,
    /// The image is animated, but its first frame is malformed or cut short.
    unreadable,
};

// GIF

const gif_header_bytes = 6;
const gif_screen_descriptor_bytes = 7;
const gif_image_descriptor_bytes = 9;
const gif_extension: u8 = 0x21;
const gif_image: u8 = 0x2c;
const gif_trailer: u8 = 0x3b;
const gif_application_label: u8 = 0xff;

/// The color table that follows a GIF screen or image descriptor whose
/// packed byte is `flags`: 3 bytes for each of 2^(n+1) colors.
fn gifColorTableBytes(flags: u8) usize {
    if (flags & 0x80 == 0) return 0;
    return 3 * (@as(usize, 1) << @intCast((flags & 0x07) + 1));
}

/// The offset just past the data sub-blocks that start at `offset`, or null
/// when they run past `bytes`.
fn gifSkipSubBlocks(bytes: []const u8, offset: usize) ?usize {
    var at = offset;
    while (at < bytes.len) {
        const size = bytes[at];
        at += 1;
        if (size == 0) return at;
        at = std.math.add(usize, at, size) catch return null;
    }
    return null;
}

const GifBlock = struct {
    kind: enum { extension, application, image, trailer },
    start: usize,
    end: usize,
};

/// The block at `offset`, or null when it is malformed or cut short.
fn gifBlockAt(bytes: []const u8, offset: usize) ?GifBlock {
    if (offset >= bytes.len) return null;
    switch (bytes[offset]) {
        gif_extension => {
            if (offset + 2 > bytes.len) return null;
            const end = gifSkipSubBlocks(bytes, offset + 2) orelse return null;
            const kind: @FieldType(GifBlock, "kind") = if (bytes[offset + 1] == gif_application_label) .application else .extension;
            return .{ .kind = kind, .start = offset, .end = end };
        },
        gif_image => {
            const descriptor_end = offset + 1 + gif_image_descriptor_bytes;
            if (descriptor_end > bytes.len) return null;
            const table_end = descriptor_end + gifColorTableBytes(bytes[descriptor_end - 1]);
            // One byte of LZW minimum code size comes before the data.
            if (table_end + 1 > bytes.len) return null;
            const end = gifSkipSubBlocks(bytes, table_end + 1) orelse return null;
            return .{ .kind = .image, .start = offset, .end = end };
        },
        gif_trailer => return .{ .kind = .trailer, .start = offset, .end = offset + 1 },
        else => return null,
    }
}

/// A GIF is animated when a second image follows its first. The copy keeps
/// the header, the global color table, and every block up to the end of the
/// first image but application blocks, such as the loop count, then ends.
pub fn gifFirstFrame(alloc: Allocator, bytes: []const u8) Allocator.Error!Still {
    const screen_end = gif_header_bytes + gif_screen_descriptor_bytes;
    if (bytes.len < screen_end) return .already_still;
    const blocks_start = screen_end + gifColorTableBytes(bytes[screen_end - 3]);

    var first_end: ?usize = null;
    var offset = blocks_start;
    const animated = while (offset < bytes.len) {
        // A second image's start is enough: a read limit may cut it short.
        if (first_end != null and bytes[offset] == gif_image) break true;
        const block = gifBlockAt(bytes, offset) orelse break false;
        switch (block.kind) {
            .trailer => break false,
            .image => first_end = block.end,
            .extension, .application => {},
        }
        offset = block.end;
    } else false;
    if (!animated) return .already_still;

    var copy: std.ArrayList(u8) = .empty;
    errdefer copy.deinit(alloc);
    try copy.appendSlice(alloc, bytes[0..blocks_start]);
    offset = blocks_start;
    while (offset < first_end.?) {
        // The walk above read every block before the second image.
        const block = gifBlockAt(bytes, offset) orelse {
            copy.deinit(alloc);
            return .unreadable;
        };
        if (block.kind != .application) try copy.appendSlice(alloc, bytes[block.start..block.end]);
        offset = block.end;
    }
    try copy.append(alloc, gif_trailer);
    return .{ .first_frame = try copy.toOwnedSlice(alloc) };
}

// PNG and APNG

const png_signature = "\x89PNG\r\n\x1a\n";
/// A chunk's length and type.
const png_chunk_header_bytes = 8;
/// The header and the checksum after the data.
const png_chunk_overhead = png_chunk_header_bytes + 4;
const png_end_chunk = "\x00\x00\x00\x00IEND\xae\x42\x60\x82";

const PngChunk = struct {
    kind: *const [4]u8,
    start: usize,
    end: usize,
};

fn pngChunkAt(bytes: []const u8, offset: usize) ?PngChunk {
    if (offset + png_chunk_overhead > bytes.len) return null;
    const length = std.mem.readInt(u32, bytes[offset..][0..4], .big);
    const end = std.math.add(usize, offset + png_chunk_overhead, length) catch return null;
    if (end > bytes.len) return null;
    return .{ .kind = bytes[offset + 4 ..][0..4], .start = offset, .end = end };
}

/// The type of the chunk at `offset` when its header is in `bytes`, whole
/// or not.
fn pngChunkKindAt(bytes: []const u8, offset: usize) ?*const [4]u8 {
    if (offset + png_chunk_header_bytes > bytes.len) return null;
    return bytes[offset + 4 ..][0..4];
}

fn isApngChunk(kind: *const [4]u8) bool {
    return std.mem.eql(u8, kind, "acTL") or std.mem.eql(u8, kind, "fcTL") or std.mem.eql(u8, kind, "fdAT");
}

/// An APNG names its animation in an `acTL` chunk before its image data. The
/// copy drops the animation chunks and keeps the default image, the `IDAT`
/// data every PNG reader shows, then ends with `IEND`.
pub fn pngFirstFrame(alloc: Allocator, bytes: []const u8) Allocator.Error!Still {
    if (bytes.len < png_signature.len or !std.mem.eql(u8, bytes[0..png_signature.len], png_signature)) return .already_still;

    var offset: usize = png_signature.len;
    const animated = while (pngChunkAt(bytes, offset)) |chunk| : (offset = chunk.end) {
        if (std.mem.eql(u8, chunk.kind, "acTL")) break true;
        if (std.mem.eql(u8, chunk.kind, "IDAT") or std.mem.eql(u8, chunk.kind, "IEND")) break false;
    } else false;
    if (!animated) return .already_still;

    var copy: std.ArrayList(u8) = .empty;
    errdefer copy.deinit(alloc);
    try copy.appendSlice(alloc, png_signature);
    // The IDAT chunks hold one zlib stream, so the image data is whole only
    // when the header of a chunk after them shows that it ended.
    var saw_image_data = false;
    var image_data_ended = false;
    offset = png_signature.len;
    while (pngChunkKindAt(bytes, offset)) |kind| {
        const image_data = std.mem.eql(u8, kind, "IDAT");
        if (saw_image_data and !image_data) {
            image_data_ended = true;
            break;
        }
        if (std.mem.eql(u8, kind, "IEND")) break;
        const chunk = pngChunkAt(bytes, offset) orelse break;
        saw_image_data = saw_image_data or image_data;
        if (!isApngChunk(chunk.kind)) try copy.appendSlice(alloc, bytes[chunk.start..chunk.end]);
        offset = chunk.end;
    }
    if (!image_data_ended) {
        copy.deinit(alloc);
        return .unreadable;
    }
    try copy.appendSlice(alloc, png_end_chunk);
    return .{ .first_frame = try copy.toOwnedSlice(alloc) };
}

// WebP

const riff_header_bytes = 12;
const riff_chunk_header_bytes = 8;
const webp_extended_flags_animation: u8 = 0x02;
const webp_extended_flags_alpha: u8 = 0x10;
const webp_frame_header_bytes = 16;

const RiffChunk = struct {
    kind: *const [4]u8,
    payload: []const u8,
    end: usize,
};

/// The chunk at `offset` within `bytes`, padded to an even size. A payload
/// cut short by the end of `bytes` is null.
fn riffChunkAt(bytes: []const u8, offset: usize) ?RiffChunk {
    if (offset + riff_chunk_header_bytes > bytes.len) return null;
    const size = std.mem.readInt(u32, bytes[offset + 4 ..][0..4], .little);
    const payload_start = offset + riff_chunk_header_bytes;
    const payload_end = std.math.add(usize, payload_start, size) catch return null;
    if (payload_end > bytes.len) return null;
    return .{
        .kind = bytes[offset..][0..4],
        .payload = bytes[payload_start..payload_end],
        .end = @min(bytes.len, payload_end + (size & 1)),
    };
}

fn appendRiffChunk(alloc: Allocator, copy: *std.ArrayList(u8), kind: *const [4]u8, payload: []const u8) Allocator.Error!void {
    try copy.appendSlice(alloc, kind);
    var size: [4]u8 = undefined;
    std.mem.writeInt(u32, &size, @intCast(payload.len), .little);
    try copy.appendSlice(alloc, &size);
    try copy.appendSlice(alloc, payload);
    if (payload.len & 1 == 1) try copy.append(alloc, 0);
}

/// An animated WebP sets the animation flag of its `VP8X` chunk and holds
/// each frame in an `ANMF` chunk. The copy is an extended WebP the size of
/// the first frame that holds that frame's alpha and image chunks.
pub fn webpFirstFrame(alloc: Allocator, bytes: []const u8) Allocator.Error!Still {
    if (bytes.len < riff_header_bytes or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WEBP")) return .already_still;

    var animated = false;
    var first_frame: ?[]const u8 = null;
    var offset: usize = riff_header_bytes;
    while (riffChunkAt(bytes, offset)) |chunk| : (offset = chunk.end) {
        if (std.mem.eql(u8, chunk.kind, "VP8X") and chunk.payload.len > 0 and chunk.payload[0] & webp_extended_flags_animation != 0) animated = true;
        if (std.mem.eql(u8, chunk.kind, "ANMF")) {
            animated = true;
            first_frame = chunk.payload;
            break;
        }
    }
    if (!animated) return .already_still;
    const frame = first_frame orelse return .unreadable;
    if (frame.len < webp_frame_header_bytes) return .unreadable;

    var alpha: ?[]const u8 = null;
    var image: ?RiffChunk = null;
    offset = webp_frame_header_bytes;
    while (riffChunkAt(frame, offset)) |chunk| : (offset = chunk.end) {
        if (std.mem.eql(u8, chunk.kind, "ALPH")) alpha = chunk.payload;
        if (std.mem.eql(u8, chunk.kind, "VP8 ") or std.mem.eql(u8, chunk.kind, "VP8L")) {
            image = chunk;
            break;
        }
    }
    const image_chunk = image orelse return .unreadable;

    var extended: [10]u8 = @splat(0);
    if (alpha != null or std.mem.eql(u8, image_chunk.kind, "VP8L")) extended[0] = webp_extended_flags_alpha;
    // The frame's width and height, each stored less one, as the canvas's.
    @memcpy(extended[4..10], frame[6..12]);

    var copy: std.ArrayList(u8) = .empty;
    errdefer copy.deinit(alloc);
    try copy.appendSlice(alloc, "RIFF\x00\x00\x00\x00WEBP");
    try appendRiffChunk(alloc, &copy, "VP8X", &extended);
    if (alpha) |payload| if (std.mem.eql(u8, image_chunk.kind, "VP8 ")) try appendRiffChunk(alloc, &copy, "ALPH", payload);
    try appendRiffChunk(alloc, &copy, image_chunk.kind, image_chunk.payload);
    const riff_size = std.math.cast(u32, copy.items.len - riff_chunk_header_bytes) orelse {
        copy.deinit(alloc);
        return .unreadable;
    };
    std.mem.writeInt(u32, copy.items[4..8], riff_size, .little);
    return .{ .first_frame = try copy.toOwnedSlice(alloc) };
}

// Tests

const test_gif_screen = "GIF89a\x01\x00\x01\x00\xf0\x00\x00" ++ "\xff\x00\x00\x00\x00\xff";
const test_gif_loop = "\x21\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00";
const test_gif_delay = "\x21\xf9\x04\x04\x32\x00\x00\x00";
const test_gif_red = "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00" ++ "\x02\x02\x44\x01\x00";
const test_gif_blue = "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00" ++ "\x02\x02\x4c\x01\x00";
const test_gif_animated = test_gif_screen ++ test_gif_loop ++ test_gif_delay ++ test_gif_red ++ test_gif_delay ++ test_gif_blue ++ "\x3b";
const test_gif_first = test_gif_screen ++ test_gif_delay ++ test_gif_red ++ "\x3b";

inline fn testPngChunk(comptime kind: *const [4]u8, comptime payload: []const u8) []const u8 {
    comptime {
        var length: [4]u8 = undefined;
        std.mem.writeInt(u32, &length, payload.len, .big);
        // The checksum is not checked here, so a fixed one stands in.
        return length ++ kind ++ payload ++ "\x00\x00\x00\x00";
    }
}

const test_png_header = testPngChunk("IHDR", "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00");
const test_png_data = testPngChunk("IDAT", "first");
const test_apng = png_signature ++ test_png_header ++ testPngChunk("acTL", "\x00\x00\x00\x02\x00\x00\x00\x00") ++
    testPngChunk("fcTL", "frame0") ++ test_png_data ++ testPngChunk("fcTL", "frame1") ++ testPngChunk("fdAT", "second") ++ png_end_chunk;
const test_apng_first = png_signature ++ test_png_header ++ test_png_data ++ png_end_chunk;

inline fn testRiffChunk(comptime kind: *const [4]u8, comptime payload: []const u8) []const u8 {
    comptime {
        var size: [4]u8 = undefined;
        std.mem.writeInt(u32, &size, payload.len, .little);
        return kind ++ size ++ payload ++ (if (payload.len & 1 == 1) "\x00" else "");
    }
}

inline fn testRiff(comptime chunks: []const u8) []const u8 {
    comptime {
        var size: [4]u8 = undefined;
        std.mem.writeInt(u32, &size, chunks.len + 4, .little);
        return "RIFF" ++ size ++ "WEBP" ++ chunks;
    }
}

// A 3 by 2 frame at (0, 0) with 100 ms delay: width and height less one.
const test_webp_frame_header = "\x00\x00\x00\x00\x00\x00\x02\x00\x00\x01\x00\x00\x64\x00\x00\x00";
const test_webp_animated = testRiff(testRiffChunk("VP8X", "\x12\x00\x00\x00\x02\x00\x00\x01\x00\x00") ++
    testRiffChunk("ANIM", "\x00\x00\x00\x00\x00\x00") ++
    testRiffChunk("ANMF", test_webp_frame_header ++ testRiffChunk("ALPH", "alpha") ++ testRiffChunk("VP8 ", "lossy")) ++
    testRiffChunk("ANMF", test_webp_frame_header ++ testRiffChunk("VP8 ", "other")));
const test_webp_first = testRiff(testRiffChunk("VP8X", "\x10\x00\x00\x00\x02\x00\x00\x01\x00\x00") ++
    testRiffChunk("ALPH", "alpha") ++ testRiffChunk("VP8 ", "lossy"));

fn expectFirstFrame(expected: []const u8, still: Still) !void {
    switch (still) {
        .first_frame => |copy| {
            defer std.testing.allocator.free(copy);
            try std.testing.expectEqualSlices(u8, expected, copy);
        },
        else => return error.TestExpectedFirstFrame,
    }
}

test "an animated GIF keeps its first frame and drops its loop block" {
    const alloc = std.testing.allocator;
    try expectFirstFrame(test_gif_first, try gifFirstFrame(alloc, test_gif_animated));
    try std.testing.expectEqual(Still.already_still, try gifFirstFrame(alloc, test_gif_first));
    // A read limit that cuts the file inside its second frame.
    try expectFirstFrame(test_gif_first, try gifFirstFrame(alloc, test_gif_animated[0 .. test_gif_animated.len - 4]));
    // A file cut inside its first frame shows no second one.
    try std.testing.expectEqual(Still.already_still, try gifFirstFrame(alloc, test_gif_animated[0 .. test_gif_screen.len + 30]));
    try std.testing.expectEqual(Still.already_still, try gifFirstFrame(alloc, "GIF89a"));
}

test "an APNG keeps its default image without its animation chunks" {
    const alloc = std.testing.allocator;
    try expectFirstFrame(test_apng_first, try pngFirstFrame(alloc, test_apng));
    try std.testing.expectEqual(Still.already_still, try pngFirstFrame(alloc, test_apng_first));
    // A read limit that cuts the file inside its second frame.
    try expectFirstFrame(test_apng_first, try pngFirstFrame(alloc, test_apng[0 .. test_apng.len - png_end_chunk.len - 3]));
    // Animation chunks with no image data after them.
    const no_data = png_signature ++ test_png_header ++ testPngChunk("acTL", "\x00\x00\x00\x02\x00\x00\x00\x00");
    try std.testing.expectEqual(Still.unreadable, try pngFirstFrame(alloc, no_data));
}

test "an APNG cut inside its image data is unreadable, not a broken copy" {
    const alloc = std.testing.allocator;
    // The default image's data spans two IDAT chunks, one zlib stream.
    const split = png_signature ++ test_png_header ++ testPngChunk("acTL", "\x00\x00\x00\x02\x00\x00\x00\x00") ++
        testPngChunk("fcTL", "frame0") ++ testPngChunk("IDAT", "first") ++ testPngChunk("IDAT", "second") ++
        testPngChunk("fcTL", "frame1") ++ png_end_chunk;
    const whole = png_signature ++ test_png_header ++ testPngChunk("IDAT", "first") ++ testPngChunk("IDAT", "second") ++ png_end_chunk;
    try expectFirstFrame(whole, try pngFirstFrame(alloc, split));
    const second_data_end = split.len - testPngChunk("fcTL", "frame1").len - png_end_chunk.len;
    // A read limit that cuts the second IDAT, or ends the file right after it.
    try std.testing.expectEqual(Still.unreadable, try pngFirstFrame(alloc, split[0 .. second_data_end - 3]));
    try std.testing.expectEqual(Still.unreadable, try pngFirstFrame(alloc, split[0..second_data_end]));
    // The next chunk's header is enough to show that the image data ended.
    try expectFirstFrame(whole, try pngFirstFrame(alloc, split[0 .. second_data_end + png_chunk_header_bytes]));
}

test "an animated WebP becomes an extended WebP of its first frame" {
    const alloc = std.testing.allocator;
    try expectFirstFrame(test_webp_first, try webpFirstFrame(alloc, test_webp_animated));
    try std.testing.expectEqual(Still.already_still, try webpFirstFrame(alloc, test_webp_first));
    try std.testing.expectEqual(Still.already_still, try webpFirstFrame(alloc, testRiff(testRiffChunk("VP8L", "lossless"))));
    // The animation flag with no frame.
    const no_frame = testRiff(testRiffChunk("VP8X", "\x02\x00\x00\x00\x02\x00\x00\x01\x00\x00"));
    try std.testing.expectEqual(Still.unreadable, try webpFirstFrame(alloc, no_frame));
    // A frame with no image chunk.
    const empty_frame = testRiff(testRiffChunk("ANMF", test_webp_frame_header ++ testRiffChunk("ALPH", "alpha")));
    try std.testing.expectEqual(Still.unreadable, try webpFirstFrame(alloc, empty_frame));
}

/// The most bytes of an input that `fuzzFirstFrame` reads. A saved input
/// past it reads as empty.
const first_frame_buffer_bytes = 2048;

fn fuzzFirstFrame(_: void, smith: *std.testing.Smith) !void {
    var bytes: [first_frame_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&bytes));
    const alloc = std.testing.allocator;
    inline for (.{ gifFirstFrame, pngFirstFrame, webpFirstFrame }) |cut| {
        switch (try cut(alloc, bytes[0..len])) {
            .first_frame => |copy| {
                defer alloc.free(copy);
                // A cut's copy has one frame, so cutting it again changes nothing.
                try std.testing.expectEqual(Still.already_still, try cut(alloc, copy));
            },
            .already_still, .unreadable => {},
        }
    }
}

test "a first-frame cut stays bounded on arbitrary bytes and its copy is still" {
    try std.testing.fuzz({}, fuzzFirstFrame, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            test_gif_animated,
            test_gif_animated[0 .. test_gif_animated.len - 4],
            test_apng,
            test_webp_animated,
            // A GIF image descriptor with a full local color table and no data.
            test_gif_screen ++ test_gif_red ++ "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x87",
            // A PNG chunk length that runs past the input.
            png_signature ++ "\xff\xff\xff\xffacTL",
            // A RIFF chunk size that runs past the input.
            "RIFF\x00\x00\x00\x00WEBPANMF\xff\xff\xff\xff",
        }) ++ @import("fuzz_corpus").still_image_first_frame.*),
    });
}

test "every saved input of the still_image_first_frame fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").still_image_first_frame, first_frame_buffer_bytes);
}
