//! Front door for the flight recorder. Outside code imports only this file.

const std = @import("std");
const testing = std.testing;

pub const format = @import("format.zig");
pub const reader = @import("reader.zig");
/// The eviction summary (`gaps.json`). Readers of a folder load it and skip the segments it counts.
pub const gaps = @import("gaps.zig");
/// File names, parsing, and bounded reads of segment files, shared by the writer and every reader.
pub const segment = @import("segment.zig");
const test_support = @import("test_support.zig");
const writer = @import("writer.zig");

pub const Result = reader.Result;
pub const read = reader.read;
/// Defaults shared with the lab, so the test program cannot drift from the writer.
pub const default_max_session_bytes = writer.max_session_bytes;
pub const default_sync_interval_ms = writer.sync_interval_ms;
/// The wake word a recorder thread parks on. Test scripts read it to know that the thread is parked.
pub const wake_state_waiting = writer.wake_state_waiting;

pub const Options = struct {
    folder: std.Io.Dir,
    io: std.Io,
    instance: u64,
    segment_bytes: usize = writer.segment_bytes,
    max_session_bytes: u64 = writer.max_session_bytes,
    sync_interval_ms: u32 = writer.sync_interval_ms,
    fail_prealloc_for_test: bool = false,
    fail_seal_for_test: bool = false,
    fault_once_for_test: ?writer.FaultSite = null,
    on_gap_written_for_test: ?writer.GapHook = null,
    on_switch_gap_for_test: ?writer.SwitchGapHook = null,
    on_seal_scan_for_test: ?writer.SealScanHook = null,
    on_sync_for_test: ?writer.SyncHook = null,
    test_ctx: ?*anyopaque = null,
};

/// Failures the recorder thread counted and recovered from. Each counts one failed step.
/// `prealloc_failures` counts each segment the recorder could not create or track.
/// `startup_dropped` counts events emitted before segment 0 existed that did not fit the startup buffer.
pub const Stats = struct {
    sync_failures: u64,
    evict_failures: u64,
    seal_failures: u64,
    prealloc_failures: u64,
    startup_dropped: u64,
};

pub const Recorder = struct {
    inner: writer.Writer,

    pub fn start(gpa: std.mem.Allocator, options: Options) !*Recorder {
        const self = try gpa.create(Recorder);
        errdefer gpa.destroy(self);
        try self.inner.start(gpa, .{
            .folder = options.folder,
            .io = options.io,
            .instance = options.instance,
            .segment_bytes = options.segment_bytes,
            .max_session_bytes = options.max_session_bytes,
            .sync_interval_ms = options.sync_interval_ms,
            .fail_prealloc_from_index = if (options.fail_prealloc_for_test) 1 else null,
            .fail_seal_for_test = options.fail_seal_for_test,
            .fault_once_for_test = options.fault_once_for_test,
            .on_gap_written_for_test = options.on_gap_written_for_test,
            .on_switch_gap_for_test = options.on_switch_gap_for_test,
            .on_seal_scan_for_test = options.on_seal_scan_for_test,
            .on_sync_for_test = options.on_sync_for_test,
            .test_ctx = options.test_ctx,
        });
        return self;
    }

    pub fn emit(self: *Recorder, kind: u16, thread: u32, payload: []const u8) void {
        self.inner.emit(kind, thread, payload);
    }

    pub fn stats(self: *const Recorder) Stats {
        return .{
            .sync_failures = self.inner.sync_failures.load(.monotonic),
            .evict_failures = self.inner.evict_failures.load(.monotonic),
            .seal_failures = self.inner.seal_failures.load(.monotonic),
            .prealloc_failures = self.inner.prealloc_failures.load(.monotonic),
            .startup_dropped = self.inner.startup_dropped.load(.monotonic),
        };
    }

    pub fn stop(self: *Recorder) void {
        const gpa = self.inner.gpa;
        self.inner.stop();
        gpa.destroy(self);
    }
};

fn readFileBytes(gpa: std.mem.Allocator, dir: std.Io.Dir, io: std.Io, name: []const u8) ![]u8 {
    return segment.readFileBounded(gpa, dir, io, name, segment.max_file_bytes);
}

/// Owns a test's recorder: stops it once and frees it once, at the test's
/// own stop or, when a step fails first, at the end of the test, so its
/// thread never outlives the test (RULES R3.9).
const RecorderOwner = struct {
    rec: *Recorder,
    writer_stopped: bool = false,
    freed: bool = false,

    /// Stops the writer and keeps the recorder, so its stats can still be read.
    fn stopWriter(self: *RecorderOwner) void {
        if (self.writer_stopped) return;
        self.writer_stopped = true;
        self.rec.inner.stop();
    }

    /// Stops the writer if it still runs, then frees the recorder, as
    /// `Recorder.stop` does.
    fn stop(self: *RecorderOwner) void {
        if (self.freed) return;
        self.stopWriter();
        self.freed = true;
        const gpa = self.rec.inner.gpa;
        gpa.destroy(self.rec);
    }
};

test "emit then stop reads frames in order and splits 3x max_payload_bytes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x1234,
        .segment_bytes = 512 * 1024,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();

    rec.emit(1, 10, "alpha");
    rec.emit(2, 10, "beta");

    const big_len = 3 * format.max_payload_bytes;
    const big = try testing.allocator.alloc(u8, big_len);
    defer testing.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i);
    rec.emit(3, 10, big);

    rec_owner.stop();

    var seg_names: std.ArrayList([]u8) = .empty;
    defer {
        for (seg_names.items) |name| testing.allocator.free(name);
        seg_names.deinit(testing.allocator);
    }
    var it = tmp.dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".seg")) {
            try seg_names.append(testing.allocator, try testing.allocator.dupe(u8, entry.name));
        }
    }
    try testing.expectEqual(@as(usize, 1), seg_names.items.len);

    const bytes = try readFileBytes(testing.allocator, tmp.dir, testing.io, seg_names.items[0]);
    defer testing.allocator.free(bytes);
    var res = try read(testing.allocator, bytes);
    defer res.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 5), res.frames.items.len);
    try testing.expectEqualStrings("alpha", res.frames.items[0].payload);
    try testing.expectEqualStrings("beta", res.frames.items[1].payload);
    try testing.expectEqual(@as(u16, format.flag_continues), res.frames.items[2].flags);
    try testing.expectEqual(@as(u16, format.flag_continues), res.frames.items[3].flags);
    try testing.expectEqual(@as(u16, 0), res.frames.items[4].flags);
    try testing.expectEqualSlices(u8, big[0..format.max_payload_bytes], res.frames.items[2].payload);
    try testing.expectEqualSlices(u8, big[format.max_payload_bytes .. 2 * format.max_payload_bytes], res.frames.items[3].payload);
    try testing.expectEqualSlices(u8, big[2 * format.max_payload_bytes .. 3 * format.max_payload_bytes], res.frames.items[4].payload);
}

fn expectContiguousSegmentIndices(indices: []u64) !void {
    std.mem.sort(u64, indices, {}, std.sort.asc(u64));
    for (indices, 0..) |index, expected| {
        try testing.expectEqual(@as(u64, @intCast(expected)), index);
    }
}

/// Half of the fewest segments that `events` frames of `payload_len` bytes can fill. The half
/// leaves slack for the segments the recorder does not fill to the brim.
fn minSealedSegments(events: usize, payload_len: usize, segment_bytes: usize) usize {
    const frame_bytes = format.frameBytes(payload_len);
    const usable_bytes = segment_bytes - format.segment_header_bytes;
    return @divCeil(events * frame_bytes, usable_bytes) / 2;
}

const max_next_segment_yields: usize = 10_000_000;

/// `next` is ready when it is set and is not `current`: during a switch, `next == current` until the winner clears it.
fn nextSegmentReady(rec: *Recorder) bool {
    const next = rec.inner.next.load(.acquire) orelse return false;
    return next != rec.inner.current.load(.acquire);
}

/// Called by a producer before each emit. It yields while the recorder has no next segment ready,
/// so no producer fills a segment before the recorder can switch to the next one. The yield count
/// is bounded: a recorder that never prepares one lets the test return and fail on its drop count.
fn yieldUntilNextSegmentReady(rec: *Recorder) void {
    var yields: usize = 0;
    while (!nextSegmentReady(rec) and yields < max_next_segment_yields) : (yields += 1) {
        // A failed yield only skips a scheduling hint, so the producer does not depend on it.
        std.Thread.yield() catch {};
    }
}

test "two threads emit 10000 events each across small segments without loss" {
    const events_per_thread: usize = 10_000;
    const payload_len: usize = 16;
    const segment_bytes: usize = 64 * 1024;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5678,
        .segment_bytes = segment_bytes,
        .max_session_bytes = 64 * 1024 * 1024,
        .sync_interval_ms = 20,
    });
    const Worker = struct {
        fn run(r: *Recorder, tid: u32) void {
            var buf: [payload_len]u8 = undefined;
            for (0..events_per_thread) |i| {
                std.mem.writeInt(u32, buf[0..4], tid, .little);
                std.mem.writeInt(u64, buf[4..12], @intCast(i), .little);
                std.mem.writeInt(u32, buf[12..16], 0, .little);
                yieldUntilNextSegmentReady(r);
                r.emit(7, tid, &buf);
                if (i % 500 == 0) {
                    // A failed yield only skips a scheduling hint, so the producers do not depend on it.
                    std.Thread.yield() catch {};
                }
            }
        }
    };

    // The recorder's writer runs until this block ends: the workers join first,
    // then it stops once, on every path, before the folder is removed or an
    // assertion fails. Nothing below uses `rec`.
    {
        defer rec.stop();
        // Wait until seg0 is active so startup buffer does not drop small-segment overflows.
        while (rec.inner.current.load(.acquire) == null) {
            try std.Thread.yield();
        }
        // Both workers join once when this block ends, so a failing step below
        // cannot join one twice.
        {
            const t1 = try std.Thread.spawn(.{}, Worker.run, .{ rec, 1 });
            defer t1.join();
            const t2 = try std.Thread.spawn(.{}, Worker.run, .{ rec, 2 });
            defer t2.join();
        }
    }

    var seen_1 = try testing.allocator.alloc(bool, events_per_thread);
    defer testing.allocator.free(seen_1);
    @memset(seen_1, false);
    var seen_2 = try testing.allocator.alloc(bool, events_per_thread);
    defer testing.allocator.free(seen_2);
    @memset(seen_2, false);

    var seg_indices: std.ArrayList(u64) = .empty;
    defer seg_indices.deinit(testing.allocator);

    var total_frames: u64 = 0;
    var total_dropped: u64 = 0;
    var total_overflowed: u64 = 0;
    var open_count: usize = 0;

    var it = tmp.dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".open")) {
            open_count += 1;
            continue;
        }
        if (!std.mem.endsWith(u8, entry.name, ".seg")) continue;
        const parsed = segment.parseSealedName(entry.name) orelse return error.InvalidSegmentName;
        try seg_indices.append(testing.allocator, parsed.index);

        const bytes = try readFileBytes(testing.allocator, tmp.dir, testing.io, entry.name);
        defer testing.allocator.free(bytes);
        var res = try read(testing.allocator, bytes);
        defer res.deinit(testing.allocator);
        try testing.expectEqual(@as(u64, 0), res.missing);
        total_dropped += res.dropped;
        total_overflowed += res.overflowed;

        for (res.frames.items) |frame| {
            total_frames += 1;
            const tid = std.mem.readInt(u32, frame.payload[0..4], .little);
            const idx = std.mem.readInt(u64, frame.payload[4..12], .little);
            if (tid == 1) {
                try testing.expect(!seen_1[idx]);
                seen_1[idx] = true;
            } else if (tid == 2) {
                try testing.expect(!seen_2[idx]);
                seen_2[idx] = true;
            } else {
                return error.UnexpectedThread;
            }
        }
    }

    try expectContiguousSegmentIndices(seg_indices.items);
    try testing.expect(seg_indices.items.len >= minSealedSegments(2 * events_per_thread, payload_len, segment_bytes));
    try testing.expectEqual(@as(usize, 0), open_count);
    try testing.expect(total_overflowed > 0);
    try testing.expectEqual(@as(u64, 0), total_dropped);
    try testing.expectEqual(@as(u64, 2 * events_per_thread), total_frames);
}

test "no next segment ready counts dropped in mapped header without waiting" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x9ABC,
        .segment_bytes = 4096,
        .fail_prealloc_for_test = true,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    while (rec.inner.current.load(.acquire) == null) {
        try std.Thread.yield();
    }

    for (0..200) |_| {
        rec.emit(1, 1, "payload-data-that-fills-a-small-segment");
    }
    rec_owner.stop();

    var seg_count: usize = 0;
    var open_count: usize = 0;
    var total_dropped: u64 = 0;
    var it = tmp.dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".open")) open_count += 1;
        if (!std.mem.endsWith(u8, entry.name, ".seg")) continue;
        seg_count += 1;
        const bytes = try readFileBytes(testing.allocator, tmp.dir, testing.io, entry.name);
        defer testing.allocator.free(bytes);
        var res = try read(testing.allocator, bytes);
        defer res.deinit(testing.allocator);
        total_dropped += res.dropped;
    }

    try testing.expectEqual(@as(usize, 1), seg_count);
    try testing.expectEqual(@as(usize, 0), open_count);
    try testing.expect(total_dropped > 0);
}

test "cap writes the summary before unlinking oldest sealed segment and never removes open" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const Probe = struct {
        dir: std.Io.Dir,
        io: std.Io,
        checked: bool = false,
        saw_seg_while_gap_present: bool = false,
        saw_open_present: bool = false,
        names_segment_zero: bool = false,

        fn onGap(ctx: ?*anyopaque, gap_name: []const u8, seg_name: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.checked = true;
            _ = self.dir.statFile(self.io, gap_name, .{}) catch return;
            _ = self.dir.statFile(self.io, seg_name, .{}) catch return;
            self.saw_seg_while_gap_present = true;
            // The summary already counts segment 0 when the hook runs, before its file is unlinked.
            var summary = gaps.Summary.load(testing.allocator, self.dir, self.io) catch return;
            defer summary.deinit(testing.allocator);
            self.names_segment_zero = summary.skips(0xDEF0, 0);

            var it = self.dir.iterate();
            while (it.next(self.io) catch null) |entry| {
                if (std.mem.endsWith(u8, entry.name, ".open")) {
                    self.saw_open_present = true;
                    break;
                }
            }
        }
    };
    var probe: Probe = .{ .dir = tmp.dir, .io = testing.io };

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0xDEF0,
        .segment_bytes = 4096,
        .max_session_bytes = 3 * 4096,
        .sync_interval_ms = 10,
        .on_gap_written_for_test = Probe.onGap,
        .test_ctx = &probe,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    while (rec.inner.current.load(.acquire) == null) {
        try std.Thread.yield();
    }

    for (0..400) |i| {
        rec.emit(1, 1, "0123456789abcdef0123456789abcdef");
        if (i % 50 == 0) {
            const ticks = rec.inner.tick_count.load(.acquire);
            rec.inner.wake();
            while (rec.inner.tick_count.load(.acquire) == ticks) {
                try std.Thread.yield();
            }
        }
    }
    rec_owner.stop();

    try testing.expect(probe.checked);
    try testing.expect(probe.names_segment_zero);
    try testing.expect(probe.saw_seg_while_gap_present);
    try testing.expect(probe.saw_open_present);

    var seg_indices: std.ArrayList(u64) = .empty;
    defer seg_indices.deinit(testing.allocator);

    var it = tmp.dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".seg")) {
            const parsed = segment.parseSealedName(entry.name) orelse return error.InvalidSegmentName;
            try seg_indices.append(testing.allocator, parsed.index);
        }
    }
    try testing.expect(seg_indices.items.len >= 1);

    // The summary counts segment 0 as evicted, and once segment 0 is unlinked its watermark is cleared.
    var summary = try gaps.Summary.load(testing.allocator, tmp.dir, testing.io);
    defer summary.deinit(testing.allocator);
    try testing.expect(summary.segments >= 1);
    try testing.expectEqual(@as(usize, 0), summary.instances.items.len);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "000000000000def0-00000000.seg", .{}));
}

test "segment with nonzero in-flight count is not sealed until count is zero" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const seg = try segment.Segment.create(testing.allocator, tmp.dir, testing.io, 0x1111, 0, 4096, 1000, false);
    _ = seg.in_flight.fetchAdd(1, .acq_rel);
    try testing.expect(!seg.canSeal());
    _ = seg.in_flight.fetchSub(1, .release);
    try testing.expect(seg.canSeal());
    try seg.seal(testing.allocator);
}

test "four producers stress tiny segments and fast sealing" {
    const payload_len: usize = 12;
    const segment_bytes: usize = 8192;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0xCAFE,
        .segment_bytes = segment_bytes,
        .max_session_bytes = 128 * 1024 * 1024,
        .sync_interval_ms = 1,
    });
    const thread_count = 4;
    const emits_per_thread = 50_000;

    const Worker = struct {
        fn run(r: *Recorder, tid: u32) void {
            var buf: [payload_len]u8 = undefined;
            for (0..emits_per_thread) |i| {
                std.mem.writeInt(u32, buf[0..4], tid, .little);
                std.mem.writeInt(u64, buf[4..12], @intCast(i), .little);
                yieldUntilNextSegmentReady(r);
                r.emit(9, tid, &buf);
            }
        }
    };

    var threads: [thread_count]std.Thread = undefined;
    // The recorder's writer runs until this block ends: the workers join first,
    // then it stops once, on every path, before the folder is removed or an
    // assertion fails. Nothing below uses `rec`.
    {
        defer rec.stop();
        while (rec.inner.current.load(.acquire) == null) {
            try std.Thread.yield();
        }
        // Every worker joins once when this block ends, so a failing step below
        // cannot join one twice.
        {
            var started: usize = 0;
            defer for (threads[0..started]) |t| t.join();
            for (&threads, 0..) |*t, idx| {
                t.* = try std.Thread.spawn(.{}, Worker.run, .{ rec, @as(u32, @intCast(idx)) });
                started += 1;
            }
        }
    }

    var seen: [thread_count][]bool = undefined;
    for (&seen) |*s| {
        s.* = try testing.allocator.alloc(bool, emits_per_thread);
        @memset(s.*, false);
    }
    defer for (&seen) |s| testing.allocator.free(s);

    var total_frames: u64 = 0;
    var total_dropped: u64 = 0;
    var total_overflowed: u64 = 0;
    var seg_indices: std.ArrayList(u64) = .empty;
    defer seg_indices.deinit(testing.allocator);
    var open_count: usize = 0;

    var it = tmp.dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".open")) {
            open_count += 1;
            continue;
        }
        if (!std.mem.endsWith(u8, entry.name, ".seg")) continue;
        const parsed = segment.parseSealedName(entry.name) orelse return error.InvalidSegmentName;
        try seg_indices.append(testing.allocator, parsed.index);

        const bytes = try readFileBytes(testing.allocator, tmp.dir, testing.io, entry.name);
        defer testing.allocator.free(bytes);
        var res = try read(testing.allocator, bytes);
        defer res.deinit(testing.allocator);
        try testing.expectEqual(@as(u64, 0), res.missing);
        total_dropped += res.dropped;
        total_overflowed += res.overflowed;

        for (res.frames.items) |frame| {
            total_frames += 1;
            const tid = std.mem.readInt(u32, frame.payload[0..4], .little);
            const idx = std.mem.readInt(u64, frame.payload[4..12], .little);
            try testing.expect(tid < thread_count);
            try testing.expect(!seen[tid][idx]);
            seen[tid][idx] = true;
        }
    }

    try expectContiguousSegmentIndices(seg_indices.items);
    try testing.expect(seg_indices.items.len >= minSealedSegments(thread_count * emits_per_thread, payload_len, segment_bytes));
    try testing.expectEqual(@as(usize, 0), open_count);
    try testing.expect(total_overflowed > 0);
    try testing.expectEqual(@as(u64, 0), total_dropped);
    try testing.expectEqual(@as(u64, thread_count * emits_per_thread), total_frames);
}

const seal_test_events: u64 = 300;
const seal_test_tick_every: usize = 50;
const seal_test_max_extra_ticks: usize = 100;

fn waitForTicks(rec: *Recorder, ticks: u64) !void {
    while (rec.inner.tick_count.load(.acquire) < ticks) {
        try std.Thread.yield();
    }
}

fn tickAndWait(rec: *Recorder) !void {
    const before = rec.inner.tick_count.load(.acquire);
    rec.inner.wake();
    try waitForTicks(rec, before + 1);
}

const SegmentTotals = struct {
    frames: u64,
    dropped: u64,
    missing: u64,
    open_files: u64,
};

fn totalSegments(dir: std.Io.Dir) !SegmentTotals {
    var totals: SegmentTotals = .{ .frames = 0, .dropped = 0, .missing = 0, .open_files = 0 };
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".open")) totals.open_files += 1;
        const is_segment = std.mem.endsWith(u8, entry.name, ".seg") or std.mem.endsWith(u8, entry.name, ".open");
        if (!is_segment) continue;
        const bytes = try readFileBytes(testing.allocator, dir, testing.io, entry.name);
        defer testing.allocator.free(bytes);
        var res = try read(testing.allocator, bytes);
        defer res.deinit(testing.allocator);
        totals.frames += res.frames.items.len;
        totals.dropped += res.dropped;
        totals.missing += res.missing;
    }
    return totals;
}

test "a failed sync is counted once and later emits still land" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5101,
        .segment_bytes = 64 * 1024,
        .fault_once_for_test = .sync,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    rec.emit(1, 1, "after-failed-sync");
    rec.emit(1, 1, "after-failed-sync");
    const stats = rec.stats();
    rec_owner.stop();

    try testing.expectEqual(@as(u64, 1), stats.sync_failures);
    try testing.expectEqual(@as(u64, 0), stats.evict_failures);
    try testing.expectEqual(@as(u64, 0), stats.seal_failures);
    const totals = try totalSegments(tmp.dir);
    try testing.expectEqual(@as(u64, 2), totals.frames);
    try testing.expectEqual(@as(u64, 0), totals.open_files);
}

test "a failed eviction is counted once and later emits still land" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5102,
        .segment_bytes = 64 * 1024,
        .fault_once_for_test = .evict,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    rec.emit(1, 1, "after-failed-evict");
    rec.emit(1, 1, "after-failed-evict");
    const stats = rec.stats();
    rec_owner.stop();

    try testing.expectEqual(@as(u64, 1), stats.evict_failures);
    try testing.expectEqual(@as(u64, 0), stats.sync_failures);
    try testing.expectEqual(@as(u64, 0), stats.seal_failures);
    const totals = try totalSegments(tmp.dir);
    try testing.expectEqual(@as(u64, 2), totals.frames);
    try testing.expectEqual(@as(u64, 0), totals.open_files);
}

test "a failed seal is counted once, the segment seals later, and no event is lost" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5103,
        .segment_bytes = 4096,
        .max_session_bytes = 64 * 1024 * 1024,
        .fault_once_for_test = .seal,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    for (0..seal_test_events) |i| {
        rec.emit(1, 1, "0123456789abcdef0123456789abcdef");
        if (i % seal_test_tick_every == 0) try tickAndWait(rec);
    }
    var extra_ticks: usize = 0;
    while (rec.stats().seal_failures == 0 and extra_ticks < seal_test_max_extra_ticks) : (extra_ticks += 1) {
        try tickAndWait(rec);
    }
    const stats = rec.stats();
    rec_owner.stop();

    try testing.expectEqual(@as(u64, 1), stats.seal_failures);
    try testing.expectEqual(@as(u64, 0), stats.sync_failures);
    try testing.expectEqual(@as(u64, 0), stats.evict_failures);
    const totals = try totalSegments(tmp.dir);
    try testing.expectEqual(seal_test_events, totals.frames + totals.dropped);
    try testing.expectEqual(@as(u64, 0), totals.open_files);
}

const prealloc_test_events: u64 = 200;

test "a failed preallocation is counted and the events it cannot hold are counted as dropped" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5104,
        .segment_bytes = 4096,
        .fail_prealloc_for_test = true,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    for (0..prealloc_test_events) |_| {
        rec.emit(1, 1, "0123456789abcdef0123456789abcdef");
    }
    const stats = rec.stats();
    rec_owner.stop();

    try testing.expect(stats.prealloc_failures >= 1);
    try testing.expectEqual(@as(u64, 0), stats.sync_failures);
    try testing.expectEqual(@as(u64, 0), stats.seal_failures);
    const totals = try totalSegments(tmp.dir);
    try testing.expect(totals.frames > 0);
    try testing.expect(totals.dropped > 0);
    try testing.expectEqual(prealloc_test_events, totals.frames + totals.dropped);
}

const cap_test_segment_bytes: usize = 4096;
const cap_test_max_segments: u64 = 3;
const cap_test_events: usize = 2000;

test "failed seals do not grow the folder past max_session_bytes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5107,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
        .fail_seal_for_test = true,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    for (0..cap_test_events) |i| {
        rec.emit(1, 1, "0123456789abcdef0123456789abcdef");
        if (i % seal_test_tick_every == 0) try tickAndWait(rec);
    }
    rec_owner.stop();

    const totals = try totalSegments(tmp.dir);
    try testing.expect(totals.open_files <= cap_test_max_segments + 2);
    try testing.expectEqual(@as(u64, cap_test_events), totals.frames + totals.dropped);
}

/// The events a folder accounts for, counted as a reader counts them: each live file the summary has not counted,
/// plus the summary's own totals. A segment the summary counts is never counted again, even while its file remains.
/// A torn frame is an event too: it was reserved and then broken, and the reader reports it apart from the holes.
fn accountedEvents(dir: std.Io.Dir) !u64 {
    var summary = try gaps.Summary.loadOrFresh(testing.allocator, dir, testing.io);
    defer summary.deinit(testing.allocator);
    var total = summary.totals.frames + summary.totals.dropped + summary.totals.missing + summary.totals.torn;
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        const parsed = segment.parseSegmentName(entry.name) orelse continue;
        if (summary.skips(parsed.instance, parsed.index)) continue;
        if (segment.regularFileStat(dir, testing.io, entry.name, entry.kind) == null) continue;
        const bytes = try readFileBytes(testing.allocator, dir, testing.io, entry.name);
        defer testing.allocator.free(bytes);
        var res = try read(testing.allocator, bytes);
        defer res.deinit(testing.allocator);
        total += res.frames.items.len + res.dropped + res.missing + res.torn.items.len;
    }
    return total;
}

test "eviction after drops keeps the dropped count in the summary" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const payload = "0123456789abcdef0123456789abcdef";

    // Instance A: segment 0 holds 45 frames and drops the other 15, because no next segment is ever prepared.
    const first = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5201,
        .segment_bytes = switch_pause_segment_bytes,
        .fail_prealloc_for_test = true,
    });
    var first_owner: RecorderOwner = .{ .rec = first };
    defer first_owner.stop();
    while (first.inner.current.load(.acquire) == null) try std.Thread.yield();
    for (0..60) |_| first.emit(1, 1, payload);
    first_owner.stop();

    // Instance B: the cap of three segments makes eviction remove A's segment 0, which holds the drops.
    const second = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5202,
        .segment_bytes = switch_pause_segment_bytes,
        .max_session_bytes = 3 * switch_pause_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var second_owner: RecorderOwner = .{ .rec = second };
    defer second_owner.stop();
    while (second.inner.next.load(.acquire) == null) try std.Thread.yield();
    try waitForTicks(second, 1);
    for (0..50) |_| second.emit(1, 2, payload);
    try tickAndWait(second);
    second_owner.stop();

    var summary = try gaps.Summary.load(testing.allocator, tmp.dir, testing.io);
    defer summary.deinit(testing.allocator);
    try testing.expect(summary.segments >= 1);
    const accounted = try accountedEvents(tmp.dir);
    try testing.expectEqual(@as(u64, 110), accounted);
}

test "a crash between the eviction summary and the unlink does not count a segment twice" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const payload = "0123456789abcdef0123456789abcdef";

    // The first unlink fails, which leaves an evicted segment on disk exactly as a crash after the summary would.
    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5601,
        .segment_bytes = switch_pause_segment_bytes,
        .max_session_bytes = 3 * switch_pause_segment_bytes,
        .sync_interval_ms = 5000,
        .fault_once_for_test = .unlink,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    for (0..200) |i| {
        if (i % 10 == 0) try tickAndWait(rec);
        rec.emit(1, 1, payload);
    }
    try tickAndWait(rec);
    try tickAndWait(rec);
    const failures = rec.stats().evict_failures;
    rec_owner.stop();

    try testing.expectEqual(@as(u64, 1), failures);
    try testing.expectEqual(@as(u64, 200), try accountedEvents(tmp.dir));
}

const SyncCounter = struct {
    count: std.atomic.Value(u64) = .init(0),

    fn onSync(ctx: ?*anyopaque) void {
        const self: *SyncCounter = @ptrCast(@alignCast(ctx.?));
        _ = self.count.fetchAdd(1, .monotonic);
    }
};

const sync_burst_wakes: usize = 10;

test "a burst of wakes syncs the current segment at most once per sync interval" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var syncs: SyncCounter = .{};
    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5203,
        .segment_bytes = 64 * 1024,
        .sync_interval_ms = 60_000,
        .on_sync_for_test = SyncCounter.onSync,
        .test_ctx = &syncs,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    for (0..sync_burst_wakes) |_| try tickAndWait(rec);
    const sync_count = syncs.count.load(.monotonic);
    rec_owner.stop();

    try testing.expectEqual(@as(u64, 1), sync_count);
}

test "a sealed segment the reader cannot parse is evicted and counted as unreadable" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const payload = "0123456789abcdef0123456789abcdef";

    // A sealed segment whose bytes are not a segment. It is created first, so eviction reaches it first.
    const corrupt_instance: u64 = 0x5301;
    var corrupt_name_buf: [segment.name_buf_bytes]u8 = undefined;
    const corrupt_name = segment.sealedFileName(&corrupt_name_buf, corrupt_instance, 0);
    var garbage: [switch_pause_segment_bytes]u8 = @splat(0xAB);
    {
        var file = try tmp.dir.createFile(testing.io, corrupt_name, .{
            .read = false,
            .truncate = true,
            .exclusive = false,
            .permissions = .fromMode(0o600),
        });
        defer file.close(testing.io);
        try file.writeStreamingAll(testing.io, &garbage);
    }

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5302,
        .segment_bytes = switch_pause_segment_bytes,
        .max_session_bytes = 3 * switch_pause_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    while (rec.inner.next.load(.acquire) == null) try std.Thread.yield();
    try waitForTicks(rec, 1);
    for (0..50) |_| rec.emit(1, 2, payload);
    try tickAndWait(rec);
    rec_owner.stop();

    try testing.expect(!fileExists(tmp.dir, corrupt_name));

    // The summary counts the evicted file as unreadable: its counts are unknown, so it adds none. The readable
    // segments evicted with it are still counted.
    var summary = try gaps.Summary.load(testing.allocator, tmp.dir, testing.io);
    defer summary.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 1), summary.unreadable);
    try testing.expect(summary.segments > summary.unreadable);
    try testing.expectEqual(summary.totals.frames, summary.totals.events);
}

test "a session cap below three segments is refused at start" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try testing.expectError(error.SessionCapTooSmall, Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5109,
        .segment_bytes = 4096,
        .max_session_bytes = 3 * 4096 - 1,
    }));

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x510A,
        .segment_bytes = 4096,
        .max_session_bytes = 3 * 4096,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    rec_owner.stop();
}

const switch_pause_segment_bytes: usize = 4096;
/// Frames of a 32-byte payload that fit in a 4096-byte segment: (4096 - 64) / 88 rounded down.
const switch_pause_frames_per_segment: usize = 45;
const switch_pause_events: usize = 60;
const switch_pause_main_events: usize = 5;

/// Holds the first switch winner between its two stores until the test releases it.
const SwitchPause = struct {
    consumed: std.atomic.Value(bool) = .init(false),
    paused: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),

    fn holdFirstSwitch(ctx: ?*anyopaque) void {
        const self: *SwitchPause = @ptrCast(@alignCast(ctx.?));
        if (self.consumed.swap(true, .acq_rel)) return;
        self.paused.store(true, .release);
        while (!self.released.load(.acquire)) {
            // A failed yield only skips a scheduling hint, so the pause does not depend on it.
            std.Thread.yield() catch {};
        }
    }
};

const EmitWorker = struct {
    fn run(rec: *Recorder, count: usize) void {
        for (0..count) |_| rec.emit(1, 1, "0123456789abcdef0123456789abcdef");
    }
};

fn stopWriter(w: *writer.Writer) void {
    w.stop();
}

fn waitForFlag(flag: *const std.atomic.Value(bool)) !void {
    while (!flag.load(.acquire)) try std.Thread.yield();
}

test "a switch paused before its next store still lets the recorder prepare the successor" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var pause: SwitchPause = .{};
    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x510B,
        .segment_bytes = switch_pause_segment_bytes,
        .sync_interval_ms = 5000,
        .on_switch_gap_for_test = SwitchPause.holdFirstSwitch,
        .test_ctx = &pause,
    });
    // The recorder stops once, and the worker is let go and joined once,
    // on every way out of these blocks.
    const stats = blk: {
        defer rec.stop();
        while (rec.inner.next.load(.acquire) == null) try std.Thread.yield();
        // The first tick may still be finishing its seal and sync steps, so wait for it to end before the paused tick.
        try waitForTicks(rec, 1);
        {
            const worker = try std.Thread.spawn(.{}, EmitWorker.run, .{ rec, switch_pause_events });
            defer worker.join();
            defer pause.released.store(true, .release);
            try waitForFlag(&pause.paused);
            try tickAndWait(rec);

            const current = rec.inner.current.load(.acquire) orelse return error.NoCurrentSegment;
            const next = rec.inner.next.load(.acquire) orelse return error.NoNextSegment;
            try testing.expect(next != current);
        }
        break :blk rec.stats();
    };

    const totals = try totalSegments(tmp.dir);
    try testing.expectEqual(@as(u64, switch_pause_events), totals.frames + totals.dropped + stats.startup_dropped);
}

test "stopping while a switch is paused before its next store keeps the current segment's frames" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var pause: SwitchPause = .{};
    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x510C,
        .segment_bytes = switch_pause_segment_bytes,
        .sync_interval_ms = 5000,
        .on_switch_gap_for_test = SwitchPause.holdFirstSwitch,
        .test_ctx = &pause,
    });
    defer testing.allocator.destroy(rec);
    // The recorder is stopped once, by the stopper thread or here, and each
    // thread is let go and joined once, on every way out of these blocks.
    {
        var stopper: ?std.Thread = null;
        defer if (stopper) |thread| thread.join() else rec.inner.stop();
        while (rec.inner.next.load(.acquire) == null) try std.Thread.yield();
        {
            const worker = try std.Thread.spawn(.{}, EmitWorker.run, .{ rec, switch_pause_events });
            defer worker.join();
            defer pause.released.store(true, .release);
            try waitForFlag(&pause.paused);
            for (0..switch_pause_main_events) |_| {
                rec.emit(1, 2, "0123456789abcdef0123456789abcdef");
            }

            // The stop takes `next` out, then waits for the paused switch to finish with its segment.
            stopper = try std.Thread.spawn(.{}, stopWriter, .{&rec.inner});
            while (rec.inner.next.load(.acquire) != null) try std.Thread.yield();
        }
    }
    const stats = rec.stats();

    const totals = try totalSegments(tmp.dir);
    try testing.expectEqual(
        @as(u64, switch_pause_events + switch_pause_main_events),
        totals.frames + totals.dropped + stats.startup_dropped,
    );
}

/// Holds the recorder inside `sealReadySegments`, between its two loads, once the test arms it.
const ScanPause = struct {
    armed: std.atomic.Value(bool) = .init(false),
    paused: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),

    fn holdArmedScan(ctx: ?*anyopaque) void {
        const self: *ScanPause = @ptrCast(@alignCast(ctx.?));
        if (!self.armed.load(.acquire)) return;
        if (self.paused.swap(true, .acq_rel)) return;
        while (!self.released.load(.acquire)) {
            // A failed yield only skips a scheduling hint, so the pause does not depend on it.
            std.Thread.yield() catch {};
        }
    }
};

fn fileExists(dir: std.Io.Dir, name: []const u8) bool {
    _ = dir.statFile(testing.io, name, .{}) catch return false;
    return true;
}

test "a seal scan never seals the segment a switch made current between its two loads" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const instance: u64 = 0x510D;
    var pause: ScanPause = .{};
    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = instance,
        .segment_bytes = switch_pause_segment_bytes,
        .sync_interval_ms = 5000,
        .on_seal_scan_for_test = ScanPause.holdArmedScan,
        .test_ctx = &pause,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    // Runs before the stop: a scan the test still holds goes on, so the stop
    // does not wait for it for ever.
    defer pause.released.store(true, .release);
    while (rec.inner.next.load(.acquire) == null) try std.Thread.yield();
    try waitForTicks(rec, 1);

    const ticks_before_scan = rec.inner.tick_count.load(.acquire);
    pause.armed.store(true, .release);
    rec.inner.wake();
    try waitForFlag(&pause.paused);

    // This thread's emits fill segment 0 and switch to the prepared segment 1 while the recorder is held.
    for (0..switch_pause_frames_per_segment + 1) |_| {
        rec.emit(1, 1, "0123456789abcdef0123456789abcdef");
    }
    pause.released.store(true, .release);
    try waitForTicks(rec, ticks_before_scan + 1);

    var open_name_buf: [segment.name_buf_bytes]u8 = undefined;
    const current_open_name = segment.openFileName(&open_name_buf, instance, 1);
    if (!fileExists(tmp.dir, current_open_name)) {
        // Stop before any emit: the segment is already sealed and unmapped, so writing to it would crash.
        rec_owner.stop();
        return error.CurrentSegmentSealed;
    }

    for (0..switch_pause_main_events) |_| {
        rec.emit(1, 2, "0123456789abcdef0123456789abcdef");
    }
    const stats = rec.stats();
    rec_owner.stop();

    const totals = try totalSegments(tmp.dir);
    try testing.expectEqual(
        @as(u64, switch_pause_frames_per_segment + 1 + switch_pause_main_events),
        totals.frames + totals.dropped + stats.startup_dropped,
    );
}

test "a recorder whose io cannot run concurrent tasks fails to start and frees its buffers" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var threaded: std.Io.Threaded = .init_single_threaded;
    try testing.expectError(error.ConcurrencyUnavailable, Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = threaded.io(),
        .instance = 0x5108,
    }));
}

test "events emitted before segment 0 exists are counted in stats once the startup buffer is full" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var rec: Recorder = undefined;
    try rec.inner.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5106,
        .segment_bytes = 4096,
        .fail_prealloc_from_index = 0,
    });
    const emitted: u64 = 200;
    for (0..emitted) |_| {
        rec.emit(1, 1, "0123456789abcdef0123456789abcdef");
    }
    rec.inner.stop();

    // Segment 0 never existed, so no event reached a segment: the buffered ones are counted as dropped at stop.
    const stats = rec.stats();
    try testing.expect(stats.startup_dropped > 0);
    try testing.expectEqual(emitted, stats.startup_dropped);
}

test "a full segment keeps its offset within one frame of capacity and its committed frames intact" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const payload = "0123456789abcdef0123456789abcdef";
    const frame_bytes = format.frameBytes(payload.len);
    const frames_that_fit = (switch_pause_segment_bytes - format.segment_header_bytes) / frame_bytes;
    const drops: u64 = 5000;

    // No next segment is ever prepared, so once segment 0 is full every later emit is a drop.
    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5401,
        .segment_bytes = switch_pause_segment_bytes,
        .fail_prealloc_for_test = true,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    while (rec.inner.current.load(.acquire) == null) try std.Thread.yield();
    const seg = rec.inner.current.load(.acquire).?;
    for (0..frames_that_fit + drops) |_| rec.emit(1, 1, payload);
    const offset = format.unpackCursor(seg.cursorPtr().load(.acquire)).offset;
    rec_owner.stop();

    try testing.expect(offset <= switch_pause_segment_bytes + frame_bytes);

    const bytes = try readFileBytes(testing.allocator, tmp.dir, testing.io, "0000000000005401-00000000.seg");
    defer testing.allocator.free(bytes);
    var res = try read(testing.allocator, bytes);
    defer res.deinit(testing.allocator);
    try testing.expectEqual(frames_that_fit, res.frames.items.len);
    try testing.expectEqual(drops, res.dropped);
}

test "a segment size whose frame count could wrap the 24-bit count is refused at start" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // One more frame of the smallest size than the 24-bit count holds. Segment 0 is never created here.
    const too_big: usize = (@as(usize, format.max_cursor_count) + 1) * format.frameBytes(0);

    var rec: Recorder = undefined;
    const result = rec.inner.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5404,
        .segment_bytes = too_big,
        .fail_prealloc_from_index = 0,
    });
    if (result) |_| {
        rec.inner.stop();
        return error.TestUnexpectedResult;
    } else |err| {
        try testing.expectEqual(error.CapacityTooLarge, err);
    }
}

test "a session of 45 segments keeps recording at the three-segment minimum cap" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const payload = "0123456789abcdef0123456789abcdef";
    const frames_per_segment = (cap_test_segment_bytes - format.segment_header_bytes) / format.frameBytes(payload.len);
    const events = 45 * frames_per_segment;

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5403,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    for (0..events) |i| {
        if (i % 10 == 0) try tickAndWait(rec);
        rec.emit(1, 1, payload);
    }
    try tickAndWait(rec);
    const over_cap = rec.inner.over_cap.load(.acquire);
    rec_owner.stop();

    try testing.expect(!over_cap);
    const totals = try totalSegments(tmp.dir);
    try testing.expectEqual(@as(u64, 0), totals.dropped);
    try testing.expectEqual(@as(u64, events), try accountedEvents(tmp.dir));
}

test "stop while producers still emit before segment 0 keeps every event counted" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var rec: Recorder = undefined;
    try rec.inner.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5402,
        .segment_bytes = 4096,
        .fail_prealloc_from_index = 0,
    });
    const per_thread: u64 = 2000;
    const Producer = struct {
        fn run(r: *Recorder) void {
            for (0..per_thread) |_| r.emit(1, 1, "0123456789abcdef0123456789abcdef");
        }
    };
    var threads: [2]std.Thread = undefined;
    {
        // The recorder stops once while the producers still emit, and each
        // started producer is joined once after it, on every way out of this
        // block.
        var started: usize = 0;
        defer for (threads[0..started]) |t| t.join();
        defer rec.inner.stop();
        for (&threads) |*t| {
            t.* = try std.Thread.spawn(.{}, Producer.run, .{&rec});
            started += 1;
        }
    }

    try testing.expectEqual(2 * per_thread, rec.stats().startup_dropped);
}

test "a failed seal at stop is counted, and its events stay readable in the open file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5105,
        .segment_bytes = 64 * 1024,
        .fault_once_for_test = .seal,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    rec.emit(1, 1, "stop-time-seal");
    rec.emit(1, 1, "stop-time-seal");

    // Stop the writer directly so the stats are read after the stop-time seal and before the recorder is freed.
    rec_owner.stopWriter();
    const stats = rec.stats();
    rec_owner.stop();

    try testing.expectEqual(@as(u64, 1), stats.seal_failures);
    try testing.expectEqual(@as(u64, 0), stats.sync_failures);
    const totals = try totalSegments(tmp.dir);
    try testing.expectEqual(@as(u64, 1), totals.open_files);

    const bytes = try readFileBytes(testing.allocator, tmp.dir, testing.io, "0000000000005105-00000000.open");
    defer testing.allocator.free(bytes);
    var res = try read(testing.allocator, bytes);
    defer res.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), res.frames.items.len);
}

/// Writes one sealed segment holding one committed frame, the way a finished run leaves its last segment.
fn writeSealedSegment(dir: std.Io.Dir, instance: u64, index: u64, payload: []const u8) !void {
    const seg = try segment.Segment.create(testing.allocator, dir, testing.io, instance, index, 4096, 0, false);
    const offset = format.segment_header_bytes;
    const written = try format.encodeFrame(seg.memory[offset..], .{
        .payload_len = @intCast(payload.len),
        .kind = 1,
        .flags = 0,
        .thread = 1,
        .reservation_index = 0,
        .seq = index + 1,
        .mono_ns = 0,
        .wall_ms = 0,
    }, payload);
    seg.cursorPtr().store(format.packCursor(.{ .offset = offset + written, .count = 1 }), .release);
    try seg.seal(testing.allocator);
}

test "200 instances that each left one sealed segment are evicted in batches, and the summary stays small" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const payload = "0123456789abcdef0123456789abcdef";
    const instances: u64 = 200;
    for (0..instances) |i| try writeSealedSegment(tmp.dir, 0x1000 + i, 0, payload);

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0xFFFF,
        .segment_bytes = 4096,
        .max_session_bytes = 3 * 4096,
        .sync_interval_ms = 5000,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    try tickAndWait(rec);
    const over_cap = rec.inner.over_cap.load(.acquire);
    rec_owner.stop();

    try testing.expect(!over_cap);
    var summary = try gaps.Summary.load(testing.allocator, tmp.dir, testing.io);
    defer summary.deinit(testing.allocator);
    try testing.expect(summary.segments > instances - 10);
    try testing.expectEqual(@as(usize, 0), summary.instances.items.len);
    const summary_size = (try tmp.dir.statFile(testing.io, gaps.file_name, .{})).size;
    try testing.expect(summary_size < gaps.reserve_bytes);
    try testing.expectEqual(instances, try accountedEvents(tmp.dir));
}

test "an unreadable summary is replaced by a fresh one that counts it, and eviction goes on" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const payload = "0123456789abcdef0123456789abcdef";
    const frames_per_segment = (cap_test_segment_bytes - format.segment_header_bytes) / format.frameBytes(payload.len);
    const events = 10 * frames_per_segment;
    {
        var file = try tmp.dir.createFile(testing.io, gaps.file_name, .{
            .truncate = true,
            .exclusive = false,
            .permissions = .fromMode(0o600),
        });
        defer file.close(testing.io);
        try file.writeStreamingAll(testing.io, "{\"version\":1,\"segm");
    }

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5701,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    for (0..events) |i| {
        if (i % 10 == 0) try tickAndWait(rec);
        rec.emit(1, 1, payload);
    }
    try tickAndWait(rec);
    const over_cap = rec.inner.over_cap.load(.acquire);
    rec_owner.stop();

    try testing.expect(!over_cap);
    var summary = try gaps.Summary.load(testing.allocator, tmp.dir, testing.io);
    defer summary.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 1), summary.unreadable_summaries);
    try testing.expect(summary.segments > 0);
    try testing.expectEqual(@as(u64, events), try accountedEvents(tmp.dir));
}

test "a failed eviction pass fails closed until a later pass finds the folder under the cap" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const payload = "0123456789abcdef0123456789abcdef";

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5a01,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
        .fault_once_for_test = .evict,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    const failed_closed = rec.inner.over_cap.load(.acquire);
    const failures = rec.stats().evict_failures;
    for (0..30) |_| rec.emit(1, 1, payload);
    try tickAndWait(rec);
    const cleared = !rec.inner.over_cap.load(.acquire);
    for (0..30) |_| rec.emit(1, 1, payload);
    rec_owner.stop();

    try testing.expect(failed_closed);
    try testing.expectEqual(@as(u64, 1), failures);
    try testing.expect(cleared);
    try testing.expectEqual(@as(u64, 60), try accountedEvents(tmp.dir));
}

test "a summary that cannot be read fails the pass closed, and a later pass clears the flag" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const payload = "0123456789abcdef0123456789abcdef";

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5a02,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    // A directory with a file in it where the summary goes: the next pass cannot read it, and cannot replace it, since
    // an empty directory is removed and replaced. The file is removed later, so the directory can be removed too.
    try tmp.dir.createDir(testing.io, gaps.file_name, .default_dir);
    try test_support.writeFile(tmp.dir, testing.io, gaps.file_name ++ "/inside.txt", "keep");
    try tickAndWait(rec);
    const failed_closed = rec.inner.over_cap.load(.acquire);
    const failures = rec.stats().evict_failures;
    try tmp.dir.deleteFile(testing.io, gaps.file_name ++ "/inside.txt");
    try tmp.dir.deleteDir(testing.io, gaps.file_name);
    try tickAndWait(rec);
    const cleared = !rec.inner.over_cap.load(.acquire);
    for (0..30) |_| rec.emit(1, 1, payload);
    rec_owner.stop();

    try testing.expect(failed_closed);
    try testing.expect(failures >= 1);
    try testing.expect(cleared);
    try testing.expectEqual(@as(u64, 30), try accountedEvents(tmp.dir));
}

test "an empty directory at gaps.json stays while a directory blocks its temporary file, and the count survives" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5a03,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    // An empty directory where the summary goes, and a directory at its temporary name, so every write fails.
    try tmp.dir.createDir(testing.io, gaps.file_name, .default_dir);
    try tmp.dir.createDir(testing.io, gaps.file_name ++ ".tmp", .default_dir);
    try tickAndWait(rec);
    try tickAndWait(rec);
    const kept_dir = if (tmp.dir.statFile(testing.io, gaps.file_name, .{ .follow_symlinks = false })) |stat| stat.kind == .directory else |_| false;
    const still_over_cap = rec.inner.over_cap.load(.acquire);

    try tmp.dir.deleteDir(testing.io, gaps.file_name ++ ".tmp");
    try tickAndWait(rec);
    rec_owner.stop();

    try testing.expect(kept_dir);
    try testing.expect(still_over_cap);
    var summary = try gaps.Summary.load(testing.allocator, tmp.dir, testing.io);
    defer summary.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 1), summary.unreadable_summaries);
}

test "a summary the pass cannot open for a permission reason fails the pass closed, and the file is kept" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var written: gaps.Summary = .{ .unreadable_summaries = 1 };
    defer written.deinit(testing.allocator);
    try written.write(testing.allocator, tmp.dir, testing.io);
    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5a04,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    var file = try tmp.dir.openFile(testing.io, gaps.file_name, .{});
    const size_before = (try file.stat(testing.io)).size;
    try file.setPermissions(testing.io, .fromMode(0));
    file.close(testing.io);
    // Root and CAP_DAC_OVERRIDE ignore mode bits, so the refused case cannot be built there.
    const testing_permissions = @import("testing_permissions");
    if (testing_permissions.canBypassReadPermissions()) {
        rec_owner.stop();
        return error.SkipZigTest;
    }
    try tickAndWait(rec);
    const failed_closed = rec.inner.over_cap.load(.acquire);
    const failures = rec.stats().evict_failures;
    rec_owner.stop();

    try testing.expect(failed_closed);
    try testing.expect(failures >= 1);
    const stat = try tmp.dir.statFile(testing.io, gaps.file_name, .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    try testing.expectEqual(size_before, stat.size);
}

/// How a worker in these tests ended: its recorder ran under the cap or over it, or one of its steps failed.
const WorkerOutcome = enum { ok, over_cap, start_failed, wait_failed, tick_failed };

var fifo_start_state: test_support.Outcome(WorkerOutcome) = .{};
var fifo_started: ?*Recorder = null;

fn startIntoState(folder: std.Io.Dir, io: std.Io) void {
    const rec = Recorder.start(testing.allocator, .{
        .folder = folder,
        .io = io,
        .instance = 0x5b01,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    }) catch {
        fifo_start_state.finish(io, .start_failed);
        return;
    };
    fifo_started = rec;
    fifo_start_state.finish(io, .ok);
}

test "a FIFO named gaps.json does not stop the recorder from starting, and the first tick replaces it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.makeFifo(tmp.dir, gaps.file_name);

    // Start runs on a worker so that a start which waits for a writer fails the test instead of hanging it.
    const worker = try std.Thread.spawn(.{}, startIntoState, .{ tmp.dir, testing.io });
    worker.detach();
    try testing.expectEqual(WorkerOutcome.ok, try fifo_start_state.wait(testing.io, 5000));

    const rec = fifo_started.?;
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    rec_owner.stop();

    var summary = try gaps.Summary.load(testing.allocator, tmp.dir, testing.io);
    defer summary.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 1), summary.unreadable_summaries);
    try testing.expectEqual(std.Io.File.Kind.file, (try tmp.dir.statFile(testing.io, gaps.file_name, .{})).kind);
}

var fifo_evict_state: test_support.Outcome(WorkerOutcome) = .{};
var fifo_evict_over_cap: bool = false;
var fifo_evict_failures: u64 = 0;

fn evictIntoState(folder: std.Io.Dir, io: std.Io) void {
    const rec = Recorder.start(testing.allocator, .{
        .folder = folder,
        .io = io,
        .instance = 0x5d03,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    }) catch {
        fifo_evict_state.finish(io, .start_failed);
        return;
    };
    waitForTicks(rec, 1) catch {
        rec.stop();
        fifo_evict_state.finish(io, .wait_failed);
        return;
    };
    tickAndWait(rec) catch {
        rec.stop();
        fifo_evict_state.finish(io, .tick_failed);
        return;
    };
    fifo_evict_over_cap = rec.inner.over_cap.load(.acquire);
    fifo_evict_failures = rec.stats().evict_failures;
    rec.stop();
    fifo_evict_state.finish(io, .ok);
}

test "links, sockets, and directories named like segments stay untouched through eviction" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{ .iterate = true });
    defer folder.close(testing.io);
    try test_support.writeFile(tmp.dir, testing.io, "victim.txt", "SECRET_VICTIM_DATA");

    // A watermark for instance 0x5f01 through segment 2 makes eviction look at each name below.
    var summary: gaps.Summary = .{};
    defer summary.deinit(testing.allocator);
    try summary.addEvicted(testing.allocator, 0x5f01, 0, .{ .events = 1, .frames = 1 });
    try summary.addEvicted(testing.allocator, 0x5f01, 1, .{ .events = 1, .frames = 1 });
    try summary.addEvicted(testing.allocator, 0x5f01, 2, .{ .events = 1, .frames = 1 });
    try summary.write(testing.allocator, folder, testing.io);
    try folder.symLink(testing.io, "../victim.txt", "0000000000005f01-00000000.seg", .{});
    try folder.symLink(testing.io, "../missing.txt", "0000000000005f01-00000001.seg", .{});
    try test_support.makeSocket(folder, testing.io, "0000000000005f01-00000002.seg");
    try folder.createDir(testing.io, "0000000000005f02-00000000.open", .default_dir);

    const worker = try std.Thread.spawn(.{}, evictIntoState, .{ folder, testing.io });
    worker.detach();
    try testing.expectEqual(WorkerOutcome.ok, try fifo_evict_state.wait(testing.io, 5000));
    try testing.expect(!fifo_evict_over_cap);
    try testing.expectEqual(@as(u64, 0), fifo_evict_failures);

    try testing.expectEqual(std.Io.File.Kind.sym_link, (try folder.statFile(testing.io, "0000000000005f01-00000000.seg", .{ .follow_symlinks = false })).kind);
    try testing.expectEqual(std.Io.File.Kind.sym_link, (try folder.statFile(testing.io, "0000000000005f01-00000001.seg", .{ .follow_symlinks = false })).kind);
    try testing.expectEqual(std.Io.File.Kind.unix_domain_socket, (try folder.statFile(testing.io, "0000000000005f01-00000002.seg", .{ .follow_symlinks = false })).kind);
    try testing.expectEqual(std.Io.File.Kind.directory, (try folder.statFile(testing.io, "0000000000005f02-00000000.open", .{ .follow_symlinks = false })).kind);
    try test_support.expectFileBytes(tmp.dir, testing.io, "victim.txt", "SECRET_VICTIM_DATA");
}

const HostileSummary = enum { link_outside, link_loop, link_dangling, socket, fifo, empty_dir, full_dir };
const hostile_victim_bytes = "{\"version\":1,\"segments\":9,\"events\":777}";
var hostile_outcomes = [_]test_support.Outcome(WorkerOutcome){ .{}, .{}, .{}, .{}, .{}, .{}, .{} };

/// Starts a recorder on `folder` and waits for its first tick. The outcome is `ok` when the tick ran under the cap,
/// `over_cap` when the pass ended over it, `start_failed` when the start failed, and `wait_failed` when waiting failed.
fn startAndTickInto(folder: std.Io.Dir, io: std.Io, outcome: *test_support.Outcome(WorkerOutcome)) void {
    const rec = Recorder.start(testing.allocator, .{
        .folder = folder,
        .io = io,
        .instance = 0x5e01,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    }) catch {
        outcome.finish(io, .start_failed);
        return;
    };
    waitForTicks(rec, 1) catch {
        rec.stop();
        outcome.finish(io, .wait_failed);
        return;
    };
    const over_cap = rec.inner.over_cap.load(.acquire);
    rec.stop();
    outcome.finish(io, if (over_cap) .over_cap else .ok);
}

fn placeHostileSummary(kind: HostileSummary, folder: std.Io.Dir, io: std.Io) !void {
    switch (kind) {
        .link_outside => try folder.symLink(io, "../victim.txt", gaps.file_name, .{}),
        .link_loop => try folder.symLink(io, gaps.file_name, gaps.file_name, .{}),
        .link_dangling => try folder.symLink(io, "../missing.txt", gaps.file_name, .{}),
        .socket => try test_support.makeSocket(folder, io, gaps.file_name),
        .fifo => try test_support.makeFifo(folder, gaps.file_name),
        .empty_dir => try folder.createDir(io, gaps.file_name, .default_dir),
        .full_dir => {
            try folder.createDir(io, gaps.file_name, .default_dir);
            var inner = try folder.openDir(io, gaps.file_name, .{});
            defer inner.close(io);
            try test_support.writeFile(inner, io, "inside.txt", "keep");
        },
    }
}

/// Places a hostile `gaps.json` in a folder beside a file outside it, starts a recorder, and expects the first tick
/// to replace the hostile entry with a summary that counts it as unreadable.
fn expectHostileSummaryReplaced(kind: HostileSummary) !void {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{ .iterate = true });
    defer folder.close(testing.io);
    try test_support.writeFile(tmp.dir, testing.io, "victim.txt", hostile_victim_bytes);
    try placeHostileSummary(kind, folder, testing.io);

    const outcome = &hostile_outcomes[@backingInt(kind)];
    const worker = try std.Thread.spawn(.{}, startAndTickInto, .{ folder, testing.io, outcome });
    worker.detach();
    try testing.expectEqual(WorkerOutcome.ok, try outcome.wait(testing.io, 5000));

    try testing.expectEqual(std.Io.File.Kind.file, (try folder.statFile(testing.io, gaps.file_name, .{ .follow_symlinks = false })).kind);
    var summary = try gaps.Summary.load(testing.allocator, folder, testing.io);
    defer summary.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 1), summary.unreadable_summaries);
    try test_support.expectFileBytes(tmp.dir, testing.io, "victim.txt", hostile_victim_bytes);
}

test "a gaps.json that links outside the folder is replaced, and the file it names is never read or changed" {
    try expectHostileSummaryReplaced(.link_outside);
}

test "a looping gaps.json link is replaced by a summary that counts it as unreadable" {
    try expectHostileSummaryReplaced(.link_loop);
}

test "a dangling gaps.json link is replaced, and is not taken for an absent summary" {
    try expectHostileSummaryReplaced(.link_dangling);
}

test "a socket named gaps.json is replaced, and the recorder still starts" {
    try expectHostileSummaryReplaced(.socket);
}

test "an empty directory named gaps.json is removed, and a summary replaces it" {
    try expectHostileSummaryReplaced(.empty_dir);
}

test "a FIFO named gaps.json is replaced by a summary that counts it as unreadable" {
    try expectHostileSummaryReplaced(.fifo);
}

test "a directory named gaps.json with files in it stays, and the pass fails closed over the cap" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{ .iterate = true });
    defer folder.close(testing.io);
    try test_support.writeFile(tmp.dir, testing.io, "victim.txt", hostile_victim_bytes);
    try placeHostileSummary(.full_dir, folder, testing.io);

    const outcome = &hostile_outcomes[@backingInt(HostileSummary.full_dir)];
    const worker = try std.Thread.spawn(.{}, startAndTickInto, .{ folder, testing.io, outcome });
    worker.detach();
    try testing.expectEqual(WorkerOutcome.over_cap, try outcome.wait(testing.io, 5000));

    try testing.expectEqual(std.Io.File.Kind.directory, (try folder.statFile(testing.io, gaps.file_name, .{ .follow_symlinks = false })).kind);
    try test_support.expectFileBytes(tmp.dir, testing.io, "victim.txt", hostile_victim_bytes);
}

test "a FIFO named like a sealed or an open segment is skipped by eviction, and never blocks the recorder" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // A watermark for instance 0x5d01 through segment 0 makes eviction name the FIFO that holds that segment's name,
    // and the open-file name of instance 0x5d02 is a dead run's leftover. A regular file of another instance is over
    // the cap, so the pass runs and lists every entry of the folder, FIFOs included.
    var summary: gaps.Summary = .{};
    defer summary.deinit(testing.allocator);
    try summary.addEvicted(testing.allocator, 0x5d01, 0, .{ .events = 1, .frames = 1 });
    try summary.write(testing.allocator, tmp.dir, testing.io);
    try test_support.makeFifo(tmp.dir, "0000000000005d01-00000000.seg");
    try test_support.makeFifo(tmp.dir, "0000000000005d02-00000000.open");
    var big = try tmp.dir.createFile(testing.io, "0000000000005d09-00000000.seg", .{
        .read = true,
        .truncate = true,
        .exclusive = false,
        .permissions = .fromMode(0o600),
    });
    try big.setLength(testing.io, cap_test_max_segments * cap_test_segment_bytes + 1);
    big.close(testing.io);

    const worker = try std.Thread.spawn(.{}, evictIntoState, .{ tmp.dir, testing.io });
    worker.detach();
    try testing.expectEqual(WorkerOutcome.ok, try fifo_evict_state.wait(testing.io, 5000));
    try testing.expect(!fifo_evict_over_cap);
    try testing.expectEqual(@as(u64, 0), fifo_evict_failures);
    try testing.expectEqual(std.Io.File.Kind.named_pipe, (try tmp.dir.statFile(testing.io, "0000000000005d01-00000000.seg", .{ .follow_symlinks = false })).kind);
    try testing.expectEqual(std.Io.File.Kind.named_pipe, (try tmp.dir.statFile(testing.io, "0000000000005d02-00000000.open", .{ .follow_symlinks = false })).kind);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "0000000000005d09-00000000.seg", .{}));
}

test "a directory or symlink named like a watermarked segment is never removed, and does not hold the cap" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // A watermark for instance 0x5c01 through segment 1. A directory holds the name of segment 0, and a symlink the
    // name of segment 1, so each one is a watermarked name that is not a regular file.
    var summary: gaps.Summary = .{};
    defer summary.deinit(testing.allocator);
    try summary.addEvicted(testing.allocator, 0x5c01, 0, .{ .events = 1, .frames = 1 });
    try summary.addEvicted(testing.allocator, 0x5c01, 1, .{ .events = 1, .frames = 1 });
    try summary.write(testing.allocator, tmp.dir, testing.io);
    try tmp.dir.createDir(testing.io, "0000000000005c01-00000000.seg", .default_dir);
    try tmp.dir.symLink(testing.io, gaps.file_name, "0000000000005c01-00000001.seg", .{});

    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5c02,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    try waitForTicks(rec, 1);
    try tickAndWait(rec);
    const over_cap = rec.inner.over_cap.load(.acquire);
    const failures = rec.stats().evict_failures;
    rec_owner.stop();

    try testing.expect(!over_cap);
    try testing.expectEqual(@as(u64, 0), failures);
    try testing.expectEqual(std.Io.File.Kind.directory, (try tmp.dir.statFile(testing.io, "0000000000005c01-00000000.seg", .{})).kind);
    try testing.expectEqual(std.Io.File.Kind.sym_link, (try tmp.dir.statFile(testing.io, "0000000000005c01-00000001.seg", .{ .follow_symlinks = false })).kind);
}

test "a summary from a newer format is refused at start, and its bytes stay as they were" {
    try expectNewerSummaryRefusedAtStart("{\"version\":2,\"segments\":7,\"layout\":\"columnar\"}");
}

test "a summary whose version is above u64 max is refused at start as newer, and its bytes stay as they were" {
    try expectNewerSummaryRefusedAtStart("{\"version\":18446744073709551616,\"segments\":7}");
}

fn expectNewerSummaryRefusedAtStart(newer: []const u8) !void {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(testing.io, gaps.file_name, .{
            .truncate = true,
            .exclusive = false,
            .permissions = .fromMode(0o600),
        });
        defer file.close(testing.io);
        try file.writeStreamingAll(testing.io, newer);
    }

    const result = Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x5801,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    });
    if (result) |rec| {
        rec.stop();
        return error.TestUnexpectedResult;
    } else |err| {
        try testing.expectEqual(error.SummaryFormatNewer, err);
    }

    const bytes = try readFileBytes(testing.allocator, tmp.dir, testing.io, gaps.file_name);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(newer, bytes);
    var it = tmp.dir.iterate();
    var entries: usize = 0;
    while (try it.next(testing.io)) |_| entries += 1;
    try testing.expectEqual(@as(usize, 1), entries);
}

test "a FIFO planted at a sealed name is kept, the seal is counted as failed, and the open file reads back its frames" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.makeFifo(tmp.dir, "0000000000007301-00000000.seg");
    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x7301,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = 64 * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    const payload = "0123456789abcdef0123456789abcdef";
    try waitForTicks(rec, 1);
    for (0..seal_test_events) |i| {
        rec.emit(1, 1, payload);
        if (i % seal_test_tick_every == 0) try tickAndWait(rec);
    }
    var extra_ticks: usize = 0;
    while (rec.stats().seal_failures == 0 and extra_ticks < seal_test_max_extra_ticks) : (extra_ticks += 1) {
        try tickAndWait(rec);
    }
    const failures = rec.stats().seal_failures;
    rec_owner.stop();

    try testing.expect(failures >= 1);
    try testing.expectEqual(std.Io.File.Kind.named_pipe, (try tmp.dir.statFile(testing.io, "0000000000007301-00000000.seg", .{ .follow_symlinks = false })).kind);
    const open_bytes = try readFileBytes(testing.allocator, tmp.dir, testing.io, "0000000000007301-00000000.open");
    defer testing.allocator.free(open_bytes);
    var res = try read(testing.allocator, open_bytes);
    defer res.deinit(testing.allocator);
    try testing.expect(res.frames.items.len > 0);
    try testing.expectEqual(seal_test_events, try accountedEvents(tmp.dir));
}

test "a directory planted at a sealed name is kept, the seal is counted as failed, and the open file reads back its frames" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "0000000000007303-00000000.seg", .default_dir);
    const rec = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x7303,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = 64 * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    const payload = "0123456789abcdef0123456789abcdef";
    try waitForTicks(rec, 1);
    for (0..seal_test_events) |i| {
        rec.emit(1, 1, payload);
        if (i % seal_test_tick_every == 0) try tickAndWait(rec);
    }
    var extra_ticks: usize = 0;
    while (rec.stats().seal_failures == 0 and extra_ticks < seal_test_max_extra_ticks) : (extra_ticks += 1) {
        try tickAndWait(rec);
    }
    const failures = rec.stats().seal_failures;
    rec_owner.stop();

    try testing.expect(failures >= 1);
    try testing.expectEqual(std.Io.File.Kind.directory, (try tmp.dir.statFile(testing.io, "0000000000007303-00000000.seg", .{ .follow_symlinks = false })).kind);
    const open_bytes = try readFileBytes(testing.allocator, tmp.dir, testing.io, "0000000000007303-00000000.open");
    defer testing.allocator.free(open_bytes);
    var res = try read(testing.allocator, open_bytes);
    defer res.deinit(testing.allocator);
    try testing.expect(res.frames.items.len > 0);
    try testing.expectEqual(seal_test_events, try accountedEvents(tmp.dir));
}

test "a link planted at a sealed name is kept, the seal is counted as failed, and the file it names is never changed" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{ .iterate = true });
    defer folder.close(testing.io);
    try test_support.writeFile(tmp.dir, testing.io, "victim.txt", "SECRET_SEG_VICTIM");
    try folder.symLink(testing.io, "../victim.txt", "0000000000007302-00000000.seg", .{});
    const rec = try Recorder.start(testing.allocator, .{
        .folder = folder,
        .io = testing.io,
        .instance = 0x7302,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = 64 * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var rec_owner: RecorderOwner = .{ .rec = rec };
    defer rec_owner.stop();
    const payload = "0123456789abcdef0123456789abcdef";
    try waitForTicks(rec, 1);
    for (0..seal_test_events) |i| {
        rec.emit(1, 1, payload);
        if (i % seal_test_tick_every == 0) try tickAndWait(rec);
    }
    var extra_ticks: usize = 0;
    while (rec.stats().seal_failures == 0 and extra_ticks < seal_test_max_extra_ticks) : (extra_ticks += 1) {
        try tickAndWait(rec);
    }
    const failures = rec.stats().seal_failures;
    rec_owner.stop();

    try testing.expect(failures >= 1);
    try testing.expectEqual(std.Io.File.Kind.sym_link, (try folder.statFile(testing.io, "0000000000007302-00000000.seg", .{ .follow_symlinks = false })).kind);
    try test_support.expectFileBytes(tmp.dir, testing.io, "victim.txt", "SECRET_SEG_VICTIM");
    _ = try folder.statFile(testing.io, "0000000000007302-00000000.open", .{});
    try testing.expectEqual(seal_test_events, try accountedEvents(folder));
}

test "stale .open files of dead instances do not wedge the cap" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const payload = "0123456789abcdef0123456789abcdef";

    // Three runs that stopped with their seal failing. Each leaves its current segment as an `.open` file with two events.
    for (0..3) |k| {
        const dead = try Recorder.start(testing.allocator, .{
            .folder = tmp.dir,
            .io = testing.io,
            .instance = 0x7000 + k,
            .segment_bytes = cap_test_segment_bytes,
            .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
            .sync_interval_ms = 5000,
            .fail_seal_for_test = true,
        });
        var dead_owner: RecorderOwner = .{ .rec = dead };
        defer dead_owner.stop();
        try waitForTicks(dead, 1);
        dead.emit(1, 1, payload);
        dead.emit(1, 1, payload);
        dead_owner.stop();
    }

    const frames_per_segment = (cap_test_segment_bytes - format.segment_header_bytes) / format.frameBytes(payload.len);
    const events = 10 * frames_per_segment;
    const live = try Recorder.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x7100,
        .segment_bytes = cap_test_segment_bytes,
        .max_session_bytes = cap_test_max_segments * cap_test_segment_bytes,
        .sync_interval_ms = 5000,
    });
    var live_owner: RecorderOwner = .{ .rec = live };
    defer live_owner.stop();
    try waitForTicks(live, 1);
    for (0..events) |i| {
        if (i % 10 == 0) try tickAndWait(live);
        live.emit(1, 1, payload);
    }
    try tickAndWait(live);
    const over_cap = live.inner.over_cap.load(.acquire);
    live_owner.stop();

    try testing.expect(!over_cap);
    try testing.expectEqual(@as(u64, 6 + events), try accountedEvents(tmp.dir));
}

test {
    _ = @import("format.zig");
    _ = @import("reader.zig");
    _ = @import("segment.zig");
    _ = @import("writer.zig");
    _ = @import("gaps.zig");
}
