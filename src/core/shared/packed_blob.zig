//! Comptime LZSS packer with lazy one-time decode into static `.bss`.
//!
//! Keeps static catalog text small on disk without build-time script wiring,
//! heap allocation, or external dependencies. Callers that never touch a
//! catalog pay zero decompression cost; first access decodes once into `.bss`
//! (0 bytes on disk) and all later reads are a single atomic acquire load.

const std = @import("std");

const window_size: usize = 4096;
const min_match: usize = 3;
const max_match: usize = 18;
const hash_bits = 11;
const hash_size: usize = 1 << hash_bits;
const max_chain: usize = 12;

fn hash3(data: []const u8, pos: usize) usize {
    const h: u32 = (@as(u32, data[pos]) << 10) ^ (@as(u32, data[pos + 1]) << 5) ^ @as(u32, data[pos + 2]);
    return (h *% 2654435761) >> @as(u5, 32 - hash_bits);
}

fn worstCaseCompressedLen(raw_len: usize) usize {
    return raw_len + (raw_len + 7) / 8 + 1;
}

fn compressInto(comptime raw: []const u8, out: []u8) usize {
    @setEvalBranchQuota(20_000_000);
    if (raw.len == 0) return 0;

    var head: [hash_size]i32 = @splat(-1);
    var prev: [raw.len]i32 = @splat(-1);

    var in_pos: usize = 0;
    var out_pos: usize = 0;

    while (in_pos < raw.len) {
        const flag_pos = out_pos;
        out[flag_pos] = 0;
        out_pos += 1;
        var flags: u8 = 0;

        var bit: u3 = 0;
        while (in_pos < raw.len) {
            var best_len: usize = 0;
            var best_dist: usize = 0;

            if (in_pos + min_match <= raw.len) {
                const max_len = @min(max_match, raw.len - in_pos);
                const min_pos = if (in_pos > window_size) in_pos - window_size else 0;
                const h = hash3(raw, in_pos);
                var cand = head[h];
                var steps: usize = 0;
                while (cand >= 0 and steps < max_chain) : (steps += 1) {
                    const cpos: usize = @intCast(cand);
                    if (cpos < min_pos) break;
                    if (raw[cpos] == raw[in_pos] and
                        raw[cpos + 1] == raw[in_pos + 1] and
                        raw[cpos + 2] == raw[in_pos + 2])
                    {
                        var l: usize = min_match;
                        while (l < max_len and raw[cpos + l] == raw[in_pos + l]) : (l += 1) {}
                        if (l > best_len) {
                            best_len = l;
                            best_dist = in_pos - cpos;
                            if (l == max_len) break;
                        }
                    }
                    cand = prev[cpos];
                }
            }

            if (best_len >= min_match) {
                flags |= @as(u8, 1) << bit;
                const d: usize = best_dist - 1;
                out[out_pos] = @intCast(d & 0xff);
                out[out_pos + 1] = @intCast(((d >> 8) & 0x0f) | ((best_len - min_match) << 4));
                out_pos += 2;
                var k: usize = 0;
                while (k < best_len) : (k += 1) {
                    const p = in_pos + k;
                    if (p + min_match <= raw.len) {
                        const ph = hash3(raw, p);
                        prev[p] = head[ph];
                        head[ph] = @intCast(p);
                    }
                }
                in_pos += best_len;
            } else {
                if (in_pos + min_match <= raw.len) {
                    const ph = hash3(raw, in_pos);
                    prev[in_pos] = head[ph];
                    head[ph] = @intCast(in_pos);
                }
                out[out_pos] = raw[in_pos];
                out_pos += 1;
                in_pos += 1;
            }

            if (bit == 7) break;
            bit += 1;
        }
        out[flag_pos] = flags;
    }
    return out_pos;
}

/// Decodes a stream emitted by `compressInto` into `out` (whose length must
/// equal the original raw byte length).
pub noinline fn decompress(compressed: []const u8, out: []u8) void {
    var in_pos: usize = 0;
    var out_pos: usize = 0;
    while (out_pos < out.len) {
        const flags = compressed[in_pos];
        in_pos += 1;
        var bit: u3 = 0;
        while (out_pos < out.len) {
            if ((flags & (@as(u8, 1) << bit)) != 0) {
                const b0 = compressed[in_pos];
                const b1 = compressed[in_pos + 1];
                in_pos += 2;
                const dist = (@as(usize, b0) | (@as(usize, b1 & 0x0f) << 8)) + 1;
                const len = @as(usize, b1 >> 4) + min_match;
                var k: usize = 0;
                while (k < len) : (k += 1) {
                    out[out_pos] = out[out_pos - dist];
                    out_pos += 1;
                }
            } else {
                out[out_pos] = compressed[in_pos];
                in_pos += 1;
                out_pos += 1;
            }
            if (bit == 7) break;
            bit += 1;
        }
    }
}

noinline fn decompressOnce(
    state: *std.atomic.Value(u8),
    compressed: []const u8,
    out: []u8,
) []const u8 {
    while (true) {
        switch (state.load(.acquire)) {
            2 => return out,
            1 => std.atomic.spinLoopHint(),
            else => {
                if (state.cmpxchgStrong(0, 1, .acquire, .acquire) == null) {
                    decompress(compressed, out);
                    state.store(2, .release);
                    return out;
                }
            },
        }
    }
}

/// Comptime-compressed static byte slice that decodes once into `.bss` on
/// first `get()`. If compression does not shrink `raw`, stores `raw` directly.
pub fn LazyBlob(comptime raw: []const u8) type {
    if (raw.len == 0) {
        return struct {
            pub fn get() []const u8 {
                return "";
            }
        };
    }

    const packed_data = comptime blk: {
        var tmp: [worstCaseCompressedLen(raw.len)]u8 = undefined;
        const len = compressInto(raw, &tmp);
        if (len >= raw.len) {
            break :blk .{ .is_compressed = false, .bytes = raw[0..raw.len].* };
        }
        break :blk .{ .is_compressed = true, .bytes = tmp[0..len].* };
    };

    if (!packed_data.is_compressed) {
        return struct {
            const bytes = packed_data.bytes;
            pub fn get() []const u8 {
                return &bytes;
            }
        };
    }

    return struct {
        const compressed = packed_data.bytes;
        var state: std.atomic.Value(u8) = .init(0);
        var storage: [raw.len]u8 = undefined;

        pub fn get() []const u8 {
            if (@inComptime()) return raw;
            if (state.load(.acquire) == 2) return storage[0..raw.len];
            return decompressOnce(&state, &compressed, storage[0..raw.len]);
        }
    };
}

test "LazyBlob round-trips empty, short, repeated, and prose inputs" {
    const Empty = LazyBlob("");
    try std.testing.expectEqualStrings("", Empty.get());

    const Short = LazyBlob("abc");
    try std.testing.expectEqualStrings("abc", Short.get());

    const Repeated = LazyBlob("abcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghij");
    try std.testing.expectEqualStrings("abcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghij", Repeated.get());
    try std.testing.expectEqualStrings("abcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghij", Repeated.get());

    const prose =
        "Show configuration and runtime information for the active workspace. " ++
        "Show configuration and runtime information for the active session. " ++
        "Usage: fx status [--json] [--workspace <path>] " ++
        "Usage: fx sessions [--json] [--workspace <path>] " ++
        "Run `fx <command> --help` for command-specific usage and options.";
    const Prose = LazyBlob(prose);
    try std.testing.expectEqualStrings(prose, Prose.get());
    try std.testing.expect(Prose.compressed.len < prose.len);
}

test "LazyBlob handles overlapping RLE matches and incompressible bytes" {
    const rle_bytes = comptime blk: {
        var b: [161]u8 = undefined;
        @memset(b[0..100], 'a');
        for (0..30) |i| {
            b[100 + i * 2] = 'x';
            b[100 + i * 2 + 1] = 'y';
        }
        b[160] = 'z';
        break :blk b;
    };
    const Rle = LazyBlob(&rle_bytes);
    try std.testing.expectEqualSlices(u8, &rle_bytes, Rle.get());

    const raw_bytes = comptime blk: {
        var b: [256]u8 = undefined;
        for (&b, 0..) |*slot, i| slot.* = @intCast(i);
        break :blk b;
    };
    const Incomp = LazyBlob(&raw_bytes);
    try std.testing.expectEqualSlices(u8, &raw_bytes, Incomp.get());
}
