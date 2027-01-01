//! Lazy one-time reader for build-time raw-deflate cold blobs.
//! Each blob inflates once on first access into static `.bss` storage
//! (0 bytes on disk, zero heap allocation) using the `std.compress.flate`
//! decompressor fx already links.

const std = @import("std");
const builtin = @import("builtin");
const cold_blobs = @import("cold_blobs");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");

const flate = std.compress.flate;

var inflate_mutex: std.Io.Mutex = .init;
/// Test only: number of distinct cold blobs inflated in this process so far.
var total_inflations: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};

fn inflationCount() u32 {
    if (comptime !builtin.is_test) @compileError("inflationCount is for tests");
    return total_inflations.load(.acquire);
}

fn LazyBlob(
    comptime name: []const u8,
    comptime compressed: []const u8,
    comptime raw_len: usize,
) type {
    return struct {
        var state: std.atomic.Value(u8) = .init(0);
        var storage: [raw_len]u8 = undefined;

        pub fn get() []const u8 {
            if (state.load(.acquire) == 2) return storage[0..raw_len];
            return ensureInflated(&state, compressed, storage[0..raw_len], name);
        }
    };
}

fn LazyPack(
    comptime name: []const u8,
    comptime compressed: []const u8,
    comptime raw_len: usize,
    comptime spans: anytype,
) type {
    return struct {
        const blob = LazyBlob(name, compressed, raw_len);

        pub fn slice(index: usize) []const u8 {
            const span = spans[index];
            return blob.get()[span.offset..][0..span.len];
        }
    };
}

noinline fn ensureInflated(
    state: *std.atomic.Value(u8),
    compressed: []const u8,
    out: []u8,
    name: []const u8,
) []const u8 {
    inflate_mutex.lockUncancelable(io_mod.getIo());
    defer inflate_mutex.unlock(io_mod.getIo());
    if (state.load(.acquire) == 2) return out;
    inflateRawInto(compressed, out);
    if (comptime builtin.is_test) _ = total_inflations.fetchAdd(1, .release);
    state.store(2, .release);
    debug_trace.logf(
        "cold_blob",
        "inflate name={s} compressed={d} raw={d}",
        .{ name, compressed.len, out.len },
    );
    return out;
}

noinline fn inflateRawInto(compressed: []const u8, out: []u8) void {
    var input = std.Io.Reader.fixed(compressed);
    var output = std.Io.Writer.fixed(out);
    var decomp = flate.Decompress.init(&input, .raw, &.{});
    const written = decomp.reader.streamRemaining(&output) catch
        @panic("cold_blob: corrupt embedded deflate payload");
    if (written != out.len) {
        @panic("cold_blob: unexpected inflated length");
    }
}

pub const themes = LazyPack(
    "themes",
    cold_blobs.themes_compressed,
    cold_blobs.themes_raw_len,
    cold_blobs.themes_spans,
);

pub const review_policy = LazyBlob(
    "review_policy",
    cold_blobs.review_policy_compressed,
    cold_blobs.review_policy_raw_len,
);

pub const bring_back = LazyBlob(
    "bring_back",
    cold_blobs.bring_back_compressed,
    cold_blobs.bring_back_raw_len,
);

pub const system_prompt = LazyBlob(
    "system_prompt",
    cold_blobs.system_prompt_compressed,
    cold_blobs.system_prompt_raw_len,
);

pub const shell_capture = LazyPack(
    "shell_capture",
    cold_blobs.shell_capture_compressed,
    cold_blobs.shell_capture_raw_len,
    cold_blobs.shell_capture_spans,
);

pub const completion_scripts = LazyPack(
    "completion_scripts",
    cold_blobs.completion_scripts_compressed,
    cold_blobs.completion_scripts_raw_len,
    cold_blobs.completion_scripts_spans,
);

pub const browser_callback = LazyPack(
    "browser_callback",
    cold_blobs.browser_callback_compressed,
    cold_blobs.browser_callback_raw_len,
    cold_blobs.browser_callback_spans,
);

pub const browser_callback_logo_len: usize = cold_blobs.browser_callback_spans[0].len;

pub fn themeIndex(comptime name: []const u8) u8 {
    return cold_blobs.themeIndex(name);
}

test "cold_blob inflates each blob once and stays idempotent" {
    const before_all = inflationCount();
    const policy_a = review_policy.get();
    const policy_b = review_policy.get();
    try std.testing.expectEqual(policy_a.ptr, policy_b.ptr);
    try std.testing.expectEqual(cold_blobs.review_policy_raw_len, policy_a.len);
    const after_policy = inflationCount();
    try std.testing.expect(after_policy >= before_all);

    const bb_a = bring_back.get();
    const bb_b = bring_back.get();
    try std.testing.expectEqual(bb_a.ptr, bb_b.ptr);
    try std.testing.expectEqual(cold_blobs.bring_back_raw_len, bb_a.len);

    const sp_a = system_prompt.get();
    const sp_b = system_prompt.get();
    try std.testing.expectEqual(sp_a.ptr, sp_b.ptr);
    try std.testing.expectEqual(cold_blobs.system_prompt_raw_len, sp_a.len);

    const zsh_a = shell_capture.slice(0);
    const bash_a = shell_capture.slice(1);
    try std.testing.expectEqual(shell_capture.slice(0).ptr, zsh_a.ptr);
    try std.testing.expectEqual(shell_capture.slice(1).ptr, bash_a.ptr);

    for (0..cold_blobs.themes_spans.len) |i| {
        const t = themes.slice(i);
        try std.testing.expect(t.len > 0);
        try std.testing.expectEqual(themes.slice(i).ptr, t.ptr);
    }

    for (0..cold_blobs.completion_scripts_spans.len) |i| {
        const s = completion_scripts.slice(i);
        try std.testing.expect(s.len > 0);
        try std.testing.expectEqual(completion_scripts.slice(i).ptr, s.ptr);
    }

    for (0..cold_blobs.browser_callback_spans.len) |i| {
        const c = browser_callback.slice(i);
        try std.testing.expect(c.len > 0);
        try std.testing.expectEqual(browser_callback.slice(i).ptr, c.ptr);
    }

    const after_first_pass = inflationCount();
    _ = review_policy.get();
    _ = bring_back.get();
    _ = system_prompt.get();
    _ = shell_capture.slice(0);
    _ = themes.slice(0);
    _ = completion_scripts.slice(0);
    _ = browser_callback.slice(0);
    try std.testing.expectEqual(after_first_pass, inflationCount());
}

test "cold_blob LazyBlob is thread-safe on concurrent first access" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;

    const ProbeBlob = LazyBlob(
        "thread_probe",
        cold_blobs.review_policy_compressed,
        cold_blobs.review_policy_raw_len,
    );

    const Worker = struct {
        fn run(expected: []const u8, start: *std.atomic.Value(bool), ok: *std.atomic.Value(bool)) void {
            while (!start.load(.acquire)) std.atomic.spinLoopHint();
            const got = ProbeBlob.get();
            if (!std.mem.eql(u8, got, expected)) ok.store(false, .release);
        }
    };

    const expected = review_policy.get();
    const before = inflationCount();
    var start = std.atomic.Value(bool).init(false);
    var ok = std.atomic.Value(bool).init(true);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ expected, &start, &ok });
    }
    start.store(true, .release);
    for (threads) |t| t.join();

    try std.testing.expect(ok.load(.acquire));
    try std.testing.expectEqual(before + 1, inflationCount());
}
