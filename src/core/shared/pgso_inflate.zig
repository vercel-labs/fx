const std = @import("std");
const builtin = @import("builtin");
const flate = std.compress.flate;
const zstd_decompress = @import("zstd_decompress.zig");

const Codec = enum { flate, zstd };

const PostInflateFn = *const fn (
    dst_ptr: [*]u8,
    dst_len: usize,
    ctx: ?*const anyopaque,
) callconv(.c) void;

/// Inflates raw-deflate `src[0..src_len]` into `dst[0..dst_len]` at most once,
/// thread-safely, synchronized by `state_ptr` (0 = uninitialized,
/// 1 = inflating, 2 = ready).
///
/// Called only from PGSO-generated cold accessors (`pgso.error_name`).
/// Never called on hot or startup paths.
pub export fn __pgso_inflate_once(
    state_ptr: *u8,
    dst_ptr: [*]u8,
    dst_len: usize,
    src_ptr: [*]const u8,
    src_len: usize,
) callconv(.c) void {
    @branchHint(.cold);
    inflateOnceImpl(.flate, false, state_ptr, dst_ptr, dst_len, 0, src_ptr, src_len, null, null);
}

/// Inflates raw-deflate `src[0..src_len]` into page-aligned `dst[0..dst_len]`
/// at most once, runs optional `post_fn(dst_ptr, dst_len, post_ctx)` while the
/// buffer is still writable (for example pointer-table rebasing), marks
/// `dst[0..map_len]` read-only with `mprotect` when page-aligned, and then
/// publishes `state = 2`.
///
/// Called only from PGSO-generated cold-rodata guards. Never called on hot,
/// startup, benchmark, crash, panic, signal, or post-fork paths.
pub export fn __pgso_inflate_once_ro(
    state_ptr: *u8,
    dst_ptr: [*]u8,
    dst_len: usize,
    map_len: usize,
    src_ptr: [*]const u8,
    src_len: usize,
    post_fn: ?PostInflateFn,
    post_ctx: ?*const anyopaque,
) callconv(.c) void {
    @branchHint(.cold);
    inflateOnceImpl(.flate, true, state_ptr, dst_ptr, dst_len, map_len, src_ptr, src_len, post_fn, post_ctx);
}

/// Decompresses a single-segment RFC 8878 Zstandard frame `src[0..src_len]`
/// (whose `window_size` equals `dst_len`, such as from `compression.zstd` or
/// `zstd --stream-size=N --no-check`) into page-aligned `dst[0..dst_len]` at
/// most once using a transient page-allocated scratch buffer, runs optional
/// `post_fn(dst_ptr, dst_len, post_ctx)` while writable, marks `dst[0..map_len]`
/// read-only with `mprotect` when page-aligned, and then publishes `state = 2`.
///
/// Called only from PGSO-generated cold-rodata guards. Never called on hot,
/// startup, benchmark, crash, panic, signal, or post-fork paths.
pub export fn __pgso_zstd_once_ro(
    state_ptr: *u8,
    dst_ptr: [*]u8,
    dst_len: usize,
    map_len: usize,
    src_ptr: [*]const u8,
    src_len: usize,
    post_fn: ?PostInflateFn,
    post_ctx: ?*const anyopaque,
) callconv(.c) void {
    @branchHint(.cold);
    inflateOnceImpl(.zstd, true, state_ptr, dst_ptr, dst_len, map_len, src_ptr, src_len, post_fn, post_ctx);
}

const RelocError = error{CorruptReloc};

fn readUlebChecked(buf: []const u8, pos: *usize) RelocError!usize {
    var result: usize = 0;
    var shift: u7 = 0;
    while (true) {
        if (pos.* >= buf.len) return error.CorruptReloc;
        const byte = buf[pos.*];
        pos.* += 1;
        const low: usize = byte & 0x7f;
        if (shift >= @bitSizeOf(usize)) return error.CorruptReloc;
        if (shift == @bitSizeOf(usize) - 1 and low > 1) return error.CorruptReloc;
        result |= low << @intCast(shift);
        if ((byte & 0x80) == 0) return result;
        shift += 7;
    }
}

fn readSlebChecked(buf: []const u8, pos: *usize) RelocError!isize {
    var result: usize = 0;
    var shift: u7 = 0;
    while (true) {
        if (pos.* >= buf.len) return error.CorruptReloc;
        const byte = buf[pos.*];
        pos.* += 1;
        const low: usize = byte & 0x7f;
        if (shift >= @bitSizeOf(usize)) return error.CorruptReloc;
        result |= low << @intCast(shift);
        shift += 7;
        if ((byte & 0x80) == 0) {
            if (shift < @bitSizeOf(usize) and (byte & 0x40) != 0) {
                result |= (~@as(usize, 0)) << @intCast(shift);
            }
            return @bitCast(result);
        }
    }
}

/// Decodes the tail relocation stream in `dst_ptr[data_len..dst_len]` and writes
/// resolved 64-bit data pointers into `dst_ptr[0..data_len]`, then zeroes the
/// tail bytes. `ctx` points to `{ data_len: u32, base_count: u32, bases: [base_count]i32 }`
/// where each `bases[i]` is a PC-relative `i32` offset from `&bases[i]` to a
/// data symbol. Rejects any out-of-bounds or truncated encoding before writing.
fn patchPtrsChecked(
    dst_ptr: [*]u8,
    dst_len: usize,
    ctx: ?*const anyopaque,
) RelocError!void {
    const raw_ctx: [*]const u32 = @ptrCast(@alignCast(ctx orelse return error.CorruptReloc));
    const data_len: usize = raw_ctx[0];
    const base_count: usize = raw_ctx[1];
    if (data_len > dst_len) return error.CorruptReloc;
    const bases: [*]const i32 = @ptrCast(raw_ctx + 2);
    const stream = dst_ptr[data_len..dst_len];
    var pos: usize = 0;
    const count = try readUlebChecked(stream, &pos);
    var slot_qword: usize = 0;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const delta = try readUlebChecked(stream, &pos);
        slot_qword = std.math.add(usize, slot_qword, delta) catch return error.CorruptReloc;
        const base_idx = try readUlebChecked(stream, &pos);
        const addend = try readSlebChecked(stream, &pos);
        if (base_idx >= base_count) return error.CorruptReloc;
        const slot_off = std.math.mul(usize, slot_qword, 8) catch return error.CorruptReloc;
        if (data_len < 8 or slot_off > data_len - 8) return error.CorruptReloc;
        const entry_addr = @intFromPtr(&bases[base_idx]);
        const target_addr = entry_addr +% @as(usize, @bitCast(@as(isize, bases[base_idx]))) +% @as(usize, @bitCast(addend));
        std.mem.writeInt(u64, dst_ptr[slot_off..][0..8], @intCast(target_addr), .little);
    }
    if (pos != stream.len) return error.CorruptReloc;
    @memset(dst_ptr[data_len..dst_len], 0);
}

/// Post-inflate hook for PGSO chunks containing cold data-pointer tables.
/// Runs inside `__pgso_inflate_once_ro` while the chunk is still writable,
/// strictly before `mprotect(PROT_READ)` and before `state = 2` is published.
pub export fn __pgso_patch_ptrs(
    dst_ptr: [*]u8,
    dst_len: usize,
    ctx: ?*const anyopaque,
) callconv(.c) void {
    @branchHint(.cold);
    patchPtrsChecked(dst_ptr, dst_len, ctx) catch @trap();
}

const IndexError = error{CorruptIndex};

const CStringIndexCtx = extern struct {
    offsets: [*]u8,
    count: usize,
    elem_size: usize,
};

fn writeOffset(offsets: [*]u8, idx: usize, val: usize, elem_size: usize) IndexError!void {
    const byte_off = std.math.mul(usize, idx, elem_size) catch return error.CorruptIndex;
    const endian = comptime builtin.target.cpu.arch.endian();
    switch (elem_size) {
        2 => {
            if (val > std.math.maxInt(u16)) return error.CorruptIndex;
            std.mem.writeInt(u16, offsets[byte_off..][0..2], @intCast(val), endian);
        },
        4 => {
            if (val > std.math.maxInt(u32)) return error.CorruptIndex;
            std.mem.writeInt(u32, offsets[byte_off..][0..4], @intCast(val), endian);
        },
        else => return error.CorruptIndex,
    }
}

fn indexCStringsChecked(raw: []const u8, ctx_ptr: ?*const anyopaque) IndexError!void {
    const ctx: *const CStringIndexCtx = @ptrCast(@alignCast(ctx_ptr orelse return error.CorruptIndex));
    if (ctx.elem_size != 2 and ctx.elem_size != 4) return error.CorruptIndex;
    try writeOffset(ctx.offsets, 0, 0, ctx.elem_size);
    var found: usize = 0;
    for (raw, 0..) |byte, i| {
        if (byte == 0) {
            if (found >= ctx.count) return error.CorruptIndex;
            found += 1;
            try writeOffset(ctx.offsets, found, i + 1, ctx.elem_size);
        }
    }
    if (found != ctx.count) return error.CorruptIndex;
    if (ctx.count == 0) {
        if (raw.len != 0) return error.CorruptIndex;
    } else if (raw[raw.len - 1] != 0) {
        return error.CorruptIndex;
    }
}

/// Post-inflate hook that rebuilds a `count + 1` offset table of `u16` or `u32`
/// entries by scanning NUL terminators in `raw_ptr[0..raw_len]`. `ctx_ptr`
/// points to `CStringIndexCtx` (`{ offsets: ptr, count: i64, elem_size: i64 }`).
pub export fn __pgso_index_cstrings(
    raw_ptr: [*]const u8,
    raw_len: usize,
    ctx_ptr: ?*anyopaque,
) callconv(.c) void {
    @branchHint(.cold);
    indexCStringsChecked(raw_ptr[0..raw_len], ctx_ptr) catch @trap();
}

inline fn inflateOnceImpl(
    comptime codec: Codec,
    comptime protect_ro: bool,
    state_ptr: *u8,
    dst_ptr: [*]u8,
    dst_len: usize,
    map_len: usize,
    src_ptr: [*]const u8,
    src_len: usize,
    post_fn: ?PostInflateFn,
    post_ctx: ?*const anyopaque,
) void {
    const state: *std.atomic.Value(u8) = @ptrCast(state_ptr);
    while (true) {
        switch (state.load(.acquire)) {
            2 => return,
            1 => std.atomic.spinLoopHint(),
            0 => {
                if (state.cmpxchgStrong(0, 1, .acquire, .acquire) != null) continue;
                switch (comptime codec) {
                    .flate => inflateRaw(dst_ptr[0..dst_len], src_ptr[0..src_len]),
                    .zstd => inflateZstd(dst_ptr[0..dst_len], src_ptr[0..src_len]),
                }
                if (post_fn) |hook| {
                    hook(dst_ptr, dst_len, post_ctx);
                }
                if (comptime protect_ro) {
                    _ = protectReadOnly(dst_ptr, map_len);
                }
                state.store(2, .release);
                return;
            },
            else => @trap(),
        }
    }
}

extern "c" fn mprotect(addr: *anyopaque, len: usize, prot: c_int) c_int;

/// Marks `dst_ptr[0..map_len]` read-only when both start and length align to
/// the runtime OS page size. Returns true when `mprotect` succeeds. If
/// alignment does not match (for example an unexpected larger page size) or
/// `mprotect` fails (for example strict seccomp or VMA limits), returns false
/// and leaves the inflated bytes readable rather than aborting.
fn protectReadOnly(dst_ptr: [*]u8, map_len: usize) bool {
    @branchHint(.cold);
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi or builtin.target.os.tag == .freestanding) {
        return false;
    }
    if (map_len == 0) return false;
    const page_size = std.heap.pageSize();
    if (page_size == 0) return false;
    const addr = @intFromPtr(dst_ptr);
    if (addr % page_size != 0 or map_len % page_size != 0) return false;
    if (comptime builtin.target.os.tag == .linux) {
        const rc = std.os.linux.mprotect(dst_ptr, map_len, .{ .READ = true });
        return std.os.linux.errno(rc) == .SUCCESS;
    }
    const prot_read: c_int = 1;
    return mprotect(@ptrFromInt(addr), map_len, prot_read) == 0;
}

noinline fn inflateRaw(dst: []u8, src: []const u8) void {
    @branchHint(.cold);
    var input = std.Io.Reader.fixed(src);
    var decompress = flate.Decompress.init(&input, .raw, &.{});
    var output = std.Io.Writer.fixed(dst);
    // Use `@trap` rather than `catch unreachable` so a corrupt payload never
    // formats `@errorName` from inside the error-name inflater itself.
    const written = decompress.reader.streamRemaining(&output) catch @trap();
    if (written != dst.len or output.end != dst.len) @trap();
}

const ZstdError = error{CorruptZstd};

fn inflateZstdChecked(dst: []u8, src: []const u8) ZstdError!void {
    if (dst.len == 0 and src.len == 0) return;
    // Require a single-segment RFC 8878 frame with the 4-byte content checksum
    // flag (FHD bit 2) set, since `zstd_decompress` only checks the checksum
    // when the frame header advertises one.
    if (src.len < 9 or (src[4] & 0x20) == 0 or (src[4] & 0x04) == 0) return error.CorruptZstd;
    // `zstd_decompress.Decompress` reserves 2 * block_size_max for block and
    // literal scratch and requires `window_size <= reader.buffer.len - block_size_max`.
    const buf_len = std.math.add(usize, dst.len, 3 * zstd_decompress.block_size_max) catch
        return error.CorruptZstd;
    const buf = std.heap.page_allocator.alloc(u8, buf_len) catch return error.CorruptZstd;
    defer std.heap.page_allocator.free(buf);

    var input = std.Io.Reader.fixed(src);
    var decompress = zstd_decompress.Decompress.init(&input, buf, .{
        .verify_checksum = true,
        .window_len = dst.len,
    });
    var output = std.Io.Writer.fixed(dst);
    const written = decompress.reader.streamRemaining(&output) catch return error.CorruptZstd;
    if (written != dst.len or output.end != dst.len) return error.CorruptZstd;
    if (decompress.err != null or !decompress.eof) return error.CorruptZstd;
    if (input.seek != input.end) return error.CorruptZstd;
}

noinline fn inflateZstd(dst: []u8, src: []const u8) void {
    @branchHint(.cold);
    inflateZstdChecked(dst, src) catch @trap();
}

fn testDeflateRaw(alloc: std.mem.Allocator, plain: []const u8) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(alloc, 1024);
    errdefer out.deinit();
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    const compress = try alloc.create(flate.Compress);
    defer alloc.destroy(compress);
    compress.* = try flate.Compress.init(&out.writer, window, .raw, .level_9);
    try compress.writer.writeAll(plain);
    try compress.finish();
    return out.toOwnedSlice();
}

test "__pgso_inflate_once inflates empty, tiny, and >32KiB raw-deflate blobs once" {
    const alloc = std.testing.allocator;

    const sizes = [_]usize{ 0, 1, 7, 64, 4096, 45_000 };
    for (sizes) |len| {
        const plain = try alloc.alloc(u8, len);
        defer alloc.free(plain);
        for (plain, 0..) |*byte, i| {
            // Mix repeating ASCII error-name-like runs and varied bytes across 32 KiB.
            byte.* = if (i % 19 == 0) 0 else @intCast('A' + ((i * 7 + (i / 257)) % 26));
        }

        const compressed = try testDeflateRaw(alloc, plain);
        defer alloc.free(compressed);

        const dst = try alloc.alloc(u8, len);
        defer alloc.free(dst);
        @memset(dst, 0);

        var state: u8 = 0;
        __pgso_inflate_once(&state, dst.ptr, dst.len, compressed.ptr, compressed.len);
        try std.testing.expectEqual(@as(u8, 2), state);
        try std.testing.expectEqualSlices(u8, plain, dst);

        // Second call must be a no-op even with an empty source slice.
        const empty: [0]u8 = .{};
        __pgso_inflate_once(&state, dst.ptr, dst.len, &empty, 0);
        try std.testing.expectEqual(@as(u8, 2), state);
        try std.testing.expectEqualSlices(u8, plain, dst);
    }
}

test "__pgso_inflate_once is thread-safe under concurrent first callers" {
    const alloc = std.testing.allocator;
    const len: usize = 40_960;
    const plain = try alloc.alloc(u8, len);
    defer alloc.free(plain);
    for (plain, 0..) |*byte, i| {
        byte.* = if (i % 23 == 0) 0 else @intCast('a' + ((i * 13 + (i / 131)) % 26));
    }
    const compressed = try testDeflateRaw(alloc, plain);
    defer alloc.free(compressed);

    const Shared = struct {
        ready: std.atomic.Value(usize),
        go: std.atomic.Value(bool),
        state: u8,
        dst: []u8,
        src: []const u8,
        expected: []const u8,
        mismatches: std.atomic.Value(usize),

        fn worker(shared: *@This()) void {
            _ = shared.ready.fetchAdd(1, .release);
            while (!shared.go.load(.acquire)) std.atomic.spinLoopHint();
            __pgso_inflate_once(&shared.state, shared.dst.ptr, shared.dst.len, shared.src.ptr, shared.src.len);
            if (!std.mem.eql(u8, shared.expected, shared.dst)) {
                _ = shared.mismatches.fetchAdd(1, .monotonic);
            }
        }
    };

    const dst = try alloc.alloc(u8, len);
    defer alloc.free(dst);

    const thread_count = 8;
    for (0..8) |_| {
        @memset(dst, 0);
        var shared: Shared = .{
            .ready = .init(0),
            .go = .init(false),
            .state = 0,
            .dst = dst,
            .src = compressed,
            .expected = plain,
            .mismatches = .init(0),
        };
        var threads: [thread_count]std.Thread = undefined;
        for (&threads) |*t| {
            t.* = try std.Thread.spawn(.{}, Shared.worker, .{&shared});
        }
        while (shared.ready.load(.acquire) < thread_count) std.atomic.spinLoopHint();
        shared.go.store(true, .release);
        for (&threads) |*t| t.join();
        try std.testing.expectEqual(@as(u8, 2), shared.state);
        try std.testing.expectEqual(@as(usize, 0), shared.mismatches.load(.monotonic));
        try std.testing.expectEqualSlices(u8, plain, dst);
    }
}

fn setReadWriteForTest(ptr: [*]u8, len: usize) bool {
    if (comptime builtin.target.os.tag == .linux) {
        const res = std.os.linux.mprotect(ptr, len, .{ .READ = true, .WRITE = true });
        return std.os.linux.errno(res) == .SUCCESS;
    } else {
        const prot_rw: c_int = 1 | 2;
        return mprotect(@ptrCast(ptr), len, prot_rw) == 0;
    }
}

test "__pgso_inflate_once_ro runs post-inflate hook once under 8 threads and marks page read-only" {
    const alloc = std.testing.allocator;
    const page_size = std.heap.pageSize();
    const raw_len: usize = 2048;
    const map_len: usize = std.mem.alignForward(usize, raw_len, page_size);

    const plain = try alloc.alloc(u8, raw_len);
    defer alloc.free(plain);
    for (plain, 0..) |*byte, i| {
        byte.* = if (i % 17 == 0) 0 else @intCast('a' + ((i * 11 + (i / 67)) % 26));
    }
    const compressed = try testDeflateRaw(alloc, plain);
    defer alloc.free(compressed);

    const expected_patched = try alloc.dupe(u8, plain);
    defer alloc.free(expected_patched);
    expected_patched[0] ^= 0x55;
    expected_patched[raw_len - 1] ^= 0xAA;

    const HookCtx = struct {
        calls: std.atomic.Value(usize),

        fn patch(dst: [*]u8, len: usize, raw_ctx: ?*const anyopaque) callconv(.c) void {
            const ctx: *@This() = @ptrCast(@alignCast(@constCast(raw_ctx.?)));
            _ = ctx.calls.fetchAdd(1, .seq_cst);
            dst[0] ^= 0x55;
            dst[len - 1] ^= 0xAA;
        }
    };

    const Shared = struct {
        ready: std.atomic.Value(usize),
        go: std.atomic.Value(bool),
        state: u8,
        dst: [*]u8,
        dst_len: usize,
        map_len: usize,
        src: []const u8,
        expected: []const u8,
        hook_ctx: *HookCtx,
        mismatches: std.atomic.Value(usize),

        fn worker(shared: *@This()) void {
            _ = shared.ready.fetchAdd(1, .release);
            while (!shared.go.load(.acquire)) std.atomic.spinLoopHint();
            __pgso_inflate_once_ro(
                &shared.state,
                shared.dst,
                shared.dst_len,
                shared.map_len,
                shared.src.ptr,
                shared.src.len,
                HookCtx.patch,
                shared.hook_ctx,
            );
            if (!std.mem.eql(u8, shared.expected, shared.dst[0..shared.dst_len])) {
                _ = shared.mismatches.fetchAdd(1, .monotonic);
            }
        }
    };

    // Allocate a dedicated page-aligned mapping so mprotect(PROT_READ) does not
    // touch any other allocation, then restore RW before freeing.
    const mapped = try std.heap.page_allocator.alloc(u8, map_len);
    defer {
        _ = setReadWriteForTest(mapped.ptr, map_len);
        std.heap.page_allocator.free(mapped);
    }
    const dst_ptr: [*]u8 = mapped.ptr;

    const thread_count = 8;
    for (0..6) |_| {
        try std.testing.expect(setReadWriteForTest(dst_ptr, map_len));
        @memset(mapped, 0);
        var hook_ctx: HookCtx = .{ .calls = .init(0) };
        var shared: Shared = .{
            .ready = .init(0),
            .go = .init(false),
            .state = 0,
            .dst = dst_ptr,
            .dst_len = raw_len,
            .map_len = map_len,
            .src = compressed,
            .expected = expected_patched,
            .hook_ctx = &hook_ctx,
            .mismatches = .init(0),
        };
        var threads: [thread_count]std.Thread = undefined;
        for (&threads) |*t| {
            t.* = try std.Thread.spawn(.{}, Shared.worker, .{&shared});
        }
        while (shared.ready.load(.acquire) < thread_count) std.atomic.spinLoopHint();
        shared.go.store(true, .release);
        for (&threads) |*t| t.join();
        try std.testing.expectEqual(@as(u8, 2), shared.state);
        try std.testing.expectEqual(@as(usize, 1), hook_ctx.calls.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 0), shared.mismatches.load(.monotonic));
        try std.testing.expectEqualSlices(u8, expected_patched, dst_ptr[0..raw_len]);
    }
}

test "__pgso_inflate_once_ro degrades safely when buffer is not page-aligned" {
    const alloc = std.testing.allocator;
    const plain = "hello cold rodata fallback";
    const compressed = try testDeflateRaw(alloc, plain);
    defer alloc.free(compressed);

    var storage: [plain.len + 1]u8 = @splat(0);
    const unaligned_ptr: [*]u8 = storage[1..].ptr;
    var state: u8 = 0;
    __pgso_inflate_once_ro(&state, unaligned_ptr, plain.len, plain.len, compressed.ptr, compressed.len, null, null);
    try std.testing.expectEqual(@as(u8, 2), state);
    try std.testing.expectEqualSlices(u8, plain, unaligned_ptr[0..plain.len]);
}

fn appendUlebForTest(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: usize) !void {
    var v = value;
    while (true) {
        const byte: u8 = @intCast(v & 0x7f);
        v >>= 7;
        if (v != 0) {
            try out.append(alloc, byte | 0x80);
        } else {
            try out.append(alloc, byte);
            return;
        }
    }
}

fn appendSlebForTest(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: isize) !void {
    var v = value;
    while (true) {
        const byte: u8 = @intCast(@as(usize, @bitCast(v)) & 0x7f);
        v >>= 7;
        const done = (v == 0 and (byte & 0x40) == 0) or (v == -1 and (byte & 0x40) != 0);
        if (done) {
            try out.append(alloc, byte);
            return;
        }
        try out.append(alloc, byte | 0x80);
    }
}

test "__pgso_patch_ptrs resolves PC-relative base pointers, zeroes tail, and runs before mprotect and ready store" {
    const alloc = std.testing.allocator;
    const page_size = std.heap.pageSize();
    const data_len: usize = 48;

    var target_a: [16]u8 = @splat(0x41);
    var target_b: [16]u8 = @splat(0x42);

    var ctx_buf: [4]u32 align(4) = undefined;
    const bases: [*]i32 = @ptrCast(&ctx_buf[2]);
    const diff_a: isize = @as(isize, @bitCast(@intFromPtr(&target_a) -% @intFromPtr(&bases[0])));
    const diff_b: isize = @as(isize, @bitCast(@intFromPtr(&target_b) -% @intFromPtr(&bases[1])));
    ctx_buf[0] = @intCast(data_len);
    ctx_buf[1] = 2;
    bases[0] = @intCast(diff_a);
    bases[1] = @intCast(diff_b);

    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(alloc);
    // 3 slots: slot 0 -> target_a + 3, slot 16 -> target_b + 0, slot 32 -> target_b - 2
    try appendUlebForTest(&stream, alloc, 3);
    try appendUlebForTest(&stream, alloc, 0);
    try appendUlebForTest(&stream, alloc, 0);
    try appendSlebForTest(&stream, alloc, 3);
    try appendUlebForTest(&stream, alloc, 2);
    try appendUlebForTest(&stream, alloc, 1);
    try appendSlebForTest(&stream, alloc, 0);
    try appendUlebForTest(&stream, alloc, 2);
    try appendUlebForTest(&stream, alloc, 1);
    try appendSlebForTest(&stream, alloc, -2);

    const plain = try alloc.alloc(u8, data_len + stream.items.len);
    defer alloc.free(plain);
    @memset(plain[0..data_len], 0);
    std.mem.writeInt(u64, plain[8..16], 0x1122334455667788, .little);
    @memcpy(plain[data_len..], stream.items);

    const compressed = try testDeflateRaw(alloc, plain);
    defer alloc.free(compressed);

    const map_len = std.mem.alignForward(usize, plain.len, page_size);
    const mapped = try std.heap.page_allocator.alloc(u8, map_len);
    defer {
        _ = setReadWriteForTest(mapped.ptr, map_len);
        std.heap.page_allocator.free(mapped);
    }
    try std.testing.expect(setReadWriteForTest(mapped.ptr, map_len));
    @memset(mapped, 0);

    const OrderCtx = struct {
        state_ptr: *const u8,
        real_ctx: *const anyopaque,
        saw_inflating_state: bool = false,
        wrote_before_mprotect: bool = false,

        fn wrapper(dst: [*]u8, len: usize, raw: ?*const anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw.?)));
            self.saw_inflating_state = (@as(*const std.atomic.Value(u8), @ptrCast(self.state_ptr)).load(.acquire) == 1);
            __pgso_patch_ptrs(dst, len, self.real_ctx);
            self.wrote_before_mprotect = true;
        }
    };

    var state: u8 = 0;
    var order_ctx: OrderCtx = .{ .state_ptr = &state, .real_ctx = @ptrCast(&ctx_buf[0]) };
    __pgso_inflate_once_ro(&state, mapped.ptr, plain.len, map_len, compressed.ptr, compressed.len, OrderCtx.wrapper, &order_ctx);

    try std.testing.expect(order_ctx.saw_inflating_state);
    try std.testing.expect(order_ctx.wrote_before_mprotect);
    try std.testing.expectEqual(@as(u8, 2), state);
    try std.testing.expectEqual(@as(u64, @intFromPtr(&target_a) + 3), std.mem.readInt(u64, mapped[0..8], .little));
    try std.testing.expectEqual(@as(u64, 0x1122334455667788), std.mem.readInt(u64, mapped[8..16], .little));
    try std.testing.expectEqual(@as(u64, @intFromPtr(&target_b)), std.mem.readInt(u64, mapped[16..24], .little));
    try std.testing.expectEqual(@as(u64, @intFromPtr(&target_b) - 2), std.mem.readInt(u64, mapped[32..40], .little));
    for (mapped[data_len..plain.len]) |b| try std.testing.expectEqual(@as(u8, 0), b);

    // Prove mprotect(PROT_READ) is active after __pgso_inflate_once_ro returns.
    if (comptime builtin.target.os.tag == .linux) {
        const pid_rc = std.os.linux.fork();
        try std.testing.expect(std.os.linux.errno(pid_rc) == .SUCCESS);
        const pid: i32 = @intCast(pid_rc);
        if (pid == 0) {
            const dfl: std.os.linux.Sigaction = .{
                .handler = .{ .handler = std.os.linux.SIG.DFL },
                .mask = std.os.linux.sigemptyset(),
                .flags = 0,
            };
            _ = std.os.linux.sigaction(std.os.linux.SIG.SEGV, &dfl, null);
            _ = std.os.linux.sigaction(std.os.linux.SIG.BUS, &dfl, null);
            const volatile_slot: *volatile u8 = @ptrCast(&mapped[0]);
            volatile_slot.* = 0xff;
            std.os.linux.exit(0);
        }
        var status: i32 = 0;
        _ = std.os.linux.waitpid(pid, &status, 0);
        const signaled = (status & 0x7f) != 0 and (status & 0x7f) != 0x7f;
        try std.testing.expect(signaled);
    } else if (comptime builtin.target.os.tag == .macos) {
        const pid = std.c.fork();
        try std.testing.expect(pid >= 0);
        if (pid == 0) {
            const volatile_slot: *volatile u8 = @ptrCast(&mapped[0]);
            volatile_slot.* = 0xff;
            std.c._exit(0);
        }
        var status: c_int = 0;
        _ = std.c.waitpid(pid, &status, 0);
        const signaled = (status & 0x7f) != 0 and (status & 0x7f) != 0x7f;
        try std.testing.expect(signaled);
    }
}

test "patchPtrsChecked rejects corrupt relocation streams without writing out of bounds" {
    var target: [8]u8 = @splat(0x5a);
    var ctx_buf: [3]u32 align(4) = undefined;
    const bases: [*]i32 = @ptrCast(&ctx_buf[2]);
    bases[0] = @intCast(@as(isize, @bitCast(@intFromPtr(&target) -% @intFromPtr(&bases[0]))));

    // Case 1: data_len > dst_len
    {
        var buf: [32]u8 align(8) = @splat(0xee);
        ctx_buf[0] = 64;
        ctx_buf[1] = 1;
        try std.testing.expectError(error.CorruptReloc, patchPtrsChecked(&buf, 32, @ptrCast(&ctx_buf[0])));
        for (buf) |b| try std.testing.expectEqual(@as(u8, 0xee), b);
    }
    // Case 2: base_idx >= base_count
    {
        var buf: [32]u8 align(8) = @splat(0xaa);
        ctx_buf[0] = 16;
        ctx_buf[1] = 1;
        // count=1, slot_delta=0, base_idx=1 (out of bounds), addend=0
        buf[16] = 1;
        buf[17] = 0;
        buf[18] = 1;
        buf[19] = 0;
        try std.testing.expectError(error.CorruptReloc, patchPtrsChecked(&buf, 20, @ptrCast(&ctx_buf[0])));
        for (buf[0..16]) |b| try std.testing.expectEqual(@as(u8, 0xaa), b);
    }
    // Case 3: slot_off + 8 > data_len (would write past data_len into sentinel)
    {
        var buf: [32]u8 align(8) = @splat(0xbb);
        ctx_buf[0] = 16;
        ctx_buf[1] = 1;
        // count=1, slot_delta=2 -> slot_off=16 >= data_len=16
        buf[16] = 1;
        buf[17] = 2;
        buf[18] = 0;
        buf[19] = 0;
        try std.testing.expectError(error.CorruptReloc, patchPtrsChecked(&buf, 20, @ptrCast(&ctx_buf[0])));
        for (buf[0..16]) |b| try std.testing.expectEqual(@as(u8, 0xbb), b);
        for (buf[20..32]) |b| try std.testing.expectEqual(@as(u8, 0xbb), b);
    }
    // Case 4: truncated ULEB128
    {
        var buf: [24]u8 align(8) = @splat(0xcc);
        ctx_buf[0] = 16;
        ctx_buf[1] = 1;
        buf[16] = 0x80;
        try std.testing.expectError(error.CorruptReloc, patchPtrsChecked(&buf, 17, @ptrCast(&ctx_buf[0])));
        for (buf[0..16]) |b| try std.testing.expectEqual(@as(u8, 0xcc), b);
    }
    // Case 5: shift overflow (>= 64-bit ULEB128)
    {
        var buf: [32]u8 align(8) = @splat(0xdd);
        ctx_buf[0] = 16;
        ctx_buf[1] = 1;
        @memset(buf[16..27], 0x81);
        buf[27] = 0x01;
        try std.testing.expectError(error.CorruptReloc, patchPtrsChecked(&buf, 28, @ptrCast(&ctx_buf[0])));
        for (buf[0..16]) |b| try std.testing.expectEqual(@as(u8, 0xdd), b);
    }
    // Case 6: trailing unread bytes
    {
        var buf: [24]u8 align(8) = @splat(0x77);
        ctx_buf[0] = 16;
        ctx_buf[1] = 1;
        buf[16] = 0; // count=0
        buf[17] = 0x42; // extra byte
        try std.testing.expectError(error.CorruptReloc, patchPtrsChecked(&buf, 18, @ptrCast(&ctx_buf[0])));
    }
}

// Single-segment RFC 8878 Zstandard fixtures generated with level 22,
// xxHash content checksum enabled, and explicit content size.
const zstd_empty_fixture = [_]u8{
    0x28, 0xb5, 0x2f, 0xfd, 0x24, 0x00, 0x01, 0x00, 0x00, 0x99, 0xe9, 0xd8,
    0x51,
};
const zstd_short_plain = "hello cold zstd rodata";
const zstd_short_fixture = [_]u8{
    0x28, 0xb5, 0x2f, 0xfd, 0x24, 0x16, 0xb1, 0x00, 0x00, 0x68, 0x65, 0x6c,
    0x6c, 0x6f, 0x20, 0x63, 0x6f, 0x6c, 0x64, 0x20, 0x7a, 0x73, 0x74, 0x64,
    0x20, 0x72, 0x6f, 0x64, 0x61, 0x74, 0x61, 0x77, 0xf7, 0xac, 0x70,
};
const zstd_medium_unit = "cold_rodata_entry_0123456789\x00";
const zstd_medium_repeats: usize = 60;
const zstd_medium_fixture = [_]u8{
    0x28, 0xb5, 0x2f, 0xfd, 0x64, 0xcc, 0x05, 0x2d, 0x01, 0x00, 0xe8, 0x63,
    0x6f, 0x6c, 0x64, 0x5f, 0x72, 0x6f, 0x64, 0x61, 0x74, 0x61, 0x5f, 0x65,
    0x6e, 0x74, 0x72, 0x79, 0x5f, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36,
    0x37, 0x38, 0x39, 0x00, 0x01, 0x00, 0xb1, 0x0a, 0x7e, 0xe5, 0x04, 0xbc,
    0x72, 0xf4, 0x6c,
};
const zstd_multiblock_unit = "0123456789abcdef";
const zstd_multiblock_repeats: usize = 16_384;
const zstd_multiblock_fixture = [_]u8{
    0x28, 0xb5, 0x2f, 0xfd, 0xa4, 0x00, 0x00, 0x04, 0x00, 0xc4, 0x00, 0x00,
    0x80, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x61,
    0x62, 0x63, 0x64, 0x65, 0x66, 0x01, 0x00, 0xda, 0xff, 0x27, 0x9f, 0x4b,
    0x45, 0x00, 0x00, 0x00, 0x01, 0x00, 0xfd, 0xff, 0x93, 0x4f, 0x20, 0x41,
    0xeb, 0x55, 0xf8,
};

fn expectWriteFaultsForTest(target: *u8) !void {
    if (comptime builtin.target.os.tag == .linux) {
        const pid_rc = std.os.linux.fork();
        try std.testing.expect(std.os.linux.errno(pid_rc) == .SUCCESS);
        const pid: i32 = @intCast(pid_rc);
        if (pid == 0) {
            const dfl: std.os.linux.Sigaction = .{
                .handler = .{ .handler = std.os.linux.SIG.DFL },
                .mask = std.os.linux.sigemptyset(),
                .flags = 0,
            };
            _ = std.os.linux.sigaction(std.os.linux.SIG.SEGV, &dfl, null);
            _ = std.os.linux.sigaction(std.os.linux.SIG.BUS, &dfl, null);
            const volatile_slot: *volatile u8 = @ptrCast(target);
            volatile_slot.* = 0xff;
            std.os.linux.exit(0);
        }
        var status: i32 = 0;
        _ = std.os.linux.waitpid(pid, &status, 0);
        const signaled = (status & 0x7f) != 0 and (status & 0x7f) != 0x7f;
        try std.testing.expect(signaled);
    } else if (comptime builtin.target.os.tag == .macos) {
        const pid = std.c.fork();
        try std.testing.expect(pid >= 0);
        if (pid == 0) {
            const volatile_slot: *volatile u8 = @ptrCast(target);
            volatile_slot.* = 0xff;
            std.c._exit(0);
        }
        var status: c_int = 0;
        _ = std.c.waitpid(pid, &status, 0);
        const signaled = (status & 0x7f) != 0 and (status & 0x7f) != 0x7f;
        try std.testing.expect(signaled);
    }
}

fn fillRepeated(buf: []u8, unit: []const u8) void {
    var pos: usize = 0;
    while (pos < buf.len) : (pos += unit.len) {
        @memcpy(buf[pos .. pos + unit.len], unit);
    }
}

test "__pgso_zstd_once_ro decodes empty, short, compressed, and multi-block frames once" {
    const alloc = std.testing.allocator;
    const empty: [0]u8 = .{};

    // Empty output with empty input.
    {
        var dst: [0]u8 = .{};
        var state: u8 = 0;
        __pgso_zstd_once_ro(&state, &dst, 0, 0, &empty, 0, null, null);
        try std.testing.expectEqual(@as(u8, 2), state);
    }
    // Empty output with valid empty single-segment frame.
    {
        var dst: [0]u8 = .{};
        var state: u8 = 0;
        __pgso_zstd_once_ro(&state, &dst, 0, 0, &zstd_empty_fixture, zstd_empty_fixture.len, null, null);
        try std.testing.expectEqual(@as(u8, 2), state);
    }
    // Short frame and idempotent second call with empty source slice.
    {
        var dst: [zstd_short_plain.len]u8 = @splat(0);
        var state: u8 = 0;
        __pgso_zstd_once_ro(&state, &dst, dst.len, 0, &zstd_short_fixture, zstd_short_fixture.len, null, null);
        try std.testing.expectEqual(@as(u8, 2), state);
        try std.testing.expectEqualSlices(u8, zstd_short_plain, &dst);

        __pgso_zstd_once_ro(&state, &dst, dst.len, 0, &empty, 0, null, null);
        try std.testing.expectEqual(@as(u8, 2), state);
        try std.testing.expectEqualSlices(u8, zstd_short_plain, &dst);
    }
    // Compressed medium frame.
    {
        const len = zstd_medium_unit.len * zstd_medium_repeats;
        const expected = try alloc.alloc(u8, len);
        defer alloc.free(expected);
        fillRepeated(expected, zstd_medium_unit);
        const dst = try alloc.alloc(u8, len);
        defer alloc.free(dst);
        @memset(dst, 0);
        var state: u8 = 0;
        __pgso_zstd_once_ro(&state, dst.ptr, dst.len, 0, &zstd_medium_fixture, zstd_medium_fixture.len, null, null);
        try std.testing.expectEqual(@as(u8, 2), state);
        try std.testing.expectEqualSlices(u8, expected, dst);
    }
    // Multi-block frame larger than zstd_decompress.block_size_max (256 KiB).
    {
        const len = zstd_multiblock_unit.len * zstd_multiblock_repeats;
        try std.testing.expect(len > zstd_decompress.block_size_max);
        const expected = try alloc.alloc(u8, len);
        defer alloc.free(expected);
        fillRepeated(expected, zstd_multiblock_unit);
        const dst = try alloc.alloc(u8, len);
        defer alloc.free(dst);
        @memset(dst, 0);
        var state: u8 = 0;
        __pgso_zstd_once_ro(&state, dst.ptr, dst.len, 0, &zstd_multiblock_fixture, zstd_multiblock_fixture.len, null, null);
        try std.testing.expectEqual(@as(u8, 2), state);
        try std.testing.expectEqualSlices(u8, expected, dst);
    }
}

test "__pgso_zstd_once_ro runs post-inflate hook once under 8 threads and marks page read-only" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const page_size = std.heap.pageSize();
    const raw_len = zstd_medium_unit.len * zstd_medium_repeats;
    const map_len = std.mem.alignForward(usize, raw_len, page_size);

    const expected = try alloc.alloc(u8, raw_len);
    defer alloc.free(expected);
    fillRepeated(expected, zstd_medium_unit);
    expected[0] ^= 0x33;
    expected[raw_len - 1] ^= 0xCC;

    const HookCtx = struct {
        calls: std.atomic.Value(usize),

        fn patch(dst: [*]u8, len: usize, raw_ctx: ?*const anyopaque) callconv(.c) void {
            const ctx: *@This() = @ptrCast(@alignCast(@constCast(raw_ctx.?)));
            _ = ctx.calls.fetchAdd(1, .seq_cst);
            dst[0] ^= 0x33;
            dst[len - 1] ^= 0xCC;
        }
    };

    const Shared = struct {
        ready: std.atomic.Value(usize),
        go: std.atomic.Value(bool),
        state: u8,
        dst: [*]u8,
        dst_len: usize,
        map_len: usize,
        expected: []const u8,
        hook_ctx: *HookCtx,
        mismatches: std.atomic.Value(usize),

        fn worker(shared: *@This()) void {
            _ = shared.ready.fetchAdd(1, .release);
            while (!shared.go.load(.acquire)) std.atomic.spinLoopHint();
            __pgso_zstd_once_ro(
                &shared.state,
                shared.dst,
                shared.dst_len,
                shared.map_len,
                &zstd_medium_fixture,
                zstd_medium_fixture.len,
                HookCtx.patch,
                shared.hook_ctx,
            );
            if (!std.mem.eql(u8, shared.expected, shared.dst[0..shared.dst_len])) {
                _ = shared.mismatches.fetchAdd(1, .monotonic);
            }
        }
    };

    const mapped = try std.heap.page_allocator.alloc(u8, map_len);
    defer {
        _ = setReadWriteForTest(mapped.ptr, map_len);
        std.heap.page_allocator.free(mapped);
    }
    try std.testing.expect(setReadWriteForTest(mapped.ptr, map_len));
    @memset(mapped, 0);

    var hook_ctx: HookCtx = .{ .calls = .init(0) };
    var shared: Shared = .{
        .ready = .init(0),
        .go = .init(false),
        .state = 0,
        .dst = mapped.ptr,
        .dst_len = raw_len,
        .map_len = map_len,
        .expected = expected,
        .hook_ctx = &hook_ctx,
        .mismatches = .init(0),
    };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Shared.worker, .{&shared});
    }
    while (shared.ready.load(.acquire) < threads.len) std.atomic.spinLoopHint();
    shared.go.store(true, .release);
    for (&threads) |*t| t.join();

    try std.testing.expectEqual(@as(u8, 2), shared.state);
    try std.testing.expectEqual(@as(usize, 1), hook_ctx.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), shared.mismatches.load(.monotonic));
    try std.testing.expectEqualSlices(u8, expected, mapped[0..raw_len]);
    try expectWriteFaultsForTest(&mapped[0]);
}

test "inflateZstdChecked rejects corrupt, truncated, mismatched, and trailing inputs" {
    const garbage = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    var empty_dst: [0]u8 = .{};
    try std.testing.expectError(error.CorruptZstd, inflateZstdChecked(&empty_dst, &garbage));

    var exact_dst: [zstd_short_plain.len]u8 = undefined;
    try std.testing.expectError(
        error.CorruptZstd,
        inflateZstdChecked(&exact_dst, zstd_short_fixture[0 .. zstd_short_fixture.len - 1]),
    );

    var bad_magic = zstd_short_fixture;
    bad_magic[0] ^= 0xff;
    try std.testing.expectError(error.CorruptZstd, inflateZstdChecked(&exact_dst, &bad_magic));

    // Single-bit flip in raw literal payload (would decode silently without checksum).
    var bad_payload = zstd_short_fixture;
    bad_payload[12] ^= 0x01;
    try std.testing.expectError(error.CorruptZstd, inflateZstdChecked(&exact_dst, &bad_payload));

    // Single-bit flip in the 4-byte xxHash checksum trailer.
    var bad_checksum = zstd_short_fixture;
    bad_checksum[bad_checksum.len - 1] ^= 0x01;
    try std.testing.expectError(error.CorruptZstd, inflateZstdChecked(&exact_dst, &bad_checksum));

    // Valid single-segment frame with checksum flag stripped (FHD = 0x20).
    var no_checksum = zstd_short_fixture[0 .. zstd_short_fixture.len - 4].*;
    no_checksum[4] &= ~@as(u8, 0x04);
    try std.testing.expectError(error.CorruptZstd, inflateZstdChecked(&exact_dst, &no_checksum));

    var short_dst: [zstd_short_plain.len - 1]u8 = undefined;
    try std.testing.expectError(error.CorruptZstd, inflateZstdChecked(&short_dst, &zstd_short_fixture));

    var long_dst: [zstd_short_plain.len + 1]u8 = undefined;
    try std.testing.expectError(error.CorruptZstd, inflateZstdChecked(&long_dst, &zstd_short_fixture));

    const trailing_byte = zstd_short_fixture ++ [_]u8{0x00};
    try std.testing.expectError(error.CorruptZstd, inflateZstdChecked(&exact_dst, &trailing_byte));

    const doubled = zstd_short_fixture ++ zstd_short_fixture;
    try std.testing.expectError(error.CorruptZstd, inflateZstdChecked(&exact_dst, &doubled));
}

test "__pgso_index_cstrings rebuilds u16 and u32 offset tables and rejects malformed inputs" {
    const endian = comptime builtin.target.cpu.arch.endian();
    const raw = "\x00Foo\x00Bar\x00";
    const expected = [_]usize{ 0, 1, 5, 9 };

    // elem_size = 2 (u16) into an unaligned destination buffer.
    {
        var storage: [4 * 2 + 1]u8 = @splat(0xaa);
        const out_ptr: [*]u8 = storage[1..].ptr;
        var ctx: CStringIndexCtx = .{ .offsets = out_ptr, .count = 3, .elem_size = 2 };
        __pgso_index_cstrings(raw.ptr, raw.len, @ptrCast(&ctx));
        try std.testing.expectEqual(@as(u8, 0xaa), storage[0]);
        for (expected, 0..) |want, i| {
            const got = std.mem.readInt(u16, out_ptr[i * 2 ..][0..2], endian);
            try std.testing.expectEqual(@as(u16, @intCast(want)), got);
        }
    }
    // elem_size = 4 (u32).
    {
        var storage: [4 * 4]u8 = @splat(0xbb);
        var ctx: CStringIndexCtx = .{ .offsets = &storage, .count = 3, .elem_size = 4 };
        __pgso_index_cstrings(raw.ptr, raw.len, @ptrCast(&ctx));
        for (expected, 0..) |want, i| {
            const got = std.mem.readInt(u32, storage[i * 4 ..][0..4], endian);
            try std.testing.expectEqual(@as(u32, @intCast(want)), got);
        }
    }
    // count = 0 for both u16 and u32.
    {
        const empty: [0]u8 = .{};
        var out16: [2]u8 = @splat(0xff);
        var ctx16: CStringIndexCtx = .{ .offsets = &out16, .count = 0, .elem_size = 2 };
        __pgso_index_cstrings(&empty, 0, @ptrCast(&ctx16));
        try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, &out16, endian));

        var out32: [4]u8 = @splat(0xff);
        var ctx32: CStringIndexCtx = .{ .offsets = &out32, .count = 0, .elem_size = 4 };
        __pgso_index_cstrings(&empty, 0, @ptrCast(&ctx32));
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, &out32, endian));
    }
    // Used as a post-inflate hook inside __pgso_inflate_once_ro with map_len = 0.
    {
        const alloc = std.testing.allocator;
        const compressed = try testDeflateRaw(alloc, raw);
        defer alloc.free(compressed);
        var dst: [raw.len]u8 = @splat(0x55);
        var offsets: [4 * 2]u8 = @splat(0);
        var ctx: CStringIndexCtx = .{ .offsets = &offsets, .count = 3, .elem_size = 2 };
        var state: u8 = 0;
        const hook: PostInflateFn = @ptrCast(&__pgso_index_cstrings);
        __pgso_inflate_once_ro(&state, &dst, dst.len, 0, compressed.ptr, compressed.len, hook, @ptrCast(&ctx));
        try std.testing.expectEqual(@as(u8, 2), state);
        try std.testing.expectEqualSlices(u8, raw, &dst);
        for (expected, 0..) |want, i| {
            try std.testing.expectEqual(@as(u16, @intCast(want)), std.mem.readInt(u16, offsets[i * 2 ..][0..2], endian));
        }
    }
    // Error cases rejected cleanly.
    {
        var out: [16]u8 = @splat(0);
        try std.testing.expectError(error.CorruptIndex, indexCStringsChecked(raw, null));

        for ([_]usize{ 0, 1, 3, 8 }) |bad_sz| {
            const ctx: CStringIndexCtx = .{ .offsets = &out, .count = 3, .elem_size = bad_sz };
            try std.testing.expectError(error.CorruptIndex, indexCStringsChecked(raw, &ctx));
        }
        const ctx_zero: CStringIndexCtx = .{ .offsets = &out, .count = 0, .elem_size = 2 };
        try std.testing.expectError(error.CorruptIndex, indexCStringsChecked("x", &ctx_zero));

        const ctx_few: CStringIndexCtx = .{ .offsets = &out, .count = 4, .elem_size = 2 };
        try std.testing.expectError(error.CorruptIndex, indexCStringsChecked(raw, &ctx_few));

        const ctx_many: CStringIndexCtx = .{ .offsets = &out, .count = 2, .elem_size = 2 };
        try std.testing.expectError(error.CorruptIndex, indexCStringsChecked(raw, &ctx_many));

        const ctx_tail: CStringIndexCtx = .{ .offsets = &out, .count = 1, .elem_size = 2 };
        try std.testing.expectError(error.CorruptIndex, indexCStringsChecked("a\x00b", &ctx_tail));

        const alloc = std.testing.allocator;
        const big = try alloc.alloc(u8, std.math.maxInt(u16) + 1);
        defer alloc.free(big);
        @memset(big[0 .. big.len - 1], 'a');
        big[big.len - 1] = 0;
        const ctx_ovf: CStringIndexCtx = .{ .offsets = &out, .count = 1, .elem_size = 2 };
        try std.testing.expectError(error.CorruptIndex, indexCStringsChecked(big, &ctx_ovf));
    }
}
