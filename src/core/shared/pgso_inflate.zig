const std = @import("std");
const builtin = @import("builtin");
const flate = std.compress.flate;

pub const PostInflateFn = *const fn (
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
    inflateOnceImpl(false, state_ptr, dst_ptr, dst_len, 0, src_ptr, src_len, null, null);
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
    inflateOnceImpl(true, state_ptr, dst_ptr, dst_len, map_len, src_ptr, src_len, post_fn, post_ctx);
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

inline fn inflateOnceImpl(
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
                inflateRaw(dst_ptr[0..dst_len], src_ptr[0..src_len]);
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
