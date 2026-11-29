//! Lock-free producer reservation/commit and single recorder thread for
//! preallocation, periodic sync, segment sealing, startup buffering, and
//! size-cap eviction (`tests/tla/flight_recorder/FlightRecorder.tla`).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const format = @import("format.zig");
const segment = @import("segment.zig");
const gaps = @import("gaps.zig");

comptime {
    std.debug.assert(builtin.target.cpu.arch.endian() == .little);
}

pub const segment_bytes: usize = format.segment_bytes;
const min_session_segments: u64 = 3;
pub const max_session_bytes: u64 = 1024 * 1024 * 1024;
pub const sync_interval_ms: u32 = 1000;
pub const startup_buffer_bytes: usize = 256 * 1024;

pub const GapHook = *const fn (ctx: ?*anyopaque, gap_name: []const u8, seg_name: []const u8) void;

/// Called by a switch winner after it sets `current` and before it clears `next`.
pub const SwitchGapHook = *const fn (ctx: ?*anyopaque) void;

/// Called by the recorder thread in `sealReadySegments` between its two loads of `current` and `next`.
pub const SealScanHook = *const fn (ctx: ?*anyopaque) void;

/// Called by the recorder thread after each successful sync of the current segment.
pub const SyncHook = *const fn (ctx: ?*anyopaque) void;

/// Recorder-thread steps that a test can make fail once.
pub const FaultSite = enum { sync, evict, seal, unlink };

pub const Options = struct {
    folder: std.Io.Dir,
    io: std.Io,
    instance: u64,
    segment_bytes: usize = segment_bytes,
    max_session_bytes: u64 = max_session_bytes,
    sync_interval_ms: u32 = sync_interval_ms,
    fail_prealloc_from_index: ?u64 = null,
    fail_seal_for_test: bool = false,
    fault_once_for_test: ?FaultSite = null,
    on_gap_written_for_test: ?GapHook = null,
    on_switch_gap_for_test: ?SwitchGapHook = null,
    on_seal_scan_for_test: ?SealScanHook = null,
    on_sync_for_test: ?SyncHook = null,
    test_ctx: ?*anyopaque = null,
};

const WakeState = enum(u32) {
    idle = 0,
    pending = 1,
    waiting = 2,
};

/// The value of `WakeState.waiting`, for readers of the wake word outside this file.
pub const wake_state_waiting: u32 = @backingInt(WakeState.waiting);

const SealedEntry = struct {
    name: []u8,
    instance: u64,
    index: u64,
    bytes: u64,
    mtime_ns: i96,
    /// False for an `.open` file of another instance: no live writer seals it, so it is a dead run's leftover.
    sealed: bool = true,
    /// The mtime of the oldest sealed segment of the same instance, set by `orderOldestFirst`.
    instance_mtime_ns: i96 = 0,
};

/// What the folder holds when an eviction pass starts.
const Listing = struct {
    /// Files an eviction pass may remove: sealed segments of any instance, and `.open` files of other instances.
    candidates: std.ArrayList(SealedEntry) = .empty,
    /// Every counted file: segments, `.open` files, and the summary.
    total_bytes: u64 = 0,
    summary_bytes: u64 = 0,
    /// The lowest index of an `.open` file of this writer's instance, which may still be sealed.
    own_open_floor: ?u64 = null,

    fn deinit(self: *Listing, gpa: std.mem.Allocator) void {
        for (self.candidates.items) |entry| gpa.free(entry.name);
        self.candidates.deinit(gpa);
    }
};

/// One eviction pass. It plans the segments to remove in batches: each batch is counted in the summary, then
/// removed, then its watermarks are cleared.
const EvictionPass = struct {
    writer: *Writer,
    summary: *gaps.Summary,
    listing: *const Listing,
    /// Bytes of the folder now, with the summary as it was last written.
    total: u64,
    /// Bytes of the summary as it was last written.
    summary_disk_len: u64,
    /// Indexes into `listing.candidates` that the current batch removes.
    planned: std.ArrayList(usize) = .empty,
    planned_bytes: u64 = 0,

    fn deinit(self: *EvictionPass, gpa: std.mem.Allocator) void {
        self.planned.deinit(gpa);
    }

    /// The folder size once the planned segments are gone, with the summary as it would be written now.
    fn projected(self: *const EvictionPass) !u64 {
        const summary_len = try Writer.summaryLen(self.writer.gpa, self.summary);
        return (self.total -| self.planned_bytes) -| self.summary_disk_len +| summary_len;
    }

    fn writeSummary(self: *EvictionPass) !void {
        const len = try Writer.summaryLen(self.writer.gpa, self.summary);
        try self.summary.write(self.writer.gpa, self.writer.folder, self.writer.io);
        self.total = self.total -| self.summary_disk_len +| len;
        self.summary_disk_len = len;
    }

    /// Removes the planned segments. The summary counts them before any is removed, so a crash in between
    /// counts nothing twice: the next pass finishes the removal without counting again.
    fn flush(self: *EvictionPass) !void {
        if (self.planned.items.len == 0) return;
        const writer = self.writer;
        try self.writeSummary();
        if (writer.on_gap_written_for_test) |hook| {
            hook(writer.test_ctx, gaps.file_name, self.listing.candidates.items[self.planned.items[0]].name);
        }
        if (writer.takeTestFault(.unlink)) return error.InjectedFault;

        for (self.planned.items) |i| {
            const entry = self.listing.candidates.items[i];
            try segment.unlink(writer.folder, writer.io, entry.name);
            self.total -|= entry.bytes;
        }
        self.planned.clearRetainingCapacity();
        self.planned_bytes = 0;
        // Every segment this batch counted is gone, so the watermarks that named them go too.
        self.summary.instances.clearRetainingCapacity();
        try self.writeSummary();
    }
};

/// Set once the folder cannot be cut below the cap any more, so producers drop instead of preparing a segment.
const no_prealloc_failure: u64 = std.math.maxInt(u64);

pub const Writer = struct {
    gpa: std.mem.Allocator,
    folder: std.Io.Dir,
    io: std.Io,
    instance: u64,
    segment_bytes: usize,
    max_session_bytes: u64,
    sync_interval_ms: u32,
    /// Read by the recorder thread on every preparation, and set by test scripts while it runs.
    fail_prealloc_from: std.atomic.Value(u64),
    fail_seal_for_test: bool,
    fault_once_for_test: ?FaultSite,
    on_gap_written_for_test: ?GapHook,
    on_switch_gap_for_test: ?SwitchGapHook,
    on_seal_scan_for_test: ?SealScanHook,
    on_sync_for_test: ?SyncHook,
    test_ctx: ?*anyopaque,

    current: std.atomic.Value(?*segment.Segment),
    next: std.atomic.Value(?*segment.Segment),
    next_seq: std.atomic.Value(u64),
    next_index: u64,

    // Two-epoch quiescent counter protecting `current` loads until `in_flight` is incremented.
    pin_epoch: std.atomic.Value(u8),
    pin_counts: [2]std.atomic.Value(u32),

    stopping: std.atomic.Value(bool),
    /// Set while the folder is still over `max_session_bytes` after eviction, so no new segment is prepared.
    over_cap: std.atomic.Value(bool),
    wake_state: std.atomic.Value(u32),
    tick_count: std.atomic.Value(u64),
    recorder: ?std.Io.Future(void),
    last_sync_at: ?std.Io.Clock.Timestamp,
    open_segments: std.ArrayList(*segment.Segment),

    startup_mutex: std.Io.Mutex,
    startup_buf: ?[]u8,
    startup_len: usize,
    startup_count: u32,
    startup_dropped: std.atomic.Value(u64),

    // Failures the recorder thread counts and recovers from, so recording goes on. Read through `Recorder.stats`.
    sync_failures: std.atomic.Value(u64),
    evict_failures: std.atomic.Value(u64),
    seal_failures: std.atomic.Value(u64),
    prealloc_failures: std.atomic.Value(u64),

    pub fn start(self: *Writer, gpa: std.mem.Allocator, options: Options) !void {
        if (options.segment_bytes <= format.segment_header_bytes) return error.CapacityTooSmall;
        // The summary must fit beside the current and the next segment (see `gaps.reserve_bytes`).
        if (options.segment_bytes < gaps.reserve_bytes) return error.CapacityTooSmall;
        if (options.segment_bytes > segment.max_file_bytes) return error.CapacityTooLarge;
        // The current and the next segment are always on disk, so eviction needs room for one more
        // sealed segment, or the folder stays over the cap and recording stops after the first segment.
        const min_session = std.math.mul(u64, min_session_segments, options.segment_bytes) catch return error.CapacityTooLarge;
        if (options.max_session_bytes < min_session) return error.SessionCapTooSmall;
        // A summary from a newer format is refused before anything changes on disk. An unreadable one is replaced
        // by the first tick's eviction pass, even when the folder is under the cap.
        if (gaps.Summary.load(gpa, options.folder, options.io)) |loaded| {
            var found = loaded;
            found.deinit(gpa);
        } else |err| switch (err) {
            error.UnreadableSummary => {},
            else => |e| return e,
        }

        const startup_buf = try gpa.alloc(u8, startup_buffer_bytes);
        errdefer gpa.free(startup_buf);

        self.* = .{
            .gpa = gpa,
            .folder = options.folder,
            .io = options.io,
            .instance = options.instance,
            .segment_bytes = options.segment_bytes,
            .max_session_bytes = options.max_session_bytes,
            .sync_interval_ms = options.sync_interval_ms,
            .fail_prealloc_from = .init(options.fail_prealloc_from_index orelse no_prealloc_failure),
            .fail_seal_for_test = options.fail_seal_for_test,
            .fault_once_for_test = options.fault_once_for_test,
            .on_gap_written_for_test = options.on_gap_written_for_test,
            .on_switch_gap_for_test = options.on_switch_gap_for_test,
            .on_seal_scan_for_test = options.on_seal_scan_for_test,
            .on_sync_for_test = options.on_sync_for_test,
            .test_ctx = options.test_ctx,
            .current = .init(null),
            .next = .init(null),
            .next_seq = .init(1),
            .next_index = 0,
            .pin_epoch = .init(0),
            .pin_counts = .{ .init(0), .init(0) },
            .stopping = .init(false),
            .over_cap = .init(false),
            .wake_state = .init(@backingInt(WakeState.idle)),
            .tick_count = .init(0),
            .recorder = null,
            .last_sync_at = null,
            .open_segments = .empty,
            .startup_mutex = .init,
            .startup_buf = startup_buf,
            .startup_len = 0,
            .startup_count = 0,
            .startup_dropped = .init(0),
            .sync_failures = .init(0),
            .evict_failures = .init(0),
            .seal_failures = .init(0),
            .prealloc_failures = .init(0),
        };

        self.recorder = try self.io.concurrent(recorderMain, .{self});
    }

    /// Sets the first segment index whose preallocation fails, or null for none. Safe while the recorder runs.
    pub fn setFailPreallocFromIndex(self: *Writer, index: ?u64) void {
        self.fail_prealloc_from.store(index orelse no_prealloc_failure, .release);
    }

    pub fn emit(self: *Writer, kind: u16, thread: u32, payload: []const u8) void {
        const mono_ns = nowMonoNs(self.io);
        const wall_ms = nowWallMs(self.io);
        var splitter = format.splitPayload(payload.len);
        while (splitter.next()) |piece| {
            self.emitFrame(kind, piece.flags, thread, payload[piece.start..piece.end], mono_ns, wall_ms);
        }
    }

    pub fn stop(self: *Writer) void {
        self.stopping.store(true, .release);
        self.wake();
        if (self.recorder) |*recorder| {
            recorder.await(self.io);
            self.recorder = null;
        }
        self.finalizeOnStop();
    }

    fn emitFrame(
        self: *Writer,
        kind: u16,
        flags: u16,
        thread: u32,
        payload: []const u8,
        mono_ns: u64,
        wall_ms: u64,
    ) void {
        const needed = format.frameBytes(payload.len);
        if (needed > self.segment_bytes - format.segment_header_bytes) {
            if (self.acquireSegment()) |seg| {
                defer _ = seg.in_flight.fetchSub(1, .release);
                _ = seg.droppedPtr().fetchAdd(1, .monotonic);
            } else {
                self.emitStartup(kind, flags, thread, payload, mono_ns, wall_ms);
            }
            return;
        }

        while (true) {
            const seg = self.acquireSegment() orelse {
                self.emitStartup(kind, flags, thread, payload, mono_ns, wall_ms);
                return;
            };

            const prev = reserve(seg, needed) orelse {
                // Model: ReserveOffset overflow -> SwitchSegment -> retry or drop.
                const maybe_next = self.next.load(.acquire);
                if (maybe_next == null or maybe_next.? == seg) {
                    // SwitchSegment in tests/tla/flight_recorder/FlightRecorder.tla: a loser of the switch retries in the new segment.
                    if (self.current.load(.seq_cst) != seg) {
                        _ = seg.in_flight.fetchSub(1, .release);
                        continue;
                    }
                    _ = seg.droppedPtr().fetchAdd(1, .monotonic);
                    _ = seg.in_flight.fetchSub(1, .release);
                    return;
                }
                const next_seg = maybe_next.?;
                if (self.current.cmpxchgStrong(seg, next_seg, .seq_cst, .acquire) == null) {
                    if (self.on_switch_gap_for_test) |hook| hook(self.test_ctx);
                    _ = self.next.cmpxchgStrong(next_seg, null, .release, .monotonic);
                    self.wake();
                }
                _ = seg.in_flight.fetchSub(1, .release);
                continue;
            };

            // Model: WriteHeader -> Copy -> Commit.
            const offset: usize = @intCast(prev.offset);
            const seq = self.next_seq.fetchAdd(1, .monotonic);
            const header = format.encodeFrameHeader(.{
                .payload_len = @intCast(payload.len),
                .kind = kind,
                .flags = flags,
                .thread = thread,
                .reservation_index = prev.count,
                .seq = seq,
                .mono_ns = mono_ns,
                .wall_ms = wall_ms,
            });
            @memcpy(seg.memory[offset..][0..format.frame_header_bytes], &header);

            const payload_start = offset + format.frame_header_bytes;
            const payload_end = payload_start + payload.len;
            @memcpy(seg.memory[payload_start..payload_end], payload);

            const padded_end = payload_start + format.align8(payload.len);
            @memset(seg.memory[payload_end..padded_end], 0);

            const trailer_ptr: *u64 = @ptrCast(@alignCast(seg.memory.ptr + padded_end));
            @atomicStore(u64, trailer_ptr, format.encodeTrailer(payload), .release);

            _ = seg.in_flight.fetchSub(1, .release);
            return;
        }
    }

    /// Reserves `needed` bytes in `seg`, and returns the cursor from before the reservation, or null when the frame
    /// does not fit. A full segment is not touched: once its offset passed capacity, a producer loads it and stops,
    /// so drops add neither offset nor count. An overflow that did reserve is counted in `overflowed`.
    /// The 24-bit count wraps only if more than `max_racing_reservations` (65,536) producers reserve in one window at
    /// once. `segment.max_file_bytes` leaves that headroom below the limit, and fx runs a few threads.
    fn reserve(seg: *segment.Segment, needed: usize) ?format.Cursor {
        if (format.unpackCursor(seg.cursorPtr().load(.acquire)).offset >= seg.capacity) return null;
        const prev = format.unpackCursor(seg.cursorPtr().fetchAdd(@as(u64, needed) + format.cursor_count_one, .acq_rel));
        if (prev.offset + needed > seg.capacity) {
            _ = seg.overflowedPtr().fetchAdd(1, .monotonic);
            return null;
        }
        return prev;
    }

    // Store-buffering pattern with `cmpxchgStrong` + `drainPinEpoch`: `pin_counts` fetchAdd
    // and `current` load use `.seq_cst` so a reclaimed segment is never unmapped while still
    // reachable (`flight_recorder.zig` "four producers stress tiny segments and fast sealing").
    fn acquireSegment(self: *Writer) ?*segment.Segment {
        const epoch: u1 = @truncate(self.pin_epoch.load(.acquire) & 1);
        _ = self.pin_counts[epoch].fetchAdd(1, .seq_cst);
        const maybe_seg = self.current.load(.seq_cst);
        if (maybe_seg) |seg| {
            _ = seg.in_flight.fetchAdd(1, .acq_rel);
        }
        _ = self.pin_counts[epoch].fetchSub(1, .release);
        return maybe_seg;
    }

    fn emitStartup(
        self: *Writer,
        kind: u16,
        flags: u16,
        thread: u32,
        payload: []const u8,
        mono_ns: u64,
        wall_ms: u64,
    ) void {
        self.startup_mutex.lockUncancelable(self.io);
        if (self.current.load(.acquire) != null) {
            self.startup_mutex.unlock(self.io);
            self.emitFrame(kind, flags, thread, payload, mono_ns, wall_ms);
            return;
        }
        defer self.startup_mutex.unlock(self.io);

        const buf = self.startup_buf orelse {
            _ = self.startup_dropped.fetchAdd(1, .monotonic);
            return;
        };
        const max_usable = @min(buf.len, self.segment_bytes - format.segment_header_bytes);
        const needed = format.frameBytes(payload.len);
        if (self.startup_len + needed > max_usable) {
            _ = self.startup_dropped.fetchAdd(1, .monotonic);
            return;
        }

        const seq = self.next_seq.fetchAdd(1, .monotonic);
        const written = format.encodeFrame(buf[self.startup_len..], .{
            .payload_len = @intCast(payload.len),
            .kind = kind,
            .flags = flags,
            .thread = thread,
            .reservation_index = self.startup_count,
            .seq = seq,
            .mono_ns = mono_ns,
            .wall_ms = wall_ms,
        }, payload) catch {
            _ = self.startup_dropped.fetchAdd(1, .monotonic);
            return;
        };
        self.startup_len += written;
        self.startup_count += 1;
    }

    pub fn wake(self: *Writer) void {
        const prev = self.wake_state.swap(@backingInt(WakeState.pending), .acq_rel);
        if (prev == @backingInt(WakeState.waiting)) {
            self.io.futexWake(u32, &self.wake_state.raw, 1);
        }
    }

    fn waitForWakeOrTick(self: *Writer) void {
        if (self.stopping.load(.acquire)) return;
        if (self.wake_state.cmpxchgStrong(
            @backingInt(WakeState.idle),
            @backingInt(WakeState.waiting),
            .acq_rel,
            .acquire,
        ) != null) {
            self.wake_state.store(@backingInt(WakeState.idle), .release);
            return;
        }

        const timeout: std.Io.Timeout = .{
            .duration = .{
                .raw = .fromMilliseconds(self.sync_interval_ms),
                .clock = .awake,
            },
        };
        const deadline = timeout.toDeadline(self.io);
        while (true) {
            if (self.stopping.load(.acquire)) {
                self.wake_state.store(@backingInt(WakeState.idle), .release);
                return;
            }
            self.io.futexWaitTimeout(u32, &self.wake_state.raw, @backingInt(WakeState.waiting), deadline) catch |err| switch (err) {
                error.Canceled => {
                    _ = self.wake_state.cmpxchgStrong(
                        @backingInt(WakeState.waiting),
                        @backingInt(WakeState.idle),
                        .acq_rel,
                        .acquire,
                    );
                    return;
                },
            };
            if (self.wake_state.load(.acquire) != @backingInt(WakeState.waiting)) {
                self.wake_state.store(@backingInt(WakeState.idle), .release);
                return;
            }
            switch (deadline) {
                .deadline => |d| if (d.untilNow(self.io).raw.nanoseconds >= 0) {
                    _ = self.wake_state.cmpxchgStrong(
                        @backingInt(WakeState.waiting),
                        @backingInt(WakeState.idle),
                        .acq_rel,
                        .acquire,
                    );
                    return;
                },
                else => {},
            }
        }
    }

    fn recorderMain(self: *Writer) void {
        while (!self.stopping.load(.acquire)) {
            self.tickOnce();
            self.waitForWakeOrTick();
        }
    }

    fn tickOnce(self: *Writer) void {
        if (self.current.load(.acquire) == null) {
            self.initFirstSegment();
        }
        if (self.current.load(.acquire) != null and !self.stopping.load(.acquire) and !self.over_cap.load(.acquire)) {
            self.prepareNextSegment();
        }
        self.sealReadySegments();
        // A failed sync or eviction is counted and retried on a later tick, so recording goes on.
        if (self.current.load(.acquire)) |cur| {
            self.syncCurrent(cur) catch {
                _ = self.sync_failures.fetchAdd(1, .monotonic);
            };
        }
        self.evictIfNeeded() catch {
            _ = self.evict_failures.fetchAdd(1, .monotonic);
        };
        _ = self.tick_count.fetchAdd(1, .release);
    }

    /// Syncs at most once per `sync_interval_ms`: a switch wakes the recorder, and a burst of wakes must not
    /// queue behind fsync while producers fill the next segment. Stop still syncs, because sealing syncs.
    fn syncCurrent(self: *Writer, cur: *segment.Segment) !void {
        if (!self.syncDue()) return;
        const cursor = format.unpackCursor(cur.cursorPtr().load(.acquire));
        const written = @min(@as(usize, @intCast(cursor.offset)), cur.capacity);
        if (self.takeTestFault(.sync)) return error.InjectedFault;
        try cur.sync(written);
        self.last_sync_at = std.Io.Clock.Timestamp.now(self.io, .awake);
        if (self.on_sync_for_test) |hook| hook(self.test_ctx);
    }

    /// True before the first sync and once `sync_interval_ms` has passed since the last one.
    fn syncDue(self: *const Writer) bool {
        const last = self.last_sync_at orelse return true;
        const elapsed_ns = last.untilNow(self.io).raw.toNanoseconds();
        return elapsed_ns >= @as(i96, self.sync_interval_ms) * std.time.ns_per_ms;
    }

    fn sealOne(self: *Writer, seg: *segment.Segment) !void {
        if (self.fail_seal_for_test) return error.InjectedFault;
        if (self.takeTestFault(.seal)) return error.InjectedFault;
        try seg.seal(self.gpa);
    }

    /// Only the recorder thread calls this after `start`, so the fault needs no atomics.
    fn takeTestFault(self: *Writer, site: FaultSite) bool {
        if (self.fault_once_for_test != site) return false;
        self.fault_once_for_test = null;
        return true;
    }

    fn shouldFailPrealloc(self: *const Writer, index: u64) bool {
        const threshold = self.fail_prealloc_from.load(.acquire);
        return threshold != no_prealloc_failure and index >= threshold;
    }

    /// Every null return counts as a prealloc failure, so the cause of later drops is visible.
    fn createNextSegment(self: *Writer) ?*segment.Segment {
        const index = self.next_index;
        const seg = segment.Segment.create(
            self.gpa,
            self.folder,
            self.io,
            self.instance,
            index,
            self.segment_bytes,
            nowWallMs(self.io),
            self.shouldFailPrealloc(index),
        ) catch {
            _ = self.prealloc_failures.fetchAdd(1, .monotonic);
            return null;
        };
        self.open_segments.append(self.gpa, seg) catch {
            seg.discardUnsealed(self.gpa);
            _ = self.prealloc_failures.fetchAdd(1, .monotonic);
            return null;
        };
        self.next_index += 1;
        return seg;
    }

    fn initFirstSegment(self: *Writer) void {
        const seg0 = self.createNextSegment() orelse return;
        var stale_buf: ?[]u8 = null;

        self.startup_mutex.lockUncancelable(self.io);
        if (self.startup_buf) |buf| {
            if (self.startup_len > 0) {
                @memcpy(seg0.memory[format.segment_header_bytes..][0..self.startup_len], buf[0..self.startup_len]);
                seg0.cursorPtr().store(format.packCursor(.{
                    .offset = format.segment_header_bytes + self.startup_len,
                    .count = self.startup_count,
                }), .release);
            }
            const startup_dropped = self.startup_dropped.load(.monotonic);
            if (startup_dropped > 0) {
                seg0.droppedPtr().store(startup_dropped, .release);
            }
            stale_buf = buf;
            self.startup_buf = null;
        }
        self.current.store(seg0, .release);
        self.startup_mutex.unlock(self.io);

        if (stale_buf) |buf| self.gpa.free(buf);
    }

    /// `next` is ready when it is set and is not `current`. A switch winner sets `current` first and
    /// clears `next` later, so `next == current` means that switch has not finished yet.
    fn prepareNextSegment(self: *Writer) void {
        while (true) {
            const observed = self.next.load(.acquire);
            if (observed) |ready_or_stale| {
                if (ready_or_stale != self.current.load(.acquire)) return;
            }
            const seg = self.createNextSegment() orelse return;
            if (self.next.cmpxchgStrong(observed, seg, .release, .acquire) == null) return;
            // The winner cleared `next` between the load and the install, so install again.
            self.discardCreatedSegment(seg);
        }
    }

    /// Removes a segment that `createNextSegment` just made but could not install. Its index is free again.
    fn discardCreatedSegment(self: *Writer, seg: *segment.Segment) void {
        const last = self.open_segments.items.len - 1;
        std.debug.assert(self.open_segments.items[last] == seg);
        _ = self.open_segments.orderedRemove(last);
        self.next_index -= 1;
        seg.discardUnsealed(self.gpa);
    }

    fn drainPinEpoch(self: *Writer) bool {
        const prev: u1 = @truncate(self.pin_epoch.load(.acquire) & 1);
        if (self.pin_counts[prev ^ 1].load(.seq_cst) != 0) return false;
        self.pin_epoch.store(prev ^ 1, .seq_cst);
        return self.pin_counts[prev].load(.seq_cst) == 0;
    }

    fn sealReadySegments(self: *Writer) void {
        // `next` is loaded before `current`. Only this thread installs `next`, and it did so earlier in this tick,
        // so a segment that becomes `current` after the `current` load was already `next` at the `next` load and is
        // skipped as `nxt`. A segment that is neither can never be acquired again; the drain covers producers that
        // acquired it earlier.
        const nxt = self.next.load(.seq_cst);
        if (self.on_seal_scan_for_test) |hook| hook(self.test_ctx);
        const cur = self.current.load(.seq_cst);
        if (!self.drainPinEpoch()) return;

        var idx: usize = 0;
        while (idx < self.open_segments.items.len) {
            const seg = self.open_segments.items[idx];
            if (seg == cur or seg == nxt or !seg.canSeal()) {
                idx += 1;
                continue;
            }
            self.sealOne(seg) catch |err| {
                _ = self.seal_failures.fetchAdd(1, .monotonic);
                // A seal that failed after its rename has freed the segment, so it leaves the list and is not retried.
                if (err == error.SealFolderSyncFailed) {
                    _ = self.open_segments.orderedRemove(idx);
                } else {
                    idx += 1;
                }
                continue;
            };
            _ = self.open_segments.orderedRemove(idx);
        }
    }

    fn finalizeOnStop(self: *Writer) void {
        if (self.current.load(.acquire) == null) {
            self.initFirstSegment();
        }
        self.discardStartupBuf();

        const next_seg = self.next.swap(null, .acq_rel);
        self.current.store(null, .seq_cst);

        while (!self.drainPinEpoch()) {
            std.atomic.spinLoopHint();
        }

        for (self.open_segments.items) |seg| {
            while (!seg.canSeal()) {
                std.atomic.spinLoopHint();
            }
            // A switch that stopped between its two stores leaves the current segment as `next`, so only an empty one is discarded.
            if (next_seg != null and seg == next_seg.? and reservedCount(seg) == 0) {
                seg.discardUnsealed(self.gpa);
                continue;
            }
            // A failed seal keeps the .open file, which readers treat as unfinished, and its frames stay readable.
            self.sealOne(seg) catch |err| {
                _ = self.seal_failures.fetchAdd(1, .monotonic);
                // A seal that failed after its rename has already freed the segment.
                if (err != error.SealFolderSyncFailed) seg.closeAndUnmap(self.gpa);
            };
        }
        self.open_segments.deinit(self.gpa);
    }

    /// Frees the startup buffer. A producer may still hold the mutex while it writes into the buffer, so the buffer
    /// is detached under the mutex and freed after it. Events still in it never reached a segment: they are dropped.
    fn discardStartupBuf(self: *Writer) void {
        self.startup_mutex.lockUncancelable(self.io);
        const buf = self.startup_buf;
        const unflushed = self.startup_count;
        self.startup_buf = null;
        self.startup_mutex.unlock(self.io);

        const detached = buf orelse return;
        _ = self.startup_dropped.fetchAdd(unflushed, .monotonic);
        self.gpa.free(detached);
    }

    fn evictIfNeeded(self: *Writer) !void {
        // Fails closed: unless a pass finishes and finds the folder under the cap, no segment is prepared, so later
        // events are dropped and counted. The flag is set before the first fallible step, so every return path sets it.
        var over_cap = true;
        defer self.over_cap.store(over_cap, .release);

        if (self.takeTestFault(.evict)) return error.InjectedFault;
        var summary = try self.loadSummary();
        defer summary.deinit(self.gpa);
        // An earlier pass counted some segments and did not finish removing them. The first tick after start does this.
        try self.finishPendingDeletes(&summary);

        var listing = try self.listFolder();
        defer listing.deinit(self.gpa);
        var pass: EvictionPass = .{
            .writer = self,
            .summary = &summary,
            .listing = &listing,
            .total = listing.total_bytes,
            .summary_disk_len = listing.summary_bytes,
        };
        defer pass.deinit(self.gpa);
        if (pass.total <= self.max_session_bytes) {
            over_cap = false;
            return;
        }

        orderOldestFirst(listing.candidates.items);
        for (listing.candidates.items, 0..) |entry, i| {
            if ((try pass.projected()) <= self.max_session_bytes) break;
            // A sealed segment waits while a lower `.open` of this writer's instance may still be sealed.
            if (self.waitsForOlderOpen(&listing, entry)) continue;
            if (!summary.hasInstance(entry.instance) and summary.instances.items.len >= gaps.max_instances) {
                try pass.flush();
            }
            const counts = gaps.countSegment(self.gpa, self.folder, self.io, entry.name, segment.max_file_bytes, !entry.sealed);
            try summary.addEvicted(self.gpa, entry.instance, entry.index, counts);
            try pass.planned.append(self.gpa, i);
            pass.planned_bytes +|= entry.bytes;
        }
        try pass.flush();
        over_cap = pass.total > self.max_session_bytes;
    }

    /// The summary this writer counts into. An unreadable one is replaced at once by an empty summary that counts it.
    fn loadSummary(self: *Writer) !gaps.Summary {
        return gaps.Summary.load(self.gpa, self.folder, self.io) catch |err| {
            if (err != error.UnreadableSummary) return err;
            // A rename cannot replace a directory, so an empty one named like the summary is removed first. rmdir
            // removes only an empty directory: a file, a link, or a FIFO is refused, and so is a directory with files.
            self.folder.deleteDir(self.io, gaps.file_name) catch {};
            const fresh: gaps.Summary = .{ .unreadable_summaries = 1 };
            try fresh.write(self.gpa, self.folder, self.io);
            return fresh;
        };
    }

    /// Finishes the removals that an earlier pass counted and did not finish. Every file at or below its instance's
    /// watermark is already in the summary, so it goes; then the watermarks go. A file that is already gone is done.
    fn finishPendingDeletes(self: *Writer, summary: *gaps.Summary) !void {
        if (summary.instances.items.len == 0) return;

        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |name| self.gpa.free(name);
            names.deinit(self.gpa);
        }
        var iter_dir = try self.folder.openDir(self.io, ".", .{ .iterate = true });
        defer iter_dir.close(self.io);
        var it = iter_dir.iterate();
        while (try it.next(self.io)) |entry| {
            const parsed = segment.parseSegmentName(entry.name) orelse continue;
            if (!summary.skips(parsed.instance, parsed.index)) continue;
            // A directory or a link with a watermarked name is never removed: its kind is checked, not trusted.
            if (segment.regularFileStat(self.folder, self.io, entry.name, entry.kind) == null) continue;
            const name = try self.gpa.dupe(u8, entry.name);
            errdefer self.gpa.free(name);
            try names.append(self.gpa, name);
        }
        for (names.items) |name| {
            segment.unlink(self.folder, self.io, name) catch |err| switch (err) {
                error.FileNotFound => {},
                else => |e| return e,
            };
        }
        summary.instances.clearRetainingCapacity();
        try summary.write(self.gpa, self.folder, self.io);
    }

    /// A sealed segment waits while an `.open` file of this writer's instance has a lower index. That file can
    /// still be sealed, and the summary skips every index at or below the evicted one.
    fn waitsForOlderOpen(self: *const Writer, listing: *const Listing, entry: SealedEntry) bool {
        if (entry.instance != self.instance) return false;
        const floor = listing.own_open_floor orelse return false;
        return floor < entry.index;
    }

    fn listFolder(self: *Writer) !Listing {
        var listing: Listing = .{};
        errdefer listing.deinit(self.gpa);

        var iter_dir = try self.folder.openDir(self.io, ".", .{ .iterate = true });
        defer iter_dir.close(self.io);
        var it = iter_dir.iterate();
        while (try it.next(self.io)) |entry| {
            const is_summary = std.mem.eql(u8, entry.name, gaps.file_name);
            const parsed = segment.parseSegmentName(entry.name);
            if (!is_summary and parsed == null) continue;
            const stat = segment.regularFileStat(self.folder, self.io, entry.name, entry.kind) orelse continue;
            listing.total_bytes +|= stat.size;
            if (is_summary) {
                listing.summary_bytes = stat.size;
                continue;
            }
            const seg_name = parsed.?;
            // This writer's own `.open` file is live, so it is never a candidate.
            if (!seg_name.sealed and seg_name.instance == self.instance) {
                listing.own_open_floor = @min(listing.own_open_floor orelse seg_name.index, seg_name.index);
                continue;
            }
            // An `.open` file of another instance is a dead run's leftover. A session has one live writer (RULES.md
            // R3.6), so no live writer still writes or seals it, and eviction may count and remove it like a sealed one.
            const name = try self.gpa.dupe(u8, entry.name);
            errdefer self.gpa.free(name);
            try listing.candidates.append(self.gpa, .{
                .name = name,
                .instance = seg_name.instance,
                .index = seg_name.index,
                .bytes = stat.size,
                .mtime_ns = stat.mtime.nanoseconds,
                .sealed = seg_name.sealed,
            });
        }
        return listing;
    }

    /// Evicts the instance whose oldest segment is oldest first, and keeps index order inside one instance.
    fn orderOldestFirst(items: []SealedEntry) void {
        for (items) |*item| {
            item.instance_mtime_ns = item.mtime_ns;
            for (items) |other| {
                if (other.instance == item.instance and other.mtime_ns < item.instance_mtime_ns) {
                    item.instance_mtime_ns = other.mtime_ns;
                }
            }
        }
        std.mem.sort(SealedEntry, items, {}, sealedOlderThan);
    }

    fn sealedOlderThan(_: void, a: SealedEntry, b: SealedEntry) bool {
        if (a.instance_mtime_ns != b.instance_mtime_ns) return a.instance_mtime_ns < b.instance_mtime_ns;
        if (a.instance != b.instance) return a.instance < b.instance;
        return a.index < b.index;
    }

    fn summaryLen(gpa: std.mem.Allocator, summary: *const gaps.Summary) !u64 {
        const bytes = try summary.render(gpa);
        defer gpa.free(bytes);
        return bytes.len;
    }
};

/// Frames reserved in a segment, overflowed reservations included. Zero means nothing was written to it.
fn reservedCount(seg: *segment.Segment) u32 {
    return format.unpackCursor(seg.cursorPtr().load(.acquire)).count;
}

fn nowMonoNs(io: std.Io) u64 {
    return std.math.cast(u64, std.Io.Clock.boot.now(io).toNanoseconds()) orelse 0;
}

fn nowWallMs(io: std.Io) u64 {
    return std.math.cast(u64, std.Io.Clock.real.now(io).toMilliseconds()) orelse 0;
}

test "a switched-away segment stays unsealed while in_flight is nonzero" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var w: Writer = undefined;
    try w.start(testing.allocator, .{
        .folder = tmp.dir,
        .io = testing.io,
        .instance = 0x2222,
        .segment_bytes = 4096,
        .sync_interval_ms = 5000,
    });
    // Wait until segment 0 is ready so we can hold an in-flight count on it.
    while (w.current.load(.acquire) == null) {
        try std.Thread.yield();
    }
    const seg0 = w.current.load(.acquire).?;
    _ = seg0.in_flight.fetchAdd(1, .acq_rel);

    // Ensure `next` is preallocated before filling seg0 so the switch succeeds.
    while (w.next.load(.acquire) == null) {
        try std.Thread.yield();
    }

    // Fill seg0 past capacity via normal emits until it switches to seg1.
    while (w.current.load(.acquire) == seg0) {
        w.emit(1, 1, "fill-to-switch-segment");
    }
    const ticks_after_switch = w.tick_count.load(.acquire);
    w.wake();
    while (w.tick_count.load(.acquire) == ticks_after_switch) {
        try std.Thread.yield();
    }
    _ = try tmp.dir.statFile(testing.io, "0000000000002222-00000000.open", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "0000000000002222-00000000.seg", .{}));

    _ = seg0.in_flight.fetchSub(1, .release);
    w.stop();
    _ = try tmp.dir.statFile(testing.io, "0000000000002222-00000000.seg", .{});
}

test "the reservation that takes the last count a segment can hold leaves its offset exact" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const seg = try segment.Segment.create(testing.allocator, tmp.dir, testing.io, 0x7001, 0, 4096, 0, false);
    defer seg.discardUnsealed(testing.allocator);

    // The count is hooked to one below its limit. A reservation takes the last count and moves the offset by its own
    // bytes only, since the count sits in the high bits of the same word.
    seg.cursorPtr().store(format.packCursor(.{ .offset = format.segment_header_bytes, .count = format.max_cursor_count - 1 }), .release);
    const prev = Writer.reserve(seg, format.frameBytes(0)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(format.max_cursor_count - 1, prev.count);
    try testing.expectEqual(@as(u64, format.segment_header_bytes), prev.offset);
    const after = format.unpackCursor(seg.cursorPtr().load(.acquire));
    try testing.expectEqual(format.max_cursor_count, after.count);
    try testing.expectEqual(@as(u64, format.segment_header_bytes + format.frameBytes(0)), after.offset);
}

test "eviction order is the same for every input order: instances by oldest segment, then index" {
    var names: [3][1]u8 = .{ "a".*, "b".*, "c".* };
    const a: SealedEntry = .{ .name = &names[0], .instance = 2, .index = 0, .bytes = 1, .mtime_ns = 100 };
    const b: SealedEntry = .{ .name = &names[1], .instance = 1, .index = 5, .bytes = 1, .mtime_ns = 50 };
    const c: SealedEntry = .{ .name = &names[2], .instance = 2, .index = 1, .bytes = 1, .mtime_ns = 40 };
    const orders = [_][3]SealedEntry{
        .{ a, b, c }, .{ a, c, b }, .{ b, a, c },
        .{ b, c, a }, .{ c, a, b }, .{ c, b, a },
    };
    for (orders) |order| {
        var items = order;
        Writer.orderOldestFirst(&items);
        try testing.expectEqual(@as(u64, 2), items[0].instance);
        try testing.expectEqual(@as(u64, 0), items[0].index);
        try testing.expectEqual(@as(u64, 2), items[1].instance);
        try testing.expectEqual(@as(u64, 1), items[1].index);
        try testing.expectEqual(@as(u64, 1), items[2].instance);
    }
}
