const std = @import("std");
const flate = std.compress.flate;

/// Inflates raw-deflate `src[0..src_len]` into `dst[0..dst_len]` at most once,
/// thread-safely, synchronized by `state_ptr` (0 = uninitialized,
/// 1 = inflating, 2 = ready).
///
/// Called only from PGSO-generated cold accessors (`pgso.error_name`,
/// `pgso.ensure_overlaid`). Never called on hot or startup paths.
pub export fn __pgso_inflate_once(
    state_ptr: *u8,
    dst_ptr: [*]u8,
    dst_len: usize,
    src_ptr: [*]const u8,
    src_len: usize,
) callconv(.c) void {
    @branchHint(.cold);
    const state: *std.atomic.Value(u8) = @ptrCast(state_ptr);
    while (true) {
        switch (state.load(.acquire)) {
            2 => return,
            1 => std.atomic.spinLoopHint(),
            0 => {
                if (state.cmpxchgStrong(0, 1, .acquire, .acquire) != null) continue;
                inflateRaw(dst_ptr[0..dst_len], src_ptr[0..src_len]);
                state.store(2, .release);
                return;
            },
            else => @trap(),
        }
    }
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
