const std = @import("std");
const input_loop_guard = @import("../../core/shared/input_loop_guard.zig");
const builtin = @import("builtin");
const full_transcript_page = @import("../../core/output/full_transcript_page.zig");
const session_child_store = @import("../../core/session/session_child_store.zig");
const types = @import("../../core/shared/types.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");
const hold_marker = @import("../../core/shared/hold_marker.zig");
const test_markers = @import("../../core/shared/test_markers.zig");
const full_transcript_screen = @import("../full_transcript_screen.zig");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const transcript_blocks = @import("../render_engine/transcript_blocks.zig");
const command_output_runtime = @import("command_output_runtime.zig");
const source_preparation = @import("source_preparation.zig");
const transcript_presentation = @import("../../core/output/transcript_presentation.zig");

const Allocator = std.mem.Allocator;
const prepared_cache_overscan_max_rows: u16 = 192;
const prepared_cache_max_bytes: usize = 2 * 1024 * 1024;

pub fn preparedWindowRequest(
    page_request: full_transcript_page.Request,
    total_rows: u32,
    target_offset: u32,
    visible_rows: u16,
) WindowRequest {
    const bounded_visible_rows = @max(visible_rows, 1);
    const cache_rows: u16 = @intCast(@max(
        @as(u32, bounded_visible_rows),
        @min(
            @as(u32, prepared_cache_overscan_max_rows),
            @as(u32, bounded_visible_rows) *| 3,
        ),
    ));
    const overscan = (cache_rows -| bounded_visible_rows) / 2;
    const max_start = total_rows -| cache_rows;
    return .{
        .page_request = page_request,
        .target_offset = target_offset,
        .start_row = @min(target_offset -| overscan, max_start),
        .row_count = cache_rows,
    };
}

test "prepared window always covers one complete visible viewport" {
    const request = preparedWindowRequest(
        .{ .content_revision = 1, .cols = 80, .anchor = .tail },
        1_000,
        780,
        220,
    );
    try std.testing.expectEqual(@as(u16, 220), request.row_count);
    try std.testing.expect(request.start_row <= request.target_offset);
    try std.testing.expect(
        request.start_row + @as(u32, request.row_count) >=
            request.target_offset + 220,
    );
}

const FullDiffSnapshot = struct {
    marker_id: u32,
    content: ?[]u8,
    lifecycle_id: ?types.ToolLifecycleId = null,

    fn deinit(self: FullDiffSnapshot, alloc: Allocator) void {
        if (self.content) |content| alloc.free(content);
        if (self.lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    }
};

pub const Source = struct {
    request: full_transcript_page.Request,
    range: full_transcript_page.SourceRange,
    entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
    tail: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
    tail_last_line: transcript_blocks.LastLine = .live,
    details: std.ArrayList(transcript_blocks.ToolDetailRecord) = .empty,
    command_blocks: std.ArrayList(command_output_runtime.CommandOutputBlock) = .empty,
    full_diffs: std.ArrayList(FullDiffSnapshot) = .empty,
    full_diff_lifecycles: std.ArrayList(types.ToolLifecycleId) = .empty,
    styles: transcript_blocks.Styles,
    capability: ?session_child_store.SessionChildCapability = null,
    presentation: transcript_presentation.State = .{},
    visible_rows: u16 = 1,

    pub fn deinit(self: *Source, alloc: Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(alloc);
        self.entries.deinit(alloc);
        for (self.tail.items) |*entry| entry.deinit(alloc);
        self.tail.deinit(alloc);
        for (self.details.items) |*detail| detail.deinit(alloc);
        self.details.deinit(alloc);
        for (self.command_blocks.items) |*block| block.deinit(alloc);
        self.command_blocks.deinit(alloc);
        for (self.full_diffs.items) |diff| diff.deinit(alloc);
        self.full_diffs.deinit(alloc);
        for (self.full_diff_lifecycles.items) |lifecycle_id| {
            alloc.free(@constCast(lifecycle_id.call_id));
        }
        self.full_diff_lifecycles.deinit(alloc);
        if (self.capability) |*capability| capability.deinit();
        self.* = undefined;
    }

    pub fn fullDiffResolver(self: *Source) ?full_transcript_screen.FullDiffResolver {
        if (self.full_diffs.items.len == 0 and
            self.full_diff_lifecycles.items.len == 0) return null;
        return .{
            .context = self,
            .full_for_marker = fullDiffForMarker,
            .has_full_for_lifecycle = hasFullDiffForLifecycle,
            .lifecycle_for_marker = lifecycleForMarker,
        };
    }

    pub fn appendFullDiff(
        self: *Source,
        alloc: Allocator,
        marker_id: u32,
        content: ?[]const u8,
        lifecycle_id: ?types.ToolLifecycleId,
    ) !void {
        const owned_content: ?[]u8 = if (content) |bytes| try alloc.dupe(u8, bytes) else null;
        errdefer if (owned_content) |bytes| alloc.free(bytes);
        const owned_lifecycle: ?types.ToolLifecycleId = if (lifecycle_id) |id| .{
            .turn_id = id.turn_id,
            .step_id = id.step_id,
            .call_id = try alloc.dupe(u8, id.call_id),
        } else null;
        errdefer if (owned_lifecycle) |id| alloc.free(@constCast(id.call_id));
        try self.full_diffs.append(alloc, .{
            .marker_id = marker_id,
            .content = owned_content,
            .lifecycle_id = owned_lifecycle,
        });
    }

    pub fn appendFullDiffLifecycle(
        self: *Source,
        alloc: Allocator,
        lifecycle_id: types.ToolLifecycleId,
    ) !void {
        const call_id = try alloc.dupe(u8, lifecycle_id.call_id);
        errdefer alloc.free(call_id);
        try self.full_diff_lifecycles.append(alloc, .{
            .turn_id = lifecycle_id.turn_id,
            .step_id = lifecycle_id.step_id,
            .call_id = call_id,
        });
    }

    fn fullDiffForMarker(raw: *anyopaque, marker_id: u32) ?[]const u8 {
        const self: *Source = @ptrCast(@alignCast(raw));
        for (self.full_diffs.items) |diff| {
            if (diff.marker_id == marker_id) return diff.content;
        }
        return null;
    }

    fn lifecycleForMarker(raw: *anyopaque, marker_id: u32) ?types.ToolLifecycleId {
        const self: *Source = @ptrCast(@alignCast(raw));
        for (self.full_diffs.items) |diff| {
            if (diff.marker_id == marker_id) return diff.lifecycle_id;
        }
        return null;
    }

    fn hasFullDiffForLifecycle(
        raw: *anyopaque,
        lifecycle_id: types.ToolLifecycleId,
    ) bool {
        const self: *Source = @ptrCast(@alignCast(raw));
        for (self.full_diff_lifecycles.items) |candidate| {
            if (candidate.eql(lifecycle_id)) return true;
        }
        return false;
    }
};

test "worker source full diff resolver preserves marker lifecycles" {
    const alloc = std.testing.allocator;
    var source = Source{
        .request = .{ .content_revision = 1, .cols = 80, .anchor = .tail },
        .range = .{ .start = 0, .end = 0 },
        .styles = .{},
    };
    defer source.deinit(alloc);
    const lifecycle: types.ToolLifecycleId = .{ .turn_id = 5, .step_id = 2, .call_id = "edit-1" };
    try source.appendFullDiff(alloc, 42, "  │ 1 + hi\n", lifecycle);
    try source.appendFullDiffLifecycle(alloc, lifecycle);

    const resolver = source.fullDiffResolver() orelse return error.TestExpectedResolver;
    try std.testing.expectEqualStrings("  │ 1 + hi\n", resolver.full_for_marker(resolver.context, 42).?);
    try std.testing.expect(resolver.has_full_for_lifecycle(resolver.context, lifecycle));
    const resolved_lifecycle = resolver.lifecycleForMarker(42) orelse return error.TestExpectedLifecycle;
    try std.testing.expect(resolved_lifecycle.eql(lifecycle));
    try std.testing.expect(resolver.lifecycleForMarker(99) == null);
}

pub const InstalledSource = struct {
    request: full_transcript_page.Request,
    range: full_transcript_page.SourceRange,
    // Stored projection segments borrow the snapshot's result and handle bytes.
    details: std.ArrayList(transcript_blocks.ToolDetailRecord) = .empty,
    capability: ?session_child_store.SessionChildCapability = null,

    pub fn deinit(self: *InstalledSource, alloc: Allocator) void {
        for (self.details.items) |*detail| detail.deinit(alloc);
        self.details.deinit(alloc);
        if (self.capability) |*capability| capability.deinit();
        self.* = undefined;
    }
};

pub const PreparedWindow = struct {
    source: source_preparation.TranscriptPreparationSource,
    start_row: u32,
    target_offset: u32 = 0,

    pub fn deinit(self: *PreparedWindow, alloc: Allocator) void {
        self.source.deinit(alloc);
        self.* = undefined;
    }
};

/// The page builds whose projection build ended, so a test can tell that a
/// stop ended a build inside it.
var test_projections_built: std.atomic.Value(usize) = .init(0);

pub const Task = struct {
    future: ?std.Io.Future(void) = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    source: Source,
    projection: ?full_transcript_screen.Projection = null,
    prepared_window: ?PreparedWindow = null,
    failure: ?anyerror = null,

    pub fn deinit(self: *Task) void {
        self.cancel_requested.store(true, .release);
        if (self.future) |*future| future.await(io_mod.getIo());
        if (self.projection) |*projection| {
            projection.deinit(std.heap.c_allocator);
        }
        if (self.prepared_window) |*window| {
            window.deinit(std.heap.c_allocator);
        }
        self.source.deinit(std.heap.c_allocator);
        std.heap.c_allocator.destroy(self);
    }

    pub fn takeProjection(self: *Task) ?full_transcript_screen.Projection {
        const projection = self.projection orelse return null;
        self.projection = null;
        return projection;
    }

    pub fn takeInstalledSource(self: *Task) InstalledSource {
        const details = self.source.details;
        self.source.details = .empty;
        const capability = self.source.capability;
        self.source.capability = null;
        return .{
            .request = self.source.request,
            .range = self.source.range,
            .details = details,
            .capability = capability,
        };
    }

    pub fn takePreparedWindow(
        self: *Task,
    ) ?PreparedWindow {
        const window = self.prepared_window orelse return null;
        self.prepared_window = null;
        return window;
    }

    fn cancelled(context: *anyopaque) bool {
        const self: *Task = @ptrCast(@alignCast(context));
        return self.cancel_requested.load(.acquire);
    }

    /// Test-only, from the environment: with `FX_TEST_FULL_TRANSCRIPT_PAGE_HELD`
    /// and `FX_TEST_FULL_TRANSCRIPT_PAGE_RELEASE` set, each page build writes
    /// the held marker and waits until the release file exists, until it is
    /// cancelled, or for at most a minute. A test then shows an approval
    /// prompt while a Ctrl+O open waits for its page ("a Ctrl-O open that
    /// waits for its page ends when an approval prompt takes the screen" in
    /// `tests/e2e/tui-full-transcript-brutal.test.ts`). The unit tests leave
    /// it out, and a build without the controls reads one variable.
    fn holdForTest(self: *Task) void {
        if (comptime builtin.is_test) return;
        const held = io_mod.getenvAbsolutePath("FX_TEST_FULL_TRANSCRIPT_PAGE_HELD") orelse return;
        const release = io_mod.getenvAbsolutePath("FX_TEST_FULL_TRANSCRIPT_PAGE_RELEASE") orelse return;
        // The first build writes the marker; a later one finds it there.
        hold_marker.write(held, "full_transcript_page_held") catch |err| {
            if (err != error.PathAlreadyExists) return;
        };
        const deadline = io_mod.milliTimestamp() + 60 * std.time.ms_per_s;
        while (!test_markers.pathExists(release) and
            !self.cancel_requested.load(.acquire) and
            io_mod.milliTimestamp() < deadline) io_mod.sleep(std.time.ns_per_ms);
    }

    fn run(self: *Task) void {
        self.holdForTest();
        const alloc = std.heap.c_allocator;
        // One checkpoint for the whole build, from the projection on: a
        // close, a resize, or a newer page stops the build at its next
        // checkpoint, also in the wrap of a retained command block of up to
        // 1 MiB, so neither Task.deinit nor the next page waits for it (R2.1).
        var checkpoint = build_checkpoint.BuildCheckpoint.init(
            self,
            Task.cancelled,
        );
        var projection = full_transcript_screen.buildProjectionWithDiffResolverAndTailInterruptible(
            alloc,
            self.source.entries.items,
            self.source.details.items,
            self.source.command_blocks.items,
            self.source.styles,
            self.source.request.cols,
            null,
            self.source.fullDiffResolver(),
            .{
                .entries = self.source.tail.items,
                .last_line = self.source.tail_last_line,
            },
            &checkpoint,
        ) catch |err| {
            self.failure = err;
            self.done.store(true, .release);
            return;
        };
        if (builtin.is_test) _ = test_projections_built.fetchAdd(1, .monotonic);
        var projection_owned = true;
        defer if (projection_owned) projection.deinit(alloc);

        const measurement = full_transcript_screen.measureProjectionForPageCacheInterruptible(
            alloc,
            &projection,
            if (self.source.capability) |*capability| capability else null,
            self.source.request.cols,
            &checkpoint,
            self.source.presentation.bookmark_command_line,
        ) catch |err| {
            self.failure = err;
            self.done.store(true, .release);
            return;
        };
        const visible_rows = @max(self.source.visible_rows, 1);
        const selected = self.source.presentation.select_visual_offset(
            measurement.total_rows,
            visible_rows,
            measurement.item_rows,
        );
        const window_request = preparedWindowRequest(
            self.source.request,
            measurement.total_rows,
            selected.offset,
            visible_rows,
        );
        const prepared_window = prepareWindowInterruptible(
            alloc,
            &projection,
            if (self.source.capability) |*capability| capability else null,
            window_request,
            &checkpoint,
        ) catch |err| {
            self.failure = err;
            self.done.store(true, .release);
            return;
        };
        debug_trace.logf(
            "full_transcript_cache",
            "page_built revision={d} cols={d} entries={d} details={d} blocks={d} segments={d} rows={d}",
            .{
                self.source.request.content_revision,
                self.source.request.cols,
                self.source.entries.items.len,
                self.source.details.items.len,
                self.source.command_blocks.items.len,
                projection.segments.items.len,
                measurement.total_rows,
            },
        );
        self.projection = projection;
        self.prepared_window = prepared_window;
        projection_owned = false;
        self.done.store(true, .release);
    }
};

pub fn cloneCommandBlockForPageSnapshot(
    alloc: Allocator,
    source: command_output_runtime.CommandOutputBlock,
) !command_output_runtime.CommandOutputBlock {
    const lifecycle_id: ?types.ToolLifecycleId = if (source.lifecycle_id) |id|
        .{
            .turn_id = id.turn_id,
            .step_id = id.step_id,
            .call_id = try alloc.dupe(u8, id.call_id),
        }
    else
        null;
    var clone = command_output_runtime.CommandOutputBlock{
        .entry_id = source.entry_id,
        .lifecycle_id = lifecycle_id,
        .total_lines = source.total_lines,
        .retained_text_bytes = source.retained_text_bytes,
        .retention_overflow = source.retention_overflow,
        .tail_trimmed = source.tail_trimmed,
        .overflow_line_index = source.overflow_line_index,
    };
    errdefer clone.deinit(alloc);
    try clone.lines.ensureTotalCapacity(alloc, source.lines.items.len);
    for (source.lines.items) |line| {
        clone.lines.appendAssumeCapacity(.{
            .stream = line.stream,
            .text = try alloc.dupe(u8, line.text),
            .record_ordinal = line.record_ordinal,
            .entry_id = line.entry_id,
            .terminated = line.terminated,
            .visible = line.visible,
        });
    }
    try clone.pruned_ranges.appendSlice(alloc, source.pruned_ranges.items);
    return clone;
}

test "installed projection retains saved output and fallback after source disposal" {
    const alloc = std.testing.allocator;
    const result_store = @import("../../core/session/result_store.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(path);

    var task = Task{ .source = .{
        .request = .{ .content_revision = 1, .cols = 80, .anchor = .tail },
        .range = .{ .start = 0, .end = 1 },
        .styles = .{},
        .capability = try session_child_store.SessionChildCapability.initLegacyRoute(
            alloc,
            path,
            .tool_results,
            .writable,
        ),
    } };
    var source_owned = true;
    defer if (source_owned) task.source.deinit(alloc);
    try task.source.details.ensureTotalCapacity(alloc, 1);
    task.source.details.appendAssumeCapacity(.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "read_file"),
    });
    const detail = &task.source.details.items[0];
    detail.result = try alloc.dupe(u8, "retained preview");
    detail.result_handle = try result_store.storeLargeResultManaged(
        alloc,
        &task.source.capability.?,
        "installed-result",
        "read_file",
        "SAVED_HEAD\nSAVED_TAIL\n",
    );
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("Read fixture.txt\n"),
        .class = .tool_status,
    } }};
    var projection = try full_transcript_screen.buildProjection(
        alloc,
        &entries,
        task.source.details.items,
        &.{},
        .{},
        80,
        null,
    );
    var installed = task.takeInstalledSource();
    defer installed.deinit(alloc);
    defer projection.deinit(alloc);
    task.source.deinit(alloc);
    source_owned = false;

    const rendered = try full_transcript_screen.renderProjectionViewportSourceInterruptible(
        alloc,
        &projection,
        &installed.capability.?,
        80,
        20,
        0,
        null,
    );
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "SAVED_HEAD") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "SAVED_TAIL") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "Full saved result unavailable.") == null);

    // A newly built view must still have a readable preview if the file disappears.
    try result_store.deleteManaged(&installed.capability.?, installed.details.items[0].result_handle.?);
    var missing = try full_transcript_screen.buildProjection(
        alloc,
        &entries,
        installed.details.items,
        &.{},
        .{},
        80,
        null,
    );
    defer missing.deinit(alloc);
    const fallback = try full_transcript_screen.renderProjectionViewportSourceInterruptible(
        alloc,
        &missing,
        &installed.capability.?,
        80,
        20,
        0,
        null,
    );
    defer alloc.free(fallback);
    try std.testing.expect(std.mem.find(u8, fallback, "retained preview") != null);
    try std.testing.expect(std.mem.find(u8, fallback, "Full saved result unavailable.") != null);
}

pub const Load = struct {
    task: ?*Task = null,

    pub fn deinit(self: *Load) void {
        if (self.task) |task| task.deinit();
        self.* = .{};
    }

    pub fn schedule(self: *Load, source: Source) !void {
        if (self.task != null) return error.FullTranscriptPageWorkerBusy;
        try self.start(source, false);
    }

    pub fn busy(self: *const Load) bool {
        return self.task != null;
    }

    pub fn cancelActive(self: *Load) void {
        const task = self.task orelse return;
        task.cancel_requested.store(true, .release);
    }

    pub fn takeCompleted(self: *Load) ?*Task {
        const task = self.task orelse return null;
        if (!task.done.load(.acquire)) return null;
        self.task = null;
        if (task.future) |*future| {
            const finished_wait = input_loop_guard.beginFinishedWait(task.done.load(.acquire));
            future.await(io_mod.getIo());
            finished_wait.end();
            task.future = null;
        }
        return task;
    }

    pub fn hasRequest(self: *const Load, request: full_transcript_page.Request) bool {
        if (self.task) |task| {
            if (full_transcript_page.sameRequest(task.source.request, request) and
                !task.cancel_requested.load(.acquire)) return true;
        }
        return false;
    }

    pub fn hasCompatibleRequest(
        self: *const Load,
        request: full_transcript_page.Request,
    ) bool {
        const task = self.task orelse return false;
        return !task.cancel_requested.load(.acquire) and
            full_transcript_page.sameSurface(task.source.request, request);
    }

    /// Starts a build. A test asks for its stop at once with `stopped`, so the
    /// build ends at its first checkpoint however fast the machine is (R7.3).
    fn start(self: *Load, source: Source, stopped: bool) !void {
        const task = try std.heap.c_allocator.create(Task);
        task.* = .{ .source = source, .cancel_requested = .init(stopped) };
        if (comptime builtin.single_threaded) {
            task.run();
            self.task = task;
            return;
        }
        // An Io task reuses a worker of the process Io instead of starting a
        // thread for each page build (R3.9).
        task.future = io_mod.getIo().concurrent(Task.run, .{task}) catch |err| {
            task.source.deinit(std.heap.c_allocator);
            std.heap.c_allocator.destroy(task);
            return err;
        };
        self.task = task;
    }
};

const WindowRequest = struct {
    page_request: full_transcript_page.Request,
    target_offset: u32,
    start_row: u32,
    row_count: u16,
};

pub const WindowTask = struct {
    future: ?std.Io.Future(void) = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    request: WindowRequest,
    projection: *full_transcript_screen.Projection,
    capability: ?*session_child_store.SessionChildCapability,
    prepared_window: ?PreparedWindow = null,
    failure: ?anyerror = null,

    fn run(self: *WindowTask) void {
        const alloc = std.heap.c_allocator;
        var checkpoint = build_checkpoint.BuildCheckpoint.init(
            self,
            WindowTask.cancelled,
        );
        self.prepared_window = prepareWindowInterruptible(
            alloc,
            self.projection,
            self.capability,
            self.request,
            &checkpoint,
        ) catch |err| {
            self.failure = err;
            self.done.store(true, .release);
            return;
        };
        self.done.store(true, .release);
    }

    fn cancelled(context: *anyopaque) bool {
        const self: *WindowTask = @ptrCast(@alignCast(context));
        return self.cancel_requested.load(.acquire);
    }

    pub fn takePreparedWindow(self: *WindowTask) ?PreparedWindow {
        const window = self.prepared_window orelse return null;
        self.prepared_window = null;
        return window;
    }

    pub fn deinit(self: *WindowTask) void {
        self.cancel_requested.store(true, .release);
        if (self.future) |*future| future.await(io_mod.getIo());
        if (self.prepared_window) |*window| {
            window.deinit(std.heap.c_allocator);
        }
        std.heap.c_allocator.destroy(self);
    }
};

fn prepareWindowInterruptible(
    alloc: Allocator,
    projection: *full_transcript_screen.Projection,
    capability: ?*session_child_store.SessionChildCapability,
    request: WindowRequest,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !PreparedWindow {
    const bytes = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(
        alloc,
        projection,
        capability,
        request.page_request.cols,
        request.row_count,
        request.start_row,
        prepared_cache_max_bytes,
        checkpoint,
    );
    const source = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(
        alloc,
        bytes,
        request.page_request.cols,
        checkpoint,
    );
    return .{
        .source = source,
        .start_row = request.start_row,
        .target_offset = request.target_offset,
    };
}

pub const WindowLoad = struct {
    task: ?*WindowTask = null,

    pub fn deinit(self: *WindowLoad) void {
        if (self.task) |task| task.deinit();
        self.* = .{};
    }

    pub fn busy(self: *const WindowLoad) bool {
        return self.task != null;
    }

    pub fn schedule(
        self: *WindowLoad,
        request: WindowRequest,
        projection: *full_transcript_screen.Projection,
        capability: ?*session_child_store.SessionChildCapability,
    ) !void {
        if (self.task != null) return error.FullTranscriptWindowWorkerBusy;
        try self.start(request, projection, capability, false);
    }

    /// Starts a window build; `stopped` as `Load.start` says.
    fn start(
        self: *WindowLoad,
        request: WindowRequest,
        projection: *full_transcript_screen.Projection,
        capability: ?*session_child_store.SessionChildCapability,
        stopped: bool,
    ) !void {
        const task = try std.heap.c_allocator.create(WindowTask);
        task.* = .{
            .request = request,
            .projection = projection,
            .capability = capability,
            .cancel_requested = .init(stopped),
        };
        if (comptime builtin.single_threaded) {
            task.run();
            self.task = task;
            return;
        }
        task.future = io_mod.getIo().concurrent(WindowTask.run, .{task}) catch |err| {
            std.heap.c_allocator.destroy(task);
            return err;
        };
        self.task = task;
    }

    pub fn cancelActive(self: *WindowLoad) void {
        const task = self.task orelse return;
        task.cancel_requested.store(true, .release);
    }

    pub fn hasTarget(self: *const WindowLoad, target_offset: u32) bool {
        const task = self.task orelse return false;
        return task.request.target_offset == target_offset and
            !task.cancel_requested.load(.acquire);
    }

    pub fn takeCompleted(self: *WindowLoad) ?*WindowTask {
        const task = self.task orelse return null;
        if (!task.done.load(.acquire)) return null;
        self.task = null;
        if (task.future) |*future| {
            const finished_wait = input_loop_guard.beginFinishedWait(task.done.load(.acquire));
            future.await(io_mod.getIo());
            finished_wait.end();
            task.future = null;
        }
        return task;
    }
};

/// A source whose page takes many checkpoint quotas to measure: `count`
/// entries of eight rows each.
fn longSourceForTest(count: u32) !Source {
    const alloc = std.heap.c_allocator;
    var source = Source{
        .request = .{ .content_revision = 1, .cols = 80, .anchor = .tail },
        .range = .{ .start = 0, .end = count },
        .styles = .{},
    };
    errdefer source.deinit(alloc);
    try source.entries.ensureTotalCapacity(alloc, count);
    for (0..count) |index| {
        const bytes = try alloc.print("entry {d}\nrow 2\nrow 3\nrow 4\nrow 5\nrow 6\nrow 7\nrow 8\n", .{index});
        source.entries.appendAssumeCapacity(.{ .raw_bytes = .{ .id = @intCast(index + 1), .bytes = bytes } });
    }
    return source;
}

/// A source of one command entry whose retained block holds a line of
/// `record_bytes` bytes, which the projection build wraps from memory.
fn retainedCommandSourceForTest(record_bytes: usize) !Source {
    const alloc = std.heap.c_allocator;
    var source = Source{
        .request = .{ .content_revision = 1, .cols = 80, .anchor = .tail },
        .range = .{ .start = 0, .end = 1 },
        .styles = .{},
    };
    errdefer source.deinit(alloc);
    const entry_bytes = try alloc.dupe(u8, "\u{2502} compact\n");
    source.entries.append(alloc, .{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = entry_bytes,
        .class = .command_output,
    } }) catch |err| {
        alloc.free(entry_bytes);
        return err;
    };
    try source.command_blocks.append(alloc, .{ .entry_id = 1 });
    const block = &source.command_blocks.items[0];
    const record = try alloc.alloc(u8, record_bytes);
    @memset(record, 'x');
    block.lines.append(alloc, .{ .stream = .stdout, .text = record }) catch |err| {
        alloc.free(record);
        return err;
    };
    block.total_lines = 1;
    block.retained_text_bytes = record_bytes;
    return source;
}

/// Waits for the build of a load's running task to end, then takes it.
fn awaitCompletedForTest(load: anytype) @TypeOf(load.takeCompleted().?) {
    const running = load.task.?;
    running.future.?.await(io_mod.getIo());
    return load.takeCompleted().?;
}

test "a page build asked to stop ends at its next checkpoint with no page" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    var load: Load = .{};
    defer load.deinit();
    try load.start(try longSourceForTest(4_000), true);

    const task = awaitCompletedForTest(&load);
    defer task.deinit();
    try std.testing.expectEqual(@as(?anyerror, error.InputPending), task.failure);
    try std.testing.expect(task.takeProjection() == null);
    try std.testing.expect(task.takePreparedWindow() == null);
}

test "a page build asked to stop ends inside its projection build" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    // More units than the checkpoint's work between two polls, and the rest
    // of the projection takes far fewer.
    const record_bytes = 4 * build_checkpoint.work_quota;
    for ([_]bool{ false, true }) |stopped| {
        errdefer std.debug.print("asked to stop: {}\n", .{stopped});
        var load: Load = .{};
        defer load.deinit();
        const built_before = test_projections_built.load(.monotonic);
        try load.start(try retainedCommandSourceForTest(record_bytes), stopped);
        const task = awaitCompletedForTest(&load);
        defer task.deinit();
        const built = test_projections_built.load(.monotonic) - built_before;
        if (stopped) {
            try std.testing.expectEqual(@as(?anyerror, error.InputPending), task.failure);
            try std.testing.expect(task.takeProjection() == null);
            try std.testing.expectEqual(@as(usize, 0), built);
        } else {
            // The same source builds its page when nothing stops it.
            try std.testing.expectEqual(@as(?anyerror, null), task.failure);
            var projection = task.takeProjection() orelse return error.TestExpectedProjection;
            projection.deinit(std.heap.c_allocator);
            try std.testing.expectEqual(@as(usize, 1), built);
        }
    }
}

test "a window build asked to stop ends at its next checkpoint with no window" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.heap.c_allocator;
    var source = try longSourceForTest(4_000);
    defer source.deinit(alloc);
    var projection = try full_transcript_screen.buildProjection(alloc, source.entries.items, &.{}, &.{}, .{}, 80, null);
    defer projection.deinit(alloc);

    var load: WindowLoad = .{};
    defer load.deinit();
    try load.start(.{
        .page_request = source.request,
        .target_offset = 0,
        .start_row = 0,
        .row_count = 30_000,
    }, &projection, null, true);

    const task = awaitCompletedForTest(&load);
    defer task.deinit();
    try std.testing.expectEqual(@as(?anyerror, error.InputPending), task.failure);
    try std.testing.expect(task.takePreparedWindow() == null);
}
