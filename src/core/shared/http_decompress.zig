//! Drop-in HTTP response decompressor supporting `identity`, `gzip`, `deflate`,
//! and `zstd` without pulling in `std.compress.zstd` / `std.sort.block`.

const std = @import("std");
const zstd_decompress = @import("zstd_decompress.zig");

const Reader = std.Io.Reader;

pub const zstd_block_size_max: usize = zstd_decompress.block_size_max;
pub const zstd_default_window_len: usize = zstd_decompress.default_window_len;
pub const zstd_decompress_buffer_bytes: usize = zstd_decompress.recommended_buffer_len;
pub const ZstdError = zstd_decompress.Error;

pub const Decompress = union(enum) {
    none: void,
    flate: std.compress.flate.Decompress,
    zstd: zstd_decompress.Decompress,

    pub fn init(
        self: *Decompress,
        input: *Reader,
        buffer: []u8,
        content_encoding: std.http.ContentEncoding,
    ) *Reader {
        switch (content_encoding) {
            .identity => {
                self.* = .none;
                return input;
            },
            .deflate => {
                self.* = .{ .flate = .init(input, .zlib, buffer) };
                return &self.flate.reader;
            },
            .gzip => {
                self.* = .{ .flate = .init(input, .gzip, buffer) };
                return &self.flate.reader;
            },
            .zstd => {
                self.* = .{ .zstd = .init(input, buffer, .{}) };
                return &self.zstd.reader;
            },
            .compress => unreachable,
        }
    }

    pub fn decoderErr(self: *const Decompress) ?anyerror {
        return switch (self.*) {
            .none => null,
            .flate => |*f| f.err,
            .zstd => |*z| z.err,
        };
    }
};
