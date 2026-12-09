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
