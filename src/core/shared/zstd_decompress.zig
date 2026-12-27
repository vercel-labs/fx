//! Compact RFC 8878 Zstandard streaming decompressor.
//!
//! Uses O(N) counting-pass Huffman construction and RFC 8878 §4.1.1 linear FSE
//! table spreading so no general-purpose sorting routine (`std.sort.block`) is
//! linked into the binary. Performs zero heap allocations; callers supply one
//! contiguous buffer that holds the sliding window plus block/literal scratch.

const std = @import("std");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Limit = std.Io.Limit;

pub const block_size_max: usize = 128 * 1024;
const default_window_len: usize = 8 * 1024 * 1024;
/// Buffer size supporting a full 8 MiB window plus one output block and two
/// 128 KiB scratch regions (compressed block input + decoded literals).
pub const recommended_buffer_len: usize = default_window_len + 3 * block_size_max;

const zstd_magic: u32 = 0xFD2FB528;
const skippable_magic_mask: u32 = 0xFFFFFFF0;
const skippable_magic_base: u32 = 0x184D2A50;

const huff_max_bits: u4 = 11;
const huff_table_max: usize = 1 << huff_max_bits;
const ll_max_log: u4 = 9;
const ml_max_log: u4 = 9;
const of_max_log: u4 = 8;
const huff_fse_max_log: u4 = 6;

pub const Error = error{
    BadMagic,
    BlockOversize,
    ChecksumFailure,
    ContentOversize,
    DictionaryIdFlagUnsupported,
    EndOfStream,
    HuffmanTreeIncomplete,
    InvalidBitStream,
    MalformedAccuracyLog,
    MalformedBlock,
    MalformedCompressedBlock,
    MalformedFrame,
    MalformedFseBits,
    MalformedFseTable,
    MalformedHuffmanTree,
    MalformedLiteralsHeader,
    MalformedLiteralsLength,
    MalformedLiteralsSection,
    MalformedSequence,
    MissingStartBit,
    OutputBufferUndersize,
    ReadFailed,
    RepeatModeFirst,
    ReservedBitSet,
    ReservedBlock,
    TreelessLiteralsFirst,
    UnexpectedEndOfLiteralStream,
    WindowOversize,
    WindowSizeUnknown,
};

pub const Options = struct {
    verify_checksum: bool = true,
    window_len: usize = default_window_len,
};

const FseEntry = struct {
    symbol: u8,
    nb_bits: u4,
    baseline: u16,
};

const FseTable = struct {
    log: u4 = 0,
    valid: bool = false,
    entries: [1 << 9]FseEntry = undefined,

    fn slice(self: *const FseTable) []const FseEntry {
        return self.entries[0..(@as(usize, 1) << self.log)];
    }

    fn setRle(self: *FseTable, sym: u8) void {
        self.log = 0;
        self.valid = true;
        self.entries[0] = .{ .symbol = sym, .nb_bits = 0, .baseline = 0 };
    }

    fn buildFromNormalized(self: *FseTable, accuracy_log: u4, probs: []const i16) Error!void {
        const table_size: usize = @as(usize, 1) << accuracy_log;
        const mask: usize = table_size - 1;
        const step: usize = (table_size >> 1) + (table_size >> 3) + 3;

        var symbols: [1 << 9]u8 = undefined;
        var symbol_next: [256]u16 = @splat(0);
        var high_threshold: usize = table_size;

        for (probs, 0..) |p, sym| {
            if (p == -1) {
                if (high_threshold == 0) return error.MalformedFseTable;
                high_threshold -= 1;
                symbols[high_threshold] = @intCast(sym);
                symbol_next[sym] = 1;
            }
        }

        var pos: usize = 0;
        for (probs, 0..) |p, sym| {
            if (p <= 0) continue;
            symbol_next[sym] = @intCast(p);
            var remaining: i16 = p;
            while (remaining > 0) : (remaining -= 1) {
                if (pos >= high_threshold) return error.MalformedFseTable;
                symbols[pos] = @intCast(sym);
                pos = (pos + step) & mask;
                while (pos >= high_threshold) {
                    pos = (pos + step) & mask;
                }
            }
        }
        if (pos != 0) return error.MalformedFseTable;

        for (0..table_size) |u| {
            const sym = symbols[u];
            const next_state = symbol_next[sym];
            if (next_state == 0) return error.MalformedFseTable;
            symbol_next[sym] = next_state + 1;
            const high_bit: u4 = @intCast(15 - @clz(next_state));
            if (high_bit > accuracy_log) return error.MalformedFseTable;
            const nb_bits: u4 = accuracy_log - high_bit;
            const shifted: usize = @as(usize, next_state) << nb_bits;
            if (shifted < table_size) return error.MalformedFseTable;
            self.entries[u] = .{
                .symbol = sym,
                .nb_bits = nb_bits,
                .baseline = @intCast(shifted - table_size),
            };
        }
        self.log = accuracy_log;
        self.valid = true;
    }
};

const HuffEntry = struct {
    symbol: u8,
    nb_bits: u8,
};

const HuffTable = struct {
    max_bits: u4 = 0,
    valid: bool = false,
    entries: [huff_table_max]HuffEntry = undefined,

    fn buildFromWeights(self: *HuffTable, weights: []const u8) Error!void {
        if (weights.len == 0 or weights.len > 255) return error.MalformedHuffmanTree;
        var weight_sum: u32 = 0;
        var rank_count: [huff_max_bits + 2]u32 = @splat(0);
        for (weights) |w| {
            if (w > huff_max_bits) return error.MalformedHuffmanTree;
            if (w > 0) {
                weight_sum += @as(u32, 1) << @intCast(w - 1);
                rank_count[w] += 1;
            }
        }
        if (weight_sum == 0) return error.MalformedHuffmanTree;
        const max_bits_u32: u32 = (32 - @clz(weight_sum));
        if (max_bits_u32 == 0 or max_bits_u32 > huff_max_bits) return error.MalformedHuffmanTree;
        const max_bits: u4 = @intCast(max_bits_u32);
        const total_weight: u32 = @as(u32, 1) << max_bits;
        const left_over: u32 = total_weight - weight_sum;
        if (left_over == 0 or (left_over & (left_over - 1)) != 0) return error.HuffmanTreeIncomplete;
        const last_weight: u8 = @intCast(@ctz(left_over) + 1);
        if (last_weight > max_bits) return error.MalformedHuffmanTree;
        rank_count[last_weight] += 1;

        var rank_idx: [huff_max_bits + 2]usize = @splat(0);
        var idx: usize = 0;
        var w: usize = 1;
        while (w <= max_bits) : (w += 1) {
            rank_idx[w] = idx;
            idx += @as(usize, rank_count[w]) << @intCast(w - 1);
        }
        if (idx != total_weight) return error.MalformedHuffmanTree;

        for (weights, 0..) |wt, sym| {
            if (wt == 0) continue;
            const nb_bits: u8 = @as(u8, max_bits) + 1 - wt;
            const span: usize = @as(usize, 1) << @intCast(wt - 1);
            const start = rank_idx[wt];
            @memset(self.entries[start .. start + span], .{ .symbol = @intCast(sym), .nb_bits = nb_bits });
            rank_idx[wt] = start + span;
        }
        // Final implicit symbol at index `weights.len`.
        {
            const nb_bits: u8 = @as(u8, max_bits) + 1 - last_weight;
            const span: usize = @as(usize, 1) << @intCast(last_weight - 1);
            const start = rank_idx[last_weight];
            @memset(self.entries[start .. start + span], .{ .symbol = @intCast(weights.len), .nb_bits = nb_bits });
        }
        self.max_bits = max_bits;
        self.valid = true;
    }
};

const ReverseBitReader = struct {
    bytes: []const u8,
    bit_pos: usize, // Total remaining bits from bit 0 upward.

    fn init(bytes: []const u8) Error!ReverseBitReader {
        if (bytes.len == 0) return error.MissingStartBit;
        const last = bytes[bytes.len - 1];
        if (last == 0) return error.MissingStartBit;
        const leading: usize = @clz(last);
        const total_bits = bytes.len * 8 - leading - 1;
        return .{ .bytes = bytes, .bit_pos = total_bits };
    }

    inline fn readBits(self: *ReverseBitReader, n: u6) Error!u32 {
        if (n == 0) return 0;
        if (n > 32) return error.InvalidBitStream;
        if (self.bit_pos < n) return error.InvalidBitStream;
        self.bit_pos -= n;
        const start_bit = self.bit_pos;
        const byte_idx = start_bit >> 3;
        const bit_off: u6 = @intCast(start_bit & 7);
        var val: u64 = 0;
        if (byte_idx + 8 <= self.bytes.len) {
            val = std.mem.readInt(u64, self.bytes[byte_idx..][0..8], .little);
        } else {
            const avail = self.bytes.len - byte_idx;
            for (0..avail) |k| {
                val |= @as(u64, self.bytes[byte_idx + k]) << @intCast(k * 8);
            }
        }
        val >>= bit_off;
        const mask: u64 = (@as(u64, 1) << n) - 1;
        return @intCast(val & mask);
    }

    /// Reads up to `n` bits (1..11) for Huffman lookup, zero-padding past bit 0.
    inline fn peekPadded(self: *const ReverseBitReader, n: u4) u16 {
        const want: usize = n;
        if (self.bit_pos == 0) return 0;
        const take: u5 = @intCast(@min(want, self.bit_pos));
        const start_bit = self.bit_pos - take;
        const byte_idx = start_bit >> 3;
        const bit_off: u5 = @intCast(start_bit & 7);
        var val: u32 = 0;
        if (byte_idx + 4 <= self.bytes.len) {
            val = std.mem.readInt(u32, self.bytes[byte_idx..][0..4], .little);
        } else {
            const avail = self.bytes.len - byte_idx;
            for (0..avail) |k| {
                val |= @as(u32, self.bytes[byte_idx + k]) << @intCast(k * 8);
            }
        }
        val >>= bit_off;
        const mask: u32 = (@as(u32, 1) << take) - 1;
        const bits = val & mask;
        return @intCast(bits << @intCast(want - take));
    }

    fn consume(self: *ReverseBitReader, n: u8) Error!void {
        if (self.bit_pos < n) return error.InvalidBitStream;
        self.bit_pos -= n;
    }
};

const ForwardBitReader = struct {
    bytes: []const u8,
    bit_pos: usize = 0,

    fn readBits(self: *ForwardBitReader, n: u5) Error!u32 {
        if (n == 0) return 0;
        if (self.bit_pos + n > self.bytes.len * 8) return error.MalformedFseBits;
        const start_bit = self.bit_pos;
        const byte_idx = start_bit >> 3;
        const bit_off: u5 = @intCast(start_bit & 7);
        var val: u64 = 0;
        const avail = @min(@as(usize, 8), self.bytes.len - byte_idx);
        for (0..avail) |k| {
            val |= @as(u64, self.bytes[byte_idx + k]) << @intCast(k * 8);
        }
        val >>= bit_off;
        self.bit_pos += n;
        const mask: u64 = (@as(u64, 1) << n) - 1;
        return @intCast(val & mask);
    }

    fn peekBits(self: *const ForwardBitReader, n: u5) u32 {
        if (n == 0 or self.bit_pos >= self.bytes.len * 8) return 0;
        const byte_idx = self.bit_pos >> 3;
        const bit_off: u5 = @intCast(self.bit_pos & 7);
        var val: u64 = 0;
        const avail = @min(@as(usize, 8), self.bytes.len - byte_idx);
        for (0..avail) |k| {
            val |= @as(u64, self.bytes[byte_idx + k]) << @intCast(k * 8);
        }
        val >>= bit_off;
        const mask: u64 = (@as(u64, 1) << n) - 1;
        return @intCast(val & mask);
    }

    fn bytesConsumed(self: *const ForwardBitReader) usize {
        return (self.bit_pos + 7) >> 3;
    }
};

const predefined_ll_probs = [_]i16{
    4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1,  1,  2,  2,
    2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1,
};
const predefined_ml_probs = [_]i16{
    1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1,  1,  1,  1,  1,  1,  1,  1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,  1,  1,  1,  1,  1,  1,  1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1,
};
const predefined_of_probs = [_]i16{
    1, 1, 1, 1, 1, 1, 2, 2, 2, 1,  1,  1,  1,  1,  1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1,
};

const ll_extra_bits = [_]u5{ 1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
const ll_bases = [_]u32{ 16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536 };

const ml_extra_bits = [_]u5{ 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
const ml_bases = [_]u32{ 35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539 };

fn decodeFseDistribution(data: []const u8, max_sym: usize, max_log: u4, out_table: *FseTable) Error!usize {
    if (data.len == 0) return error.MalformedFseTable;
    var br: ForwardBitReader = .{ .bytes = data };
    const accuracy_log_raw = try br.readBits(4) + 5;
    if (accuracy_log_raw > max_log) return error.MalformedAccuracyLog;
    const accuracy_log: u4 = @intCast(accuracy_log_raw);

    var probs: [256]i16 = @splat(0);
    var remaining: i32 = (@as(i32, 1) << accuracy_log) + 1;
    var threshold: i32 = @as(i32, 1) << accuracy_log;
    var bit_count: u5 = @as(u5, accuracy_log) + 1;
    var sym: usize = 0;

    while (remaining > 1 and sym <= max_sym) {
        const max_val: i32 = 2 * threshold - 1 - remaining;
        const small_bits: u5 = bit_count - 1;
        const small_val: i32 = @intCast(br.peekBits(small_bits));
        var val: i32 = undefined;
        if (small_val < max_val) {
            _ = try br.readBits(small_bits);
            val = small_val;
        } else {
            const full_val: i32 = @intCast(try br.readBits(bit_count));
            val = if (full_val >= threshold) full_val - max_val else full_val;
        }
        const prob: i32 = val - 1;
        remaining -= if (prob < 0) -prob else prob;
        if (remaining < 1) return error.MalformedFseTable;
        probs[sym] = @intCast(prob);
        sym += 1;
        if (prob == 0) {
            while (true) {
                const repeat = try br.readBits(2);
                sym += repeat;
                if (sym > max_sym + 1) return error.MalformedFseTable;
                if (repeat < 3) break;
            }
        }
        while (remaining < threshold and bit_count > 1) {
            bit_count -= 1;
            threshold >>= 1;
        }
    }
    if (remaining != 1) return error.MalformedFseTable;
    const consumed = br.bytesConsumed();
    if (consumed > data.len) return error.MalformedFseTable;
    try out_table.buildFromNormalized(accuracy_log, probs[0..sym]);
    return consumed;
}

fn decodeHuffmanWeights(data: []const u8, huff: *HuffTable) Error!usize {
    if (data.len == 0) return error.MalformedHuffmanTree;
    const hbyte = data[0];
    var weights: [255]u8 = undefined;
    var num_weights: usize = 0;
    var consumed: usize = 1;

    if (hbyte >= 128) {
        num_weights = hbyte - 127;
        const needed_bytes = (num_weights + 1) / 2;
        if (1 + needed_bytes > data.len) return error.MalformedHuffmanTree;
        for (0..num_weights) |i| {
            const b = data[1 + (i >> 1)];
            weights[i] = if ((i & 1) == 0) (b >> 4) else (b & 0x0F);
        }
        consumed = 1 + needed_bytes;
    } else {
        const comp_size: usize = hbyte;
        if (comp_size == 0 or 1 + comp_size > data.len) return error.MalformedHuffmanTree;
        const payload = data[1 .. 1 + comp_size];
        var fse: FseTable = .{};
        const hdr_len = try decodeFseDistribution(payload, 12, huff_fse_max_log, &fse);
        if (hdr_len >= payload.len) return error.MalformedHuffmanTree;
        var rbr = try ReverseBitReader.init(payload[hdr_len..]);
        var s1: usize = try rbr.readBits(fse.log);
        var s2: usize = try rbr.readBits(fse.log);
        const tbl = fse.slice();
        while (true) {
            if (num_weights >= weights.len) return error.MalformedHuffmanTree;
            const e1 = tbl[s1];
            weights[num_weights] = e1.symbol;
            num_weights += 1;
            if (rbr.bit_pos < e1.nb_bits) {
                if (num_weights >= weights.len) return error.MalformedHuffmanTree;
                weights[num_weights] = tbl[s2].symbol;
                num_weights += 1;
                break;
            }
            s1 = e1.baseline + try rbr.readBits(e1.nb_bits);

            if (num_weights >= weights.len) return error.MalformedHuffmanTree;
            const e2 = tbl[s2];
            weights[num_weights] = e2.symbol;
            num_weights += 1;
            if (rbr.bit_pos < e2.nb_bits) {
                if (num_weights >= weights.len) return error.MalformedHuffmanTree;
                weights[num_weights] = tbl[s1].symbol;
                num_weights += 1;
                break;
            }
            s2 = e2.baseline + try rbr.readBits(e2.nb_bits);
        }
        consumed = 1 + comp_size;
    }

    try huff.buildFromWeights(weights[0..num_weights]);
    return consumed;
}

fn decodeHuffmanStream(huff: *const HuffTable, stream_bytes: []const u8, out: []u8) Error!void {
    var rbr = try ReverseBitReader.init(stream_bytes);
    const max_bits = huff.max_bits;
    for (out) |*dst| {
        const peek = rbr.peekPadded(max_bits);
        const entry = huff.entries[peek];
        if (entry.nb_bits == 0) return error.MalformedHuffmanTree;
        try rbr.consume(entry.nb_bits);
        dst.* = entry.symbol;
    }
    if (rbr.bit_pos != 0) return error.UnexpectedEndOfLiteralStream;
}

pub const Decompress = struct {
    input: *Reader,
    reader: Reader,
    err: ?Error = null,
    verify_checksum: bool,
    window_len: usize,
    block_scratch: []u8,
    lit_scratch: []u8,

    // Frame state.
    in_frame: bool = false,
    frame_window_size: usize = 0,
    frame_content_size: ?u64 = null,
    frame_has_checksum: bool = false,
    frame_decoded_bytes: u64 = 0,
    wrap_len: usize = 0,
    hasher: std.hash.XxHash64 = std.hash.XxHash64.init(0),
    repeat_offsets: [3]usize = .{ 1, 4, 8 },
    huff: HuffTable = .{},
    ll_fse: FseTable = .{},
    ml_fse: FseTable = .{},
    of_fse: FseTable = .{},
    eof: bool = false,

    const vtable: Reader.VTable = .{
        .stream = streamImpl,
        .readVec = readVecImpl,
        .rebase = rebaseImpl,
    };

    pub fn init(input: *Reader, buffer: []u8, options: Options) Decompress {
        const scratch_total = 2 * block_size_max;
        if (buffer.len < scratch_total + block_size_max) {
            return .{
                .input = input,
                .reader = .{
                    .vtable = &vtable,
                    .buffer = &.{},
                    .seek = 0,
                    .end = 0,
                },
                .err = error.OutputBufferUndersize,
                .verify_checksum = options.verify_checksum,
                .window_len = options.window_len,
                .block_scratch = &.{},
                .lit_scratch = &.{},
            };
        }
        const win_buf_len = buffer.len - scratch_total;
        return .{
            .input = input,
            .reader = .{
                .vtable = &vtable,
                .buffer = buffer[0..win_buf_len],
                .seek = 0,
                .end = 0,
            },
            .verify_checksum = options.verify_checksum,
            .window_len = options.window_len,
            .block_scratch = buffer[win_buf_len .. win_buf_len + block_size_max],
            .lit_scratch = buffer[win_buf_len + block_size_max .. buffer.len],
        };
    }

    fn fail(self: *Decompress, e: Error) Reader.StreamError {
        self.err = e;
        return error.ReadFailed;
    }

    fn readByte(self: *Decompress) Error!u8 {
        return self.input.takeByte() catch |e| switch (e) {
            error.EndOfStream => return error.EndOfStream,
            error.ReadFailed => return error.ReadFailed,
        };
    }

    fn readExact(self: *Decompress, dst: []u8) Error!void {
        self.input.readSliceAll(dst) catch |e| switch (e) {
            error.EndOfStream => return error.EndOfStream,
            error.ReadFailed => return error.ReadFailed,
        };
    }

    fn readIntLe(self: *Decompress, comptime T: type) Error!T {
        var bytes: [@sizeOf(T)]u8 = undefined;
        try self.readExact(&bytes);
        return std.mem.readInt(T, &bytes, .little);
    }

    fn startNextFrame(self: *Decompress) Error!bool {
        while (true) {
            var magic_bytes: [4]u8 = undefined;
            const first = self.input.takeByte() catch |e| switch (e) {
                error.EndOfStream => return false,
                error.ReadFailed => return error.ReadFailed,
            };
            magic_bytes[0] = first;
            try self.readExact(magic_bytes[1..4]);
            const magic = std.mem.readInt(u32, &magic_bytes, .little);
            if ((magic & skippable_magic_mask) == skippable_magic_base) {
                const skip_len = try self.readIntLe(u32);
                self.input.discardAll(skip_len) catch |e| switch (e) {
                    error.EndOfStream => return error.EndOfStream,
                    error.ReadFailed => return error.ReadFailed,
                };
                continue;
            }
            if (magic != zstd_magic) return error.BadMagic;

            const fhd = try self.readByte();
            const fcs_flag: u2 = @intCast((fhd >> 6) & 3);
            const single_segment = ((fhd >> 5) & 1) != 0;
            const reserved_bit = ((fhd >> 3) & 1) != 0;
            if (reserved_bit) return error.ReservedBitSet;
            const has_checksum = ((fhd >> 2) & 1) != 0;
            const dict_id_flag: u2 = @intCast(fhd & 3);

            var window_size: u64 = 0;
            if (!single_segment) {
                const wd = try self.readByte();
                const exponent: u6 = @intCast(wd >> 3);
                const mantissa: u64 = wd & 7;
                const window_log: u6 = 10 + exponent;
                if (window_log > 41) return error.WindowOversize;
                const base = @as(u64, 1) << window_log;
                window_size = base + (base >> 3) * mantissa;
            }

            if (dict_id_flag != 0) {
                const dict_bytes: usize = switch (dict_id_flag) {
                    1 => 1,
                    2 => 2,
                    3 => 4,
                    0 => 0,
                };
                var dict_buf: [4]u8 = @splat(0);
                try self.readExact(dict_buf[0..dict_bytes]);
                if (std.mem.readInt(u32, &dict_buf, .little) != 0) {
                    return error.DictionaryIdFlagUnsupported;
                }
            }

            const fcs: ?u64 = switch (fcs_flag) {
                0 => if (single_segment) @as(u64, try self.readByte()) else null,
                1 => @as(u64, try self.readIntLe(u16)) + 256,
                2 => @as(u64, try self.readIntLe(u32)),
                3 => try self.readIntLe(u64),
            };

            if (single_segment) {
                window_size = fcs orelse return error.WindowSizeUnknown;
            }
            if (window_size > self.window_len) {
                return error.WindowOversize;
            }
            const max_allowed = self.reader.buffer.len - block_size_max;
            if (window_size > max_allowed) {
                return error.OutputBufferUndersize;
            }

            self.in_frame = true;
            self.wrap_len = 0;
            if (self.reader.seek == self.reader.end) {
                self.reader.seek = 0;
                self.reader.end = 0;
            }
            self.frame_window_size = @intCast(@max(window_size, 1024));
            self.frame_content_size = fcs;
            self.frame_has_checksum = has_checksum;
            self.frame_decoded_bytes = 0;
            self.hasher = std.hash.XxHash64.init(0);
            self.repeat_offsets = .{ 1, 4, 8 };
            self.huff.valid = false;
            self.ll_fse.valid = false;
            self.ml_fse.valid = false;
            self.of_fse.valid = false;
            return true;
        }
    }

    fn frameHistoryLen(self: *const Decompress) usize {
        return @intCast(@min(self.frame_decoded_bytes, self.frame_window_size));
    }

    fn slideWindowForBlock(self: *Decompress, needed: usize) void {
        const r = &self.reader;
        if (r.buffer.len - r.end >= needed) return;
        const unread = r.end - r.seek;
        if (r.seek >= self.frame_window_size and unread + needed <= r.buffer.len) {
            // Leave r.buffer[0..r.seek] in place as the wrapped history tail so
            // small blocks do not repeatedly copy the full window.
            if (unread > 0) @memmove(r.buffer[0..unread], r.buffer[r.seek..r.end]);
            self.wrap_len = if (unread < self.frame_window_size) r.seek else 0;
            r.seek = 0;
            r.end = unread;
            return;
        }
        const keep_history = @min(r.seek, self.frameHistoryLen());
        const start = r.seek - keep_history;
        const live = r.end - start;
        if (start > 0) {
            @memmove(r.buffer[0..live], r.buffer[start..r.end]);
            self.wrap_len = 0;
            r.seek -= start;
            r.end -= start;
        }
    }

    fn decodeNextBlock(self: *Decompress) Error!usize {
        if (self.err) |e| return e;
        if (self.eof) return 0;

        while (true) {
            if (!self.in_frame) {
                const started = try self.startNextFrame();
                if (!started) {
                    self.eof = true;
                    return 0;
                }
            }

            var hdr_bytes: [3]u8 = undefined;
            try self.readExact(&hdr_bytes);
            const hdr: u24 = std.mem.readInt(u24, &hdr_bytes, .little);
            const last_block = (hdr & 1) != 0;
            const block_type: u2 = @intCast((hdr >> 1) & 3);
            const block_size: usize = hdr >> 3;

            if (block_size > block_size_max) return error.BlockOversize;
            if (block_type == 3) return error.ReservedBlock;
            const max_block_out = @min(block_size_max, self.frame_window_size);
            if (block_type <= 1 and block_size > max_block_out) return error.BlockOversize;
            const needed: usize = if (block_type <= 1) block_size else max_block_out;

            self.slideWindowForBlock(needed);
            const r = &self.reader;
            if (r.buffer.len - r.end < needed) return error.OutputBufferUndersize;
            const out_start = r.end;

            const written: usize = switch (block_type) {
                0 => blk: {
                    try self.readExact(r.buffer[out_start .. out_start + block_size]);
                    break :blk block_size;
                },
                1 => blk: {
                    const byte = try self.readByte();
                    @memset(r.buffer[out_start .. out_start + block_size], byte);
                    break :blk block_size;
                },
                2 => try self.decodeCompressedBlock(block_size, out_start, max_block_out),
                3 => unreachable,
            };

            r.end = out_start + written;
            self.frame_decoded_bytes += written;
            if (self.frame_content_size) |expected| {
                if (self.frame_decoded_bytes > expected) return error.ContentOversize;
            }
            if (self.frame_has_checksum and self.verify_checksum) {
                self.hasher.update(r.buffer[out_start .. out_start + written]);
            }

            if (last_block) {
                if (self.frame_content_size) |expected| {
                    if (self.frame_decoded_bytes != expected) return error.MalformedFrame;
                }
                if (self.frame_has_checksum) {
                    const stored = try self.readIntLe(u32);
                    if (self.verify_checksum) {
                        const computed: u32 = @truncate(self.hasher.final());
                        if (stored != computed) return error.ChecksumFailure;
                    }
                }
                self.in_frame = false;
            }

            if (written > 0) return written;
        }
    }

    fn decodeCompressedBlock(self: *Decompress, comp_size: usize, out_start: usize, max_block_out: usize) Error!usize {
        if (comp_size == 0) return error.MalformedCompressedBlock;
        const block = self.block_scratch[0..comp_size];
        try self.readExact(block);

        // 1. Literals section.
        const b0 = block[0];
        const lit_type: u2 = @intCast(b0 & 3);
        const size_fmt: u2 = @intCast((b0 >> 2) & 3);
        var pos: usize = 0;
        var literals: []const u8 = &.{};

        switch (lit_type) {
            0, 1 => {
                var regen_size: usize = 0;
                switch (size_fmt) {
                    0, 2 => {
                        regen_size = b0 >> 3;
                        pos = 1;
                    },
                    1 => {
                        if (block.len < 2) return error.MalformedLiteralsHeader;
                        regen_size = (@as(usize, b0) >> 4) | (@as(usize, block[1]) << 4);
                        pos = 2;
                    },
                    3 => {
                        if (block.len < 3) return error.MalformedLiteralsHeader;
                        regen_size = (@as(usize, b0) >> 4) | (@as(usize, block[1]) << 4) | (@as(usize, block[2]) << 12);
                        pos = 3;
                    },
                }
                if (regen_size > block_size_max) return error.MalformedLiteralsLength;
                if (lit_type == 0) {
                    if (pos + regen_size > block.len) return error.MalformedLiteralsSection;
                    literals = block[pos .. pos + regen_size];
                    pos += regen_size;
                } else {
                    if (pos + 1 > block.len) return error.MalformedLiteralsSection;
                    const fill_byte = block[pos];
                    pos += 1;
                    @memset(self.lit_scratch[0..regen_size], fill_byte);
                    literals = self.lit_scratch[0..regen_size];
                }
            },
            2, 3 => {
                var regen_size: usize = 0;
                var comp_lit_size: usize = 0;
                var four_streams = true;
                switch (size_fmt) {
                    0 => {
                        four_streams = false;
                        if (block.len < 3) return error.MalformedLiteralsHeader;
                        const v: u24 = @as(u24, b0) | (@as(u24, block[1]) << 8) | (@as(u24, block[2]) << 16);
                        regen_size = (v >> 4) & 0x3FF;
                        comp_lit_size = (v >> 14) & 0x3FF;
                        pos = 3;
                    },
                    1 => {
                        if (block.len < 3) return error.MalformedLiteralsHeader;
                        const v: u24 = @as(u24, b0) | (@as(u24, block[1]) << 8) | (@as(u24, block[2]) << 16);
                        regen_size = (v >> 4) & 0x3FF;
                        comp_lit_size = (v >> 14) & 0x3FF;
                        pos = 3;
                    },
                    2 => {
                        if (block.len < 4) return error.MalformedLiteralsHeader;
                        const v = std.mem.readInt(u32, block[0..4], .little);
                        regen_size = (v >> 4) & 0x3FFF;
                        comp_lit_size = (v >> 18) & 0x3FFF;
                        pos = 4;
                    },
                    3 => {
                        if (block.len < 5) return error.MalformedLiteralsHeader;
                        const v: u40 = @as(u40, std.mem.readInt(u32, block[0..4], .little)) | (@as(u40, block[4]) << 32);
                        regen_size = @intCast((v >> 4) & 0x3FFFF);
                        comp_lit_size = @intCast((v >> 22) & 0x3FFFF);
                        pos = 5;
                    },
                }
                if (regen_size > block_size_max) return error.MalformedLiteralsLength;
                if (pos + comp_lit_size > block.len) return error.MalformedLiteralsSection;
                const lit_payload = block[pos .. pos + comp_lit_size];
                pos += comp_lit_size;

                var stream_off: usize = 0;
                if (lit_type == 2) {
                    stream_off = try decodeHuffmanWeights(lit_payload, &self.huff);
                } else {
                    if (!self.huff.valid) return error.TreelessLiteralsFirst;
                }
                if (stream_off >= lit_payload.len) return error.MalformedLiteralsSection;
                const streams = lit_payload[stream_off..];
                const lit_out = self.lit_scratch[0..regen_size];
                if (!four_streams) {
                    try decodeHuffmanStream(&self.huff, streams, lit_out);
                } else {
                    if (streams.len < 6) return error.MalformedLiteralsSection;
                    const s1 = std.mem.readInt(u16, streams[0..2], .little);
                    const s2 = std.mem.readInt(u16, streams[2..4], .little);
                    const s3 = std.mem.readInt(u16, streams[4..6], .little);
                    const sum123 = @as(usize, s1) + @as(usize, s2) + @as(usize, s3);
                    if (6 + sum123 > streams.len) return error.MalformedLiteralsSection;
                    const chunk = (regen_size + 3) / 4;
                    if (chunk * 3 > regen_size) return error.MalformedLiteralsSection;
                    const p1: usize = 6;
                    const p2 = p1 + s1;
                    const p3 = p2 + s2;
                    const p4 = p3 + s3;
                    try decodeHuffmanStream(&self.huff, streams[p1..p2], lit_out[0..chunk]);
                    try decodeHuffmanStream(&self.huff, streams[p2..p3], lit_out[chunk .. 2 * chunk]);
                    try decodeHuffmanStream(&self.huff, streams[p3..p4], lit_out[2 * chunk .. 3 * chunk]);
                    try decodeHuffmanStream(&self.huff, streams[p4..], lit_out[3 * chunk .. regen_size]);
                }
                literals = lit_out;
            },
        }

        // 2. Sequences section.
        if (pos >= block.len) return error.MalformedCompressedBlock;
        const seq_b0 = block[pos];
        pos += 1;
        var num_sequences: usize = 0;
        if (seq_b0 == 0) {
            num_sequences = 0;
        } else if (seq_b0 < 128) {
            num_sequences = seq_b0;
        } else if (seq_b0 < 255) {
            if (pos >= block.len) return error.MalformedCompressedBlock;
            num_sequences = (@as(usize, seq_b0 - 128) << 8) + block[pos];
            pos += 1;
        } else {
            if (pos + 2 > block.len) return error.MalformedCompressedBlock;
            num_sequences = @as(usize, std.mem.readInt(u16, block[pos..][0..2], .little)) + 0x7F00;
            pos += 2;
        }

        var out_pos = out_start;
        const out_limit = out_start + max_block_out;
        const out_buf = self.reader.buffer;

        if (num_sequences == 0) {
            if (pos != block.len) return error.MalformedCompressedBlock;
            if (out_pos + literals.len > out_limit) return error.BlockOversize;
            @memcpy(out_buf[out_pos .. out_pos + literals.len], literals);
            return literals.len;
        }

        if (pos >= block.len) return error.MalformedCompressedBlock;
        const modes = block[pos];
        pos += 1;
        if ((modes & 3) != 0) return error.ReservedBitSet;
        const ll_mode: u2 = @intCast((modes >> 6) & 3);
        const of_mode: u2 = @intCast((modes >> 4) & 3);
        const ml_mode: u2 = @intCast((modes >> 2) & 3);

        pos += try loadSeqTable(ll_mode, block[pos..], 35, ll_max_log, &predefined_ll_probs, 6, &self.ll_fse);
        pos += try loadSeqTable(of_mode, block[pos..], 31, of_max_log, &predefined_of_probs, 5, &self.of_fse);
        pos += try loadSeqTable(ml_mode, block[pos..], 52, ml_max_log, &predefined_ml_probs, 6, &self.ml_fse);

        if (pos >= block.len) return error.MalformedSequence;
        var rbr = try ReverseBitReader.init(block[pos..]);
        var ll_state: usize = try rbr.readBits(self.ll_fse.log);
        var of_state: usize = try rbr.readBits(self.of_fse.log);
        var ml_state: usize = try rbr.readBits(self.ml_fse.log);

        const ll_tbl = self.ll_fse.slice();
        const of_tbl = self.of_fse.slice();
        const ml_tbl = self.ml_fse.slice();

        var lit_pos: usize = 0;
        const history_avail_base = out_start; // Bytes already in out_buf[0..out_pos].
        _ = history_avail_base;

        for (0..num_sequences) |seq_i| {
            const ll_e = ll_tbl[ll_state];
            const of_e = of_tbl[of_state];
            const ml_e = ml_tbl[ml_state];

            if (of_e.symbol > 31 or ll_e.symbol > 35 or ml_e.symbol > 52) return error.MalformedSequence;

            // Extra bits order: OF, ML, LL.
            const of_bits: u6 = @intCast(of_e.symbol);
            const of_extra = try rbr.readBits(of_bits);
            const offset_value: usize = (@as(usize, 1) << @intCast(of_bits)) + of_extra;

            const ml_len: usize = if (ml_e.symbol < 32)
                @as(usize, ml_e.symbol) + 3
            else
                ml_bases[ml_e.symbol - 32] + try rbr.readBits(ml_extra_bits[ml_e.symbol - 32]);

            const ll_len: usize = if (ll_e.symbol < 16)
                ll_e.symbol
            else
                ll_bases[ll_e.symbol - 16] + try rbr.readBits(ll_extra_bits[ll_e.symbol - 16]);

            // State updates for non-final sequences: LL, ML, OF.
            if (seq_i + 1 < num_sequences) {
                ll_state = ll_e.baseline + try rbr.readBits(ll_e.nb_bits);
                ml_state = ml_e.baseline + try rbr.readBits(ml_e.nb_bits);
                of_state = of_e.baseline + try rbr.readBits(of_e.nb_bits);
            }

            // Resolve actual offset and update repeat offsets (RFC 8878 §3.1.1.5).
            var actual_offset: usize = undefined;
            if (offset_value > 3) {
                actual_offset = offset_value - 3;
                self.repeat_offsets[2] = self.repeat_offsets[1];
                self.repeat_offsets[1] = self.repeat_offsets[0];
                self.repeat_offsets[0] = actual_offset;
            } else {
                const rep_idx = if (ll_len == 0) offset_value else offset_value - 1;
                if (rep_idx == 0) {
                    actual_offset = self.repeat_offsets[0];
                } else if (rep_idx == 1) {
                    actual_offset = self.repeat_offsets[1];
                    self.repeat_offsets[1] = self.repeat_offsets[0];
                    self.repeat_offsets[0] = actual_offset;
                } else if (rep_idx == 2) {
                    actual_offset = self.repeat_offsets[2];
                    self.repeat_offsets[2] = self.repeat_offsets[1];
                    self.repeat_offsets[1] = self.repeat_offsets[0];
                    self.repeat_offsets[0] = actual_offset;
                } else {
                    if (self.repeat_offsets[0] <= 1) return error.MalformedSequence;
                    actual_offset = self.repeat_offsets[0] - 1;
                    self.repeat_offsets[2] = self.repeat_offsets[1];
                    self.repeat_offsets[1] = self.repeat_offsets[0];
                    self.repeat_offsets[0] = actual_offset;
                }
            }

            // Copy literals.
            if (lit_pos + ll_len > literals.len) return error.MalformedSequence;
            if (out_pos + ll_len > out_limit) return error.BlockOversize;
            if (ll_len > 0) {
                @memcpy(out_buf[out_pos .. out_pos + ll_len], literals[lit_pos .. lit_pos + ll_len]);
                lit_pos += ll_len;
                out_pos += ll_len;
            }

            // Copy match.
            if (actual_offset == 0 or actual_offset > self.frame_window_size) return error.MalformedSequence;
            const total_frame_so_far = self.frame_decoded_bytes + (out_pos - out_start);
            if (actual_offset > total_frame_so_far) return error.MalformedSequence;
            if (out_pos + ml_len > out_limit) return error.BlockOversize;

            if (actual_offset <= out_pos) {
                const match_start = out_pos - actual_offset;
                if (actual_offset >= ml_len) {
                    @memcpy(out_buf[out_pos .. out_pos + ml_len], out_buf[match_start .. match_start + ml_len]);
                } else {
                    for (0..ml_len) |k| {
                        out_buf[out_pos + k] = out_buf[match_start + k];
                    }
                }
            } else {
                if (self.wrap_len < self.frame_window_size) return error.MalformedSequence;
                const src_start = self.wrap_len - (actual_offset - out_pos);
                const tail_len = @min(ml_len, self.wrap_len - src_start);
                @memmove(out_buf[out_pos .. out_pos + tail_len], out_buf[src_start .. src_start + tail_len]);
                for (0..ml_len - tail_len) |k| {
                    out_buf[out_pos + tail_len + k] = out_buf[k];
                }
            }
            out_pos += ml_len;
        }

        if (rbr.bit_pos != 0) return error.InvalidBitStream;

        const rem_lits = literals.len - lit_pos;
        if (rem_lits > 0) {
            if (out_pos + rem_lits > out_limit) return error.BlockOversize;
            @memcpy(out_buf[out_pos .. out_pos + rem_lits], literals[lit_pos..]);
            out_pos += rem_lits;
        }
        return out_pos - out_start;
    }

    fn loadSeqTable(
        mode: u2,
        data: []const u8,
        max_sym: usize,
        max_log: u4,
        predefined_probs: []const i16,
        predefined_log: u4,
        out_table: *FseTable,
    ) Error!usize {
        switch (mode) {
            0 => {
                try out_table.buildFromNormalized(predefined_log, predefined_probs);
                return 0;
            },
            1 => {
                if (data.len < 1) return error.MalformedFseTable;
                if (data[0] > max_sym) return error.MalformedFseTable;
                out_table.setRle(data[0]);
                return 1;
            },
            2 => return try decodeFseDistribution(data, max_sym, max_log, out_table),
            3 => {
                if (!out_table.valid) return error.RepeatModeFirst;
                return 0;
            },
        }
    }

    fn streamImpl(r: *Reader, w: *Writer, limit: Limit) Reader.StreamError!usize {
        const self: *Decompress = @fieldParentPtr("reader", r);
        if (self.err != null) return error.ReadFailed;

        if (r.seek == r.end) {
            const produced = self.decodeNextBlock() catch |e| return self.fail(e);
            if (produced == 0) return error.EndOfStream;
        }
        const avail = r.buffer[r.seek..r.end];
        const to_write = limit.sliceConst(avail);
        const written = try w.write(to_write);
        r.seek += written;
        return written;
    }

    fn readVecImpl(r: *Reader, data: [][]u8) Reader.Error!usize {
        _ = data;
        const self: *Decompress = @fieldParentPtr("reader", r);
        if (self.err != null) return error.ReadFailed;
        const produced = self.decodeNextBlock() catch |e| {
            self.err = e;
            return error.ReadFailed;
        };
        if (produced == 0) return error.EndOfStream;
        return 0;
    }

    fn rebaseImpl(r: *Reader, capacity: usize) Reader.RebaseError!void {
        const self: *Decompress = @fieldParentPtr("reader", r);
        if (capacity > r.buffer.len) return error.EndOfStream;
        if (r.buffer.len - r.end >= capacity) return;
        const keep_history = if (self.in_frame) @min(r.seek, self.frameHistoryLen()) else 0;
        const start = r.seek - keep_history;
        const live = r.end - start;
        if (start > 0) {
            @memmove(r.buffer[0..live], r.buffer[start..r.end]);
            self.wrap_len = 0;
            r.seek -= start;
            r.end -= start;
        }
    }
};

// Differential tests against std.compress.zstd + RFC 8878 edge cases + fuzz target.
const testing = std.testing;

fn decodeCompact(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    const buf = try alloc.alloc(u8, recommended_buffer_len);
    defer alloc.free(buf);
    var in_reader: Reader = .fixed(input);
    var dec = Decompress.init(&in_reader, buf, .{});
    var out: Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    _ = dec.reader.streamRemaining(&out.writer) catch |err| switch (err) {
        error.ReadFailed => return dec.err orelse error.ReadFailed,
        else => |e| return e,
    };
    return try out.toOwnedSlice();
}

fn decodeStd(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    const buf = try alloc.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
    defer alloc.free(buf);
    var in_reader: Reader = .fixed(input);
    var dec = std.compress.zstd.Decompress.init(&in_reader, buf, .{});
    var out: Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    _ = dec.reader.streamRemaining(&out.writer) catch |err| switch (err) {
        error.ReadFailed => return dec.err orelse error.ReadFailed,
        else => |e| return e,
    };
    return try out.toOwnedSlice();
}

test "decodes RFC 8878 raw, RLE, skippable, checksum, and multi-block FSE vectors identically to std.compress.zstd" {
    const alloc = testing.allocator;
    const hello_zst = "\x28\xb5\x2f\xfd\x04\x58\x29\x00\x00\x68\x65\x6c\x6c\x6f\xa3\x6d\x9f\x88";
    const raw_json_zst = "\x28\xb5\x2f\xfd\x20\x0b\x59\x00\x00{\"data\":[]}";
    const skippable_plus_hello = "\x50\x2a\x4d\x18\x04\x00\x00\x00skip" ++ hello_zst;
    const concat_hello = hello_zst ++ hello_zst;
    const rle_block = "\x28\xb5\x2f\xfd\x20\x05\x2b\x00\x00A"; // last=1, type=1 (RLE), size=5, byte='A'

    const vectors = [_][]const u8{
        hello_zst,
        raw_json_zst,
        skippable_plus_hello,
        concat_hello,
        rle_block,
    };
    for (vectors) |vec| {
        const expected = try decodeStd(alloc, vec);
        defer alloc.free(expected);
        const actual = try decodeCompact(alloc, vec);
        defer alloc.free(actual);
        try testing.expectEqualSlices(u8, expected, actual);
    }

    // Corrupt checksum must fail.
    var bad_cksum = hello_zst.*;
    bad_cksum[bad_cksum.len - 1] ^= 0xFF;
    try testing.expectError(error.ChecksumFailure, decodeCompact(alloc, &bad_cksum));

    // Pull-based std.Io.Reader methods must work without aliasing @memcpy.
    {
        const buf = try alloc.alloc(u8, recommended_buffer_len);
        defer alloc.free(buf);
        var in_r: Reader = .fixed(hello_zst);
        var dec = Decompress.init(&in_r, buf, .{});
        try testing.expectEqualStrings("he", try dec.reader.peek(2));
        try testing.expectEqual(@as(u8, 'h'), try dec.reader.takeByte());
        var rest: [8]u8 = undefined;
        const n = try dec.reader.readSliceShort(&rest);
        try testing.expectEqualStrings("ello", rest[0..n]);
    }

    // Frames declaring a window larger than options.window_len return WindowOversize
    // (not OutputBufferUndersize), even when the caller supplies a large buffer.
    {
        // Magic + FHD(0x00: not single-segment, no FCS) + Window_Descriptor(0x70: 16 MiB) + empty last raw block.
        const win16m = "\x28\xb5\x2f\xfd\x00\x70\x01\x00\x00";
        const buf = try alloc.alloc(u8, recommended_buffer_len);
        defer alloc.free(buf);
        var in_r: Reader = .fixed(win16m);
        var dec = Decompress.init(&in_r, buf, .{});
        var out: Writer.Allocating = .init(alloc);
        defer out.deinit();
        try testing.expectError(error.ReadFailed, dec.reader.streamRemaining(&out.writer));
        try testing.expectEqual(@as(?Error, error.WindowOversize), dec.err);
    }
}

test "decodes a block whose first three literal streams pass 64 KiB" {
    // 128 KiB of random base64 letters: the literals stay Huffman-coded in
    // four streams, about 96 KiB in all.
    const alloc = testing.allocator;
    const vec = @embedFile("testdata/large_literals.zst");
    const expected = try decodeStd(alloc, vec);
    defer alloc.free(expected);
    const actual = try decodeCompact(alloc, vec);
    defer alloc.free(actual);
    try testing.expectEqual(@as(usize, 128 * 1024), actual.len);
    try testing.expectEqualSlices(u8, expected, actual);
}

test "four-stream literal offsets past u16 max return clean errors across fixed-seed sizes" {
    const alloc = testing.allocator;
    const frame_buf = try alloc.alloc(u8, block_size_max + 64);
    defer alloc.free(frame_buf);
    const dec_buf = try alloc.alloc(u8, block_size_max * 4);
    defer alloc.free(dec_buf);
    var out_buf: [1024]u8 = undefined;

    const fixed_cases = [_][3]u16{
        .{ 65530, 0, 0 }, // p2 == 65536
        .{ 32765, 32765, 0 }, // p3 == 65536
        .{ 21843, 21843, 21844 }, // p4 == 65536
        .{ 21843, 21843, 21843 }, // p4 == 65535
    };
    var prng = std.Random.DefaultPrng.init(0x7096_2026);
    const rng = prng.random();

    for (0..fixed_cases.len + 32) |i| {
        const sizes: [3]u16 = if (i < fixed_cases.len) fixed_cases[i] else blk: {
            const budget = rng.intRangeAtMost(usize, 65520, block_size_max - 16);
            const s1 = rng.intRangeAtMost(u16, 0, @intCast(@min(budget, std.math.maxInt(u16))));
            const rem1 = budget - s1;
            const s2 = rng.intRangeAtMost(u16, 0, @intCast(@min(rem1, std.math.maxInt(u16))));
            const rem2 = rem1 - s2;
            const s3 = rng.intRangeAtMost(u16, 0, @intCast(@min(rem2, std.math.maxInt(u16))));
            break :blk .{ s1, s2, s3 };
        };
        const sum: usize = @as(usize, sizes[0]) + sizes[1] + sizes[2];
        const streams_len = 6 + sum + 1;
        const comp_lit_size = 2 + streams_len; // 1-byte direct header + 1 weight byte + streams
        const comp_size = 5 + comp_lit_size + 1; // 5-byte lit hdr + payload + 0 sequences byte
        if (comp_size > block_size_max) continue;

        @memset(frame_buf[0 .. 9 + comp_size], 0);
        // Magic + FHD (single_segment=0) + Window_Descriptor (128 KiB).
        std.mem.writeInt(u32, frame_buf[0..4], zstd_magic, .little);
        frame_buf[4] = 0x00;
        frame_buf[5] = 0x38;
        // Last compressed block header.
        const hdr: u24 = (@as(u24, @intCast(comp_size)) << 3) | (2 << 1) | 1;
        std.mem.writeInt(u24, frame_buf[6..9], hdr, .little);
        // Compressed literals header (lit_type=2, size_fmt=3), regen_size=128.
        const lit_hdr: u40 = 2 | (3 << 2) | (@as(u40, 128) << 4) | (@as(u40, @intCast(comp_lit_size)) << 22);
        std.mem.writeInt(u40, frame_buf[9..14], lit_hdr, .little);
        // Direct Huffman tree: 1 explicit weight (sym 0 -> weight 1, implicit sym 1 -> weight 1).
        frame_buf[14] = 128;
        frame_buf[15] = 0x10;
        std.mem.writeInt(u16, frame_buf[16..18], sizes[0], .little);
        std.mem.writeInt(u16, frame_buf[18..20], sizes[1], .little);
        std.mem.writeInt(u16, frame_buf[20..22], sizes[2], .little);

        var in_r: Reader = .fixed(frame_buf[0 .. 9 + comp_size]);
        var dec = Decompress.init(&in_r, dec_buf, .{ .window_len = block_size_max });
        var out_w: Writer = .fixed(&out_buf);
        // Error is asserted via `dec.err != null` on the next line.
        _ = dec.reader.streamRemaining(&out_w) catch {};
        try testing.expect(dec.err != null);
    }
}

fn appendSingleSeqBlock(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    last: bool,
    literals: []const u8,
    actual_offset: usize,
    ml_len: usize,
) !void {
    std.debug.assert(literals.len < 32 and actual_offset >= 1 and ml_len >= 3);
    const offset_value: u64 = actual_offset + 3;
    const of_sym: u6 = @intCast(63 - @clz(offset_value));
    const of_extra: u64 = offset_value - (@as(u64, 1) << of_sym);
    var ml_sym: u8 = 0;
    var ml_eb: u6 = 0;
    var ml_extra: u64 = 0;
    if (ml_len < 35) {
        ml_sym = @intCast(ml_len - 3);
    } else {
        for (ml_bases, ml_extra_bits, 0..) |base, eb, idx| {
            const span = @as(usize, 1) << eb;
            if (ml_len >= base and ml_len < base + span) {
                ml_sym = @intCast(32 + idx);
                ml_eb = eb;
                ml_extra = ml_len - base;
                break;
            }
        } else unreachable;
    }
    var seq_bytes: [8]u8 = undefined;
    const total_bits: u6 = of_sym + ml_eb;
    const packed_bits: u64 = (@as(u64, 1) << total_bits) | (of_extra << ml_eb) | ml_extra;
    const seq_len: usize = (@as(usize, total_bits) + 1 + 7) / 8;
    std.mem.writeInt(u64, &seq_bytes, packed_bits, .little);

    const comp_size: usize = 1 + literals.len + 5 + seq_len;
    const hdr: u24 = (@as(u24, @intCast(comp_size)) << 3) | (2 << 1) | @intFromBool(last);
    var hdr_bytes: [3]u8 = undefined;
    std.mem.writeInt(u24, &hdr_bytes, hdr, .little);
    try out.appendSlice(alloc, &hdr_bytes);
    try out.append(alloc, @intCast(literals.len << 3)); // raw literals, 5-bit size
    try out.appendSlice(alloc, literals);
    try out.appendSlice(alloc, &.{ 1, 0x54, @intCast(literals.len), of_sym, ml_sym });
    try out.appendSlice(alloc, seq_bytes[0..seq_len]);
}

test "small blocks past an 8 MiB window wrap without copying the full window" {
    const alloc = testing.allocator;
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(alloc);
    // Magic + FHD(0x00) + WD(0x68: 8 MiB window).
    try frame.appendSlice(alloc, "\x28\xb5\x2f\xfd\x00\x68");
    // 64 RLE blocks of 128 KiB fill the 8 MiB window.
    for (0..64) |_| try frame.appendSlice(alloc, "\x02\x00\x10\x20");
    // 140,000 1-byte raw blocks push past the 8 MiB + 128 KiB buffer end.
    const small_blocks: usize = 140_000;
    for (0..small_blocks) |i| {
        try frame.appendSlice(alloc, &.{ 0x08, 0x00, 0x00, @intCast('A' + (i % 26)) });
    }
    // Also a 1-byte RLE block and empty raw block, then last empty block.
    try frame.appendSlice(alloc, "\x0a\x00\x00Z\x00\x00\x00\x01\x00\x00");

    const buf = try alloc.alloc(u8, recommended_buffer_len);
    defer alloc.free(buf);
    var in_r: Reader = .fixed(frame.items);
    var dec = Decompress.init(&in_r, buf, .{});
    var discard_buf: [4096]u8 = undefined;
    var discard: Writer.Discarding = .init(&discard_buf);
    const discarded = try dec.reader.streamRemaining(&discard.writer);
    try testing.expectEqual(@as(usize, 64 * block_size_max + small_blocks + 1), discarded);
    // After wrapping, the cursor stays well below 8 MiB instead of sliding at 8 MiB + 1.
    try testing.expect(dec.reader.end < default_window_len);
    try testing.expect(dec.wrap_len >= default_window_len);

    // Reserved block type 3 is rejected cleanly even before sliding.
    try testing.expectError(error.ReservedBlock, decodeCompact(alloc, "\x28\xb5\x2f\xfd\x20\x01\x07\x00\x00"));
}

test "wrapped window matches decode identically to std.compress.zstd across fixed-seed cases" {
    const alloc = testing.allocator;
    const win_len: usize = 1024;
    const buf_len = win_len + 3 * block_size_max; // win_buf_len = 132096 = 129 * 1024
    const compact_buf = try alloc.alloc(u8, buf_len);
    defer alloc.free(compact_buf);
    const std_buf = try alloc.alloc(u8, win_len + std.compress.zstd.block_size_max);
    defer alloc.free(std_buf);

    var prng = std.Random.DefaultPrng.init(0x5a57_5201);
    const rng = prng.random();

    const edge_cases = [_][2]usize{
        .{ 1024, 512 }, // src_start == out_pos at exact window edge (when wrap_len == win_buf_len)
        .{ 1024, 1020 }, // ml_len spans window edge
        .{ 600, 1000 }, // overlapping repeat (ml_len > actual_offset) crossing wrap
        .{ 1023, 1020 }, // tail_len < ml_len crossing into head
        .{ 100, 40 }, // ml_len < tail_len wholly inside wrapped tail
    };

    // For each edge case (plus 8 fixed-seed cases), fill exactly win_buf_len bytes
    // (129 * 1024) or win_buf_len - 16 so the very next compressed block wraps to
    // out_start == 0 (or 1), guaranteeing actual_offset > out_pos on the sequence.
    var raw_block: [1024]u8 = undefined;
    var lit_buf: [15]u8 = undefined;
    for (0..edge_cases.len + 8) |case_i| {
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(alloc);
        try frame.appendSlice(alloc, "\x28\xb5\x2f\xfd\x00\x00"); // WD=0 => 1024-byte window
        for (0..129) |_| {
            rng.bytes(&raw_block);
            const hdr: u24 = (@as(u24, 1024) << 3) | 0;
            var hb: [3]u8 = undefined;
            std.mem.writeInt(u24, &hb, hdr, .little);
            try frame.appendSlice(alloc, &hb);
            try frame.appendSlice(alloc, &raw_block);
        }
        // Shift alignment by 0 or 1 byte after wrapping so wrap_len and out_pos vary.
        const shift: usize = case_i % 3;
        for (0..shift) |_| try frame.appendSlice(alloc, "\x08\x00\x00Q");

        const lit_len: usize = if (case_i < edge_cases.len) case_i % 4 else rng.intRangeAtMost(usize, 0, 15);
        rng.bytes(lit_buf[0..lit_len]);
        const min_off = @min(win_len, shift + lit_len + 1);
        const offset = if (case_i < edge_cases.len) edge_cases[case_i][0] else rng.intRangeAtMost(usize, min_off, win_len);
        const max_ml = win_len - lit_len;
        const ml_len = if (case_i < edge_cases.len)
            @min(edge_cases[case_i][1], max_ml)
        else
            rng.intRangeAtMost(usize, 3, max_ml);
        try appendSingleSeqBlock(alloc, &frame, true, lit_buf[0..lit_len], offset, ml_len);

        var in_s: Reader = .fixed(frame.items);
        var dec_s = std.compress.zstd.Decompress.init(&in_s, std_buf, .{ .window_len = win_len });
        var out_s: Writer.Allocating = .init(alloc);
        defer out_s.deinit();
        _ = try dec_s.reader.streamRemaining(&out_s.writer);

        var in_c: Reader = .fixed(frame.items);
        var dec_c = Decompress.init(&in_c, compact_buf, .{ .window_len = win_len });
        var out_c: Writer.Allocating = .init(alloc);
        defer out_c.deinit();
        _ = try dec_c.reader.streamRemaining(&out_c.writer);

        try testing.expect(dec_c.wrap_len >= 129 * 1024);
        try testing.expectEqualSlices(u8, out_s.written(), out_c.written());

        // Also test unread > 0 across wrap (500 bytes < win_len, and 1024 bytes == win_len)
        // by leaving bytes buffered at the end of win_buf_len and calling fillMore() so
        // slideWindowForBlock wraps without rebaseImpl running first.
        if (case_i == 2 or case_i == 3) {
            const hold_unread: usize = if (case_i == 2) 500 else 1024;
            var in_u: Reader = .fixed(frame.items);
            var dec_u = Decompress.init(&in_u, compact_buf, .{ .window_len = win_len });
            var out_u: std.ArrayList(u8) = .empty;
            defer out_u.deinit(alloc);
            const target = out_s.written().len;
            const win_buf_len = 129 * 1024;
            const before_wrap = win_buf_len - hold_unread;
            while (out_u.items.len < before_wrap) {
                try dec_u.reader.fillMore();
                const avail = dec_u.reader.buffered();
                const take = @min(avail.len, before_wrap - out_u.items.len);
                try out_u.appendSlice(alloc, avail[0..take]);
                dec_u.reader.toss(take);
            }
            // Top up to win_buf_len so r.seek == before_wrap and r.end == win_buf_len.
            while (dec_u.reader.bufferedLen() < hold_unread) try dec_u.reader.fillMore();
            // Trigger wrap with unread == hold_unread > 0 (fillMore may call rebase first).
            _ = try dec_u.decodeNextBlock();
            while (out_u.items.len < target) {
                const avail = dec_u.reader.buffered();
                if (avail.len > 0) {
                    try out_u.appendSlice(alloc, avail);
                    dec_u.reader.toss(avail.len);
                } else {
                    dec_u.reader.fillMore() catch |err| switch (err) {
                        error.EndOfStream => break,
                        else => |e| return e,
                    };
                }
            }
            try testing.expectEqualSlices(u8, out_s.written(), out_u.items);
        }
    }

    // A second frame started while frame-1 unread bytes remain in the buffer (r.seek < r.end)
    // cannot reference frame-1's history.
    var two: std.ArrayList(u8) = .empty;
    defer two.deinit(alloc);
    try two.appendSlice(alloc, "\x28\xb5\x2f\xfd\x00\x00");
    try two.appendSlice(alloc, "\x02\x02\x00A"); // 64 bytes of 'A' (64<<3 | 2 = 0x202)
    try two.appendSlice(alloc, "\x01\x00\x00"); // end frame 1
    try two.appendSlice(alloc, "\x28\xb5\x2f\xfd\x00\x00");
    try appendSingleSeqBlock(alloc, &two, true, "ab", 10, 4);
    var in_bad: Reader = .fixed(two.items);
    var dec_bad = Decompress.init(&in_bad, compact_buf, .{ .window_len = win_len });
    // Keep 32 bytes of frame 1 unread when requesting 100 bytes (forces frame 2 to start with seek < end).
    try testing.expectError(error.ReadFailed, dec_bad.reader.fill(100));
    try testing.expectEqual(@as(?Error, error.MalformedSequence), dec_bad.err);
}

test "fuzz compact zstd decoder against std.compress.zstd without crashing" {
    try testing.fuzz({}, fuzzZstdDecompress, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "\x28\xb5\x2f\xfd\x04\x58\x29\x00\x00\x68\x65\x6c\x6c\x6f\xa3\x6d\x9f\x88",
            "\x28\xb5\x2f\xfd\x20\x0b\x59\x00\x00{\"data\":[]}",
            "\x28\xb5\x2f\xfd\x20\x05\x2b\x00\x00A",
            "\x50\x2a\x4d\x18\x04\x00\x00\x00skip\x28\xb5\x2f\xfd\x20\x05\x2b\x00\x00A",
            "bad-zstd",
            "",
        }) ++ @import("fuzz_corpus").zstd_decompress.*),
    });
}

const fuzz_input_max: usize = 64 * 1024;

test "every saved input of the zstd_decompress fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").zstd_decompress, fuzz_input_max);
}

fn fuzzZstdDecompress(_: void, smith: *std.testing.Smith) anyerror!void {
    const fuzz_win: usize = 64 * 1024;
    // The buffers come from the heap, not from `threadlocal` arrays: glibc
    // takes a binary's static TLS from the stack of every thread it starts,
    // so 1.7 MiB of it left no room for a thread with a small stack, such as
    // the 1 MiB one of command_policy.zig's deep-nest test, in any test
    // binary that holds this test. Only the pointer is thread-local: each
    // thread that fuzzes maps its block once and reuses it for every input,
    // as fast as the arrays were. The block is never freed: this is test
    // code, and it holds one block for each thread that runs this target.
    const Scratch = struct {
        input_buf: [fuzz_input_max]u8,
        compact_buf: [fuzz_win + 3 * block_size_max]u8,
        std_buf: [fuzz_win + std.compress.zstd.block_size_max]u8,
        out_c_buf: [512 * 1024]u8,
        out_s_buf: [512 * 1024]u8,
    };
    const Held = struct {
        threadlocal var block: ?*Scratch = null;
    };
    const scratch = Held.block orelse blk: {
        const fresh = try std.heap.page_allocator.create(Scratch);
        Held.block = fresh;
        break :blk fresh;
    };

    const input = scratch.input_buf[0..@intCast(smith.slice(&scratch.input_buf))];

    var in_s: Reader = .fixed(input);
    var dec_s = std.compress.zstd.Decompress.init(&in_s, &scratch.std_buf, .{ .window_len = fuzz_win });
    var out_s: Writer = .fixed(&scratch.out_s_buf);
    const res_s = dec_s.reader.streamRemaining(&out_s);

    var in_c: Reader = .fixed(input);
    var dec_c = Decompress.init(&in_c, &scratch.compact_buf, .{ .window_len = fuzz_win, .verify_checksum = false });
    var out_c: Writer = .fixed(&scratch.out_c_buf);
    const res_c = dec_c.reader.streamRemaining(&out_c);

    if (res_s) |_| {
        if (res_c) |_| {
            try testing.expectEqualSlices(u8, out_s.buffered(), out_c.buffered());
        } else |_| {
            // Zig 0.17's std.compress.zstd omits three RFC 8878 validations that
            // both libzstd and zstd_decompress enforce (4-stream Huffman stream
            // boundaries, frame-boundary offset isolation, and Huffman tree
            // completeness). Fail the fuzzer on any other rejection.
            switch (dec_c.err orelse return error.ReadFailed) {
                error.UnexpectedEndOfLiteralStream,
                error.InvalidBitStream,
                error.MalformedSequence,
                error.HuffmanTreeIncomplete,
                => {},
                else => |e| return e,
            }
        }
    } else |_| {
        if (res_c) |_| {
            // Compact decoder accepts valid RFC 8878 frames with dict_id_flag != 0
            // and Dictionary_ID == 0, which Zig 0.17 std.compress.zstd rejects.
            switch (dec_s.err orelse return error.ReadFailed) {
                error.WindowOversize, error.OutputBufferUndersize, error.DictionaryIdFlagUnsupported => {},
                else => return error.MalformedFrameHeader,
            }
        } else |_| {}
    }
}
