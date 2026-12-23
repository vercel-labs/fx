const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../core/shared/debug_trace.zig");
const display_width = @import("../core/shared/display_width.zig");
const io_mod = @import("../core/shared/io.zig");
const json_depth = @import("../core/shared/json_depth.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const execution_memory = @import("../core/agent/execution_memory.zig");
const tool_result_display = @import("../core/tooling/tool_result_display.zig");
const command_output_content = @import("../core/tooling/command_output_content.zig");
const command_replay_store = @import("../core/session/command_replay_store.zig");
const result_store = @import("../core/session/result_store.zig");
const session_child_store = @import("../core/session/session_child_store.zig");
const diff_mod = @import("../core/output/diff.zig");
const transcript_presentation = @import("../core/output/transcript_presentation.zig");
const full_transcript_metadata = @import("../core/output/full_transcript_metadata.zig");
const assistant_wrap = @import("render_engine/assistant_wrap.zig");
const build_checkpoint = @import("render_engine/build_checkpoint.zig");
const transcript_blocks = @import("render_engine/transcript_blocks.zig");
const command_output_runtime = @import("transcript/command_output_runtime.zig");
const tool_group_projection = @import("transcript/tool_group_projection.zig");
const types = @import("../core/shared/types.zig");
const vt_emulator = @import("../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;

const ToolDetailRecord = transcript_blocks.ToolDetailRecord;
const BuildCheckpoint = build_checkpoint.BuildCheckpoint;

const PendingInputProbe = struct {
    polls: usize = 0,

    fn pending(context: *anyopaque) bool {
        const self: *PendingInputProbe = @ptrCast(@alignCast(context));
        self.polls += 1;
        return true;
    }
};

test "projection source index resolves direct tool and command associations" {
    const alloc = std.testing.allocator;
    const block_call_id = try alloc.dupe(u8, "command-7");
    defer alloc.free(block_call_id);
    const lookup_call_id = try alloc.dupe(u8, "command-7");
    defer alloc.free(lookup_call_id);
    var block = command_output_runtime.CommandOutputBlock{
        .entry_id = 20,
        .lifecycle_id = .{ .turn_id = 7, .call_id = block_call_id },
        .retention_overflow = true,
    };
    try block.source_entry_ids.append(alloc, 21);
    defer block.source_entry_ids.deinit(alloc);
    const blocks = [_]command_output_runtime.CommandOutputBlock{block};
    const details = [_]ToolDetailRecord{.{
        .entry_id = 10,
        .tool_name = @constCast("run_command"),
        .lifecycle_id = .{ .turn_id = 7, .call_id = lookup_call_id },
        .command_output_entry_id = 20,
    }};

    var index = try ProjectionSourceIndex.build(alloc, &.{}, &details, &blocks, null, null);
    defer index.deinit(alloc);

    try std.testing.expect(index.detailForEntry(10) == &details[0]);
    try std.testing.expectEqual(@as(?usize, 0), index.commandBlockIndexForEntry(20));
    try std.testing.expectEqual(
        @as(?usize, 0),
        index.commandBlockIndexForLifecycle(.{ .turn_id = 7, .call_id = lookup_call_id }),
    );
    try std.testing.expectEqual(@as(?usize, 0), index.commandBlockIndexForDetail(&details[0]));
    try std.testing.expect(index.commandSourceOwned(21));
}

test "interruptible full projection checks inside one oversized assistant entry" {
    const alloc = std.testing.allocator;
    var entries = [_]transcript_blocks.TranscriptEntry{.{ .assistant_turn = .{
        .id = 1,
        .segments = .{},
    } }};
    defer entries[0].assistant_turn.segments.deinit(alloc);
    try entries[0].assistant_turn.segments.text.appendNTimes(alloc, 'x', 4 * build_checkpoint.work_quota);

    var probe = PendingInputProbe{};
    var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
    try std.testing.expectError(
        error.InputPending,
        buildProjectionWithDiffResolverInterruptible(
            alloc,
            &entries,
            &.{},
            &.{},
            .{},
            80,
            null,
            null,
            &checkpoint,
        ),
    );
    try std.testing.expectEqual(@as(usize, 1), probe.polls);

    var retry = try buildProjectionWithDiffResolverInterruptible(
        alloc,
        &entries,
        &.{},
        &.{},
        .{},
        80,
        null,
        null,
        null,
    );
    defer retry.deinit(alloc);
    var baseline = try buildProjectionWithDiffResolverInterruptible(
        alloc,
        &entries,
        &.{},
        &.{},
        .{},
        80,
        null,
        null,
        null,
    );
    defer baseline.deinit(alloc);
    const retry_bytes = try renderProjectionViewportSource(
        alloc,
        &retry,
        null,
        80,
        std.math.maxInt(u16),
        0,
    );
    defer alloc.free(retry_bytes);
    const baseline_bytes = try renderProjectionViewportSource(
        alloc,
        &baseline,
        null,
        80,
        std.math.maxInt(u16),
        0,
    );
    defer alloc.free(baseline_bytes);
    try std.testing.expectEqualStrings(baseline_bytes, retry_bytes);
}

test "bounded code tab and blockquote full transcript projection stays bounded across widths" {
    const alloc = std.testing.allocator;
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(alloc);
    try code.appendNTimes(alloc, '\t', 50);
    try code.appendSlice(alloc, "   ");
    try code.appendNTimes(alloc, 'a', 200);
    try code.appendSlice(alloc, "CODE_END");

    var quote_text: std.ArrayList(u8) = .empty;
    defer quote_text.deinit(alloc);
    for (0..16) |_| try quote_text.appendSlice(alloc, "\x1b[2m\xe2\x94\x82 \x1b[22m");
    try quote_text.appendSlice(alloc, "> > > > Q_HEAD middle Q_TAIL\n");
    try quote_text.appendNTimes(alloc, 'z', 200);
    try quote_text.appendSlice(alloc, "QUOTE_END");

    var entries = [_]transcript_blocks.TranscriptEntry{
        .{ .assistant_code_block = .{ .id = 1, .block = .{ .language = "", .code = code.items } } },
        .{ .assistant_turn = .{ .id = 2, .segments = .{} } },
    };
    defer entries[1].assistant_turn.segments.deinit(alloc);
    try entries[1].assistant_turn.segments.text.appendSlice(alloc, quote_text.items);

    for ([_]u16{ 0, 1, 2, 7, 20, 80 }) |cols| {
        var projection = try buildProjectionWithDiffResolverInterruptible(
            alloc,
            &entries,
            &.{},
            &.{},
            .{},
            cols,
            null,
            null,
            null,
        );
        defer projection.deinit(alloc);
        if (cols == 0) continue;
        const rendered = try renderProjectionViewportSource(
            alloc,
            &projection,
            null,
            cols,
            std.math.maxInt(u16),
            0,
        );
        defer alloc.free(rendered);
        try std.testing.expectEqual(@as(usize, 50), std.mem.count(u8, rendered, "\t"));
        try std.testing.expect(rendered.len <= 10 * (code.items.len + quote_text.items.len) + 16 * 1024);
        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(alloc);
        var i: usize = 0;
        while (i < rendered.len) {
            if (rendered[i] == 0x1b) {
                i = @max(display_width.ansiSequenceEnd(rendered, i), i + 1);
                continue;
            }
            if (rendered[i] != ' ' and rendered[i] != '\n' and rendered[i] != '\t') {
                try plain.append(alloc, rendered[i]);
            }
            i += 1;
        }
        for ([_][]const u8{ "CODE_END", ">>>>Q_HEADmiddleQ_TAIL", "QUOTE_END" }) |needle| {
            try std.testing.expect(std.mem.find(u8, plain.items, needle) != null);
        }
    }
}

test "interruptible full projection measurement checks inside one static segment" {
    const alloc = std.testing.allocator;
    var projection = Projection{ .styles = .{} };
    defer projection.deinit(alloc);
    const bytes = try alloc.alloc(u8, 4 * build_checkpoint.work_quota);
    @memset(bytes, 'x');
    try projection.segments.append(alloc, .{ .static = bytes });

    var probe = PendingInputProbe{};
    var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
    try std.testing.expectError(
        error.InputPending,
        measureProjectionInterruptible(alloc, &projection, null, 80, &checkpoint),
    );
    try std.testing.expectEqual(@as(usize, 1), probe.polls);

    const completed = try measureProjectionInterruptible(alloc, &projection, null, 80, null);
    try std.testing.expect(completed.total_rows > 0);
}

test "interruptible stored result measurement preserves projection state" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    const content = try alloc.alloc(u8, 4 * build_checkpoint.work_quota);
    defer alloc.free(content);
    @memset(content, 'x');
    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "interruptible-result",
        "read_file",
        content,
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    var projection = Projection{ .styles = .{} };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .stored_result = .{
        .handle = handle,
        .preview = "preview",
    } });

    var probe = PendingInputProbe{};
    var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
    try std.testing.expectError(
        error.InputPending,
        measureProjectionInterruptible(alloc, &projection, &capability, 80, &checkpoint),
    );
    const stored = projection.segments.items[0].stored_result;
    try std.testing.expectEqual(StoredResultKind.tool_result, stored.kind);
    try std.testing.expectEqualStrings(handle, stored.handle);
    try std.testing.expect(stored.fallback_handle == null);
    try std.testing.expect(!stored.unavailable);

    var baseline = Projection{ .styles = .{} };
    defer baseline.deinit(alloc);
    try baseline.segments.append(alloc, .{ .stored_result = .{
        .handle = handle,
        .preview = "preview",
    } });
    const retry_measurement = try measureProjection(alloc, &projection, &capability, 80);
    const baseline_measurement = try measureProjection(alloc, &baseline, &capability, 80);
    try std.testing.expectEqual(baseline_measurement.total_rows, retry_measurement.total_rows);
    const retry = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        @intCast(retry_measurement.total_rows),
        0,
    );
    defer alloc.free(retry);
    const uninterrupted = try renderProjectionViewportSource(
        alloc,
        &baseline,
        &capability,
        80,
        @intCast(baseline_measurement.total_rows),
        0,
    );
    defer alloc.free(uninterrupted);
    try std.testing.expectEqualStrings(uninterrupted, retry);
}

test "interruptible full projection rendering retries after cancellation" {
    const alloc = std.testing.allocator;
    var projection = Projection{ .styles = .{} };
    defer projection.deinit(alloc);
    const bytes = try alloc.alloc(u8, 4 * build_checkpoint.work_quota);
    @memset(bytes, 'x');
    try projection.segments.append(alloc, .{ .static = bytes });
    _ = try measureProjection(alloc, &projection, null, 80);

    var probe = PendingInputProbe{};
    var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
    try std.testing.expectError(
        error.InputPending,
        renderProjectionViewportSourceWithSelection(
            alloc,
            &projection,
            null,
            80,
            std.math.maxInt(u16),
            .{ .fixed_offset = 0 },
            &checkpoint,
            std.math.maxInt(usize),
        ),
    );

    const completed = try renderProjectionViewportSource(
        alloc,
        &projection,
        null,
        80,
        std.math.maxInt(u16),
        0,
    );
    defer alloc.free(completed);
    try std.testing.expect(completed.len > 0);
}

pub const FullDiffResolver = struct {
    context: *anyopaque,
    full_for_marker: *const fn (context: *anyopaque, id: u32) ?[]const u8,
    has_full_for_lifecycle: *const fn (context: *anyopaque, lifecycle_id: types.ToolLifecycleId) bool,
    lifecycle_for_marker: ?*const fn (context: *anyopaque, id: u32) ?types.ToolLifecycleId = null,

    pub fn lifecycleForMarker(self: FullDiffResolver, id: u32) ?types.ToolLifecycleId {
        const lookup = self.lifecycle_for_marker orelse return null;
        return lookup(self.context, id);
    }
};

const ViewportOffsetSelector = struct {
    context: *anyopaque,
    select_offset: *const fn (context: *anyopaque, measurement: ProjectionMeasurement, visible_rows: u16) u32,
    priority_bookmark: ?transcript_presentation.CommandLineBookmark = null,
};

const StoredResultKind = enum {
    tool_result,
    command_result,
    command_artifact,
    command_replay,
};

const StoredResult = struct {
    kind: StoredResultKind = .tool_result,
    handle: []const u8,
    preview: ?[]const u8,
    framed_bytes: usize = 0,
    fallback_handle: ?[]const u8 = null,
    fallback_artifact_handle: ?[]const u8 = null,
    retained_command_fallback: ?[]u8 = null,
    owner_entry_id: ?u32 = null,
    start_record: usize = 0,
    end_record: ?usize = null,
    unavailable: bool = false,
    required_replay_unavailable: bool = false,
    retained_command_complete: bool = false,
    line_prefix: []const u8 = "  ",

    fn deinit(self: StoredResult, alloc: Allocator) void {
        if (self.retained_command_fallback) |bytes| alloc.free(bytes);
    }
};

const CommandArtifactReader = struct {
    file: session_child_store.ManagedFile,
    size: usize,

    fn deinit(self: *CommandArtifactReader) void {
        self.file.deinit();
        self.* = undefined;
    }
};

const StoredResultReader = union(StoredResultKind) {
    tool_result: result_store.ResultReader,
    command_result: result_store.ResultReader,
    command_artifact: CommandArtifactReader,
    command_replay: command_replay_store.Reader,

    fn deinit(self: *StoredResultReader) void {
        switch (self.*) {
            .tool_result => |*reader| reader.deinit(),
            .command_result => |*reader| reader.deinit(),
            .command_artifact => |*reader| reader.deinit(),
            .command_replay => |*reader| reader.deinit(),
        }
        self.* = undefined;
    }

    fn size(self: *const StoredResultReader) usize {
        return switch (self.*) {
            .tool_result => |reader| reader.size,
            .command_result => |reader| reader.size,
            .command_artifact => |reader| reader.size,
            .command_replay => |reader| reader.size,
        };
    }

    fn readPage(
        self: *StoredResultReader,
        alloc: Allocator,
        offset: usize,
        max_bytes: usize,
    ) ![]u8 {
        return switch (self.*) {
            .tool_result => |*reader| reader.readPage(alloc, offset, max_bytes),
            .command_result => |*reader| reader.readPage(alloc, offset, max_bytes),
            .command_artifact => |*reader| reader.file.readRange(
                alloc,
                @intCast(offset),
                @min(max_bytes, reader.size -| offset),
            ),
            .command_replay => error.InvalidReplayPageRead,
        };
    }
};

const Segment = union(enum) {
    static: []u8,
    stored_result: StoredResult,
};

const ProjectionCheckpoint = struct {
    row: u32,
    col: u16,
    row_has_bytes: bool,
};

const ProjectionWindowStart = struct {
    segment_index: usize,
    checkpoint: ProjectionCheckpoint,
};

/// A width-rendered Ctrl-O document. Static transcript bytes and retained
/// command fallbacks are owned by the projection; stored-result handles remain
/// borrowed and are read through the session capability only on demand.
pub const Projection = struct {
    segments: std.ArrayList(Segment) = .empty,
    anchor_segment_index: ?usize = null,
    item_boundaries: std.ArrayList(ItemBoundary) = .empty,
    measured_item_rows: std.ArrayList(transcript_presentation.ItemRow) = .empty,
    measured_segment_checkpoints: std.ArrayList(ProjectionCheckpoint) = .empty,
    measurement_cols: ?u16 = null,
    measured_command_lines: bool = false,
    measured_priority_bookmark: ?transcript_presentation.CommandLineBookmark = null,
    measured_total_rows: u32 = 0,
    measured_anchor_row: ?u32 = null,
    styles: transcript_blocks.Styles,

    fn invalidateMeasurement(self: *Projection) void {
        self.measurement_cols = null;
        self.measured_command_lines = false;
        self.measured_priority_bookmark = null;
        self.measured_total_rows = 0;
        self.measured_anchor_row = null;
    }

    fn windowStart(self: *const Projection, cols: u16, start_row: u32) ProjectionWindowStart {
        const origin = ProjectionCheckpoint{
            .row = 0,
            .col = 1,
            .row_has_bytes = false,
        };
        if (self.measurement_cols != cols or
            self.measured_segment_checkpoints.items.len != self.segments.items.len)
        {
            return .{ .segment_index = 0, .checkpoint = origin };
        }

        var selected = ProjectionWindowStart{ .segment_index = 0, .checkpoint = origin };
        for (self.measured_segment_checkpoints.items, 0..) |checkpoint, index| {
            if (checkpoint.row > start_row) break;
            const starts_inside_visible_row = checkpoint.row == start_row and
                (checkpoint.row_has_bytes or checkpoint.col != 1);
            if (starts_inside_visible_row) continue;
            selected = .{ .segment_index = index, .checkpoint = checkpoint };
        }
        return selected;
    }

    pub fn deinit(self: *Projection, alloc: Allocator) void {
        for (self.segments.items) |segment| switch (segment) {
            .static => |bytes| alloc.free(bytes),
            .stored_result => |stored| stored.deinit(alloc),
        };
        self.segments.deinit(alloc);
        self.item_boundaries.deinit(alloc);
        self.measured_item_rows.deinit(alloc);
        self.measured_segment_checkpoints.deinit(alloc);
        self.* = undefined;
    }
};

const ItemBoundary = struct {
    entry_id: u32,
    segment_index: usize,
    command_line: ?transcript_presentation.CommandLineBookmark = null,
};

test "projection applies actions by transcript position after lifecycle reposition" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 2, .bytes = "second\n" } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "third\n" } },
        .{ .raw_bytes = .{ .id = 1, .bytes = "old status\n" } },
    };
    const actions = [_]transcript_blocks.EntryRenderAction{
        .keep,
        .keep,
        .{ .override = .{ .kind = .tool_status, .bytes = "new status\n" } },
    };
    var projection = try buildProjectionWithEntryActionsInterruptible(
        alloc,
        &entries,
        &.{},
        &.{},
        .{},
        80,
        null,
        null,
        &actions,
        null,
    );
    defer projection.deinit(alloc);
    const rendered = try renderProjectionViewportSource(alloc, &projection, null, 80, 10, 0);
    defer alloc.free(rendered);

    try std.testing.expect(std.mem.find(u8, rendered, "new status") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "old status") == null);
}

pub const ProjectionMeasurement = struct {
    total_rows: u32,
    anchor_row: ?u32,
    item_rows: []const transcript_presentation.ItemRow = &.{},
};

/// Owns the in-progress static writer while composing a Projection, so every
/// build-time segment boundary transfers through one place.
const ProjectionBuilder = struct {
    alloc: Allocator,
    projection: Projection,
    projection_cols: u16,
    out: std.Io.Writer.Allocating,

    fn init(
        alloc: Allocator,
        projection_styles: transcript_blocks.Styles,
        projection_cols: u16,
    ) ProjectionBuilder {
        return .{
            .alloc = alloc,
            .projection = .{ .styles = projection_styles },
            .projection_cols = projection_cols,
            .out = .init(alloc),
        };
    }

    fn deinit(self: *ProjectionBuilder) void {
        self.out.deinit();
        self.projection.deinit(self.alloc);
        self.* = undefined;
    }

    fn staticOut(self: *ProjectionBuilder) *std.Io.Writer.Allocating {
        return &self.out;
    }

    fn styles(self: *const ProjectionBuilder) transcript_blocks.Styles {
        return self.projection.styles;
    }

    fn markAnchor(self: *ProjectionBuilder) !void {
        try self.flushStatic();
        self.projection.anchor_segment_index = self.projection.segments.items.len;
    }

    fn markEntryWithCommandLine(
        self: *ProjectionBuilder,
        entry_id: u32,
        command_line: ?transcript_presentation.CommandLineBookmark,
    ) !void {
        try self.flushStatic();
        try self.projection.item_boundaries.append(self.alloc, .{
            .entry_id = entry_id,
            .segment_index = self.projection.segments.items.len,
            .command_line = command_line,
        });
    }

    fn markCommandLine(self: *ProjectionBuilder, owner_entry_id: u32, record_ordinal: usize) !void {
        if (record_ordinal > std.math.maxInt(u32)) return;
        try self.markEntryWithCommandLine(owner_entry_id, .{
            .owner_entry_id = owner_entry_id,
            .record_ordinal = @intCast(record_ordinal),
        });
    }

    fn appendStoredResult(self: *ProjectionBuilder, stored: StoredResult) !void {
        errdefer stored.deinit(self.alloc);
        try self.flushStatic();
        try self.projection.segments.append(self.alloc, .{ .stored_result = stored });
    }

    fn finish(self: *ProjectionBuilder) !Projection {
        try self.flushStatic();
        try self.projection.measured_item_rows.ensureTotalCapacity(
            self.alloc,
            self.projection.item_boundaries.items.len,
        );
        try self.projection.measured_segment_checkpoints.ensureTotalCapacity(
            self.alloc,
            self.projection.segments.items.len,
        );
        self.out.deinit();
        const projection = self.projection;
        self.* = undefined;
        return projection;
    }

    fn flushStatic(self: *ProjectionBuilder) !void {
        if (self.out.written().len == 0) return;
        const bytes = try self.out.toOwnedSlice();
        errdefer self.alloc.free(bytes);
        try self.projection.segments.append(self.alloc, .{ .static = bytes });
        self.out = .init(self.alloc);
    }
};

test "full projection replaces a compact command entry with the retained command block" {
    const alloc = std.testing.allocator;

    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = @constCast("● Ran command\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .created_at_ms = 0, .bytes = @constCast("│ first\n│ ... 2 command lines folded\n"), .class = .command_output } },
    };
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{ .entry_id = 2 }};
    defer blocks[0].deinit(alloc);
    try blocks[0].lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "first\n") });
    try blocks[0].lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "second\n") });
    try blocks[0].lines.append(alloc, .{ .stream = .stderr, .text = try alloc.dupe(u8, "third\n") });
    blocks[0].total_lines = blocks[0].lines.items.len;
    blocks[0].retained_text_bytes = "first\n".len + "second\n".len + "third\n".len;

    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .command_output_entry_id = 2,
    }};
    defer details[0].deinit(alloc);
    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        1,
    );
    defer projection.deinit(alloc);
    const rendered = try renderProjectionViewportSource(alloc, &projection, null, 80, 12, 0);
    defer alloc.free(rendered);

    try std.testing.expect(std.mem.find(u8, rendered, "    first") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "    second") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "    third") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "folded") == null);
    try std.testing.expectEqual(@as(?u32, 0), (try measureProjection(alloc, &projection, null, 80)).anchor_row);
}

test "full projection wraps retained command records under the detail indent on every physical row" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("│ compact\n"),
        .class = .command_output,
    } }};
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{ .entry_id = 1 }};
    defer blocks[0].deinit(alloc);
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "paragraph words"),
    });
    blocks[0].total_lines = 1;
    blocks[0].retained_text_bytes = "paragraph words".len;

    var projection = try buildProjection(
        alloc,
        &entries,
        &.{},
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        16,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 16, 8, 0);
    defer alloc.free(source);

    try std.testing.expect(std.mem.find(u8, source, "    paragraph\n    words\n") != null);
    try std.testing.expect(std.mem.find(u8, source, "    paragraph words") == null);
}

test "full projection keeps noncontiguous retained command records at source entries" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .subagent_status,
        } },
        .{ .raw_bytes = .{
            .id = 2,
            .created_at_ms = 0,
            .bytes = @constCast("│ compact first\n"),
            .class = .command_output,
        } },
        .{ .raw_bytes = .{
            .id = 3,
            .created_at_ms = 0,
            .bytes = @constCast("UNRELATED_NOTICE\n"),
            .class = .subagent_status,
        } },
        .{ .raw_bytes = .{
            .id = 4,
            .created_at_ms = 0,
            .bytes = @constCast("│ compact second\n"),
            .class = .command_output,
        } },
    };
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{ .entry_id = 2 }};
    defer blocks[0].deinit(alloc);
    try blocks[0].source_entry_ids.appendSlice(alloc, &.{ 2, 4 });
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "FULL_FIRST"),
        .record_ordinal = 0,
        .entry_id = 2,
        .terminated = true,
    });
    try blocks[0].lines.append(alloc, .{
        .stream = .stderr,
        .text = try alloc.dupe(u8, "FULL_SECOND"),
        .record_ordinal = 1,
        .entry_id = 4,
        .terminated = true,
    });
    blocks[0].total_lines = 2;
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .result = try alloc.dupe(u8, "exit_code=0\n<stdout>\nSTORED_DUPLICATE\n</stdout>\n"),
        .command_output_entry_id = 2,
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
    defer alloc.free(source);
    const first = std.mem.find(u8, source, "FULL_FIRST") orelse return error.TestExpectedFirstRecord;
    const notice = std.mem.find(u8, source, "UNRELATED_NOTICE") orelse return error.TestExpectedNotice;
    const second = std.mem.find(u8, source, "FULL_SECOND") orelse return error.TestExpectedSecondRecord;
    try std.testing.expect(first < notice and notice < second);
    try std.testing.expect(std.mem.find(u8, source, "STORED_DUPLICATE") == null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, source, "  result"));
}

test "full transcript shows a notice link as its label and URL" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .semantic_notice = .{
        .id = 1,
        .topic = "",
        .tone = .warning,
        .body = "Needs a pass.\n├ \x1b]8;;https://a.example/pass\x1b\\Subscribe to Token Pass\x1b]8;;\x1b\\",
        .visibility = .compact_and_full,
    } }};
    var projection = try buildProjection(
        alloc,
        &entries,
        &.{},
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
    defer alloc.free(source);
    try std.testing.expect(std.mem.find(u8, source, "├ Subscribe to Token Pass (https://a.example/pass)") != null);
    try std.testing.expect(std.mem.find(u8, source, "\\x1b]8") == null);
    try std.testing.expect(std.mem.find(u8, source, "\x1b") == null);
}

test "full transcript writes a notice topic as plain text, as it writes the body" {
    // The topic goes into the line as plain text, so no link or other escape
    // in it reaches the terminal.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example/t\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    const Case = struct { topic: []const u8, line: []const u8 };
    const cases = [_]Case{
        .{ .topic = link ++ "topic" ++ close, .line = "topic (https://a.example/t): hello" },
        .{ .topic = link ++ "topic", .line = "topic: hello" },
        .{ .topic = "\x1b[31mred\x1b[0m", .line = "\\x1b[31mred\\x1b[0m: hello" },
    };
    for (cases) |case| {
        errdefer std.debug.print("topic {f}\n", .{std.zig.fmtString(case.topic)});
        const entries = [_]transcript_blocks.TranscriptEntry{.{ .semantic_notice = .{
            .id = 1,
            .topic = case.topic,
            .tone = .warning,
            .body = "hello",
            .visibility = .compact_and_full,
        } }};
        var projection = try buildProjection(
            alloc,
            &entries,
            &.{},
            &.{},
            .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
            80,
            null,
        );
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);
        errdefer std.debug.print("source {f}\n", .{std.zig.fmtString(source)});
        try std.testing.expect(std.mem.find(u8, source, case.line) != null);
        try std.testing.expect(std.mem.find(u8, source, "\x1b") == null);
    }
}

test "full projection matches file details to full diffs by marker and lifecycle" {
    const alloc = std.testing.allocator;
    const compact_first = try @import("../core/output/diff.zig").wrapWithMarkers(
        alloc,
        101,
        "\x1b[38;5;252m  │ \x1b[38;5;203m1 -\x1b[38;5;252m ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnCOMPACT_FIRST_TAIL\x1b[0m\n",
    );
    defer alloc.free(compact_first);
    const compact_second = try @import("../core/output/diff.zig").wrapWithMarkers(
        alloc,
        102,
        "\x1b[38;5;252m  │ \x1b[38;5;77m1 +\x1b[38;5;252m ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnCOMPACT_SECOND_TAIL\x1b[0m\n",
    );
    defer alloc.free(compact_second);
    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = @constCast("● Write first.txt\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .created_at_ms = 0, .bytes = compact_first, .class = .diff_block } },
        .{ .raw_bytes = .{ .id = 3, .created_at_ms = 0, .bytes = @constCast("● Write second.txt\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .created_at_ms = 0, .bytes = compact_second, .class = .diff_block } },
    };
    var details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "write_file"),
            .arguments_json = try alloc.dupe(u8, "{\"content\":\"RAW_FIRST\\\\n\"}"),
            .lifecycle_id = .{ .turn_id = 41, .call_id = try alloc.dupe(u8, "first") },
        },
        .{
            .entry_id = 3,
            .tool_name = try alloc.dupe(u8, "write_file"),
            .arguments_json = try alloc.dupe(u8, "{\"content\":\"RAW_SECOND\\\\n\"}"),
            .lifecycle_id = .{ .turn_id = 41, .call_id = try alloc.dupe(u8, "second") },
        },
    };
    defer for (&details) |*detail| detail.deinit(alloc);

    const Resolver = struct {
        const full_first = "\x1b[38;5;252m  │ \x1b[38;5;203m1 -\x1b[38;5;252m ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnFULL_FIRST_TAIL\x1b[0m\n";

        fn fullForMarker(_: *anyopaque, id: u32) ?[]const u8 {
            return if (id == 101) full_first else null;
        }

        fn hasFullForLifecycle(_: *anyopaque, lifecycle_id: types.ToolLifecycleId) bool {
            return lifecycle_id.turn_id == 41 and std.mem.eql(u8, lifecycle_id.call_id, "first");
        }
    };
    var resolver_context: u8 = 0;
    const styles: transcript_blocks.Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };
    var projection = try buildProjectionWithResolver(
        alloc,
        &entries,
        &details,
        &.{},
        styles,
        48,
        null,
        .{
            .context = &resolver_context,
            .full_for_marker = Resolver.fullForMarker,
            .has_full_for_lifecycle = Resolver.hasFullForLifecycle,
        },
    );
    defer projection.deinit(alloc);
    const measurement = try measureProjection(alloc, &projection, null, 48);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 48, @intCast(measurement.total_rows), 0);
    defer alloc.free(source);

    try std.testing.expect(std.mem.find(u8, source, "  │     \x1b[0m\x1b[38;5;252m\x1b[38;5;203m\x1b[38;5;252mFULL_FIRST_TAIL") != null);
    try std.testing.expect(std.mem.find(u8, source, "COMPACT_FIRST_TAIL") == null);
    try std.testing.expect(std.mem.find(u8, source, "RAW_FIRST") == null);
    try std.testing.expect(std.mem.find(u8, source, "  │     \x1b[0m\x1b[38;5;252m\x1b[38;5;77m\x1b[38;5;252mCOMPACT_SECOND_TAIL") != null);
    try std.testing.expect(std.mem.find(u8, source, "RAW_SECOND") != null);

    var wide_projection = try buildProjectionWithResolver(
        alloc,
        &entries,
        &details,
        &.{},
        styles,
        120,
        null,
        .{
            .context = &resolver_context,
            .full_for_marker = Resolver.fullForMarker,
            .has_full_for_lifecycle = Resolver.hasFullForLifecycle,
        },
    );
    defer wide_projection.deinit(alloc);
    const wide_measurement = try measureProjection(alloc, &wide_projection, null, 120);
    const wide_source = try renderProjectionViewportSource(
        alloc,
        &wide_projection,
        null,
        120,
        @intCast(wide_measurement.total_rows),
        0,
    );
    defer alloc.free(wide_source);

    try std.testing.expect(std.mem.find(u8, wide_source, "FULL_FIRST_TAIL") != null);
    try std.testing.expect(std.mem.find(u8, wide_source, "COMPACT_SECOND_TAIL") != null);
    try std.testing.expect(std.mem.find(u8, wide_source, "  │     ") == null);
    try std.testing.expect(std.mem.find(u8, wide_source, "RAW_SECOND") != null);
}

test "full projection preserves inline block gaps around expanded tool detail" {
    const alloc = std.testing.allocator;
    var entries = [_]transcript_blocks.TranscriptEntry{
        .{ .user_turn = .{ .id = 1, .turn = .{
            .text = try alloc.dupe(u8, "Read the config."),
            .images = try alloc.alloc(types.ImageAttachment, 0),
        } } },
        .{ .assistant_turn = .{ .id = 2, .segments = .{} } },
        .{ .raw_bytes = .{
            .id = 3,
            .bytes = try alloc.dupe(u8, "● Read config\n"),
            .class = .subagent_status,
        } },
        .{ .assistant_turn = .{ .id = 4, .segments = .{} } },
    };
    defer for (&entries) |*entry| entry.deinit(alloc);
    try entries[1].assistant_turn.segments.text.appendSlice(alloc, "Summary before tool");
    try entries[3].assistant_turn.segments.text.appendSlice(alloc, "Summary after tool");

    var details = [_]ToolDetailRecord{.{
        .entry_id = 3,
        .tool_name = try alloc.dupe(u8, "read_file"),
        .arguments_json = try alloc.dupe(u8, "{\"path\":\"config\"}"),
        .result = try alloc.dupe(u8, "value"),
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
    defer alloc.free(source);

    try std.testing.expect(std.mem.find(u8, source, "\n\n  Summary before tool") != null);
    try std.testing.expect(std.mem.find(u8, source, "  value\n\n  Summary after tool") != null);
}

test "full tool detail indents every wrapped row and keeps it secondary" {
    const alloc = std.testing.allocator;
    const styles = transcript_blocks.Styles{
        .reset_style = "<reset>",
        .dim_style = "<dim>",
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try appendTerminalSafeToolOutput(
        &out.writer,
        alloc,
        styles,
        "alpha beta gamma delta",
        16,
    );

    try std.testing.expectEqualStrings(
        "<dim>    alpha beta<reset>\n" ++
            "<dim>    gamma delta<reset>\n",
        out.written(),
    );
}

test "full projection retains consecutive in-memory tool details" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = @constCast("● Listed .\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .created_at_ms = 0, .bytes = @constCast("● Read README.md\n"), .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "glob_files"),
            .arguments_json = try alloc.dupe(u8, "{\"path\":\".\"}"),
            .result = try alloc.dupe(u8, "LIST_FULL_DETAIL_MARKER"),
        },
        .{
            .entry_id = 2,
            .tool_name = try alloc.dupe(u8, "read_file"),
            .arguments_json = try alloc.dupe(u8, "{\"path\":\"README.md\"}"),
            .result = try alloc.dupe(u8, "READ_FULL_DETAIL_MARKER"),
        },
    };
    defer for (&details) |*detail| detail.deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 24, 0);
    defer alloc.free(source);

    try std.testing.expect(std.mem.find(u8, source, "LIST_FULL_DETAIL_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, source, "READ_FULL_DETAIL_MARKER") != null);
}

/// Paints the whole measured projection through the terminal engine, as the
/// Ctrl-O screen shows it, and returns each row's visible text on its own
/// line. The caller owns the result.
fn paintProjectionRowsForTest(alloc: Allocator, projection: *Projection, cols: u16) ![]u8 {
    const measurement = try measureProjection(alloc, projection, null, cols);
    const rows: u16 = @intCast(measurement.total_rows);
    const source = try renderProjectionViewportSource(alloc, projection, null, cols, rows, 0);
    defer alloc.free(source);
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    defer grid.deinit();
    // The last row's newline would scroll the first one out of the grid.
    try grid.feed(std.mem.trimEnd(u8, source, "\n"));

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var row: u16 = 1;
    while (row <= rows) : (row += 1) {
        try grid.rowTextTrimmed(row, &out);
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

/// Painted text with tree rails, line breaks, and spaces removed, so a wrapped
/// heading compares equal to its source wherever the wrap fell.
fn compactPaintedTextForTest(alloc: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < text.len) {
        const glyph = for ([_][]const u8{ "│", "├", "└" }) |candidate| {
            if (std.mem.startsWith(u8, text[index..], candidate)) break candidate;
        } else null;
        if (glyph) |matched| {
            index += matched.len;
            continue;
        }
        if (text[index] != ' ' and text[index] != '\n') try out.append(alloc, text[index]);
        index += 1;
    }
    return out.toOwnedSlice(alloc);
}

test "full projection wraps a long tool status instead of clipping it" {
    const alloc = std.testing.allocator;
    var entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .bytes = try alloc.dupe(u8, "● Searched a deliberately long query that reaches FULL_STATUS_TAIL\n"),
        .class = .tool_status,
    } }};
    defer entries[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &.{},
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        24,
        null,
    );
    defer projection.deinit(alloc);
    const painted = try paintProjectionRowsForTest(alloc, &projection, 24);
    defer alloc.free(painted);

    try std.testing.expect(std.mem.find(u8, painted, "● Searched a") != null);
    try std.testing.expect(std.mem.find(u8, painted, "\n    ") != null);
    try std.testing.expect(std.mem.find(u8, painted, "FULL_STATUS_TAIL") != null);
    try std.testing.expect(std.mem.find(u8, painted, "…") == null);
}

test "full projection shows a terminal session launch command in full" {
    const alloc = std.testing.allocator;
    // `interact` carries no command argument, so the launch command reaches
    // the full transcript only through the stored command display. The status
    // phrase itself was frozen at the compact activity bound.
    const launch = "cd . && python3 - <<'PYEOF' import pathlib led = pathlib.Path(\"docs/workflows/ledger.md\"); " ++
        "s = led.read_text() old = \"Fixed in draft (b226cd28e,\" assert old in s LAUNCH_COMMAND_TAIL";
    var entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .bytes = try alloc.dupe(u8, "● Observed " ++ launch[0..109] ++ "...\n"),
        .class = .tool_status,
    } }};
    defer entries[0].deinit(alloc);
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "shell"),
        .activity_kind = .command,
        .arguments_json = try alloc.dupe(u8, "{\"action\":\"interact\",\"session_id\":\"shell-922\"}"),
        .command_display = try alloc.dupe(u8, launch),
        .command_action_label = try alloc.dupe(u8, "Observed"),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        60,
        null,
    );
    defer projection.deinit(alloc);
    const painted = try paintProjectionRowsForTest(alloc, &projection, 60);
    defer alloc.free(painted);
    const compact = try compactPaintedTextForTest(alloc, painted);
    defer alloc.free(compact);
    const expected = try compactPaintedTextForTest(alloc, "Observed " ++ launch);
    defer alloc.free(expected);

    try std.testing.expect(std.mem.find(u8, painted, "● Observed cd . && python3") != null);
    try std.testing.expect(std.mem.find(u8, compact, expected) != null);
    try std.testing.expect(std.mem.find(u8, painted, "…") == null);
    try std.testing.expect(std.mem.find(u8, painted, "...") == null);
    try std.testing.expect(std.mem.find(u8, painted, "action: interact") != null);
    try std.testing.expect(std.mem.find(u8, painted, "session_id: shell-922") != null);
}

test "full projection shows a command once even when its line wraps" {
    const alloc = std.testing.allocator;
    const command = "printf a deliberately long command with FULL_ARGUMENT_TAIL";
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .bytes = @constCast("● Ran printf a deliberately long command with FULL_ARGUMENT_TAIL\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "terminal"),
        .captured_command = true,
        .arguments_json = try alloc.print(
            "{{\"action\":\"exec\",\"command\":\"{s}\",\"profile\":\"clean\"}}",
            .{command},
        ),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        24,
        null,
    );
    defer projection.deinit(alloc);
    const painted = try paintProjectionRowsForTest(alloc, &projection, 24);
    defer alloc.free(painted);

    // The line wraps instead of clipping and shows the whole command, so its
    // argument row would only repeat it; other arguments stay.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, painted, "FULL_ARGUMENT_TAIL"));
    try std.testing.expect(std.mem.find(u8, painted, "…") == null);
    try std.testing.expect(std.mem.find(u8, painted, "command: printf") == null);
    try std.testing.expect(std.mem.find(u8, painted, "action: exec") == null);
    try std.testing.expect(std.mem.find(u8, painted, "profile: clean") != null);
    try std.testing.expect(std.mem.find(u8, painted, "{\"command\"") == null);
}

test "full projection keeps short session input that a long heading contains by chance" {
    const alloc = std.testing.allocator;
    const launch = "cd . && python3 - <<'PYEOF' import pathlib led = pathlib.Path(\"docs/workflows/ledger.md\"); " ++
        "s = led.read_text() old = \"Fixed in draft\" assert old in s";
    var entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .bytes = try alloc.dupe(u8, "● Sent input to " ++ launch[0..100] ++ "...\n"),
        .class = .tool_status,
    } }};
    defer entries[0].deinit(alloc);
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "shell"),
        .activity_kind = .command,
        .arguments_json = try alloc.dupe(u8, "{\"action\":\"interact\",\"session_id\":\"shell-922\",\"chars\":\"y\"}"),
        .command_display = try alloc.dupe(u8, launch),
        .command_action_label = try alloc.dupe(u8, "Sent input to"),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const painted = try paintProjectionRowsForTest(alloc, &projection, 80);
    defer alloc.free(painted);

    // "y" occurs inside "python3" in the heading, which does not make the
    // typed input visible.
    try std.testing.expect(std.mem.find(u8, painted, "Sent input to cd . && python3") != null);
    try std.testing.expect(std.mem.find(u8, painted, "chars: y") != null);
    try std.testing.expect(std.mem.find(u8, painted, "session_id: shell-922") != null);
}

test "full projection keeps arguments that appear only past the first status line" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .bytes = @constCast("● Read notes\n  SECOND_LINE_ARGUMENT\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "read_file"),
        .arguments_json = try alloc.dupe(u8, "{\"path\":\"SECOND_LINE_ARGUMENT\"}"),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const painted = try paintProjectionRowsForTest(alloc, &projection, 80);
    defer alloc.free(painted);

    // The heading shows only the first status line, so the argument keeps
    // its own row even though the raw status mentions it later.
    try std.testing.expect(std.mem.find(u8, painted, "path: SECOND_LINE_ARGUMENT") != null);
}

test "full projection shows a call's arguments once it starts, not while it streams in" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .bytes = @constCast("● Reading result-1111.txt\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "read_tool_result"),
        .arguments_json = try alloc.dupe(u8, "{\"handle\":\"result-1111.txt\",\"query\":\"STREAMED_QUERY\"}"),
        .streaming = true,
    }};
    defer details[0].deinit(alloc);
    const styles: transcript_blocks.Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };

    var streaming = try buildProjection(alloc, &entries, &details, &.{}, styles, 80, null);
    defer streaming.deinit(alloc);
    const while_streaming = try paintProjectionRowsForTest(alloc, &streaming, 80);
    defer alloc.free(while_streaming);
    try std.testing.expect(std.mem.find(u8, while_streaming, "STREAMED_QUERY") == null);

    details[0].streaming = false;
    var started = try buildProjection(alloc, &entries, &details, &.{}, styles, 80, null);
    defer started.deinit(alloc);
    const once_started = try paintProjectionRowsForTest(alloc, &started, 80);
    defer alloc.free(once_started);
    try std.testing.expect(std.mem.find(u8, once_started, "query: STREAMED_QUERY") != null);
}

test "full projection names a web search by its words and shows its whole query in its query row, though core's status cuts it" {
    const alloc = std.testing.allocator;
    const query = "github free open source tool fetch web pages behind Cloudflare JavaScript challenge for AI agents (crawl4ai, firecrawl, camoufox)";
    // Core cuts a query at 120 characters (`tool_presentation.formatWebSearchActionDetail`).
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .bytes = @constCast("● Searched " ++ query[0..117] ++ "...\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "exa_search"),
        .activity_kind = .read,
        .arguments_json = try alloc.dupe(u8, "{\"query\":\"" ++ query ++ "\",\"num_results\":8,\"include_domains\":[\"github.com\"]}"),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);
    const styles: transcript_blocks.Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };
    var projection = try buildProjection(alloc, &entries, &details, &.{}, styles, 120, null);
    defer projection.deinit(alloc);
    const painted = try paintProjectionRowsForTest(alloc, &projection, 120);
    defer alloc.free(painted);
    errdefer std.debug.print("painted:\n{s}\n", .{painted});

    // The heading names the site and the words, uncut; the query row keeps
    // the query as the model sent it, so Ctrl+O shows it whole.
    try std.testing.expect(std.mem.find(u8, painted, "Searched GitHub for free open source tool fetch") != null);
    try std.testing.expect(std.mem.find(u8, painted, "query: github free open source tool fetch") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, painted, "camoufox)"));
    try std.testing.expect(std.mem.find(u8, painted, "...") == null);
    // The other arguments keep their rows.
    try std.testing.expect(std.mem.find(u8, painted, "num_results: 8") != null);
    try std.testing.expect(std.mem.find(u8, painted, "include_domains: [\"github.com\"]") != null);
}

test "full projection shows a short web search's query in its query row, since its heading names only the search's words" {
    const alloc = std.testing.allocator;
    // Core's status holds the whole query, but Ctrl+O's heading drops the
    // site's word from it, so only the query row shows the query.
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .bytes = @constCast("● Searched github zig tls client\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "exa_search"),
        .activity_kind = .read,
        .arguments_json = try alloc.dupe(u8, "{\"query\":\"github zig tls client\",\"include_domains\":[\"github.com\"]}"),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);
    const styles: transcript_blocks.Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };
    var projection = try buildProjection(alloc, &entries, &details, &.{}, styles, 120, null);
    defer projection.deinit(alloc);
    const painted = try paintProjectionRowsForTest(alloc, &projection, 120);
    defer alloc.free(painted);
    errdefer std.debug.print("painted:\n{s}\n", .{painted});

    try std.testing.expect(std.mem.find(u8, painted, "Searched GitHub for zig tls client") != null);
    try std.testing.expect(std.mem.find(u8, painted, "query: github zig tls client") != null);
}

test "stored result projection streams terminal-safe head middle and tail pages" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    try content.appendSlice(alloc, "HEAD-SENTINEL ");
    try content.appendNTimes(alloc, 'x', result_store.full_read_chunk_bytes - 16);
    try content.appendSlice(alloc, "\x1b[31m\xf0\x9f\x98\x80");
    const half_result_bytes = 4 * 1024 * 1024;
    try content.appendNTimes(alloc, 'x', half_result_bytes - content.items.len);
    try content.appendSlice(alloc, "MIDDLE-SENTINEL");
    try content.appendNTimes(alloc, 'x', half_result_bytes);
    try content.appendSlice(alloc, "TAIL-SENTINEL");
    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "paged-detail",
        "read_file",
        content.items,
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "before\n") });
    try projection.segments.append(alloc, .{ .stored_result = .{
        .handle = handle,
        .preview = "preview",
    } });
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "after\n") });

    const measurement = try measureProjection(alloc, &projection, &capability, 24);
    try std.testing.expect(measurement.total_rows > 3);

    var bounded_memory: [512 * 1024]u8 = undefined;
    var bounded_alloc = std.heap.FixedBufferAllocator.init(&bounded_memory);
    const bounded_measurement = try measureProjection(
        bounded_alloc.allocator(),
        &projection,
        &capability,
        24,
    );
    try std.testing.expectEqual(measurement.total_rows, bounded_measurement.total_rows);

    const tail = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        24,
        3,
        measurement.total_rows - 3,
    );
    defer alloc.free(tail);
    try std.testing.expect(std.mem.find(u8, tail, "TAIL-SENTINEL") != null);
    try std.testing.expect(std.mem.find(u8, tail, "after") != null);

    // Every physical row reserves the two-cell result prefix. Escaping ESC
    // adds three cells while the four-byte emoji occupies two, so the marker
    // begins one content cell past its raw byte offset.
    const middle_marker_row = @as(u32, 1) +
        @as(u32, @intCast((half_result_bytes + 1) / (24 - 2)));
    const middle = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        24,
        3,
        middle_marker_row,
    );
    defer alloc.free(middle);
    try std.testing.expect(std.mem.find(u8, middle, "MIDDL") != null);
    try std.testing.expect(std.mem.find(u8, middle, "E-SENTINEL") != null);

    const head = try renderProjectionViewportSource(alloc, &projection, &capability, 24, 3, 0);
    defer alloc.free(head);
    try std.testing.expect(std.mem.find(u8, head, "before") != null);
    try std.testing.expect(std.mem.find(u8, head, "HEAD-SENTINEL") != null);
}

test "stored Unicode result remains pageable at the minimum projection width" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    try content.appendSlice(alloc, "MIN_WIDTH_HEAD_");
    for (0..8_192) |_| try content.appendSlice(alloc, "👩‍💻界é");
    try content.appendSlice(alloc, "_MIN_WIDTH_TAIL");
    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "minimum-width-unicode",
        "read_file",
        content.items,
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    var projection = Projection{ .styles = .{} };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .stored_result = .{
        .handle = handle,
        .preview = null,
        .line_prefix = detail_indent,
    } });

    var bounded_memory: [512 * 1024]u8 = undefined;
    var bounded = std.heap.FixedBufferAllocator.init(&bounded_memory);
    const measurement = try measureProjection(
        bounded.allocator(),
        &projection,
        &capability,
        1,
    );
    try std.testing.expect(measurement.total_rows > 8_192);

    const head = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        1,
        32,
        0,
    );
    defer alloc.free(head);
    try std.testing.expect(std.unicode.utf8ValidateSlice(head));
    try std.testing.expect(std.mem.find(u8, head, "MIN_WIDTH_HEAD") != null);

    const tail = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        1,
        32,
        measurement.total_rows -| 32,
    );
    defer alloc.free(tail);
    try std.testing.expect(std.unicode.utf8ValidateSlice(tail));
    try std.testing.expect(std.mem.find(u8, tail, "MIN_WIDTH_TAIL") != null);
}

test "a stored result and its retained preview draw a character wider than one column as ?" {
    // At one column the rows must not write a character wider than the row
    // as it is: the painter would count a row the terminal never draws, and
    // fx would end with AnsiBandOverflow.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();
    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "one-column-wide",
        "read_file",
        "<path>a.txt</path>\n<content>\nab 日本\n1\u{fe0f}\u{20e3} x\u{0301}\n</content>",
    );
    defer alloc.free(handle);
    // Cleanup only: `tmp.cleanup()` removes the stored result's folder
    // anyway, so a failed delete changes nothing the test checks.
    defer result_store.deleteManaged(&capability, handle) catch {};

    var projection = Projection{ .styles = .{} };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .stored_result = .{
        .kind = .tool_result,
        .handle = handle,
        .preview = null,
        .line_prefix = detail_indent,
    } });
    try projection.segments.append(alloc, .{ .stored_result = .{
        .handle = "missing-result.txt",
        .preview = "kept 日本 #\u{fe0f}\u{20e3}",
    } });

    const measurement = try measureProjection(alloc, &projection, &capability, 1);
    const source = try renderProjectionViewportSource(alloc, &projection, &capability, 1, @intCast(measurement.total_rows), 0);
    defer alloc.free(source);
    try std.testing.expect(std.mem.find(u8, source, "Full saved result unavailable.") != null);
    try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, source, "?"));
    // Each row draws on as many rows as the painter counts for it.
    var rows = std.mem.splitScalar(u8, source, '\n');
    while (rows.next()) |row| {
        const measured = transcript_blocks.visualRowsForLine(row, 1);
        var grid = try vt_emulator.Grid.init(alloc, 1, measured + 1);
        defer grid.deinit();
        grid.over_limit = .drop;
        var stats: vt_emulator.FeedStats = .{};
        try grid.feedWithStats(row, &stats);
        errdefer std.debug.print("row {any}: {d} measured, {d} drawn\n", .{ row, measured, stats.max_row_touched });
        try std.testing.expectEqual(measured, @max(stats.max_row_touched, 1));
    }
}

test "a page boundary inside a stored result's character changes none of its rows" {
    // The rows get a stored result one 64 KiB page at a time, so a keycap
    // whose base ends one page and whose zero-width rest starts the next must
    // still be one character to them. Else at one column they keep both, the
    // terminal draws one wide keycap, the painter counts a row the terminal
    // never draws, and fx ends with AnsiBandOverflow.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    const Result = struct {
        /// Lines of x, `before` bytes of them, then `character` and a tail.
        /// The caller owns the bytes.
        fn text(a: Allocator, before: usize, character: []const u8) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(a);
            for (0..before) |index| try out.append(a, if ((index + 1) % 64 == 0) '\n' else 'x');
            try out.appendSlice(a, character);
            try out.appendSlice(a, " tail\n");
            return out.toOwnedSlice(a);
        }

        /// The last rows the stored result `bytes` draws `cols` wide. The
        /// caller owns them.
        fn lastRows(
            a: Allocator,
            result_capability: *session_child_store.SessionChildCapability,
            bytes: []const u8,
            cols: u16,
        ) ![]u8 {
            const handle = try result_store.storeLargeResultManaged(a, result_capability, "page-boundary", "read_file", bytes);
            defer a.free(handle);
            // Cleanup only: `tmp.cleanup()` removes the folder anyway.
            defer result_store.deleteManaged(result_capability, handle) catch {};
            var projection = Projection{ .styles = .{} };
            defer projection.deinit(a);
            try projection.segments.append(a, .{ .stored_result = .{
                .kind = .tool_result,
                .handle = handle,
                .preview = null,
                .line_prefix = detail_indent,
            } });
            const measurement = try measureProjection(a, &projection, result_capability, cols);
            const visible_rows: u16 = 24;
            return renderProjectionViewportSource(a, &projection, result_capability, cols, visible_rows, measurement.total_rows -| visible_rows);
        }
    };
    const characters = [_][]const u8{
        "1\u{fe0f}\u{20e3}",
        "#\u{fe0f}\u{20e3}",
        "\u{2764}\u{fe0f}",
        "\u{1f1ef}\u{1f1f5}",
        "\u{1f469}\u{200d}\u{1f4bb}",
        "e\u{301}",
        "日",
        // A run of marks longer than the carry, which at one
        // column the row drops with the `?` it draws for the character.
        "日" ++ text_utils.repeat("\u{301}", 30),
    };
    for (characters) |character| for (1..character.len) |cut| {
        // The first page ends `cut` bytes into the character. One line of x
        // earlier, the whole character is on the first page, after the same
        // rows.
        const split = try Result.text(alloc, result_store.full_read_chunk_bytes - cut, character);
        defer alloc.free(split);
        const whole = try Result.text(alloc, result_store.full_read_chunk_bytes - cut - 64, character);
        defer alloc.free(whole);
        for ([_]u16{ 1, 2, 3, 80 }) |cols| {
            errdefer std.debug.print("{any} cut after {d} bytes, {d} columns\n", .{ character, cut, cols });
            const expected = try Result.lastRows(alloc, &capability, whole, cols);
            defer alloc.free(expected);
            const rows_source = try Result.lastRows(alloc, &capability, split, cols);
            defer alloc.free(rows_source);
            try std.testing.expectEqualStrings(expected, rows_source);
            // Each row draws on as many rows as the painter counts for it.
            var rows = std.mem.splitScalar(u8, rows_source, '\n');
            while (rows.next()) |row| {
                const measured = transcript_blocks.visualRowsForLine(row, cols);
                var grid = try vt_emulator.Grid.init(alloc, cols, measured + 1);
                defer grid.deinit();
                grid.over_limit = .drop;
                var stats: vt_emulator.FeedStats = .{};
                try grid.feedWithStats(row, &stats);
                errdefer std.debug.print("row {any}: {d} measured, {d} drawn\n", .{ row, measured, stats.max_row_touched });
                try std.testing.expectEqual(measured, @max(stats.max_row_touched, 1));
            }
        }
    };
}

test "a character drawn as ? takes its marks off the next piece of its text, not off a new text" {
    // The rows drop the marks after a `?` across calls, so marks that a page
    // edge puts on the next page never draw with the `?`.
    const alloc = std.testing.allocator;
    const marks = text_utils.repeat("\u{301}", 30);
    for ([_]bool{ true, false }) |same_text| {
        var walker = ProjectionRowWalker.initWindow(alloc, 1, 0, std.math.maxInt(u16), null);
        defer walker.deinit();
        walker.beginText();
        _ = try walker.appendTextPiece("日" ++ marks[0..10], "");
        if (same_text) {
            _ = try walker.appendTextPiece("", "");
            _ = try walker.appendTextPiece(marks[10..] ++ "x", "");
        } else {
            _ = try walker.appendWithSoftWrapPrefix(marks[10..] ++ "x", "");
        }
        const rows = try walker.toOwnedSlice();
        defer alloc.free(rows);
        try std.testing.expectEqualStrings(if (same_text) "?x" else "?" ++ marks[10..] ++ "x", rows);
    }
}

test "a character drawn as ? takes the marks after its tab, in one piece or past a page edge" {
    // At one column a tab moves no column, so the terminal joins a
    // mark after it to the `?`. A page edge can fall before the tab, after
    // it, or between two marks.
    // A tab that ends a piece after the `?` must not be written before the
    // next piece shows whether a mark follows it, or the split writes the tab
    // that one piece drops with the mark, and the next character draws on
    // the `?`'s cell. Each split gives the
    // text's rows in one piece: the same bytes, the same count, and the same
    // rows in each window, and fx's terminal engine draws them on that count.
    const alloc = std.testing.allocator;
    const Case = struct { pieces: []const []const u8, rows: []const u8, total_rows: u32 };
    const cases = [_]Case{
        // `?` takes the one column, and what draws next starts a row.
        .{ .pieces = &.{"日\t\u{301}\t\u{302}x"}, .rows = "?x", .total_rows = 2 },
        .{ .pieces = &.{ "日", "\t\u{301}x" }, .rows = "?x", .total_rows = 2 },
        .{ .pieces = &.{ "日", "\t", "\u{301}x" }, .rows = "?x", .total_rows = 2 },
        .{ .pieces = &.{ "日\t", "\t", "", "\u{301}x" }, .rows = "?x", .total_rows = 2 },
        .{ .pieces = &.{ "日\t\u{301}", "\t\u{302}x" }, .rows = "?x", .total_rows = 2 },
        // A tab that something other than a mark follows ends the marks. At
        // the full row it stays on the row's last column, so what comes next
        // draws there, on the `?`'s row.
        .{ .pieces = &.{ "日\t", "x\u{301}" }, .rows = "?\tx\u{301}", .total_rows = 1 },
        .{ .pieces = &.{ "日", "\t", "x\u{301}" }, .rows = "?\tx\u{301}", .total_rows = 1 },
        .{ .pieces = &.{ "日\tx", "\t\u{301}" }, .rows = "?\tx\t\u{301}", .total_rows = 1 },
    };
    for (cases) |case| {
        errdefer std.debug.print("pieces {any}\n", .{case.pieces});
        const whole = try std.mem.concat(alloc, u8, case.pieces);
        defer alloc.free(whole);
        const total_rows = case.total_rows;
        var row: u32 = 0;
        while (row <= total_rows) : (row += 1) {
            const start, const visible: u16 = if (row == total_rows) .{ 0, std.math.maxInt(u16) } else .{ row, 1 };
            var walker = ProjectionRowWalker.initWindow(alloc, 1, start, visible, null);
            defer walker.deinit();
            walker.beginText();
            for (case.pieces) |piece| _ = try walker.appendTextPiece(piece, "");
            const rows = try walker.toOwnedSlice();
            defer alloc.free(rows);
            var one = ProjectionRowWalker.initWindow(alloc, 1, start, visible, null);
            defer one.deinit();
            _ = try one.appendWithSoftWrapPrefix(whole, "");
            const one_rows = try one.toOwnedSlice();
            defer alloc.free(one_rows);
            errdefer std.debug.print("window from row {d}: {f}, one piece {f}\n", .{ start, std.zig.fmtString(rows), std.zig.fmtString(one_rows) });
            try std.testing.expectEqualStrings(one_rows, rows);
            if (row == total_rows) {
                try std.testing.expectEqualStrings(case.rows, rows);
                try std.testing.expectEqual(total_rows, walker.totalRows());
                try std.testing.expectEqual(total_rows, one.totalRows());
                var grid = try vt_emulator.Grid.init(alloc, 1, @intCast(total_rows + 2));
                defer grid.deinit();
                var stats: vt_emulator.FeedStats = .{};
                try grid.feedWithStats(rows, &stats);
                try std.testing.expectEqual(total_rows, @max(stats.max_row_touched, 1));
            }
        }
    }
}

// The rows count work for the marks they skip after a `?`, so a key pressed
// while they drop a run of marks, in one piece or over whole pages, stops
// them (R2.1).
test "a pending key stops the rows while they drop the marks after a ?" {
    const alloc = std.testing.allocator;
    // More marks than the checkpoint's work between two polls.
    const marks = try alloc.alloc(u8, 2 * build_checkpoint.work_quota * "\u{301}".len);
    defer alloc.free(marks);
    for (0..marks.len / 2) |index| @memcpy(marks[2 * index ..][0..2], "\u{301}");
    for ([_]bool{ true, false }) |one_piece| {
        errdefer std.debug.print("marks in one piece: {}\n", .{one_piece});
        var probe = PendingInputProbe{};
        var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
        var walker = ProjectionRowWalker.initWindow(alloc, 1, 0, std.math.maxInt(u16), &checkpoint);
        defer walker.deinit();
        walker.beginText();
        if (one_piece) {
            const text = try std.mem.concat(alloc, u8, &.{ "日", marks, "x" });
            defer alloc.free(text);
            try std.testing.expectError(error.InputPending, walker.appendTextPiece(text, ""));
        } else {
            // A page of the text that holds only marks.
            _ = try walker.appendTextPiece("日", "");
            try std.testing.expectError(error.InputPending, walker.appendTextPiece(marks, ""));
        }
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
}

test "the Ctrl+O rows step over a run of tabs past the row's end at once" {
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    const tails = [_][]const u8{ "", "X", "XY", "\r\nxyz", "\u{301}x" };
    for ([_]u16{ 1, 2, 3, 4, 8, 9, 10, 20, 80 }) |cols| for ([_][]const u8{ "", "abc", "abcdefghij" }) |lead| for (tails) |tail| {
        errdefer std.debug.print("{d} columns, lead {f}, tail {f}\n", .{ cols, std.zig.fmtString(lead), std.zig.fmtString(tail) });
        var steps: [2]usize = undefined;
        for ([_]usize{ 5_000, 50_000 }, 0..) |tab_count, index| {
            text.clearRetainingCapacity();
            try text.appendSlice(alloc, lead);
            try text.appendNTimes(alloc, '\t', tab_count);
            try text.appendSlice(alloc, tail);
            var walker = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
            defer walker.deinit();
            const before = test_walker_steps;
            _ = try walker.append(text.items);
            steps[index] = test_walker_steps - before;
            // The rows write each byte of the text, and fx's terminal engine
            // draws them on as many rows as the walker counts.
            const rows = try walker.toOwnedSlice();
            defer alloc.free(rows);
            try std.testing.expectEqualStrings(text.items, rows);
            var grid = try vt_emulator.Grid.init(alloc, cols, @intCast(walker.totalRows() + 2));
            defer grid.deinit();
            var stats: vt_emulator.FeedStats = .{};
            try grid.feedWithStats(rows, &stats);
            try std.testing.expectEqual(walker.totalRows(), @max(stats.max_row_touched, 1));
        }
        errdefer std.debug.print("{d} steps for the shorter run, {d} for the longer\n", .{ steps[0], steps[1] });
        try std.testing.expectEqual(steps[0], steps[1]);
    };
    // The tabs held after a `?` that fills its one column, which draw once
    // the next piece shows no mark after them.
    var steps: [2]usize = undefined;
    for ([_]usize{ 5_000, 50_000 }, 0..) |tab_count, index| {
        text.clearRetainingCapacity();
        try text.appendSlice(alloc, "\u{65e5}");
        try text.appendNTimes(alloc, '\t', tab_count);
        var walker = ProjectionRowWalker.initWindow(alloc, 1, 0, std.math.maxInt(u16), null);
        defer walker.deinit();
        walker.beginText();
        const before = test_walker_steps;
        _ = try walker.appendTextPiece(text.items, "");
        _ = try walker.appendTextPiece("x", "");
        steps[index] = test_walker_steps - before;
        const rows = try walker.toOwnedSlice();
        defer alloc.free(rows);
        try std.testing.expectEqualStrings("?", rows[0..1]);
        try std.testing.expectEqual(tab_count, std.mem.countScalar(u8, rows, '\t'));
        try std.testing.expectEqualStrings("x", rows[rows.len - 1 ..]);
        try std.testing.expectEqual(@as(u32, 1), walker.totalRows());
    }
    try std.testing.expectEqual(steps[0], steps[1]);
}

// The rows count more than one unit of work for a long escape sequence, so a
// key pressed while they write a long link stops them (R2.1).
test "a pending key stops the Ctrl+O rows in a long escape sequence or run of tabs" {
    const alloc = std.testing.allocator;
    // More bytes than the checkpoint's work between two polls.
    const run_len = build_checkpoint.work_quota * 3 / 2;
    const long = try alloc.alloc(u8, run_len);
    defer alloc.free(long);
    @memset(long, 'a');
    const params = try alloc.alloc(u8, run_len);
    defer alloc.free(params);
    for (0..params.len / 2) |index| @memcpy(params[2 * index ..][0..2], "1;");
    const Case = struct { name: []const u8, parts: []const []const u8, tabs: usize = 0, cols: u16 = 80 };
    const cases = [_]Case{
        .{ .name = "link closed by ST", .parts = &.{ "\x1b]8;;https://example.com/", long, "\x1b\\link\x1b]8;;\x1b\\" } },
        .{ .name = "link closed by BEL", .parts = &.{ "\x1b]8;;https://example.com/", long, "\x07link\x1b]8;;\x07" } },
        .{ .name = "style with many parameters", .parts = &.{ "\x1b[", params, "1mx" } },
        // At one column the `x` fills the row, so each tab moves nowhere.
        .{ .name = "tabs past the row's end", .parts = &.{"x"}, .tabs = run_len, .cols = 1 },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        for (case.parts) |part| try text.appendSlice(alloc, part);
        try text.appendNTimes(alloc, '\t', case.tabs);
        var probe = PendingInputProbe{};
        var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
        var walker = ProjectionRowWalker.initWindow(alloc, case.cols, 0, std.math.maxInt(u16), &checkpoint);
        defer walker.deinit();
        try std.testing.expectError(error.InputPending, walker.append(text.items));
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
}

test "a pending key stops a stored result's rows on its pages of marks after a ?" {
    // The stored result's pages reach the rows through the same
    // walk, which no other step of the measure counts.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    // A wide character, then three pages of its marks.
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    try content.appendSlice(alloc, "日");
    for (0..3 * result_store.full_read_chunk_bytes / 2) |_| try content.appendSlice(alloc, "\u{301}");
    try content.appendSlice(alloc, " end\n");
    const handle = try result_store.storeLargeResultManaged(alloc, &capability, "marks-after-wide", "read_file", content.items);
    defer alloc.free(handle);
    // Cleanup only: `tmp.cleanup()` removes the folder anyway.
    defer result_store.deleteManaged(&capability, handle) catch {};

    var projection = Projection{ .styles = .{} };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .stored_result = .{
        .kind = .tool_result,
        .handle = handle,
        .preview = null,
        .line_prefix = detail_indent,
    } });
    var probe = PendingInputProbe{};
    var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
    try std.testing.expectError(
        error.InputPending,
        measureProjectionInterruptible(alloc, &projection, &capability, 1, &checkpoint),
    );
    // At 2 columns the character draws, and so does each mark, so the same
    // pages stop the measure there too.
    probe = .{};
    checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
    try std.testing.expectError(
        error.InputPending,
        measureProjectionInterruptible(alloc, &projection, &capability, 2, &checkpoint),
    );
}

test "stored result projection preserves line breaks" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "multiline-detail",
        "read_file",
        "<path>README.md</path>\n<content>\nFIRST_RESULT_LINE\nSECOND_RESULT_LINE\nTHIRD_RESULT_LINE\n</content>",
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .stored_result = .{
        .handle = handle,
        .preview = null,
    } });

    const measurement = try measureProjection(alloc, &projection, &capability, 80);
    try std.testing.expectEqual(@as(u32, 3), measurement.total_rows);

    const source = try renderProjectionViewportSource(alloc, &projection, &capability, 80, 3, 0);
    defer alloc.free(source);
    try std.testing.expect(std.mem.find(u8, source, "FIRST_RESULT_LINE") != null);
    try std.testing.expect(std.mem.find(u8, source, "SECOND_RESULT_LINE") != null);
    try std.testing.expect(std.mem.find(u8, source, "THIRD_RESULT_LINE") != null);
}

test "stored tool result repeats its indent on every physical wrap row" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "wrapped-detail",
        "grep_files",
        "alpha beta gamma delta epsilon zeta",
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    var projection = Projection{ .styles = .{} };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .stored_result = .{
        .handle = handle,
        .preview = null,
        .line_prefix = detail_indent,
    } });

    const measurement = try measureProjection(alloc, &projection, &capability, 16);
    try std.testing.expect(measurement.total_rows > 1);
    const source = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        16,
        @intCast(measurement.total_rows),
        0,
    );
    defer alloc.free(source);

    // Each physical row, wrapped by the walker, starts under the indent.
    try std.testing.expectEqual(@as(usize, measurement.total_rows), std.mem.count(u8, source, detail_indent));
    try std.testing.expect(std.mem.find(u8, source, "│") == null);
}

test "projection measurement cache is reused at one width and recomputed after resize" {
    const alloc = std.testing.allocator;
    var projection = Projection{ .styles = .{} };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{
        .static = try alloc.dupe(u8, "12345678901234567890\nsecond\n"),
    });

    const narrow = try measureProjection(alloc, &projection, null, 10);
    try std.testing.expectEqual(@as(?u16, 10), projection.measurement_cols);
    const cached = try measureProjection(alloc, &projection, null, 10);
    try std.testing.expectEqual(narrow.total_rows, cached.total_rows);
    try std.testing.expectEqual(@as(?u16, 10), projection.measurement_cols);

    const wide = try measureProjection(alloc, &projection, null, 20);
    try std.testing.expect(wide.total_rows < narrow.total_rows);
    try std.testing.expectEqual(@as(?u16, 20), projection.measurement_cols);
}

test "measured segment checkpoints preserve viewport bytes from a full walk" {
    const alloc = std.testing.allocator;
    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    for ([_][]const u8{
        "row-0\nrow-1\nrow-2\n",
        "\x1b[31mmid",
        "dle\x1b[0m\nrow-4 wide \xe7\x95\x8c\n",
        "row-5\nrow-6\n",
    }) |bytes| {
        try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, bytes) });
    }
    try projection.measured_segment_checkpoints.ensureTotalCapacity(
        alloc,
        projection.segments.items.len,
    );

    for (0..7) |offset| {
        _ = try measureProjection(alloc, &projection, null, 12);
        const accelerated = try renderProjectionViewportSource(
            alloc,
            &projection,
            null,
            12,
            2,
            @intCast(offset),
        );
        defer alloc.free(accelerated);

        projection.invalidateMeasurement();
        const full_walk = try renderProjectionViewportSource(
            alloc,
            &projection,
            null,
            12,
            2,
            @intCast(offset),
        );
        defer alloc.free(full_walk);
        try std.testing.expectEqualStrings(full_walk, accelerated);
    }

    _ = try measureProjection(alloc, &projection, null, 12);
    try std.testing.expect(projection.windowStart(12, 4).segment_index > 0);
}

test "viewport selector receives the same-walk measurement and its offset picks the window" {
    const alloc = std.testing.allocator;

    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "one\ntwo\n") });
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "three\nfour\n") });
    projection.anchor_segment_index = 1;

    const Recorder = struct {
        calls: u32 = 0,
        measurement: ?ProjectionMeasurement = null,
        visible_rows: ?u16 = null,

        fn selectOffset(context: *anyopaque, measurement: ProjectionMeasurement, visible_rows: u16) u32 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.measurement = measurement;
            self.visible_rows = visible_rows;
            return measurement.anchor_row.?;
        }
    };
    var recorder = Recorder{};

    const selected = try renderProjectionViewportSourceWithSelector(alloc, &projection, null, 80, 2, .{
        .context = &recorder,
        .select_offset = Recorder.selectOffset,
    });
    defer alloc.free(selected);

    try std.testing.expectEqual(@as(u32, 1), recorder.calls);
    try std.testing.expectEqual(@as(u32, 4), recorder.measurement.?.total_rows);
    try std.testing.expectEqual(@as(?u32, 2), recorder.measurement.?.anchor_row);
    try std.testing.expectEqual(@as(?u16, 2), recorder.visible_rows);

    const direct = try renderProjectionViewportSource(alloc, &projection, null, 80, 2, 2);
    defer alloc.free(direct);
    try std.testing.expectEqualStrings(direct, selected);
}

test "viewport selector sees the degraded measurement when a stored segment is unavailable" {
    const alloc = std.testing.allocator;

    const dim = "\x1b[38;5;245m";
    const reset = "\x1b[39m";

    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = reset,
        .dim_style = dim,
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "head\n") });
    try projection.segments.append(alloc, .{ .stored_result = .{
        .handle = "missing-handle",
        .preview = "preview-line",
        .line_prefix = detail_indent,
    } });

    const Recorder = struct {
        calls: u32 = 0,
        measurement: ?ProjectionMeasurement = null,
        visible_rows: ?u16 = null,

        fn selectOffset(context: *anyopaque, measurement: ProjectionMeasurement, visible_rows: u16) u32 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.measurement = measurement;
            self.visible_rows = visible_rows;
            return 0;
        }
    };
    var recorder = Recorder{};

    const selected = try renderProjectionViewportSourceWithSelector(alloc, &projection, null, 80, 8, .{
        .context = &recorder,
        .select_offset = Recorder.selectOffset,
    });
    defer alloc.free(selected);

    // The unreadable segment degrades during the measure walk, so the selector
    // must be handed the post-degrade totals, not the pre-degrade document.
    const post_degrade = try measureProjection(alloc, &projection, null, 80);
    try std.testing.expectEqual(@as(u32, 1), recorder.calls);
    try std.testing.expectEqual(post_degrade.total_rows, recorder.measurement.?.total_rows);
    try std.testing.expectEqual(@as(?u16, 8), recorder.visible_rows);
    try std.testing.expect(std.mem.find(u8, selected, "preview-line") != null);
    try std.testing.expect(std.mem.find(u8, selected, "Full saved result unavailable.") != null);
    try std.testing.expect(std.mem.find(u8, selected, "│") == null);
    try std.testing.expect(std.mem.find(u8, selected, dim ++ "    preview-line" ++ reset) != null);
    try std.testing.expect(std.mem.find(u8, selected, dim ++ "    Full saved result unavailable." ++ reset) != null);
}

test "a window walk degrade re-selects the offset in the same frame" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "degrade-detail",
        "read_file",
        "STORED_LINE_ONE\nSTORED_LINE_TWO\nSTORED_LINE_THREE\n",
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "head\n") });
    try projection.segments.append(alloc, .{ .stored_result = .{
        .handle = handle,
        .preview = "stored-preview",
    } });

    const Saboteur = struct {
        calls: u32 = 0,
        last_total_rows: ?u32 = null,
        visible_rows: ?u16 = null,
        capability: *session_child_store.SessionChildCapability,
        handle: []const u8,

        fn selectOffset(context: *anyopaque, measurement: ProjectionMeasurement, visible_rows: u16) u32 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.last_total_rows = measurement.total_rows;
            self.visible_rows = visible_rows;
            if (self.calls == 1) result_store.deleteManaged(self.capability, self.handle) catch {};
            return 0;
        }
    };
    var saboteur = Saboteur{ .capability = &capability, .handle = handle };

    const selected = try renderProjectionViewportSourceWithSelector(alloc, &projection, &capability, 80, 8, .{
        .context = &saboteur,
        .select_offset = Saboteur.selectOffset,
    });
    defer alloc.free(selected);

    // Deleting the stored result between the measure and window walks forces
    // the window walk to degrade; the pipeline must re-measure and re-select
    // rather than emit a window at the stale offset.
    try std.testing.expectEqual(@as(u32, 2), saboteur.calls);
    try std.testing.expectEqual(@as(?u16, 8), saboteur.visible_rows);
    const post_degrade = try measureProjection(alloc, &projection, &capability, 80);
    try std.testing.expectEqual(post_degrade.total_rows, saboteur.last_total_rows.?);
    try std.testing.expect(std.mem.find(u8, selected, "stored-preview") != null);
    try std.testing.expect(std.mem.find(u8, selected, "Full saved result unavailable.") != null);
}

test "full projection prefers a persisted command artifact over the compact tool sidecar" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "commands");
    const command_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "commands");
    defer alloc.free(command_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        command_dir,
        .command_artifacts,
        .writable,
    );
    defer capability.deinit();

    const artifact_name = "fx-command-full-transcript.log";
    var artifact = try capability.createExclusiveFile(
        alloc,
        .command_artifacts,
        artifact_name,
    );
    defer artifact.deinit();
    try artifact.writeAll(
        "COMMAND_ARTIFACT_HEAD\n" ++
            "<stdout>\n" ++
            "LITERAL_ARTIFACT_ENVELOPE\n" ++
            "</stdout>\n" ++
            "COMMAND_ARTIFACT_TAIL\n",
    );
    try artifact.sync();

    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran command\n"),
        .class = .tool_status,
    } }};
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{ .entry_id = 2 }};
    defer blocks[0].deinit(alloc);
    const retained_duplicate = try alloc.dupe(u8, "RETAINED_COMMAND_DUPLICATE\n");
    try blocks[0].lines.append(alloc, .{ .stream = .stdout, .text = retained_duplicate });
    blocks[0].total_lines = 1;
    blocks[0].retained_text_bytes = retained_duplicate.len;
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .result = try alloc.dupe(u8, "bounded sidecar preview"),
        .result_handle = try alloc.dupe(u8, "missing-compact-sidecar.txt"),
        .command_artifact_handle = try alloc.dupe(u8, artifact_name),
        .command_output_entry_id = 2,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const measurement = try measureProjection(alloc, &projection, &capability, 80);
    const source = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        8,
        measurement.total_rows -| 8,
    );
    defer alloc.free(source);

    try std.testing.expect(std.mem.find(u8, source, "COMMAND_ARTIFACT_HEAD") != null);
    try std.testing.expect(std.mem.find(u8, source, "COMMAND_ARTIFACT_TAIL") != null);
    try std.testing.expect(std.mem.find(u8, source, "<stdout>") != null);
    try std.testing.expect(std.mem.find(u8, source, "LITERAL_ARTIFACT_ENVELOPE") != null);
    try std.testing.expect(std.mem.find(u8, source, "RETAINED_COMMAND_DUPLICATE") == null);
    try std.testing.expect(std.mem.find(u8, source, "Full saved result unavailable.") == null);

    const degraded_measurement = try measureProjection(alloc, &projection, null, 80);
    const degraded = try renderProjectionViewportSource(
        alloc,
        &projection,
        null,
        80,
        8,
        degraded_measurement.total_rows -| 8,
    );
    defer alloc.free(degraded);
    try std.testing.expect(std.mem.find(u8, degraded, "RETAINED_COMMAND_DUPLICATE") != null);
    try std.testing.expect(std.mem.find(u8, degraded, "Full saved result unavailable.") != null);
}

test "stored command artifact appends records beyond the callback count once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "commands");
    const command_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "commands");
    defer alloc.free(command_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        command_dir,
        .command_artifacts,
        .writable,
    );
    defer capability.deinit();

    const artifact_name = "fx-command-late-tail.log";
    var artifact = try capability.createExclusiveFile(
        alloc,
        .command_artifacts,
        artifact_name,
    );
    defer artifact.deinit();
    try artifact.writeAll("CALLBACK_0\nCALLBACK_1\nARTIFACT_LATE_TAIL\n");
    try artifact.sync();

    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .subagent_status,
        } },
        .{ .raw_bytes = .{
            .id = 2,
            .created_at_ms = 0,
            .bytes = @constCast("│ compact callback 0\n"),
            .class = .command_output,
        } },
        .{ .raw_bytes = .{
            .id = 3,
            .created_at_ms = 0,
            .bytes = @constCast("│ compact callback 1\n"),
            .class = .command_output,
        } },
        .{ .raw_bytes = .{
            .id = 4,
            .created_at_ms = 0,
            .bytes = @constCast("FOLLOWING_STATIC_BLOCK\n"),
            .class = .tool_status,
        } },
    };
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{
        .entry_id = 2,
        .total_lines = 2,
    }};
    defer blocks[0].deinit(alloc);
    try blocks[0].source_entry_ids.appendSlice(alloc, &.{ 2, 3 });
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "CALLBACK_0"),
        .record_ordinal = 0,
        .entry_id = 2,
        .terminated = true,
    });
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "CALLBACK_1"),
        .record_ordinal = 1,
        .entry_id = 3,
        .terminated = true,
    });
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .command_artifact_handle = try alloc.dupe(u8, artifact_name),
        .command_output_entry_id = 2,
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const measurement = try measureProjection(alloc, &projection, &capability, 80);
    const source = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        @intCast(measurement.total_rows),
        0,
    );
    defer alloc.free(source);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "CALLBACK_0"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "CALLBACK_1"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "ARTIFACT_LATE_TAIL"));
    const callback = std.mem.find(u8, source, "CALLBACK_1") orelse
        return error.TestExpectedCallbackRecord;
    const tail = std.mem.find(u8, source, "ARTIFACT_LATE_TAIL") orelse
        return error.TestExpectedArtifactTail;
    const following = std.mem.find(u8, source, "FOLLOWING_STATIC_BLOCK") orelse
        return error.TestExpectedFollowingBlock;
    try std.testing.expect(callback < tail and tail < following);
}

test "full projection prefers ordered replay and omits command envelopes and input" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(capture_alloc, 8, &capability);
    capture.appendAccepted(capture_alloc, .stdout, "A");
    capture.appendAccepted(capture_alloc, .stderr, "B\n");
    capture.appendAccepted(capture_alloc, .stdout, "\n");
    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    defer capability.delete(.command_artifacts, descriptor.handle) catch {};

    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran printf replay\n"),
        .class = .tool_status,
    } }};
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{ .entry_id = 2 }};
    defer blocks[0].deinit(alloc);
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "RETAINED_DUPLICATE"),
    });
    blocks[0].total_lines = 1;
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .arguments_json = try alloc.dupe(u8, "{\"command\":\"printf replay\"}"),
        .result = try alloc.dupe(u8, "exit_code=0\n<stdout>\nWRONG_ENVELOPE\n</stdout>\n"),
        .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay),
        .command_process_presentation = .{ .exit_code = 7 },
        .outcome = .completed,
        .command_output_entry_id = 2,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const measurement = try measureProjection(alloc, &projection, &capability, 80);
    const source = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        @intCast(@min(measurement.total_rows, 20)),
        0,
    );
    defer alloc.free(source);

    const a_index = std.mem.find(u8, source, "    A") orelse return error.TestExpectedStdout;
    const b_index = std.mem.find(u8, source, "    B") orelse return error.TestExpectedStderr;
    try std.testing.expect(a_index < b_index);
    try std.testing.expect(std.mem.find(u8, source, "RETAINED_DUPLICATE") == null);
    try std.testing.expect(std.mem.find(u8, source, "WRONG_ENVELOPE") == null);
    try std.testing.expect(std.mem.find(u8, source, "<stdout>") == null);
    try std.testing.expect(std.mem.find(u8, source, "  input") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "    exit code 7"));
}

test "cancelled command detail keeps its semantic heading without raw arguments" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("▪ Cancelled ./z.sh\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .arguments_json = try alloc.dupe(u8, "{\"command\":\"./z.sh\"}"),
        .outcome = .cancelled,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 8, 0);
    defer alloc.free(source);

    try std.testing.expect(std.mem.find(u8, source, "Cancelled ./z.sh") != null);
    try std.testing.expect(std.mem.find(u8, source, "  input") == null);
    try std.testing.expect(std.mem.find(u8, source, "{\"command\":\"./z.sh\"}") == null);
}

test "head-pruned command replay fills absolute prefix and suffix ranges once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(capture_alloc, 8, &capability);
    capture.appendAccepted(
        capture_alloc,
        .stdout,
        "LOST_HEAD\nSURVIVING_RECORD\nLOST_SUFFIX\n",
    );
    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    defer capability.delete(.command_artifacts, descriptor.handle) catch {};

    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .tool_status,
        } },
        .{ .raw_bytes = .{
            .id = 2,
            .created_at_ms = 0,
            .bytes = @constCast("│ compact survivor\n"),
            .class = .command_output,
        } },
        .{ .raw_bytes = .{
            .id = 3,
            .created_at_ms = 0,
            .bytes = @constCast("PRUNED_RANGE_NOTICE\n"),
            .class = .tool_status,
        } },
        .{ .raw_bytes = .{
            .id = 4,
            .created_at_ms = 0,
            .bytes = @constCast("│ compact lost suffix\n"),
            .class = .command_output,
        } },
    };
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{
        .entry_id = 2,
        .total_lines = 3,
        .retention_overflow = true,
        .overflow_line_index = 1,
    }};
    defer blocks[0].deinit(alloc);
    try blocks[0].source_entry_ids.appendSlice(alloc, &.{ 2, 4 });
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "SURVIVING_RECORD"),
        .record_ordinal = 1,
        .entry_id = 2,
        .terminated = true,
    });
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "INCOMPLETE_SUFFIX_PREFIX"),
        .record_ordinal = 2,
        .entry_id = 4,
    });
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay),
        .command_output_entry_id = 2,
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);
    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const measurement = try measureProjection(alloc, &projection, &capability, 80);
    const source = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        @intCast(measurement.total_rows),
        0,
    );
    defer alloc.free(source);
    const head = std.mem.find(u8, source, "LOST_HEAD") orelse return error.TestExpectedLostHead;
    const survivor = std.mem.find(u8, source, "SURVIVING_RECORD") orelse return error.TestExpectedSurvivor;
    const notice = std.mem.find(u8, source, "PRUNED_RANGE_NOTICE") orelse return error.TestExpectedNotice;
    const suffix = std.mem.find(u8, source, "LOST_SUFFIX") orelse return error.TestExpectedLostSuffix;
    try std.testing.expect(head < survivor and survivor < notice and notice < suffix);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "SURVIVING_RECORD"));
    try std.testing.expect(std.mem.find(u8, source, "INCOMPLETE_SUFFIX_PREFIX") == null);
}

test "active overflow marker is replaced by the terminal source" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .tool_status,
        } },
        .{ .raw_bytes = .{
            .id = 2,
            .created_at_ms = 0,
            .bytes = @constCast("│ compact stable\n"),
            .class = .command_output,
        } },
        .{ .raw_bytes = .{
            .id = 3,
            .created_at_ms = 0,
            .bytes = @constCast("ACTIVE_UNRELATED_NOTICE\n"),
            .class = .tool_status,
        } },
        .{ .raw_bytes = .{
            .id = 4,
            .created_at_ms = 0,
            .bytes = @constCast("│ compact unstable\n"),
            .class = .command_output,
        } },
    };
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{
        .entry_id = 2,
        .retention_overflow = true,
        .overflow_line_index = 1,
    }};
    defer blocks[0].deinit(alloc);
    try blocks[0].source_entry_ids.appendSlice(alloc, &.{ 2, 4 });
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "stable prefix"),
        .record_ordinal = 0,
        .entry_id = 2,
        .terminated = true,
    });
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "UNSTABLE_TRUNCATED_RECORD"),
        .record_ordinal = 1,
        .entry_id = 4,
    });
    blocks[0].total_lines = 2;
    var active_details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .command_output_entry_id = 2,
    }};
    defer active_details[0].deinit(alloc);

    var active = try buildProjection(
        alloc,
        &entries,
        &active_details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer active.deinit(alloc);
    const active_measurement = try measureProjection(alloc, &active, null, 80);
    const active_source = try renderProjectionViewportSource(
        alloc,
        &active,
        null,
        80,
        @intCast(active_measurement.total_rows),
        0,
    );
    defer alloc.free(active_source);
    try std.testing.expect(std.mem.find(u8, active_source, "    stable prefix") != null);
    try std.testing.expect(std.mem.find(u8, active_source, "UNSTABLE_TRUNCATED_RECORD") == null);
    try std.testing.expect(std.mem.find(
        u8,
        active_source,
        "    … full output available when command finishes",
    ) != null);
    const active_stable = std.mem.find(u8, active_source, "    stable prefix") orelse
        return error.TestExpectedStablePrefix;
    const active_notice = std.mem.find(u8, active_source, "ACTIVE_UNRELATED_NOTICE") orelse
        return error.TestExpectedNotice;
    const active_marker = std.mem.find(
        u8,
        active_source,
        "available when command finishes",
    ) orelse return error.TestExpectedActiveMarker;
    try std.testing.expect(active_stable < active_notice and active_notice < active_marker);

    active_details[0].outcome = .completed;
    active_details[0].result = try alloc.dupe(
        u8,
        "exit_code=0\n<stdout>\nstable prefix\nTERMINAL_COMPLETE_TAIL\n</stdout>\n",
    );
    var terminal = try buildProjection(
        alloc,
        &entries,
        &active_details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer terminal.deinit(alloc);
    const terminal_measurement = try measureProjection(alloc, &terminal, null, 80);
    const terminal_source = try renderProjectionViewportSource(
        alloc,
        &terminal,
        null,
        80,
        @intCast(terminal_measurement.total_rows),
        0,
    );
    defer alloc.free(terminal_source);
    try std.testing.expect(std.mem.find(u8, terminal_source, "TERMINAL_COMPLETE_TAIL") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, terminal_source, "    stable prefix"));
    const terminal_stable = std.mem.find(u8, terminal_source, "    stable prefix") orelse
        return error.TestExpectedStablePrefix;
    const terminal_notice = std.mem.find(u8, terminal_source, "ACTIVE_UNRELATED_NOTICE") orelse
        return error.TestExpectedNotice;
    const terminal_tail = std.mem.find(u8, terminal_source, "TERMINAL_COMPLETE_TAIL") orelse
        return error.TestExpectedTerminalTail;
    try std.testing.expect(terminal_stable < terminal_notice and terminal_notice < terminal_tail);
    try std.testing.expect(std.mem.find(
        u8,
        terminal_source,
        "available when command finishes",
    ) == null);
}

test "corrupt required replay keeps a safe fallback and permanent marker" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    const handle = "fx-command-replay-corrupt.bin";
    var corrupt = try capability.createExclusiveFile(alloc, .command_artifacts, handle);
    defer corrupt.deinit();
    try corrupt.writeAll("not replay");
    try corrupt.sync();
    defer capability.delete(.command_artifacts, handle) catch {};

    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran command\n"),
        .class = .tool_status,
    } }};
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{ .entry_id = 2 }};
    defer blocks[0].deinit(alloc);
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "SAFE_RETAINED_FALLBACK"),
    });
    blocks[0].total_lines = 1;
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .command_output_replay = .{ .available = .{
            .handle = try alloc.dupe(u8, handle),
            .framed_bytes = "not replay".len,
        } },
        .outcome = .completed,
        .command_output_entry_id = 2,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, &capability, 80, 10, 0);
    defer alloc.free(source);
    try std.testing.expect(std.mem.find(u8, source, "SAFE_RETAINED_FALLBACK") != null);
    try std.testing.expect(std.mem.find(u8, source, "    … full output unavailable") != null);
    try std.testing.expect(std.mem.find(
        u8,
        source,
        "available when command finishes",
    ) == null);
}

test "unavailable replay extracts a grammar-valid inline command fallback" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran command\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .result = try alloc.dupe(
            u8,
            "exit_code=0\n<stdout>\nINLINE_COMMAND_FALLBACK\n</stdout>\n",
        ),
        .command_output_replay = .unavailable,
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 10, 0);
    defer alloc.free(source);

    try std.testing.expect(std.mem.find(u8, source, "    INLINE_COMMAND_FALLBACK") != null);
    try std.testing.expect(std.mem.find(u8, source, "exit_code=0") == null);
    try std.testing.expect(std.mem.find(u8, source, "<stdout>") == null);
    try std.testing.expect(std.mem.find(u8, source, "</stdout>") == null);
    try std.testing.expect(std.mem.find(u8, source, "Full saved result unavailable") == null);
    try std.testing.expect(std.mem.find(u8, source, "    … full output unavailable") != null);
}

test "unavailable replay terminal-safes an ambiguous inline command fallback" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran command\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .result = try alloc.dupe(
            u8,
            "exit_code=0\n<stdout>\n\x1b[2JAMBIGUOUS_INLINE\n</stdout>\ntrailing bytes\n",
        ),
        .command_output_replay = .unavailable,
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 12, 0);
    defer alloc.free(source);

    try std.testing.expect(std.mem.find(u8, source, "AMBIGUOUS_INLINE") != null);
    try std.testing.expect(std.mem.find(u8, source, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, source, "\\x1b") != null);
    try std.testing.expect(std.mem.find(u8, source, "Full saved result unavailable") == null);
    try std.testing.expect(std.mem.find(u8, source, "    … full output unavailable") != null);
}

test "stored command detail keeps one normal gap before a following assistant" {
    const alloc = std.testing.allocator;
    var entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .tool_status,
        } },
        .{ .assistant_turn = .{ .id = 2, .segments = .{} } },
    };
    try entries[1].assistant_turn.segments.text.appendSlice(alloc, "AFTER_COMMAND");
    defer entries[1].deinit(alloc);
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .result = try alloc.dupe(
            u8,
            "exit_code=0\n<stdout>\nCOMMAND_RESULT\n</stdout>\n",
        ),
        .command_output_replay = .unavailable,
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
    defer alloc.free(source);

    try std.testing.expect(std.mem.find(
        u8,
        source,
        "    … full output unavailable\n\n  AFTER_COMMAND",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        source,
        "    … full output unavailable\n\n\n  AFTER_COMMAND",
    ) == null);
}

test "deferred command replay keeps one normal gap before a following assistant" {
    const alloc = std.testing.allocator;
    var entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .tool_status,
        } },
        .{ .raw_bytes = .{
            .id = 2,
            .created_at_ms = 0,
            .bytes = @constCast("│ compact placeholder\n"),
            .class = .command_output,
        } },
        .{ .assistant_turn = .{ .id = 3, .segments = .{} } },
    };
    try entries[2].assistant_turn.segments.text.appendSlice(alloc, "AFTER_DEFERRED_COMMAND");
    defer entries[2].deinit(alloc);
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{
        .entry_id = 2,
        .total_lines = 1,
        .retention_overflow = true,
    }};
    defer blocks[0].deinit(alloc);
    try blocks[0].pruned_ranges.append(alloc, .{
        .anchor_entry_id = 2,
        .start_record = 0,
        .end_record = 1,
    });
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .result = try alloc.dupe(u8, "exit_code=0\n<stdout>\nDEFERRED_RESULT\n</stdout>\n"),
        .command_output_replay = .unavailable,
        .command_output_entry_id = 2,
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
    defer alloc.free(source);

    try std.testing.expect(std.mem.find(
        u8,
        source,
        "    … full output unavailable\n\n  AFTER_DEFERRED_COMMAND",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        source,
        "    … full output unavailable\n\n\n  AFTER_DEFERRED_COMMAND",
    ) == null);
}

test "legacy command result without replay does not claim permanent loss" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran legacy command\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .result = try alloc.dupe(u8, "preflight result \x1b[2JLEGACY_COMMAND_RESULT"),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 10, 0);
    defer alloc.free(source);

    try std.testing.expect(std.mem.find(u8, source, "LEGACY_COMMAND_RESULT") != null);
    try std.testing.expect(std.mem.find(u8, source, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, source, "\\x1b") != null);
    try std.testing.expect(std.mem.find(u8, source, "full output unavailable") == null);
}

test "bounded command source rejects a truncated absolute record range" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const handle = "fx-command-artifact-short-range.bin";
    var artifact = try capability.createExclusiveFile(alloc, .command_artifacts, handle);
    defer artifact.deinit();
    try artifact.writeAll("ONLY_RECORD\n");
    try artifact.sync();
    defer capability.delete(.command_artifacts, handle) catch {};

    var walker = ProjectionRowWalker.initMeasure(80, null);
    try std.testing.expectError(
        error.CommandProjectionRecordMissing,
        appendCommandStoredResultContent(
            alloc,
            &walker,
            &capability,
            .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
            .{
                .kind = .command_artifact,
                .handle = handle,
                .preview = null,
                .start_record = 0,
                .end_record = 2,
            },
        ),
    );
}

// The bounded command source renders each record with checkpoints, so a key
// pressed while the wrap drops a long run of marks after a `?` stops it
// (R2.1).
test "a pending key stops a bounded command source while it renders a record's marks after a ?" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    // A wide character, then more marks than the checkpoint's work between
    // two polls. At 1 column the record draws the character as `?` and drops
    // its marks, so it draws almost nothing.
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    try content.appendSlice(alloc, "\u{65e5}");
    for (0..2 * build_checkpoint.work_quota) |_| try content.appendSlice(alloc, "\u{301}");
    try content.appendSlice(alloc, "x\n");
    const handle = "fx-command-artifact-marks-after-wide.bin";
    var artifact = try capability.createExclusiveFile(alloc, .command_artifacts, handle);
    defer artifact.deinit();
    try artifact.writeAll(content.items);
    try artifact.sync();
    defer capability.delete(.command_artifacts, handle) catch {};

    var probe = PendingInputProbe{};
    var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
    var walker = ProjectionRowWalker.initMeasure(1, &checkpoint);
    try std.testing.expectError(
        error.InputPending,
        appendCommandStoredResultContent(
            alloc,
            &walker,
            &capability,
            .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
            .{
                .kind = .command_artifact,
                .handle = handle,
                .preview = null,
                .start_record = 0,
                .end_record = 1,
            },
        ),
    );
    try std.testing.expectEqual(@as(usize, 1), probe.polls);
}

/// A saved command result with a body in each stream, which the merged
/// command source reads with one reader for each stream.
const MergedCommandResultFixture = struct {
    tmp: std.testing.TmpDir,
    result_dir: []u8,
    capability: session_child_store.SessionChildCapability,
    handle: []u8,

    fn init(alloc: Allocator) !MergedCommandResultFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "results");
        const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
        errdefer alloc.free(result_dir);
        var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
            alloc,
            result_dir,
            .tool_results,
            .writable,
        );
        errdefer capability.deinit();

        // Each body is longer than the checkpoint's work between two polls,
        // so the first reader's open polls while it finds the streams' ranges,
        // and the five readers poll again while they read the bodies.
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(alloc);
        try content.appendSlice(alloc, "exit_code=0\n");
        const line_count = build_checkpoint.work_quota * 3 / 2 / "stdout line 0000\n".len;
        for ([_][]const u8{ "stdout", "stderr" }) |stream| {
            try content.print(alloc, "<{s}>\n", .{stream});
            for (0..line_count) |line| try content.print(alloc, "{s} line {d:0>4}\n", .{ stream, line });
            try content.print(alloc, "</{s}>\n", .{stream});
        }
        const handle = try result_store.storeLargeResultManaged(
            alloc,
            &capability,
            "merged-command-result",
            "shell",
            content.items,
        );
        return .{ .tmp = tmp, .result_dir = result_dir, .capability = capability, .handle = handle };
    }

    fn deinit(self: *MergedCommandResultFixture, alloc: Allocator) void {
        result_store.deleteManaged(&self.capability, self.handle) catch {};
        alloc.free(self.handle);
        self.capability.deinit();
        alloc.free(self.result_dir);
        self.tmp.cleanup();
    }

    fn stored(self: *const MergedCommandResultFixture) StoredResult {
        return .{ .kind = .command_result, .handle = self.handle, .preview = null };
    }

    fn append(alloc: Allocator, self: *MergedCommandResultFixture, checkpoint: ?*BuildCheckpoint) !bool {
        var walker = ProjectionRowWalker.initMeasure(80, checkpoint);
        return appendMergedCommandSource(alloc, &walker, &self.capability, .{}, self.stored(), null);
    }

    fn appendDiscardingResult(alloc: Allocator, self: *MergedCommandResultFixture) !void {
        _ = try append(alloc, self, null);
    }
};

/// A probe that reports a pending key at its `at`-th poll only.
const PendingAtPollProbe = struct {
    at: usize,
    polls: usize = 0,

    fn pending(context: *anyopaque) bool {
        const self: *PendingAtPollProbe = @ptrCast(@alignCast(context));
        self.polls += 1;
        return self.polls == self.at;
    }
};

test "the merged command source frees each reader it opened when a later open fails for memory" {
    const alloc = std.testing.allocator;
    var fixture = try MergedCommandResultFixture.init(alloc);
    defer fixture.deinit(alloc);
    try std.testing.expect(try MergedCommandResultFixture.append(alloc, &fixture, null));
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        MergedCommandResultFixture.appendDiscardingResult,
        .{&fixture},
    );
}

test "the merged command source frees each reader it opened when a key is pending at any poll" {
    const alloc = std.testing.allocator;
    var fixture = try MergedCommandResultFixture.init(alloc);
    defer fixture.deinit(alloc);
    var at: usize = 1;
    while (true) : (at += 1) {
        var probe = PendingAtPollProbe{ .at = at };
        var checkpoint = BuildCheckpoint.init(&probe, PendingAtPollProbe.pending);
        if (MergedCommandResultFixture.append(alloc, &fixture, &checkpoint)) |_| {
            break;
        } else |err| {
            try std.testing.expectEqual(error.InputPending, err);
        }
    }
    // The first reader polls while it finds the ranges, and the five readers
    // poll while they read the bodies.
    try std.testing.expect(at > 5);
}

test "oversized newline-free replay stays paged through measurement and tail rendering" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(capture_alloc, 8, &capability);
    var chunk: [4096]u8 = undefined;
    @memset(&chunk, 'x');
    for (0..270) |_| capture.appendAccepted(capture_alloc, .stdout, &chunk);
    capture.appendAccepted(capture_alloc, .stdout, "OVERSIZED_REPLAY_TAIL");
    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    defer capability.delete(.command_artifacts, descriptor.handle) catch {};

    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran command\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);
    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);

    var bounded_memory: [512 * 1024]u8 = undefined;
    var bounded_alloc = std.heap.FixedBufferAllocator.init(&bounded_memory);
    const measurement = try measureProjection(
        bounded_alloc.allocator(),
        &projection,
        &capability,
        80,
    );
    try std.testing.expect(measurement.total_rows > 10_000);
    const tail = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        3,
        measurement.total_rows -| 3,
    );
    defer alloc.free(tail);
    try std.testing.expect(std.mem.find(u8, tail, "OVERSIZED_REPLAY_TAIL") != null);
    var lines = std.mem.splitScalar(u8, tail, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try std.testing.expect(std.mem.startsWith(u8, line, "    "));
    }
}

test "oversized replay keeps shared orphan wrapping in the paged record" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(capture_alloc, 8, &capability);
    var chunk: [4096]u8 = undefined;
    @memset(&chunk, 'x');
    for (0..49) |_| capture.appendAccepted(capture_alloc, .stdout, &chunk);
    capture.appendAccepted(capture_alloc, .stdout, "xxxxxxxx aaa bbb ccc ddd\n");
    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    defer capability.delete(.command_artifacts, descriptor.handle) catch {};

    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran command\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);
    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        14,
        null,
    );
    defer projection.deinit(alloc);

    const measurement = try measureProjection(alloc, &projection, &capability, 14);
    const tail = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        14,
        2,
        measurement.total_rows -| 2,
    );
    defer alloc.free(tail);
    var logical_record: std.ArrayList(u8) = .empty;
    defer logical_record.deinit(alloc);
    try logical_record.appendNTimes(alloc, 'x', 49 * chunk.len + 8);
    try logical_record.appendSlice(alloc, " aaa bbb ccc ddd");
    const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(
        alloc,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        logical_record.items,
        14,
    );
    defer alloc.free(expected);
    const final_separator = std.mem.findScalarLast(u8, expected[0 .. expected.len - 1], '\n') orelse
        return error.TestExpectedWrappedRecord;
    const prior_separator = std.mem.findScalarLast(u8, expected[0..final_separator], '\n') orelse
        return error.TestExpectedWrappedRecord;
    try std.testing.expectEqualStrings(expected[prior_separator + 1 ..], tail);
}

test "oversized zero width replay has bounded measurement and visible output" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(capture_alloc, 8, &capability);
    capture.appendAccepted(capture_alloc, .stdout, "a");
    var combining_chunk: [4096]u8 = undefined;
    for (0..combining_chunk.len / 2) |index| {
        combining_chunk[index * 2] = 0xcc;
        combining_chunk[index * 2 + 1] = 0x81;
    }
    for (0..80) |_| capture.appendAccepted(capture_alloc, .stdout, &combining_chunk);
    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    defer capability.delete(.command_artifacts, descriptor.handle) catch {};

    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran command\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);
    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);

    var bounded_memory: [128 * 1024]u8 = undefined;
    var bounded_alloc = std.heap.FixedBufferAllocator.init(&bounded_memory);
    const measurement = try measureProjection(
        bounded_alloc.allocator(),
        &projection,
        &capability,
        80,
    );
    try std.testing.expect(measurement.total_rows > 1000);
    const selected_row = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        1,
        measurement.total_rows -| 1,
    );
    defer alloc.free(selected_row);
    try std.testing.expect(selected_row.len < 512);
    const full = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        @intCast(measurement.total_rows),
        0,
    );
    defer alloc.free(full);
    try std.testing.expectEqual(
        @as(usize, 80 * (combining_chunk.len / 2)),
        std.mem.count(u8, full, "\xcc\x81"),
    );
}

test "oversized interleaved replay preserves more than sixty four record ordinals" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(capture_alloc, 8, &capability);
    capture.appendAccepted(capture_alloc, .stdout, "\xc3");
    var stderr_record: std.ArrayList(u8) = .empty;
    defer stderr_record.deinit(alloc);
    for (0..100) |index| {
        stderr_record.clearRetainingCapacity();
        var prefix_buffer: [16]u8 = undefined;
        const prefix = try std.mem.print(&prefix_buffer, "E{d:0>3}-", .{index});
        try stderr_record.appendSlice(alloc, prefix);
        try stderr_record.appendNTimes(alloc, 'x', 2048);
        if (index == 99) try stderr_record.appendSlice(alloc, "-INTERLEAVED_TAIL");
        try stderr_record.append(alloc, '\n');
        capture.appendAccepted(capture_alloc, .stderr, stderr_record.items);
    }
    capture.appendAccepted(capture_alloc, .stdout, "\xa9 progress\rDONE\n");
    capture.appendAccepted(capture_alloc, .stdout, "\x1b[31m\x1b[0m");
    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    defer capability.delete(.command_artifacts, descriptor.handle) catch {};

    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran command\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);
    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);

    var bounded_memory: [512 * 1024]u8 = undefined;
    var bounded_alloc = std.heap.FixedBufferAllocator.init(&bounded_memory);
    const measurement = try measureProjection(
        bounded_alloc.allocator(),
        &projection,
        &capability,
        80,
    );
    const head = try renderProjectionViewportSource(alloc, &projection, &capability, 80, 8, 0);
    defer alloc.free(head);
    const tail = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        4,
        measurement.total_rows -| 4,
    );
    defer alloc.free(tail);
    const done_index = std.mem.find(u8, head, "    DONE") orelse return error.TestExpectedStdout;
    const first_stderr_index = std.mem.find(u8, head, "    E000-") orelse return error.TestExpectedStderr;
    try std.testing.expect(done_index < first_stderr_index);
    try std.testing.expect(std.mem.find(u8, head, "progress") == null);
    try std.testing.expect(std.mem.find(u8, tail, "INTERLEAVED_TAIL") != null);
    try std.testing.expect(std.mem.find(u8, tail, "\x1b") == null);
}

test "opaque command sources back a stored artifact without a duplicate static row" {
    const alloc = std.testing.allocator;
    const marker = "│ OPAQUE_RETAINED_COMMAND\n";
    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .tool_status,
        } },
        .{ .raw_bytes = .{
            .id = 2,
            .created_at_ms = 0,
            .bytes = @constCast(marker),
            .class = .command_output,
        } },
    };
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{
        .entry_id = 2,
        .total_lines = 1,
    }};
    defer blocks[0].deinit(alloc);
    try blocks[0].source_entry_ids.append(alloc, 2);
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .result = try alloc.dupe(u8, "bounded preview"),
        .command_artifact_handle = try alloc.dupe(u8, "missing-command.log"),
        .command_output_entry_id = 2,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);

    var stored_segments: usize = 0;
    for (projection.segments.items) |segment| switch (segment) {
        .static => |bytes| try std.testing.expect(std.mem.find(u8, bytes, marker) == null),
        .stored_result => |stored| {
            stored_segments += 1;
            const retained = stored.retained_command_fallback orelse
                return error.TestExpectedRetainedCommandFallback;
            try std.testing.expectEqualStrings(marker, retained);
        },
    };
    try std.testing.expectEqual(@as(usize, 1), stored_segments);

    const degraded = try renderProjectionViewportSource(alloc, &projection, null, 80, 8, 0);
    defer alloc.free(degraded);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, degraded, marker));
}

test "stored result projection yields a terminal-safe source window for the shared painter" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "shared-source",
        "read_file",
        "<path>README.md</path>\n<content>\nFIRST_SOURCE_LINE\nSECOND_SOURCE_LINE\nTHIRD_SOURCE_LINE\n</content>",
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "before\n") });
    try projection.segments.append(alloc, .{ .stored_result = .{
        .handle = handle,
        .preview = null,
    } });
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "after\n") });

    const source = try renderProjectionViewportSource(alloc, &projection, &capability, 80, 5, 0);
    defer alloc.free(source);
    try std.testing.expect(std.mem.find(u8, source, "before") != null);
    try std.testing.expect(std.mem.find(u8, source, "FIRST_SOURCE_LINE") != null);
    try std.testing.expect(std.mem.find(u8, source, "SECOND_SOURCE_LINE") != null);
    try std.testing.expect(std.mem.find(u8, source, "THIRD_SOURCE_LINE") != null);
    try std.testing.expect(std.mem.find(u8, source, "<path>") == null);
    try std.testing.expect(std.mem.find(u8, source, "\\x0a") == null);
}

test "stored tool result unwraps canonical edit_range envelope and keeps malformed edit_range literal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    const valid_handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "valid-range",
        "read_file",
        "<path>README.md</path>\n<content>\n1\tALPHA_RANGE_LINE\n2\tBETA_RANGE_LINE\n</content>\n<edit_range>v1:1:2:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef</edit_range>",
    );
    defer alloc.free(valid_handle);

    const malformed_handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "bad-range",
        "read_file",
        "<path>README.md</path>\n<content>\n1\tLITERAL_LINE\n</content>\n<edit_range>bad-token</edit_range>",
    );
    defer alloc.free(malformed_handle);

    var valid_projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer valid_projection.deinit(alloc);
    try valid_projection.segments.append(alloc, .{ .stored_result = .{ .handle = valid_handle, .preview = null } });
    const rendered_valid = try renderProjectionViewportSource(alloc, &valid_projection, &capability, 120, 8, 0);
    defer alloc.free(rendered_valid);
    try std.testing.expect(std.mem.find(u8, rendered_valid, "ALPHA_RANGE_LINE") != null);
    try std.testing.expect(std.mem.find(u8, rendered_valid, "BETA_RANGE_LINE") != null);
    try std.testing.expect(std.mem.find(u8, rendered_valid, "<path>") == null);
    try std.testing.expect(std.mem.find(u8, rendered_valid, "<edit_range>") == null);

    var bad_projection = Projection{ .styles = valid_projection.styles };
    defer bad_projection.deinit(alloc);
    try bad_projection.segments.append(alloc, .{ .stored_result = .{ .handle = malformed_handle, .preview = null } });
    const rendered_bad = try renderProjectionViewportSource(alloc, &bad_projection, &capability, 120, 8, 0);
    defer alloc.free(rendered_bad);
    try std.testing.expect(std.mem.find(u8, rendered_bad, "<path>README.md</path>") != null);
    try std.testing.expect(std.mem.find(u8, rendered_bad, "<edit_range>bad-token</edit_range>") != null);

    try result_store.deleteManaged(&capability, valid_handle);
    try result_store.deleteManaged(&capability, malformed_handle);
}

test "stored tool result indents every physical row and keeps it secondary" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "styled-source",
        "read_file",
        "<path>README.md</path>\n<content>\nalpha beta gamma delta epsilon\nsecond row\n</content>",
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    const reset = "\x1b[39m";
    const dim = "\x1b[38;5;245m";
    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = reset,
        .dim_style = dim,
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .stored_result = .{
        .kind = .tool_result,
        .handle = handle,
        .preview = null,
        .line_prefix = detail_indent,
    } });

    const measurement = try measureProjection(alloc, &projection, &capability, 16);
    const source = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        16,
        @intCast(measurement.total_rows),
        0,
    );
    defer alloc.free(source);

    try std.testing.expect(measurement.total_rows >= 3);
    const styled_rows = std.mem.count(u8, source, dim ++ detail_indent);
    try std.testing.expectEqual(
        @as(usize, measurement.total_rows),
        styled_rows,
    );
    try std.testing.expect(std.mem.find(u8, source, "│") == null);
    try std.testing.expect(std.mem.endsWith(
        u8,
        std.mem.trimEnd(u8, source, "\n"),
        reset,
    ));
}

test "missing stored result renders the retained preview and partial notice" {
    const alloc = std.testing.allocator;
    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .stored_result = .{
        .handle = "missing-result.txt",
        .preview = "retained preview",
    } });

    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 3, 0);
    defer alloc.free(source);
    try std.testing.expect(std.mem.find(u8, source, "retained preview") != null);
    try std.testing.expect(std.mem.find(u8, source, "Full saved result unavailable.") != null);
}

test "missing command artifact uses the retained tool result sidecar" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    const fallback_handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "command-fallback",
        "run_command",
        "exit_code=0\n<stdout>\nRETAINED_COMMAND_FALLBACK\n</stdout>\n",
    );
    defer alloc.free(fallback_handle);
    defer result_store.deleteManaged(&capability, fallback_handle) catch {};

    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .stored_result = .{
        .kind = .command_artifact,
        .handle = "fx-command-missing.log",
        .preview = "preview",
        .fallback_handle = fallback_handle,
    } });

    const source = try renderProjectionViewportSource(alloc, &projection, &capability, 80, 3, 0);
    defer alloc.free(source);
    try std.testing.expect(std.mem.find(u8, source, "RETAINED_COMMAND_FALLBACK") != null);
    try std.testing.expect(std.mem.find(u8, source, "<stdout>") == null);
    try std.testing.expect(std.mem.find(u8, source, "Full saved result unavailable.") == null);
}

/// A command result's reader over a copy of `content`, read from memory. The
/// reader owns the copy.
fn testCommandResultReader(alloc: Allocator, content: []const u8) !StoredResultReader {
    return .{ .command_result = .{
        .size = content.len,
        .source = .{ .bytes = .{ .alloc = alloc, .data = try alloc.dupe(u8, content) } },
    } };
}

test "a Ctrl+O cursor finds a tag that crosses a window's or a page's end, as a search of the whole text does" {
    const alloc = std.testing.allocator;
    const tag = "\n</stdout>\n";
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    // Starts around the first window's end, the first page's end, and the
    // second page's end, which a step that crosses the first one moves back
    // by the tag's length, less one.
    const work = build_checkpoint.work_quota;
    const page = result_store.full_read_chunk_bytes;
    const second_page_end = 2 * page - (tag.len - 1);
    for ([_]usize{ work, page, second_page_end }) |edge| for (edge - tag.len - 2..edge + 3) |start| {
        errdefer std.debug.print("tag at {d}\n", .{start});
        content.clearRetainingCapacity();
        try content.appendNTimes(alloc, 'a', start);
        // A start of the tag that does not finish it, just before the edge.
        content.items[start - 4] = '\n';
        content.items[start - 3] = '<';
        try content.appendSlice(alloc, tag);
        try content.appendNTimes(alloc, 'b', 100);
        var reader = try testCommandResultReader(alloc, content.items);
        defer reader.deinit();
        var cursor = PagedReaderCursor{ .reader = &reader, .checkpoint = null };
        defer cursor.deinit(alloc);
        const expected = std.mem.find(u8, content.items, tag);
        try std.testing.expectEqual(expected, try cursor.findFrom(alloc, 0, tag));
        try std.testing.expectEqual(@as(?usize, null), try cursor.findFrom(alloc, start + 1, tag));
    };
}

test "a Ctrl+O scan of a command result's envelope steps over it a window at a time" {
    const alloc = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    try content.appendSlice(alloc, "exit_code=0\n<stdout>\n");
    try content.appendNTimes(alloc, 'o', 512 * 1024);
    try content.appendSlice(alloc, "\n</stdout>\n<stderr>\n");
    try content.appendNTimes(alloc, 'e', 512 * 1024);
    try content.appendSlice(alloc, "\n</stderr>\n");
    var reader = try testCommandResultReader(alloc, content.items);
    defer reader.deinit();

    const before = test_cursor_find_steps;
    const ranges = try commandResultBodyRanges(alloc, &reader, null);
    const steps = test_cursor_find_steps - before;
    errdefer std.debug.print("{d} steps for {d} bytes\n", .{ steps, content.items.len });
    try std.testing.expectEqual(@as(usize, 2), ranges.len);
    const stdout_start = "exit_code=0\n<stdout>\n".len;
    const stdout_end = stdout_start + 512 * 1024;
    const stderr_start = stdout_end + "\n</stdout>\n<stderr>\n".len;
    try std.testing.expectEqual(CommandBodyRange{ .stream = .stdout, .start = stdout_start, .end = stdout_end }, ranges.items[0]);
    try std.testing.expectEqual(CommandBodyRange{ .stream = .stderr, .start = stderr_start, .end = stderr_start + 512 * 1024 }, ranges.items[1]);
    // A step reads a window of `build_checkpoint.work_quota` bytes, less a
    // tag's length where it moves on.
    try std.testing.expect(steps <= content.items.len / (build_checkpoint.work_quota / 2) + 8);
}

/// An envelope scan's cursor over `quotas` checkpoint quotas of bytes with no
/// tag in them, and the checkpoint it counts its work on.
const EnvelopeScanFixture = struct {
    const tag = "\n</stdout>\n";
    const quotas = 64;

    reader: StoredResultReader,
    probe: PendingAtPollProbe,
    checkpoint: BuildCheckpoint = undefined,
    cursor: PagedReaderCursor = undefined,

    fn init(self: *EnvelopeScanFixture, alloc: Allocator, pending_at_poll: usize) !void {
        const content = try alloc.alloc(u8, quotas * build_checkpoint.work_quota);
        defer alloc.free(content);
        @memset(content, 'a');
        self.* = .{ .reader = try testCommandResultReader(alloc, content), .probe = .{ .at = pending_at_poll } };
        self.checkpoint = BuildCheckpoint.init(&self.probe, PendingAtPollProbe.pending);
        self.cursor = .{ .reader = &self.reader, .checkpoint = &self.checkpoint };
    }

    fn deinit(self: *EnvelopeScanFixture, alloc: Allocator) void {
        self.cursor.deinit(alloc);
        self.reader.deinit();
    }
};

// The envelope scan gets a checkpoint here, so a scan that counts none of its
// bytes as work fails (R2.1).
test "a Ctrl+O envelope scan polls for input once for each quota of bytes it reads" {
    const alloc = std.testing.allocator;
    const tag = EnvelopeScanFixture.tag;
    var missing: EnvelopeScanFixture = undefined;
    try missing.init(alloc, std.math.maxInt(usize));
    defer missing.deinit(alloc);
    try std.testing.expectEqual(@as(?usize, null), try missing.cursor.findFrom(alloc, 0, tag));
    try std.testing.expectEqual(@as(usize, EnvelopeScanFixture.quotas), missing.probe.polls);

    var found: EnvelopeScanFixture = undefined;
    try found.init(alloc, std.math.maxInt(usize));
    defer found.deinit(alloc);
    const at = EnvelopeScanFixture.quotas / 2 * build_checkpoint.work_quota + 5;
    @memcpy(found.reader.command_result.source.bytes.data[at..][0..tag.len], tag);
    try std.testing.expectEqual(@as(?usize, at), try found.cursor.findFrom(alloc, 0, tag));
    try std.testing.expectEqual(@as(usize, EnvelopeScanFixture.quotas / 2), found.probe.polls);
}

test "a pending key stops a Ctrl+O envelope scan within a window of its poll" {
    const alloc = std.testing.allocator;
    for ([_]usize{ 1, 2, EnvelopeScanFixture.quotas / 2 }) |pending_at_poll| {
        errdefer std.debug.print("pending at poll {d}\n", .{pending_at_poll});
        var fixture: EnvelopeScanFixture = undefined;
        try fixture.init(alloc, pending_at_poll);
        defer fixture.deinit(alloc);
        const before = test_cursor_find_steps;
        try std.testing.expectError(error.InputPending, fixture.cursor.findFrom(alloc, 0, EnvelopeScanFixture.tag));
        try std.testing.expectEqual(pending_at_poll, fixture.probe.polls);
        // A step reads one quota, less a tag's length, or up to a page's
        // end, so poll N comes in step N + 1 at most, plus one for each page
        // edge before it.
        const page_edges = pending_at_poll * build_checkpoint.work_quota / result_store.full_read_chunk_bytes;
        const steps = test_cursor_find_steps - before;
        errdefer std.debug.print("{d} steps\n", .{steps});
        try std.testing.expect(steps <= pending_at_poll + 1 + page_edges);
    }
}

test "a Ctrl+O envelope scan fails when a page ends before a tag fits and before the result's size" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "session", std.Io.File.Permissions.fromMode(0o700));
    var session_dir = try tmp.dir.openDir(io, "session", .{ .iterate = true, .follow_symlinks = false });
    defer session_dir.close(io);
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(alloc, session_dir, session_path, .writable, .{});
    defer capability.deinit();

    const page = result_store.full_read_chunk_bytes;
    const content = try alloc.alloc(u8, page + 1024);
    defer alloc.free(content);
    @memset(content, 'a');
    const handle = try result_store.storeLargeResultManaged(alloc, &capability, "short-page", "run_command", content);
    defer alloc.free(handle);
    var reader: StoredResultReader = .{ .command_result = try result_store.openReaderManaged(alloc, &capability, handle) };
    defer reader.deinit();
    try std.testing.expectEqual(content.len, reader.size());

    // Cut the file to one page after the reader took its size, so the page
    // read where the scan's last step starts holds fewer bytes than the tag.
    const path = try std.Io.Dir.path.join(alloc, &.{ "session", "tool-results", handle });
    defer alloc.free(path);
    var file = try tmp.dir.openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    try file.setLength(io, page);

    var cursor = PagedReaderCursor{ .reader = &reader, .checkpoint = null };
    defer cursor.deinit(alloc);
    try std.testing.expectError(error.UnexpectedEndOfResult, cursor.findFrom(alloc, 0, EnvelopeScanFixture.tag));
}

test "paged command result removes an envelope split across source pages" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const prefix = "exit_code=0\n<stdout>\n";
    const tail_marker = "PAGED_RESULT_TAIL";
    const body_len = result_store.full_read_chunk_bytes - 2 - prefix.len;
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(alloc);
    try result.appendSlice(alloc, prefix);
    try result.appendNTimes(alloc, 'x', body_len - tail_marker.len);
    try result.appendSlice(alloc, tail_marker);
    try result.appendSlice(alloc, "\n</stdout>\n");
    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "paged-command-result",
        "run_command",
        result.items,
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran command\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .result_handle = try alloc.dupe(u8, handle),
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);
    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &.{},
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const measurement = try measureProjection(alloc, &projection, &capability, 80);
    const head = try renderProjectionViewportSource(alloc, &projection, &capability, 80, 3, 0);
    defer alloc.free(head);
    const tail = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        3,
        measurement.total_rows -| 3,
    );
    defer alloc.free(tail);
    try std.testing.expect(std.mem.find(u8, head, "exit_code=0") == null);
    try std.testing.expect(std.mem.find(u8, head, "<stdout>") == null);
    // Literal rows break at the screen's width, so the marker can straddle
    // a wrap; joined back, the tail still ends with it.
    const joined = try std.mem.replaceOwned(u8, alloc, tail, "\n" ++ detail_indent, "");
    defer alloc.free(joined);
    try std.testing.expect(std.mem.find(u8, joined, tail_marker) != null);
    try std.testing.expect(std.mem.find(u8, tail, "</stdout>") == null);
}

test "resumed command detail pages its exact result handle without replay" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "resumed-command-result",
        "run_command",
        "exit_code=0\n<stdout>\nRESUMED_EXACT_RESULT\n</stdout>\n",
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran resumed command\n"),
            .class = .tool_status,
        } },
        .{ .raw_bytes = .{
            .id = 2,
            .created_at_ms = 0,
            .bytes = @constCast("│ compact resumed placeholder\n"),
            .class = .command_output,
        } },
    };
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{
        .entry_id = 2,
        .total_lines = 1,
    }};
    defer blocks[0].deinit(alloc);
    try blocks[0].source_entry_ids.append(alloc, 2);
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "run_command"),
        .result_handle = try alloc.dupe(u8, handle),
        .command_output_entry_id = 2,
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);
    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, &capability, 80, 10, 0);
    defer alloc.free(source);
    try std.testing.expect(std.mem.find(u8, source, "RESUMED_EXACT_RESULT") != null);
    try std.testing.expect(std.mem.find(u8, source, "compact resumed placeholder") == null);
    try std.testing.expect(std.mem.find(u8, source, "exit_code=0") == null);
    try std.testing.expect(std.mem.find(u8, source, "<stdout>") == null);
}

test "projection measurement continues across a stored segment boundary" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    // Envelope trimming leaves the stored segment ending mid-row.
    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "boundary-detail",
        "read_file",
        "<path>x</path>\n<content>\nALPHA\nBRAVO\n</content>",
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "before\n") });
    try projection.segments.append(alloc, .{ .stored_result = .{
        .handle = handle,
        .preview = null,
    } });
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "\nafter\n") });

    // before / ALPHA / BRAVO / after: the newline opening the final static
    // segment terminates BRAVO's row rather than counting as a row of its own.
    const measurement = try measureProjection(alloc, &projection, &capability, 80);
    try std.testing.expectEqual(@as(u32, 4), measurement.total_rows);

    const last_row = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        1,
        measurement.total_rows - 1,
    );
    defer alloc.free(last_row);
    try std.testing.expect(std.mem.find(u8, last_row, "after") != null);

    const past_end = try renderProjectionViewportSource(
        alloc,
        &projection,
        &capability,
        80,
        1,
        measurement.total_rows,
    );
    defer alloc.free(past_end);
    try std.testing.expectEqualStrings("", past_end);

    const saturated = try renderProjectionViewportSource(
        alloc,
        &projection,
        null,
        10,
        std.math.maxInt(u16),
        std.math.maxInt(u32),
    );
    defer alloc.free(saturated);
    try std.testing.expectEqualStrings("", saturated);
}

test "projection window applies the carriage return column reset measurement uses" {
    const alloc = std.testing.allocator;
    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "AAAAAAAAA\rBB\n") });

    const measurement = try measureProjection(alloc, &projection, null, 10);
    try std.testing.expectEqual(@as(u32, 1), measurement.total_rows);

    // The overwritten tail must not wrap onto a row past the measured document.
    const row = try renderProjectionViewportSource(alloc, &projection, null, 10, 1, 0);
    defer alloc.free(row);
    try std.testing.expect(std.mem.find(u8, row, "BB") != null);
}

test "projection window applies positional tab measurement and preserves bytes" {
    const alloc = std.testing.allocator;
    const text = "1234567\tXYZ\n";
    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, text) });

    const measurement = try measureProjection(alloc, &projection, null, 10);
    try std.testing.expectEqual(@as(u32, 2), measurement.total_rows);

    const full = try renderProjectionViewportSource(alloc, &projection, null, 10, 2, 0);
    defer alloc.free(full);
    try std.testing.expectEqualStrings(text, full);

    const wrapped_tail = try renderProjectionViewportSource(alloc, &projection, null, 10, 1, 1);
    defer alloc.free(wrapped_tail);
    try std.testing.expectEqualStrings("Z\n", wrapped_tail);
}

test "projection window handles scroll offsets at and past the document tail" {
    const alloc = std.testing.allocator;
    var projection = Projection{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    defer projection.deinit(alloc);
    try projection.segments.append(alloc, .{ .static = try alloc.dupe(u8, "one\ntwo\nthree\n") });

    const measurement = try measureProjection(alloc, &projection, null, 10);
    try std.testing.expectEqual(@as(u32, 3), measurement.total_rows);

    const tail = try renderProjectionViewportSource(alloc, &projection, null, 10, 5, 2);
    defer alloc.free(tail);
    try std.testing.expect(std.mem.find(u8, tail, "three") != null);
    try std.testing.expect(std.mem.find(u8, tail, "two") == null);

    const past_end = try renderProjectionViewportSource(
        alloc,
        &projection,
        null,
        10,
        5,
        measurement.total_rows + 100,
    );
    defer alloc.free(past_end);
    try std.testing.expectEqualStrings("", past_end);
}

pub fn buildProjection(
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    details: []const ToolDetailRecord,
    command_blocks: []const command_output_runtime.CommandOutputBlock,
    styles: transcript_blocks.Styles,
    cols: u16,
    anchor_entry_id: ?u32,
) !Projection {
    return buildProjectionWithDiffResolverInterruptible(
        alloc,
        entries,
        details,
        command_blocks,
        styles,
        cols,
        anchor_entry_id,
        null,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn buildProjectionWithResolver(
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    details: []const ToolDetailRecord,
    command_blocks: []const command_output_runtime.CommandOutputBlock,
    styles: transcript_blocks.Styles,
    cols: u16,
    anchor_entry_id: ?u32,
    full_diff_resolver: ?FullDiffResolver,
) !Projection {
    return buildProjectionWithDiffResolverInterruptible(
        alloc,
        entries,
        details,
        command_blocks,
        styles,
        cols,
        anchor_entry_id,
        full_diff_resolver,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

const LiveTail = struct {
    entries: []const transcript_blocks.TranscriptEntry = &.{},
    last_line: transcript_blocks.LastLine = .live,
};

/// Builds the projection and polls `checkpoint` as it goes, so the page
/// worker's build stops at its next checkpoint once its page is no longer
/// wanted (R2.1).
pub fn buildProjectionWithDiffResolverInterruptible(
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    details: []const ToolDetailRecord,
    command_blocks: []const command_output_runtime.CommandOutputBlock,
    styles: transcript_blocks.Styles,
    cols: u16,
    anchor_entry_id: ?u32,
    full_diff_resolver: ?FullDiffResolver,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    return buildProjectionWithDiffResolverAndTailInterruptible(
        alloc,
        entries,
        details,
        command_blocks,
        styles,
        cols,
        anchor_entry_id,
        full_diff_resolver,
        .{},
        checkpoint,
    );
}

pub fn buildProjectionWithDiffResolverAndTailInterruptible(
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    details: []const ToolDetailRecord,
    command_blocks: []const command_output_runtime.CommandOutputBlock,
    styles: transcript_blocks.Styles,
    cols: u16,
    anchor_entry_id: ?u32,
    full_diff_resolver: ?FullDiffResolver,
    tail: LiveTail,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    var group_projection = try tool_group_projection.buildExpandedStyledInterruptible(
        alloc,
        entries,
        details,
        cols,
        checkpoint,
    );
    defer group_projection.deinit(alloc);
    return buildProjectionWithEntryActionsAndTailInterruptible(
        alloc,
        entries,
        details,
        command_blocks,
        styles,
        cols,
        anchor_entry_id,
        full_diff_resolver,
        group_projection.entry_actions.items,
        tail,
        checkpoint,
    );
}

fn buildProjectionWithEntryActionsInterruptible(
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    details: []const ToolDetailRecord,
    command_blocks: []const command_output_runtime.CommandOutputBlock,
    styles: transcript_blocks.Styles,
    cols: u16,
    anchor_entry_id: ?u32,
    full_diff_resolver: ?FullDiffResolver,
    entry_actions: []const transcript_blocks.EntryRenderAction,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    return buildProjectionWithEntryActionsAndTailInterruptible(
        alloc,
        entries,
        details,
        command_blocks,
        styles,
        cols,
        anchor_entry_id,
        full_diff_resolver,
        entry_actions,
        .{},
        checkpoint,
    );
}

const StepOrderedEntries = struct {
    entries: []const transcript_blocks.TranscriptEntry,
    entry_actions: []const transcript_blocks.EntryRenderAction,
    owned_entries: ?[]transcript_blocks.TranscriptEntry = null,
    owned_actions: ?[]transcript_blocks.EntryRenderAction = null,

    fn deinit(self: *StepOrderedEntries, alloc: Allocator) void {
        if (self.owned_entries) |slice| alloc.free(slice);
        if (self.owned_actions) |slice| alloc.free(slice);
        self.* = undefined;
    }
};

fn isToolStatusEntry(entry: transcript_blocks.TranscriptEntry) bool {
    return switch (entry) {
        .raw_bytes => |raw| raw.class == .tool_status,
        else => false,
    };
}

/// Orders `.tool_status` entries sharing a `step_order.step_id` by ascending
/// `ordinal` so non-provisional calls (such as unknown tools appended after
/// provisional sibling rows) render in model call order in Ctrl+O, matching
/// compact view and session resume (UI-5.4, UI-4.2). Zero-copy fast path when
/// every step is already in order.
fn orderEntriesByStepOrder(
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    entry_actions: []const transcript_blocks.EntryRenderAction,
    details: []const ToolDetailRecord,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !StepOrderedEntries {
    var order_by_entry: std.AutoHashMapUnmanaged(u32, types.ToolStepOrder) = .empty;
    defer order_by_entry.deinit(alloc);
    for (details) |detail| {
        try build_checkpoint.tick(checkpoint);
        if (detail.step_order) |order| {
            try order_by_entry.put(alloc, detail.entry_id, order);
        }
    }
    if (order_by_entry.count() == 0) {
        return .{ .entries = entries, .entry_actions = entry_actions };
    }

    var max_ordinal_by_step: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer max_ordinal_by_step.deinit(alloc);
    var needs_reorder = false;
    for (entries) |entry| {
        try build_checkpoint.tick(checkpoint);
        if (!isToolStatusEntry(entry)) continue;
        const order = order_by_entry.get(entry.id()) orelse continue;
        const gop = try max_ordinal_by_step.getOrPut(alloc, order.step_id);
        if (!gop.found_existing) {
            gop.value_ptr.* = order.ordinal;
        } else if (order.ordinal < gop.value_ptr.*) {
            needs_reorder = true;
            break;
        } else {
            gop.value_ptr.* = order.ordinal;
        }
    }
    if (!needs_reorder) {
        return .{ .entries = entries, .entry_actions = entry_actions };
    }

    const owned_entries = try alloc.dupe(transcript_blocks.TranscriptEntry, entries);
    errdefer alloc.free(owned_entries);
    const owned_actions = try alloc.dupe(transcript_blocks.EntryRenderAction, entry_actions);
    errdefer alloc.free(owned_actions);

    var i: usize = 0;
    while (i < owned_entries.len) : (i += 1) {
        try build_checkpoint.tick(checkpoint);
        const entry = owned_entries[i];
        if (!isToolStatusEntry(entry)) continue;
        const order = order_by_entry.get(entry.id()) orelse continue;
        var target: ?usize = null;
        var j: usize = 0;
        while (j < i) : (j += 1) {
            const earlier = owned_entries[j];
            if (!isToolStatusEntry(earlier)) continue;
            const earlier_order = order_by_entry.get(earlier.id()) orelse continue;
            if (earlier_order.step_id == order.step_id and earlier_order.ordinal > order.ordinal) {
                target = j;
                break;
            }
        }
        if (target) |dest| {
            const moved_entry = owned_entries[i];
            const moved_action = owned_actions[i];
            @memmove(owned_entries[dest + 1 .. i + 1], owned_entries[dest..i]);
            @memmove(owned_actions[dest + 1 .. i + 1], owned_actions[dest..i]);
            owned_entries[dest] = moved_entry;
            owned_actions[dest] = moved_action;
        }
    }

    return .{
        .entries = owned_entries,
        .entry_actions = owned_actions,
        .owned_entries = owned_entries,
        .owned_actions = owned_actions,
    };
}

pub fn buildProjectionWithEntryActionsAndTailInterruptible(
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    details: []const ToolDetailRecord,
    command_blocks: []const command_output_runtime.CommandOutputBlock,
    styles: transcript_blocks.Styles,
    cols: u16,
    anchor_entry_id: ?u32,
    full_diff_resolver: ?FullDiffResolver,
    entry_actions: []const transcript_blocks.EntryRenderAction,
    tail: LiveTail,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    std.debug.assert(entry_actions.len == entries.len);
    var ordered = try orderEntriesByStepOrder(alloc, entries, entry_actions, details, checkpoint);
    defer ordered.deinit(alloc);
    var builder = ProjectionBuilder.init(alloc, styles, cols);
    errdefer builder.deinit();
    var source_index = try ProjectionSourceIndex.build(
        alloc,
        ordered.entries,
        details,
        command_blocks,
        full_diff_resolver,
        checkpoint,
    );
    defer source_index.deinit(alloc);
    const emitted_command_blocks = try alloc.alloc(bool, command_blocks.len);
    defer alloc.free(emitted_command_blocks);
    @memset(emitted_command_blocks, false);

    var context = ProjectionComposeContext{
        .alloc = alloc,
        .builder = &builder,
        .entries = ordered.entries,
        .source_index = &source_index,
        .entry_actions = ordered.entry_actions,
        .anchor_entry_id = anchor_entry_id,
        .emitted_command_blocks = emitted_command_blocks,
        .full_diff_resolver = full_diff_resolver,
        .cols = cols,
        .checkpoint = checkpoint,
    };
    const sink = transcript_blocks.FullPresentationSink{
        .context = &context,
        .skip_entry = ProjectionComposeContext.skipEntry,
        .override_kind = ProjectionComposeContext.overrideKind,
        .append_override = ProjectionComposeContext.appendOverride,
        .before_entry = ProjectionComposeContext.beforeEntry,
        .append_detail = ProjectionComposeContext.appendDetail,
        .attaches_below = ProjectionComposeContext.attachesBelow,
    };
    try transcript_blocks.renderEntriesWithTailForFullPresentationInterruptible(
        alloc,
        ordered.entries,
        tail.entries,
        tail.last_line,
        cols,
        builder.styles(),
        &sink,
        builder.staticOut(),
        checkpoint,
    );
    return builder.finish();
}

/// Counts the visual document without materializing stored sidecars. A valid
/// handle is scanned in fixed-size raw pages through the terminal-safe encoder.
fn measureProjection(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
) !ProjectionMeasurement {
    return measureProjectionInterruptible(alloc, projection, capability, cols, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn measureProjectionForPageCache(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
) !ProjectionMeasurement {
    return measureProjectionForPageCacheWithBookmark(alloc, projection, capability, cols, null);
}

fn measureProjectionForPageCacheWithBookmark(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
    priority_bookmark: ?transcript_presentation.CommandLineBookmark,
) !ProjectionMeasurement {
    return measureProjectionForPageCacheInterruptible(
        alloc,
        projection,
        capability,
        cols,
        null,
        priority_bookmark,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn measureProjectionInterruptible(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
) !ProjectionMeasurement {
    return measureProjectionWithOptionsInterruptible(
        alloc,
        projection,
        capability,
        cols,
        checkpoint,
        null,
        null,
    );
}

pub fn measureProjectionForPageCacheInterruptible(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
    priority_bookmark: ?transcript_presentation.CommandLineBookmark,
) !ProjectionMeasurement {
    return measureProjectionWithOptionsInterruptible(
        alloc,
        projection,
        capability,
        cols,
        checkpoint,
        alloc,
        priority_bookmark,
    );
}

fn measureProjectionWithOptionsInterruptible(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
    command_line_alloc: ?Allocator,
    priority_bookmark: ?transcript_presentation.CommandLineBookmark,
) !ProjectionMeasurement {
    const cache_matches_command_lines = command_line_alloc == null or
        (projection.measured_command_lines and
            std.meta.eql(projection.measured_priority_bookmark, priority_bookmark));
    if (projection.measurement_cols == cols and cache_matches_command_lines) return .{
        .total_rows = projection.measured_total_rows,
        .anchor_row = projection.measured_anchor_row,
        .item_rows = projection.measured_item_rows.items,
    };
    while (true) {
        var item_rows: std.ArrayList(transcript_presentation.ItemRow) = .empty;
        defer item_rows.deinit(alloc);
        var segment_checkpoints: std.ArrayList(ProjectionCheckpoint) = .empty;
        defer segment_checkpoints.deinit(alloc);
        const capture_item_rows = command_line_alloc != null or
            projection.measured_item_rows.capacity >= projection.item_boundaries.items.len;
        const capture_segment_checkpoints = projection.measured_segment_checkpoints.capacity >=
            projection.segments.items.len;
        if (capture_item_rows) {
            try item_rows.ensureTotalCapacity(
                alloc,
                projection.item_boundaries.items.len,
            );
        }
        if (capture_segment_checkpoints) {
            try segment_checkpoints.ensureTotalCapacity(
                alloc,
                projection.segments.items.len,
            );
        }

        var walker = ProjectionRowWalker.initMeasure(cols, checkpoint);
        if (capture_item_rows and command_line_alloc != null) {
            walker.item_rows = &item_rows;
            walker.item_rows_alloc = alloc;
            walker.priority_bookmark = priority_bookmark;
        }
        const anchor_row = walkProjectionSegments(
            alloc,
            projection,
            capability,
            &walker,
            0,
            0,
            if (capture_item_rows) &item_rows else null,
            if (capture_segment_checkpoints) &segment_checkpoints else null,
        ) catch |err| switch (err) {
            error.StoredSegmentDegraded => continue,
            else => |other| return other,
        };
        if (command_line_alloc) |grow_alloc| {
            try projection.measured_item_rows.ensureTotalCapacity(grow_alloc, item_rows.items.len);
        }
        projection.measured_item_rows.items.len = 0;
        projection.measured_item_rows.appendSliceAssumeCapacity(item_rows.items);
        projection.measured_segment_checkpoints.items.len = 0;
        projection.measured_segment_checkpoints.appendSliceAssumeCapacity(
            segment_checkpoints.items,
        );
        projection.measured_total_rows = walker.totalRows();
        projection.measured_anchor_row = anchor_row;
        projection.measurement_cols = cols;
        projection.measured_command_lines = command_line_alloc != null;
        projection.measured_priority_bookmark = if (command_line_alloc != null) priority_bookmark else null;
        return .{
            .total_rows = projection.measured_total_rows,
            .anchor_row = projection.measured_anchor_row,
            .item_rows = projection.measured_item_rows.items,
        };
    }
}

fn walkProjectionSegments(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    walker: *ProjectionRowWalker,
    start_segment_index: usize,
    start_item_index: usize,
    item_rows: ?*std.ArrayList(transcript_presentation.ItemRow),
    segment_checkpoints: ?*std.ArrayList(ProjectionCheckpoint),
) !?u32 {
    var anchor_row: ?u32 = null;
    var boundary_index = start_item_index;
    for (projection.segments.items[start_segment_index..], start_segment_index..) |*segment, index| {
        if (segment_checkpoints) |captured| {
            captured.appendAssumeCapacity(walker.checkpoint());
        }
        while (boundary_index < projection.item_boundaries.items.len and
            projection.item_boundaries.items[boundary_index].segment_index == index)
        {
            const boundary = projection.item_boundaries.items[boundary_index];
            if (item_rows) |captured| try captured.append(alloc, .{
                .entry_id = boundary.entry_id,
                .row = walker.totalRows(),
                .command_line = boundary.command_line,
            });
            boundary_index += 1;
        }
        if (projection.anchor_segment_index) |anchor_index| {
            if (anchor_index == index) anchor_row = walker.totalRows();
        }
        const keep_scanning = switch (segment.*) {
            .static => |bytes| try walker.append(bytes),
            .stored_result => |*stored| if (stored.unavailable)
                try appendStoredResultFallback(alloc, walker, projection.styles, stored.*)
            else
                appendStoredResultContent(alloc, walker, capability, projection.styles, stored.*) catch |err| {
                    if (err == error.InputPending) return err;
                    // Rows walked so far are stale once the segment degrades.
                    _ = degradeStoredResult(stored, err);
                    projection.invalidateMeasurement();
                    return error.StoredSegmentDegraded;
                },
        };
        if (!keep_scanning) break;
    }
    if (item_rows) |captured| while (boundary_index < projection.item_boundaries.items.len) : (boundary_index += 1) {
        const boundary = projection.item_boundaries.items[boundary_index];
        try captured.append(alloc, .{
            .entry_id = boundary.entry_id,
            .row = walker.totalRows(),
            .command_line = boundary.command_line,
        });
    };
    if (projection.anchor_segment_index) |anchor_index| {
        if (anchor_index == projection.segments.items.len) anchor_row = walker.totalRows();
    }
    return anchor_row;
}

/// The steps the Ctrl+O rows take: one for each character, escape sequence,
/// or run of tabs they read, and one for each tab that moves to a stop, for
/// the test that a run of tabs at the row's end takes one step.
threadlocal var test_walker_steps: usize = 0;

/// Single row-geometry walk (wrap rules of `visualRowsForLine`) behind both
/// measurement and window extraction, so scroll bounds cannot disagree with
/// the rows the window yields. A window captures rows [start_row, end_row).
const ProjectionRowWalker = struct {
    const max_measured_command_line_rows: usize = 65_536;
    const max_measured_command_line_rows_per_owner: usize = 16_384;
    const max_measured_non_priority_command_line_rows: usize = 32_768;

    cols: u16,
    row: u32 = 0,
    col: u16 = 1,
    row_has_bytes: bool = false,
    /// The last piece of the text ended with a character the row drew as
    /// `?`, and its marks or tabs, so the zero-width marks that start the
    /// next piece, after any tabs, are that character's, and go with it, as
    /// in one piece.
    drops_marks: bool = false,
    /// The tabs after such a `?` that a mark in the next piece can still
    /// follow. They go with that mark, as in one piece, or draw as tabs once
    /// something else comes. Held at a text's end, they draw nothing: the
    /// `?` filled its one-column row.
    held_tabs: usize = 0,
    window: ?Window = null,
    build_checkpoint: ?*BuildCheckpoint = null,
    max_output_bytes: usize = std.math.maxInt(usize),
    item_rows: ?*std.ArrayList(transcript_presentation.ItemRow) = null,
    item_rows_alloc: ?Allocator = null,
    priority_bookmark: ?transcript_presentation.CommandLineBookmark = null,
    command_line_rows_captured: usize = 0,
    non_priority_rows_captured: usize = 0,
    current_owner_entry_id: ?u32 = null,
    current_owner_rows: usize = 0,
    owner_cap_logged: bool = false,
    non_priority_cap_logged: bool = false,
    total_cap_logged: bool = false,

    const Window = struct {
        writer: std.Io.Writer.Allocating,
        start_row: u32,
        end_row: u32,
    };

    fn initMeasure(cols: u16, build_checkpoint_ptr: ?*BuildCheckpoint) ProjectionRowWalker {
        return .{ .cols = @max(cols, 1), .build_checkpoint = build_checkpoint_ptr };
    }

    fn initWindow(
        alloc: Allocator,
        cols: u16,
        start_row: u32,
        visible_rows: u16,
        build_checkpoint_ptr: ?*BuildCheckpoint,
    ) ProjectionRowWalker {
        return initWindowAt(alloc, cols, start_row, visible_rows, .{
            .row = 0,
            .col = 1,
            .row_has_bytes = false,
        }, build_checkpoint_ptr);
    }

    fn initWindowAt(
        alloc: Allocator,
        cols: u16,
        start_row: u32,
        visible_rows: u32,
        start_checkpoint: ProjectionCheckpoint,
        build_checkpoint_ptr: ?*BuildCheckpoint,
    ) ProjectionRowWalker {
        return .{
            .cols = @max(cols, 1),
            .row = start_checkpoint.row,
            .col = start_checkpoint.col,
            .row_has_bytes = start_checkpoint.row_has_bytes,
            .build_checkpoint = build_checkpoint_ptr,
            .window = .{
                .writer = .init(alloc),
                .start_row = start_row,
                .end_row = start_row +| visible_rows,
            },
        };
    }

    fn checkpoint(self: *const ProjectionRowWalker) ProjectionCheckpoint {
        return .{
            .row = self.row,
            .col = self.col,
            .row_has_bytes = self.row_has_bytes,
        };
    }

    fn deinit(self: *ProjectionRowWalker) void {
        if (self.window) |*window| window.writer.deinit();
        self.* = undefined;
    }

    /// Rows the walked content occupies so far; a final partial row counts.
    fn totalRows(self: *const ProjectionRowWalker) u32 {
        return self.row +| @intFromBool(self.row_has_bytes);
    }

    fn recordCommandLine(
        self: *ProjectionRowWalker,
        owner_entry_id: ?u32,
        record_ordinal: usize,
    ) !void {
        const alloc = self.item_rows_alloc orelse return;
        const item_rows = self.item_rows orelse return;
        const owner = owner_entry_id orelse return;
        if (record_ordinal > std.math.maxInt(u32)) return;

        if (self.current_owner_entry_id != owner) {
            self.current_owner_entry_id = owner;
            self.current_owner_rows = 0;
            self.owner_cap_logged = false;
        }

        const priority_target = if (self.priority_bookmark) |bookmark|
            if (bookmark.owner_entry_id == owner) bookmark.record_ordinal else null
        else
            null;
        const is_priority_owner = priority_target != null;
        const is_exact_priority_target = if (priority_target) |target_ordinal|
            record_ordinal == target_ordinal
        else
            false;

        if (!is_priority_owner) {
            if (self.priority_bookmark != null and
                self.non_priority_rows_captured >= max_measured_non_priority_command_line_rows)
            {
                if (!self.non_priority_cap_logged) {
                    self.non_priority_cap_logged = true;
                    debug_trace.logf(
                        "full_transcript_cache",
                        "command_line_bookmarks_dropped owner={d} captured={d} reason=reserved_for_bookmarked_owner",
                        .{ owner, self.command_line_rows_captured },
                    );
                }
                return;
            }
            if (self.current_owner_rows >= max_measured_command_line_rows_per_owner) {
                if (!self.owner_cap_logged) {
                    self.owner_cap_logged = true;
                    debug_trace.logf(
                        "full_transcript_cache",
                        "command_line_bookmarks_dropped owner={d} captured={d} reason=per_owner_cap",
                        .{ owner, self.current_owner_rows },
                    );
                }
                return;
            }
        }

        const total_limit = if (self.priority_bookmark != null and !is_exact_priority_target)
            max_measured_command_line_rows - 1
        else
            max_measured_command_line_rows;
        if (self.command_line_rows_captured >= total_limit) {
            if (!self.total_cap_logged) {
                self.total_cap_logged = true;
                debug_trace.logf(
                    "full_transcript_cache",
                    "command_line_bookmarks_dropped owner={d} captured={d} reason=total_cap",
                    .{ owner, self.command_line_rows_captured },
                );
            }
            return;
        }

        try item_rows.append(alloc, .{
            .entry_id = owner,
            .row = self.totalRows(),
            .command_line = .{
                .owner_entry_id = owner,
                .record_ordinal = @intCast(record_ordinal),
            },
        });
        self.command_line_rows_captured += 1;
        self.current_owner_rows += 1;
        if (!is_priority_owner) self.non_priority_rows_captured += 1;
    }

    fn windowFilled(self: *const ProjectionRowWalker) bool {
        const window = self.window orelse return false;
        return self.row >= window.end_row;
    }

    fn emit(self: *ProjectionRowWalker, bytes: []const u8) !void {
        if (try self.windowWriter(bytes.len)) |writer| try writer.writeAll(bytes);
    }

    /// The writer of the armed window when the current row is in it and
    /// `len` more bytes fit there; null in a measure, or when the row is
    /// above the window.
    fn windowWriter(self: *ProjectionRowWalker, len: usize) !?*std.Io.Writer {
        const window = if (self.window) |*armed| armed else return null;
        if (self.row < window.start_row) return null;
        if (len > self.max_output_bytes -| window.writer.written().len) {
            return error.PreparedWindowTooLarge;
        }
        return &window.writer.writer;
    }

    /// Returns false once the armed window is fully captured.
    fn append(self: *ProjectionRowWalker, bytes: []const u8) !bool {
        return self.appendWithSoftWrapPrefix(bytes, "");
    }

    /// Appends `bytes` as a text of its own. Returns false once the armed
    /// window is fully captured.
    fn appendWithSoftWrapPrefix(
        self: *ProjectionRowWalker,
        bytes: []const u8,
        soft_wrap_prefix: []const u8,
    ) !bool {
        self.beginText();
        return self.appendTextPiece(bytes, soft_wrap_prefix);
    }

    /// Starts a text that comes in pieces (`appendTextPiece`).
    fn beginText(self: *ProjectionRowWalker) void {
        self.drops_marks = false;
        self.held_tabs = 0;
    }

    /// Writes `count` tabs, each of which moves to the next stop. At a full
    /// row a tab stays on the row's last column, where the next character
    /// draws, as fx's terminal engine and xterm draw it, and so does each tab
    /// after it, so the walker writes the rest of the run at once.
    fn appendTabs(self: *ProjectionRowWalker, count: usize) !void {
        if (count == 0) return;
        var left = count;
        while (left > 0 and self.col < self.cols) : (left -= 1) {
            if (builtin.is_test) test_walker_steps += 1;
            try self.emit("\t");
            self.col = display_width.nextTabStopColumn(self.col, self.cols);
        }
        if (left > 0) {
            if (try self.windowWriter(left)) |writer| try writer.splatByteAll('\t', left);
            self.col = self.cols;
        }
        self.row_has_bytes = true;
    }

    /// Appends `bytes`, the next piece of the text the walker is in, cut
    /// between two characters. Returns false once the armed window is fully
    /// captured.
    fn appendTextPiece(
        self: *ProjectionRowWalker,
        bytes: []const u8,
        soft_wrap_prefix: []const u8,
    ) !bool {
        var index: usize = 0;
        if (self.drops_marks) {
            index = display_width.marksRunEnd(bytes, 0);
            // A mark at this piece's start follows the held tabs, so they go
            // with it.
            if (index > 0) self.held_tabs = 0;
            // The marks go on into the next piece only when they, and the
            // tabs that a mark can still follow, fill this one.
            self.drops_marks = display_width.marksRunGoesOn(bytes, index);
            // The bytes of the marks it drops count as work, so a page of them
            // still polls for input (R2.1).
            try build_checkpoint.consume(self.build_checkpoint, index);
        }
        if (self.drops_marks) {
            try self.holdTabs(bytes.len - index);
            return !self.windowFilled();
        }
        // What comes now is no mark of the `?`, so the tabs held for one
        // draw as tabs.
        if (self.windowFilled()) return false;
        try self.appendTabs(self.held_tabs);
        self.held_tabs = 0;
        while (index < bytes.len) {
            if (builtin.is_test) test_walker_steps += 1;
            try build_checkpoint.tick(self.build_checkpoint);
            if (self.windowFilled()) return false;
            const ch = bytes[index];
            if (ch == 0x1b) {
                const end = display_width.ansiSequenceEnd(bytes, index);
                // The tick counted the escape's first byte, and the rest
                // count too, so a long link still polls for input (R2.1).
                try build_checkpoint.consume(self.build_checkpoint, end -| (index + 1));
                try self.emit(bytes[index..end]);
                self.row_has_bytes = true;
                index = end;
                continue;
            }
            if (ch == '\n') {
                try self.emit(bytes[index .. index + 1]);
                self.row +|= 1;
                self.col = 1;
                self.row_has_bytes = false;
                index += 1;
                continue;
            }
            if (ch == '\r') {
                try self.emit(bytes[index .. index + 1]);
                self.col = 1;
                self.row_has_bytes = true;
                index += 1;
                continue;
            }
            if (ch == '\t') {
                // The run goes in one step. The tick counted its first tab,
                // and the rest count too (R2.1).
                const run_end = std.mem.findNonePos(u8, bytes, index, "\t") orelse bytes.len;
                try build_checkpoint.consume(self.build_checkpoint, run_end - index - 1);
                try self.appendTabs(run_end - index);
                index = run_end;
                continue;
            }
            if (ch < 32) {
                try self.emit(bytes[index .. index + 1]);
                self.row_has_bytes = true;
                index += 1;
                continue;
            }
            // A character wider than the row draws as `?`, which the
            // terminal holds where the row count puts it.
            const unit = display_width.displayUnitAt(bytes, index);
            const drawn = transcript_blocks.unitOnRow(bytes, index, unit, self.cols);
            // A `?` takes its marks with it in one step, so their bytes count
            // as work, as each mark that draws counts one.
            if (drawn.replaced) try build_checkpoint.consume(self.build_checkpoint, drawn.end - index - unit.byte_len);
            const width = drawn.cell_width;
            if (width > 0 and display_width.shouldWrapAt(self.col, @intCast(width), self.cols)) {
                self.row +|= 1;
                self.col = 1;
                self.row_has_bytes = false;
                if (self.windowFilled()) return false;
                const prefix_width = display_width.visibleWidthIgnoringAnsi(soft_wrap_prefix);
                if (prefix_width > 0 and
                    prefix_width + width <= self.cols)
                {
                    try self.emit(soft_wrap_prefix);
                    self.col = 1 + @as(u16, @intCast(prefix_width));
                    self.row_has_bytes = true;
                }
            }
            try self.emit(drawn.bytes);
            self.row_has_bytes = true;
            if (width > 0) self.col +|= @intCast(width);
            index = drawn.end;
            self.drops_marks = drawn.replaced and display_width.marksRunGoesOn(bytes, drawn.end);
            if (self.drops_marks) {
                try self.holdTabs(bytes.len - index);
                break;
            }
        }
        return !self.windowFilled();
    }

    /// Holds the `count` tabs that end a piece after a `?`, until the next
    /// piece shows whether a mark follows them. Their bytes count as work,
    /// so a page of them still polls for input (R2.1).
    fn holdTabs(self: *ProjectionRowWalker, count: usize) !void {
        self.held_tabs += count;
        try build_checkpoint.consume(self.build_checkpoint, count);
    }

    fn toOwnedSlice(self: *ProjectionRowWalker) ![]u8 {
        return self.window.?.writer.toOwnedSlice();
    }
};

const StoredResultRange = struct {
    start: usize,
    end: usize,
};

const CommandBodyRange = struct {
    stream: command_output_content.Stream,
    start: usize,
    end: usize,
};

/// How many steps `PagedReaderCursor.findFrom` took in tests, so a test can
/// pin that it reads a window at a time, not a byte, without reading a clock
/// (`RULES.md` R7.3).
threadlocal var test_cursor_find_steps: usize = 0;

const PagedReaderCursor = struct {
    reader: *StoredResultReader,
    checkpoint: ?*BuildCheckpoint,
    page: ?[]u8 = null,
    page_start: usize = 0,

    fn deinit(self: *PagedReaderCursor, alloc: Allocator) void {
        if (self.page) |page| alloc.free(page);
        self.* = undefined;
    }

    fn byteAt(self: *PagedReaderCursor, alloc: Allocator, offset: usize) !u8 {
        if (offset >= self.reader.size()) return error.UnexpectedEndOfResult;
        try self.ensurePage(alloc, offset);
        return self.page.?[offset - self.page_start];
    }

    fn startsWithAt(
        self: *PagedReaderCursor,
        alloc: Allocator,
        offset: usize,
        expected: []const u8,
    ) !bool {
        const end = std.math.add(usize, offset, expected.len) catch return false;
        if (end > self.reader.size()) return false;
        for (expected, 0..) |byte, index| {
            if (try self.byteAt(alloc, offset + index) != byte) return false;
        }
        return true;
    }

    /// The offset of the first `needle` at or after `start`, or null. Each
    /// step looks through a window of at most `build_checkpoint.work_quota`
    /// bytes of the page, and the bytes it steps over count as work, so a
    /// pending key stops it (R2.1). A needle can start in a window's last
    /// bytes and end past it, so the next step starts there, in a page that
    /// holds the whole needle.
    fn findFrom(
        self: *PagedReaderCursor,
        alloc: Allocator,
        start: usize,
        needle: []const u8,
    ) !?usize {
        if (needle.len == 0) return start;
        const size = self.reader.size();
        const window_bytes = @max(build_checkpoint.work_quota, needle.len);
        var offset = start;
        while (offset < size) {
            if (builtin.is_test) test_cursor_find_steps += 1;
            try self.ensurePage(alloc, offset);
            const page_end = self.page_start + self.page.?.len;
            if (page_end - offset < needle.len and page_end < size) try self.loadPage(alloc, offset);
            const page = self.page.?;
            const local = offset - self.page_start;
            const window = page[local..@min(page.len, local + window_bytes)];
            if (std.mem.find(u8, window, needle)) |found| {
                try build_checkpoint.consume(self.checkpoint, found + 1);
                return offset + found;
            }
            if (offset + window.len == size) {
                try build_checkpoint.consume(self.checkpoint, window.len);
                return null;
            }
            // Only a page cut short by the reader ends before the needle fits.
            if (window.len < needle.len) return error.UnexpectedEndOfResult;
            const next = offset + window.len - (needle.len - 1);
            try build_checkpoint.consume(self.checkpoint, next - offset);
            offset = next;
        }
        return null;
    }

    fn ensurePage(self: *PagedReaderCursor, alloc: Allocator, offset: usize) !void {
        if (self.page) |page| {
            if (offset >= self.page_start and offset < self.page_start + page.len) return;
        }
        try self.loadPage(alloc, offset);
    }

    /// Reads the page that starts at `offset`, in place of the one it holds.
    fn loadPage(self: *PagedReaderCursor, alloc: Allocator, offset: usize) !void {
        if (self.page) |page| {
            alloc.free(page);
            self.page = null;
        }
        self.page_start = offset;
        const page = try self.reader.readPage(
            alloc,
            offset,
            @min(result_store.full_read_chunk_bytes, self.reader.size() - offset),
        );
        if (page.len == 0) {
            alloc.free(page);
            return error.UnexpectedEndOfResult;
        }
        self.page = page;
    }
};

const CommandBodyRanges = struct {
    items: [2]CommandBodyRange = undefined,
    len: usize = 0,

    fn append(self: *CommandBodyRanges, range: CommandBodyRange) void {
        std.debug.assert(self.len < self.items.len);
        self.items[self.len] = range;
        self.len += 1;
    }
};

/// How many times `commandResultBodyRanges` scanned a stored result in tests,
/// so a test can pin that one Ctrl+O pass scans it once.
threadlocal var test_command_body_scans: usize = 0;

fn commandResultBodyRanges(
    alloc: Allocator,
    reader: *StoredResultReader,
    checkpoint: ?*BuildCheckpoint,
) !CommandBodyRanges {
    if (builtin.is_test) test_command_body_scans += 1;
    var cursor = PagedReaderCursor{ .reader = reader, .checkpoint = checkpoint };
    defer cursor.deinit(alloc);

    const status_end = try cursor.findFrom(alloc, 0, "\n") orelse
        return error.InvalidCommandResultEnvelope;
    if (!try validForegroundStatusRange(alloc, &cursor, status_end)) {
        return error.InvalidCommandResultEnvelope;
    }
    var offset = status_end + 1;
    if (try cursor.startsWithAt(alloc, offset, "(no output)\n")) {
        if (offset + "(no output)\n".len != reader.size()) {
            return error.InvalidCommandResultEnvelope;
        }
        return .{};
    }

    var ranges = CommandBodyRanges{};
    for ([_]command_output_content.Stream{ .stdout, .stderr }) |stream| {
        const label = @tagName(stream);
        var open_buffer: [16]u8 = undefined;
        const open = std.mem.print(&open_buffer, "<{s}>\n", .{label}) catch
            unreachable;
        if (!try cursor.startsWithAt(alloc, offset, open)) continue;
        const body_start = offset + open.len;

        var close_buffer: [20]u8 = undefined;
        const close = std.mem.print(&close_buffer, "\n</{s}>\n", .{label}) catch
            unreachable;
        const close_start = try cursor.findFrom(alloc, body_start, close) orelse
            return error.InvalidCommandResultEnvelope;
        ranges.append(.{
            .stream = stream,
            .start = body_start,
            .end = close_start,
        });
        offset = close_start + close.len;
    }
    if (ranges.len == 0 or offset != reader.size()) {
        return error.InvalidCommandResultEnvelope;
    }
    return ranges;
}

fn validForegroundStatusRange(
    alloc: Allocator,
    cursor: *PagedReaderCursor,
    status_end: usize,
) !bool {
    if (status_end > 64) return false;
    var status_buffer: [64]u8 = undefined;
    for (0..status_end) |index| {
        status_buffer[index] = try cursor.byteAt(alloc, index);
    }
    return command_output_content.validForegroundStatus(status_buffer[0..status_end]);
}

const CommandFrame = struct {
    stream: command_output_content.Stream,
    payload: []u8,
};

const RangedCommandFrameReader = struct {
    reader: StoredResultReader,
    ranges: CommandBodyRanges,
    range_index: usize = 0,
    offset: usize = 0,

    fn deinit(self: *RangedCommandFrameReader) void {
        self.reader.deinit();
        self.* = undefined;
    }

    fn next(self: *RangedCommandFrameReader, alloc: Allocator) !?CommandFrame {
        while (self.range_index < self.ranges.len) {
            const range = self.ranges.items[self.range_index];
            if (self.offset == 0) self.offset = range.start;
            if (self.offset >= range.end) {
                self.range_index += 1;
                self.offset = 0;
                continue;
            }
            const page = try self.reader.readPage(
                alloc,
                self.offset,
                @min(result_store.full_read_chunk_bytes, range.end - self.offset),
            );
            errdefer alloc.free(page);
            if (page.len == 0) return error.UnexpectedEndOfResult;
            self.offset += page.len;
            return .{ .stream = range.stream, .payload = page };
        }
        return null;
    }
};

const CommandFrameReader = union(enum) {
    replay: command_replay_store.Reader,
    ranged: RangedCommandFrameReader,

    /// Opens `stored`. A command result's bodies come from `known_ranges`
    /// when a reader of the same result found them already (`bodyRanges`),
    /// since the scan reads the whole result, and from a scan of
    /// its own otherwise.
    fn init(
        alloc: Allocator,
        capability: ?*session_child_store.SessionChildCapability,
        stored: StoredResult,
        known_ranges: ?CommandBodyRanges,
        checkpoint: ?*BuildCheckpoint,
    ) !CommandFrameReader {
        var source: CommandFrameReader = undefined;
        try initInto(&source, alloc, capability, stored, known_ranges, checkpoint);
        return source;
    }

    /// The bodies the open found in a command result or an artifact, for the
    /// next reader of the same stored result. Null for a replay.
    fn bodyRanges(self: *const CommandFrameReader) ?CommandBodyRanges {
        return switch (self.*) {
            .replay => null,
            .ranged => |reader| reader.ranges,
        };
    }

    // noinline keeps the comptime-known error returns behind a call
    // boundary; inlined into a `!CommandFrameReader` result location they
    // each materialize a union-sized (~8KB) error-union constant.
    noinline fn initInto(
        out: *CommandFrameReader,
        alloc: Allocator,
        capability: ?*session_child_store.SessionChildCapability,
        stored: StoredResult,
        known_ranges: ?CommandBodyRanges,
        checkpoint: ?*BuildCheckpoint,
    ) !void {
        const managed = capability orelse return error.ResultHandleUnavailable;
        switch (stored.kind) {
            .command_replay => out.* = .{ .replay = try command_replay_store.Reader.open(
                alloc,
                managed,
                .{ .handle = stored.handle, .framed_bytes = stored.framed_bytes },
            ) },
            .command_artifact, .command_result => {
                var reader = try openStoredResultReader(alloc, capability, stored);
                errdefer reader.deinit();
                var ranges = CommandBodyRanges{};
                if (known_ranges) |known| {
                    ranges = known;
                } else if (stored.kind == .command_result) {
                    ranges = try commandResultBodyRanges(alloc, &reader, checkpoint);
                } else {
                    ranges.append(.{
                        .stream = .stdout,
                        .start = 0,
                        .end = reader.size(),
                    });
                }
                out.* = .{ .ranged = .{
                    .reader = reader,
                    .ranges = ranges,
                } };
            },
            .tool_result => return error.NotCommandStoredResult,
        }
    }

    fn deinit(self: *CommandFrameReader) void {
        switch (self.*) {
            .replay => |*reader| reader.deinit(),
            .ranged => |*reader| reader.deinit(),
        }
        self.* = undefined;
    }

    fn next(self: *CommandFrameReader, alloc: Allocator) !?CommandFrame {
        return switch (self.*) {
            .replay => |*reader| if (try reader.next(alloc)) |frame|
                .{ .stream = frame.stream, .payload = frame.payload }
            else
                null,
            .ranged => |*reader| reader.next(alloc),
        };
    }
};

const command_projection_scratch_bytes: usize = 192 * 1024;
const command_record_exact_bytes: usize = 16 * 1024;

fn appendCommandStoredResultContent(
    alloc: Allocator,
    walker: *ProjectionRowWalker,
    capability: ?*session_child_store.SessionChildCapability,
    styles: transcript_blocks.Styles,
    stored: StoredResult,
) !bool {
    return switch (try appendBoundedCommandSource(alloc, walker, capability, styles, stored)) {
        .drawn => |keep_scanning| keep_scanning,
        .too_large => |known_ranges| appendMergedCommandSource(alloc, walker, capability, styles, stored, known_ranges),
    };
}

const BoundedCommandOutcome = union(enum) {
    /// Whether the walk goes on after the rows it drew.
    drawn: bool,
    /// The canonical content exceeds the bounded scratch budget. Holds the
    /// bodies the bounded source found, so the merged source does not scan
    /// the whole result again.
    too_large: ?CommandBodyRanges,
};

fn appendBoundedCommandSource(
    alloc: Allocator,
    walker: *ProjectionRowWalker,
    capability: ?*session_child_store.SessionChildCapability,
    styles: transcript_blocks.Styles,
    stored: StoredResult,
) !BoundedCommandOutcome {
    if (stored.kind == .command_replay and
        stored.framed_bytes > command_projection_scratch_bytes)
    {
        return .{ .too_large = null };
    }
    const scratch = alloc.alloc(u8, command_projection_scratch_bytes) catch |err| switch (err) {
        error.OutOfMemory => return .{ .too_large = null },
    };
    defer alloc.free(scratch);
    var scratch_alloc = std.heap.FixedBufferAllocator.init(scratch);

    var source = try CommandFrameReader.init(alloc, capability, stored, null, walker.build_checkpoint);
    defer source.deinit();
    var output: command_output_content.CanonicalOutput = .{};
    defer output.deinit(scratch_alloc.allocator());

    while (try source.next(alloc)) |frame| {
        defer alloc.free(frame.payload);
        output.append(scratch_alloc.allocator(), frame.stream, frame.payload) catch |err| switch (err) {
            error.OutOfMemory => return .{ .too_large = source.bodyRanges() },
        };
    }
    output.finish(scratch_alloc.allocator()) catch |err| switch (err) {
        error.OutOfMemory => return .{ .too_large = source.bodyRanges() },
    };

    const end_record = stored.end_record orelse output.records.items.len;
    if (stored.start_record > output.records.items.len or
        end_record > output.records.items.len or
        stored.start_record > end_record)
    {
        return error.CommandProjectionRecordMissing;
    }
    for (output.records.items[stored.start_record..end_record], stored.start_record..) |record, record_ordinal| {
        try walker.recordCommandLine(stored.owner_entry_id, record_ordinal);
        // A record can hold up to the scratch budget, so its wrap polls too.
        const rendered = try command_output_runtime.renderFullDetailCommandOutputRecordInterruptible(
            alloc,
            styles,
            record.text.items,
            walker.cols,
            walker.build_checkpoint,
        );
        defer alloc.free(rendered);
        if (!try walker.append(rendered)) return .{ .drawn = false };
        if (!std.mem.endsWith(u8, rendered, "\n")) {
            if (!try walker.append("\n")) return .{ .drawn = false };
        }
    }
    return .{ .drawn = true };
}

/// How many units `PagedLiteralCommandRecord.appendUnits` has stepped over in
/// tests, so a test can pin how much work a record does without reading a
/// clock (`RULES.md` R7.3).
threadlocal var test_paged_record_steps: usize = 0;

const PagedLiteralCommandRecord = struct {
    walker: *ProjectionRowWalker,
    styles: transcript_blocks.Styles,
    exact: std.ArrayList(u8) = .empty,
    streaming: bool = false,
    pending_row: std.ArrayList(u8) = .empty,
    pending_tabs: std.ArrayList(TabSpaces) = .empty,
    /// The blanks the break after the pending row dropped, as the text had
    /// them: spaces, and a tab for each tab's spaces.
    pending_separator: std.ArrayList(u8) = .empty,
    pending_valid: bool = false,
    row: std.ArrayList(u8) = .empty,
    row_tabs: std.ArrayList(TabSpaces) = .empty,
    /// The rest of the row that a reflow moves, as `drawRowRest` draws it.
    moved_row: std.ArrayList(u8) = .empty,
    row_width: u16 = 0,
    /// A unit that draws a cell, not a space, is on the row, so a space can
    /// break it, as in the shared wrap. A tab is no such unit.
    row_has_word: bool = false,
    /// The row goes on from a row with the line's word on it, as one that
    /// the zero-width bound starts does, so a space on it is a break from its
    /// start. The shared renderer that draws the held rows starts from it.
    row_starts_after_word: bool = false,
    pending_starts_after_word: bool = false,
    last_space_byte: ?usize = null,
    zero_width_run_bytes: usize = 0,
    /// The command decoder hands the text on one codepoint at a time.
    carry: UnitCarry = .{},
    /// The last piece of the text ended with a character the row drew as
    /// `?`, and its marks or tabs, so the zero-width marks that start the
    /// next piece, after any tabs, are that character's, and go with it, as
    /// in the shared wrap.
    drops_marks: bool = false,

    /// Where `count` tabs drew their `len` spaces in a row, from `start`. A
    /// tab breaks no word, so the spaces are no break, and the held rows go
    /// through the shared renderer with the tabs in their place.
    /// A reflow draws them again from their new column, as the shared wrap
    /// does. A tab at the row's last column draws no space, so it
    /// has no entry: it stays in the row's bytes as the text had it
    /// (`keepTabRun`), and a row's entries are at most its tabs that draw
    /// spaces, each at least one column.
    const TabSpaces = struct { start: usize, len: usize, count: usize };

    fn deinit(self: *PagedLiteralCommandRecord, alloc: Allocator) void {
        self.exact.deinit(alloc);
        self.pending_row.deinit(alloc);
        self.pending_tabs.deinit(alloc);
        self.pending_separator.deinit(alloc);
        self.row.deinit(alloc);
        self.row_tabs.deinit(alloc);
        self.moved_row.deinit(alloc);
        self.carry.deinit(alloc);
        self.* = undefined;
    }

    fn append(self: *PagedLiteralCommandRecord, alloc: Allocator, text: []const u8) !void {
        if (!self.streaming) {
            if (text.len <= command_record_exact_bytes -| self.exact.items.len) {
                try self.exact.appendSlice(alloc, text);
                return;
            }
            self.streaming = true;
            try self.appendStreaming(alloc, self.exact.items);
            self.exact.clearRetainingCapacity();
        }
        try self.appendStreaming(alloc, text);
    }

    fn appendStreaming(self: *PagedLiteralCommandRecord, alloc: Allocator, text: []const u8) !void {
        try self.appendUnits(alloc, try self.carry.take(alloc, text));
    }

    fn appendUnits(self: *PagedLiteralCommandRecord, alloc: Allocator, text: []const u8) !void {
        var offset: usize = 0;
        if (self.drops_marks) {
            offset = display_width.marksRunEnd(text, 0);
            self.drops_marks = display_width.marksRunGoesOn(text, offset);
            // The marks go in one step, so their bytes count as work, as the
            // rows count them (R2.1).
            try build_checkpoint.consume(self.walker.build_checkpoint, offset);
        }
        while (offset < text.len) {
            if (builtin.is_test) test_paged_record_steps += 1;
            const byte = text[offset];
            if (byte == '\n') {
                try self.finishLine(alloc);
                offset += 1;
                continue;
            }
            if (byte == '\t') {
                const absolute_col = self.gutterWidth() + self.row_width + 1;
                const next_col = display_width.nextTabStopColumn(absolute_col, self.walker.cols);
                const spaces = next_col -| absolute_col;
                if (spaces == 0) {
                    // At the row's last column a tab writes nothing and starts
                    // no row, and so does each tab after it, as the tabs after
                    // a `?` at one column do, so the record steps over the run
                    // at once. Its bytes still count as work (R2.1). It draws
                    // no cell, so the zero-width run goes on past it, and a row
                    // of such tabs and zero-width characters still ends at
                    // `literal_command_zero_width_row_byte_limit`, as in the
                    // shared wrap.
                    const run_end = std.mem.findNonePos(u8, text, offset, "\t") orelse text.len;
                    try build_checkpoint.consume(self.walker.build_checkpoint, run_end - offset);
                    try self.keepTabRun(alloc, &self.row, run_end - offset);
                    offset = run_end;
                    continue;
                }
                self.zero_width_run_bytes = 0;
                try self.row_tabs.append(alloc, .{ .start = self.row.items.len, .len = spaces, .count = 1 });
                try self.row.appendNTimes(alloc, ' ', spaces);
                self.row_width += spaces;
                offset += 1;
                continue;
            }
            const unit = display_width.displayUnitAt(text, offset);
            const width_usize = unit.cell_width;
            if (byte == ' ') {
                try self.appendSpace(alloc);
            } else if (width_usize == 0) {
                if (self.zero_width_run_bytes +| unit.byte_len <=
                    assistant_wrap.literal_command_zero_width_row_byte_limit)
                {
                    try self.row.appendSlice(alloc, text[offset .. offset + unit.byte_len]);
                    self.zero_width_run_bytes += unit.byte_len;
                } else {
                    // The bound starts a row that goes on with the line, as
                    // in the shared wrap: a space on it after the line's word
                    // is still a break.
                    const had_word = self.row_has_word;
                    try self.emitCurrentRow(alloc, "");
                    self.row_has_word = had_word;
                    self.row_starts_after_word = had_word;
                    try self.row.appendSlice(alloc, text[offset .. offset + unit.byte_len]);
                    self.zero_width_run_bytes = unit.byte_len;
                }
            } else {
                self.zero_width_run_bytes = 0;
                const width: u16 = @intCast(width_usize);
                try self.appendVisibleUnit(alloc, text[offset .. offset + unit.byte_len], width);
                if (width > self.contentCols()) {
                    // The row draws it as `?`, and its marks go with it. Their
                    // bytes count as work.
                    const marks_start = offset + unit.byte_len;
                    offset = display_width.marksRunEnd(text, marks_start);
                    self.drops_marks = display_width.marksRunGoesOn(text, offset);
                    try build_checkpoint.consume(self.walker.build_checkpoint, offset - marks_start);
                    continue;
                }
            }
            offset += unit.byte_len;
        }
    }

    fn finish(self: *PagedLiteralCommandRecord, alloc: Allocator) !void {
        if (!self.streaming) {
            const rendered = try command_output_runtime.renderFullDetailCommandOutputRecordInterruptible(
                alloc,
                self.styles,
                self.exact.items,
                self.walker.cols,
                self.walker.build_checkpoint,
            );
            defer alloc.free(rendered);
            if (!try self.walker.append(rendered)) return error.WindowFilled;
            return;
        }
        try self.appendUnits(alloc, try self.carry.finish(alloc, ""));
        // The rows it still holds end the record, even when nothing is held:
        // after a final line break, or a tab that took no column there, the
        // shared wrap still draws that last row.
        const rendered = try self.renderHeldRows(alloc);
        defer alloc.free(rendered);
        if (!try self.walker.append(rendered)) return error.WindowFilled;
    }

    /// Ends the line at a line break as the shared wrap does: the rows it still
    /// holds go through the shared renderer, which places the line's last
    /// words, and the next line starts at its first column with nothing held.
    fn finishLine(self: *PagedLiteralCommandRecord, alloc: Allocator) !void {
        const rendered = try self.renderHeldRows(alloc);
        defer alloc.free(rendered);
        // A line break follows, so the shared wrap of the whole record frames
        // the line's last row in the dim style even when it is empty, as an
        // empty line with no gutter is, or a row after a space that did not
        // fit. Rendered alone, that last row is left bare.
        const bare_last_row = rendered.len == 1 or std.mem.endsWith(u8, rendered, "\n\n");
        if (bare_last_row) {
            if (!try self.walker.append(rendered[0 .. rendered.len - 1])) return error.WindowFilled;
            if (!try self.walker.append(self.styles.dim_style)) return error.WindowFilled;
            if (!try self.walker.append(self.styles.reset_style)) return error.WindowFilled;
            if (!try self.walker.append("\n")) return error.WindowFilled;
        } else if (!try self.walker.append(rendered)) return error.WindowFilled;
        self.clearHeldRows();
    }

    fn clearHeldRows(self: *PagedLiteralCommandRecord) void {
        self.pending_row.clearRetainingCapacity();
        self.pending_tabs.clearRetainingCapacity();
        self.pending_separator.clearRetainingCapacity();
        self.pending_valid = false;
        self.row.clearRetainingCapacity();
        self.row_tabs.clearRetainingCapacity();
        self.row_width = 0;
        self.row_has_word = false;
        self.row_starts_after_word = false;
        self.pending_starts_after_word = false;
        self.last_space_byte = null;
        self.zero_width_run_bytes = 0;
    }

    /// The rows the record holds, through the shared renderer. The caller
    /// owns the bytes. A run of zero-width bytes in a row ends at
    /// `literal_command_zero_width_row_byte_limit`, but each visible unit
    /// starts a new run, so the two rows it can hold reach about 39 KiB at 80
    /// columns, and their render counts as work (R2.1).
    fn renderHeldRows(self: *PagedLiteralCommandRecord, alloc: Allocator) ![]u8 {
        // The rows go back with their tabs, so the shared renderer breaks
        // them where its wrap of the whole text does.
        var tail: std.ArrayList(u8) = .empty;
        defer tail.deinit(alloc);
        if (self.pending_valid) {
            try appendWithTabs(&tail, alloc, self.pending_row.items, 0, self.pending_tabs.items);
            try tail.appendSlice(alloc, self.pending_separator.items);
        }
        try appendWithTabs(&tail, alloc, self.row.items, 0, self.row_tabs.items);
        return command_output_runtime.renderFullDetailCommandRowsInterruptible(
            alloc,
            self.styles,
            tail.items,
            self.walker.cols,
            self.walker.build_checkpoint,
            if (self.pending_valid) self.pending_starts_after_word else self.row_starts_after_word,
        );
    }

    fn reset(self: *PagedLiteralCommandRecord) void {
        self.exact.clearRetainingCapacity();
        self.carry.reset();
        // The next record's marks are its own.
        self.drops_marks = false;
        self.streaming = false;
        self.clearHeldRows();
    }

    /// `bytes` with the tabs of each of `tabs` in place of its spaces, whose
    /// starts count from `base` in the row that `bytes` comes from.
    fn appendWithTabs(
        out: *std.ArrayList(u8),
        alloc: Allocator,
        bytes: []const u8,
        base: usize,
        tabs: []const TabSpaces,
    ) !void {
        var at: usize = 0;
        for (tabs) |tab| {
            const start = tab.start - base;
            try out.appendSlice(alloc, bytes[at..start]);
            try out.appendNTimes(alloc, '\t', tab.count);
            at = start + tab.len;
        }
        try out.appendSlice(alloc, bytes[at..]);
    }

    /// The most tabs a run needs to reach the row's last column from any
    /// column: each tab moves at least to the next stop of eight.
    fn tabRunLimit(self: *const PagedLiteralCommandRecord) usize {
        return @as(usize, self.walker.cols) / 8 + 2;
    }

    /// Keeps `count` tabs at the row's last column, which draw no space, at
    /// the end of `bytes`, the row's bytes, as the text has them, among the
    /// zero-width bytes around them, so the held rows go back to the shared
    /// renderer with each in its place, and they take one byte each, not an
    /// entry. A run keeps at most `tabRunLimit` tabs, which take any column
    /// to the last. The command decoder hands the text on one codepoint at a
    /// time, so a run comes one tab at a time: each piece joins the tabs that
    /// `bytes` ends with.
    fn keepTabRun(self: *const PagedLiteralCommandRecord, alloc: Allocator, bytes: *std.ArrayList(u8), count: usize) !void {
        const limit = self.tabRunLimit();
        var kept: usize = 0;
        while (kept < limit and kept < bytes.items.len and bytes.items[bytes.items.len - 1 - kept] == '\t') kept += 1;
        if (kept >= limit) return;
        try bytes.appendNTimes(alloc, '\t', @min(count, limit - kept));
    }

    fn appendVisibleUnit(
        self: *PagedLiteralCommandRecord,
        alloc: Allocator,
        bytes: []const u8,
        unit_width: u16,
    ) !void {
        const content_cols = self.contentCols();
        var display_bytes = bytes;
        var display_width_cells = unit_width;
        if (unit_width > content_cols) {
            display_bytes = "?";
            display_width_cells = 1;
        }
        while (self.row_width + display_width_cells > content_cols) {
            // The break moves the row's rest down only when the rest, its
            // tabs drawn again there, and this unit fit on the next row, as
            // the shared wrap's reflow decides. Otherwise the row ends as it
            // is.
            if (self.last_space_byte != null) {
                const rest_start = self.breakRestStart();
                const rest_cols = try self.drawRowRest(alloc, rest_start, null);
                if (@as(usize, rest_cols) + display_width_cells <= content_cols) {
                    try self.wrapAtLastSpace(alloc, rest_start);
                    continue;
                }
            }
            try self.emitCurrentRow(alloc, "");
        }
        try self.row.appendSlice(alloc, display_bytes);
        self.row_width += display_width_cells;
        self.row_has_word = true;
    }

    fn appendSpace(self: *PagedLiteralCommandRecord, alloc: Allocator) !void {
        self.zero_width_run_bytes = 0;
        if (self.row_width >= self.contentCols()) {
            try self.emitCurrentRow(alloc, " ");
            return;
        }
        const space_index = self.row.items.len;
        try self.row.append(alloc, ' ');
        // A space after a word on the row starts a break, unless it goes on
        // a run of spaces. A tab's spaces end a run, since the shared wrap's
        // breaks hold only spaces.
        if (self.row_has_word and !self.followsSpace(space_index)) {
            self.last_space_byte = space_index;
        }
        self.row_width += 1;
    }

    /// Whether the byte before `index`, past any tabs at the row's last
    /// column, which draw nothing, is a space of the text's own, not one of
    /// a tab's.
    fn followsSpace(self: *const PagedLiteralCommandRecord, index: usize) bool {
        var before = index;
        while (before > 0 and self.row.items[before - 1] == '\t') before -= 1;
        if (before == 0 or self.row.items[before - 1] != ' ') return false;
        const last = self.row_tabs.last() orelse return true;
        return last.start + last.len != before;
    }

    /// The byte after the last space of the run that the row's last break
    /// drops. A tab's spaces end the run: they move with the rest of the
    /// row, as the shared wrap moves them. Tabs at the row's last column
    /// within the run go with it, and the ones after its last space move.
    fn breakRestStart(self: *const PagedLiteralCommandRecord) usize {
        const break_index = self.last_space_byte.?;
        var rest_start = break_index;
        var next_tab = firstTabFrom(self.row_tabs.items, break_index);
        var at = break_index;
        while (at < self.row.items.len) : (at += 1) {
            const byte = self.row.items[at];
            if (byte == '\t') continue;
            if (byte != ' ') break;
            while (next_tab < self.row_tabs.items.len and self.row_tabs.items[next_tab].start < at) next_tab += 1;
            if (next_tab < self.row_tabs.items.len and self.row_tabs.items[next_tab].start == at) break;
            rest_start = at + 1;
        }
        return rest_start;
    }

    /// Ends the row at its last break and moves its rest, from `rest_start`,
    /// to the next row.
    fn wrapAtLastSpace(self: *PagedLiteralCommandRecord, alloc: Allocator, rest_start: usize) !void {
        const break_index = self.last_space_byte.?;
        // The tabs before the break go with the row it ends, the ones in its
        // blanks with the separator, and the rest move with the row's rest.
        const separator_tabs = firstTabFrom(self.row_tabs.items, break_index);
        const kept_tabs = firstTabFrom(self.row_tabs.items, rest_start);
        try self.queueRow(
            alloc,
            self.row.items[0..break_index],
            self.row_tabs.items[0..separator_tabs],
            self.row.items[break_index..rest_start],
            break_index,
            self.row_tabs.items[separator_tabs..kept_tabs],
        );
        self.moved_row.clearRetainingCapacity();
        _ = try self.drawRowRest(alloc, rest_start, &self.moved_row);
        std.mem.swap(std.ArrayList(u8), &self.row, &self.moved_row);
        self.remeasureRow();
    }

    /// Draws `row[rest_start..]` from the start of a row, as a reflow moves
    /// it: each byte as it is, but each run of tabs with the spaces that its
    /// tabs take from their new column, as the shared wrap's
    /// `redrawMovedText` does. Returns the columns the rest
    /// takes. With `moved`, it appends the rest there and moves its tab runs
    /// to the front of `row_tabs`, at their new places.
    fn drawRowRest(
        self: *PagedLiteralCommandRecord,
        alloc: Allocator,
        rest_start: usize,
        moved: ?*std.ArrayList(u8),
    ) !u16 {
        const start_col: u16 = self.gutterWidth() + 1;
        var col = start_col;
        var index = rest_start;
        var moved_tabs: std.ArrayList(TabSpaces) = .empty;
        defer moved_tabs.deinit(alloc);
        for (self.row_tabs.items[firstTabFrom(self.row_tabs.items, rest_start)..]) |tab| {
            col = try self.drawUnits(alloc, index, tab.start, col, moved, &moved_tabs);
            col = try self.drawTabRun(alloc, col, tab.count, moved, &moved_tabs);
            index = tab.start + tab.len;
        }
        col = try self.drawUnits(alloc, index, self.row.items.len, col, moved, &moved_tabs);
        if (moved != null) {
            self.row_tabs.clearRetainingCapacity();
            try self.row_tabs.appendSlice(alloc, moved_tabs.items);
        }
        return col - start_col;
    }

    /// Draws `row[from..to]`, which holds no tab's spaces, from column
    /// `col`, appends it to `moved` when given, and returns the column after
    /// it. A run of tabs that drew nothing at the row's last column draws
    /// again from its new column.
    fn drawUnits(
        self: *const PagedLiteralCommandRecord,
        alloc: Allocator,
        from: usize,
        to: usize,
        col: u16,
        moved: ?*std.ArrayList(u8),
        moved_tabs: *std.ArrayList(TabSpaces),
    ) !u16 {
        var at = col;
        var index = from;
        var copied = from;
        while (index < to) {
            if (self.row.items[index] == '\t') {
                const run_end = std.mem.findNonePos(u8, self.row.items[0..to], index, "\t") orelse to;
                if (moved) |bytes| try bytes.appendSlice(alloc, self.row.items[copied..index]);
                at = try self.drawTabRun(alloc, at, run_end - index, moved, moved_tabs);
                index = run_end;
                copied = run_end;
                continue;
            }
            const unit = display_width.displayUnitAt(self.row.items[0..to], index);
            at +|= @intCast(unit.cell_width);
            index += @max(unit.byte_len, 1);
        }
        if (moved) |bytes| try bytes.appendSlice(alloc, self.row.items[copied..to]);
        return at;
    }

    /// Draws a run of `count` tabs from column `col`: each moves to the next
    /// stop, and past the row's last column the rest draw nothing. With
    /// `moved`, a run that draws spaces gets an entry and its spaces, and one
    /// that draws none stays tabs, which join the tabs before them
    /// (`keepTabRun`). Returns the column after the run.
    fn drawTabRun(
        self: *const PagedLiteralCommandRecord,
        alloc: Allocator,
        col: u16,
        count: usize,
        moved: ?*std.ArrayList(u8),
        moved_tabs: *std.ArrayList(TabSpaces),
    ) !u16 {
        const cols = self.walker.cols;
        var at = col;
        var steps: usize = 0;
        while (steps < count and at < cols) : (steps += 1) at = display_width.nextTabStopColumn(at, cols);
        if (moved) |bytes| {
            if (at > col) {
                try moved_tabs.append(alloc, .{ .start = bytes.items.len, .len = at - col, .count = count });
                try bytes.appendNTimes(alloc, ' ', at - col);
            } else {
                try self.keepTabRun(alloc, bytes, count);
            }
        }
        return at;
    }

    /// The index of the first of `tabs` that starts at `index` or after it.
    fn firstTabFrom(tabs: []const TabSpaces, index: usize) usize {
        for (tabs, 0..) |tab, at| {
            if (tab.start >= index) return at;
        }
        return tabs.len;
    }

    fn emitCurrentRow(
        self: *PagedLiteralCommandRecord,
        alloc: Allocator,
        separator: []const u8,
    ) !void {
        try self.queueRow(alloc, self.row.items, self.row_tabs.items, separator, 0, &.{});
        self.row.clearRetainingCapacity();
        self.row_tabs.clearRetainingCapacity();
        self.row_width = 0;
        self.row_has_word = false;
        self.row_starts_after_word = false;
        self.last_space_byte = null;
    }

    /// Holds `content` as the pending row, with its tabs, and the blanks of
    /// its break, `separator`, whose tabs start from `separator_base`.
    fn queueRow(
        self: *PagedLiteralCommandRecord,
        alloc: Allocator,
        content: []const u8,
        content_tabs: []const TabSpaces,
        separator: []const u8,
        separator_base: usize,
        separator_tabs: []const TabSpaces,
    ) !void {
        if (self.pending_valid) try self.emitPendingRow();
        self.pending_row.clearRetainingCapacity();
        try self.pending_row.appendSlice(alloc, content);
        self.pending_tabs.clearRetainingCapacity();
        try self.pending_tabs.appendSlice(alloc, content_tabs);
        self.pending_separator.clearRetainingCapacity();
        try appendWithTabs(&self.pending_separator, alloc, separator, separator_base, separator_tabs);
        // `content` starts where the current row does.
        self.pending_starts_after_word = self.row_starts_after_word;
        self.pending_valid = true;
    }

    fn emitPendingRow(self: *PagedLiteralCommandRecord) !void {
        if (!try self.walker.append(self.styles.dim_style)) return error.WindowFilled;
        if (!try self.walker.append(detail_indent[0..self.gutterWidth()])) return error.WindowFilled;
        // The tabs at the row's last column draw nothing, as in the shared
        // wrap, so the row goes on without them. The walker measures the row
        // as the screen gets it, joined, in one text: a character after such
        // a tab can join the one before it, as U+FE0F makes a keycap's base
        // or an emoji wide. The row is cleared next, so its tabs
        // go in place.
        var kept: usize = 0;
        for (self.pending_row.items) |byte| {
            if (byte == '\t') continue;
            self.pending_row.items[kept] = byte;
            kept += 1;
        }
        self.pending_row.shrinkRetainingCapacity(kept);
        if (!try self.walker.append(self.pending_row.items)) return error.WindowFilled;
        if (!try self.walker.append(self.styles.reset_style)) return error.WindowFilled;
        if (!try self.walker.append("\n")) return error.WindowFilled;
        self.pending_row.clearRetainingCapacity();
        self.pending_tabs.clearRetainingCapacity();
        self.pending_separator.clearRetainingCapacity();
        self.pending_valid = false;
    }

    fn remeasureRow(self: *PagedLiteralCommandRecord) void {
        self.row_width = @intCast(@min(
            display_width.visibleWidthIgnoringAnsi(self.row.items),
            std.math.maxInt(u16),
        ));
        // The rest of a row after its last break holds no space of the
        // text's own, only a tab's, which breaks no word: the row has no
        // break until its next space, as the shared wrap keeps none after a
        // reflow.
        self.last_space_byte = null;
    }

    fn gutterWidth(self: *const PagedLiteralCommandRecord) u16 {
        return if (self.walker.cols > assistant_wrap.full_detail_indent + 1) assistant_wrap.full_detail_indent else 0;
    }

    fn contentCols(self: *const PagedLiteralCommandRecord) u16 {
        return @max(self.walker.cols -| self.gutterWidth(), 1);
    }
};

test "paged command records match shared wrapping geometry" {
    const alloc = std.testing.allocator;
    const tabbed = try alloc.alloc(u8, command_record_exact_bytes + 1);
    defer alloc.free(tabbed);
    @memset(tabbed, 'x');
    @memcpy(tabbed[0..11], "aa\tbbbbbbbb");
    // Runs of 1, 2 and 3 spaces at every width: a paged row keeps or drops
    // the spaces of a run at its end as the shared wrap does.
    var runs: std.ArrayList(u8) = .empty;
    defer runs.deinit(alloc);
    while (runs.items.len <= command_record_exact_bytes) try runs.appendSlice(alloc, "aaaa bbbb aaaa  bbbb aaaa   bbbb ");
    // Line breaks end a paged line as they end the shared wrap's: each line
    // starts at its first column, so a tab that starts it stops where the
    // shared wrap's does, an empty line still takes its row, and so does the
    // end after a final break.
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(alloc);
    while (lines.items.len <= command_record_exact_bytes) try lines.appendSlice(alloc, "aaaa bbbb\n");
    var tabbed_lines: std.ArrayList(u8) = .empty;
    defer tabbed_lines.deinit(alloc);
    while (tabbed_lines.items.len <= command_record_exact_bytes) try tabbed_lines.appendSlice(alloc, "a\n\taa bb  cc\n\n\tdddd\n");
    // A long line past the paged limit, then short lines and no final break.
    var long_then_short: std.ArrayList(u8) = .empty;
    defer long_then_short.deinit(alloc);
    while (long_then_short.items.len <= command_record_exact_bytes) try long_then_short.appendSlice(alloc, "gggg hhhh ");
    try long_then_short.appendSlice(alloc, "\nii jj\n\tkkkk llll mmmm");
    // A tab after the final line break takes no column at 1 column, and the
    // shared wrap still draws its row.
    var trailing_tab: std.ArrayList(u8) = .empty;
    defer trailing_tab.deinit(alloc);
    try trailing_tab.appendSlice(alloc, lines.items);
    try trailing_tab.append(alloc, '\t');
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    // Each row is framed in these as the shared renderer frames it, an empty
    // line before a break too. They are escapes, which take no column.
    var dimmed = plain;
    dimmed.dim_style = "\x1b[2m";
    dimmed.reset_style = "\x1b[0m";

    for ([_]transcript_blocks.Styles{ plain, dimmed }) |styles| for ([_][]const u8{ tabbed, runs.items, lines.items, tabbed_lines.items, long_then_short.items, trailing_tab.items }) |text| {
        for ([_]u16{ 1, 2, 5, 7, 10, 16, 40, 80 }) |cols| {
            const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(
                alloc,
                styles,
                text,
                cols,
            );
            defer alloc.free(expected);
            var walker = ProjectionRowWalker.initWindow(
                alloc,
                cols,
                0,
                std.math.maxInt(u16),
                null,
            );
            defer walker.deinit();
            var projector = PagedLiteralCommandRecord{
                .walker = &walker,
                .styles = styles,
            };
            defer projector.deinit(alloc);

            try projector.append(alloc, text);
            try projector.finish(alloc);
            const actual = try walker.toOwnedSlice();
            defer alloc.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        }
    };
}

/// Pages `text` through a record that pages from its first byte, as it does
/// past `command_record_exact_bytes`, and returns its rows. The caller owns
/// the bytes.
fn pagedRecordRowsForTest(alloc: Allocator, text: []const u8, cols: u16) ![]u8 {
    var walker = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
    defer walker.deinit();
    var projector = PagedLiteralCommandRecord{
        .walker = &walker,
        .styles = test_plain_styles,
        .streaming = true,
    };
    defer projector.deinit(alloc);
    try projector.append(alloc, text);
    try projector.finish(alloc);
    return walker.toOwnedSlice();
}

const test_plain_styles = transcript_blocks.Styles{
    .system_notice_label_style = "",
    .system_notice_text_style = "",
    .reset_style = "",
    .dim_style = "",
    .red_style = "",
};

test "a paged command record wraps tabs as the shared wrap does" {
    const alloc = std.testing.allocator;
    const tails = [_][]const u8{
        // A space breaks words where a tab does not, so held rows that went
        // through the shared renderer with each tab's spaces in its place
        // would draw this as `abc` / `xyz` at 10 columns, where the shared
        // wrap draws `abc  x` / `yz`.
        "abc\t\txyz",
        "\nabc\tdef",
        "\nabc\tdef\n",
        // A tab that drew nothing at the row's end moves with the word, and
        // draws again from its new column.
        "\ncd  cd\t\tcda",
        "\naa\tbb\tcc\tdd\tee\tff\tgg\thh\tii\tjj\tkk",
        // A tab's spaces end the break's run of spaces, and move with the
        // word after it.
        "\nab \tcd ef \tgh ij \tkl",
        // A space after a tab's spaces is a break, also after a run of tabs
        // that reached the row's last column.
        "\nab\t cd\t ef\t gh\t ij\t kl\t mn",
        "\n b\t\t\t bcdaxcdefghijklm",
        "\n\t\txcd  \t\t xefghijklm",
        // Tabs and spaces that start a row are no word, so they make no
        // break.
        "\n\t \tab cd",
        // A word whose rest, with its tabs drawn again, does not fit the next
        // row stays, and the row ends where it is.
        "\nx\tyyyyyyyyyyyyyyyyyyyyyyyy",
        "\nabcdefghi\t\t\tjk lm",
        "\nword\t\n\tword\t",
    };
    for (tails) |tail| {
        for (1..25) |cols_usize| {
            const cols: u16 = @intCast(cols_usize);
            errdefer std.debug.print("tail {any} at {d} columns\n", .{ tail, cols });
            const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(alloc, test_plain_styles, tail, cols);
            defer alloc.free(expected);
            const actual = try pagedRecordRowsForTest(alloc, tail, cols);
            defer alloc.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }
}

test "a paged command record draws what the shared wrap draws for random lines of words, spaces, and tabs" {
    // A seeded mix of words, runs of spaces, and runs of tabs, each at every
    // width from 1 to 24 columns.
    const alloc = std.testing.allocator;
    const pieces = [_][]const u8{ "a", "b", "cd", " ", "  ", "\t", "\t\t", "\n", "efghijklm", "x" };
    // The record holds back a line's last two rows, but at the end of a line
    // that ends with blanks, the shared wrap's orphan rule can move a word
    // down more than two rows back. These cases still differ, and
    // `OrphanRule.actsBeforeHeldRows` checks that each differs only so. When
    // a case draws what the shared wrap draws, the test fails: take it out.
    const orphan_rule_cases = [_]struct { index: usize, cols: u16 }{
        .{ .index = 199, .cols = 3 },
        .{ .index = 199, .cols = 7 },
    };
    const OrphanRule = struct {
        /// Whether the record's `actual` rows of `text` differ from the
        /// shared wrap's `expected` rows only where the orphan rule acts
        /// before the rows the record holds: the text ends with blanks,
        /// without them both draw the same rows, the shared wrap draws the
        /// same words on the same rows with them, and the first row that
        /// differs comes before the record's last two.
        fn actsBeforeHeldRows(a: Allocator, text: []const u8, cols: u16, expected: []const u8, actual: []const u8) !bool {
            const trimmed = std.mem.trimEnd(u8, text, " \t");
            if (trimmed.len == text.len) return false;
            const trimmed_expected = try command_output_runtime.renderFullDetailCommandOutputRecord(a, test_plain_styles, trimmed, cols);
            defer a.free(trimmed_expected);
            const trimmed_actual = try pagedRecordRowsForTest(a, trimmed, cols);
            defer a.free(trimmed_actual);
            if (!std.mem.eql(u8, trimmed_expected, trimmed_actual)) return false;
            if (!sameTextRows(expected, trimmed_expected)) return false;
            var expected_rows = std.mem.splitScalar(u8, expected, '\n');
            var actual_rows = std.mem.splitScalar(u8, actual, '\n');
            var first_difference: usize = 0;
            while (expected_rows.next()) |want| : (first_difference += 1) {
                const got = actual_rows.next() orelse break;
                if (!std.mem.eql(u8, want, got)) break;
            }
            return first_difference + 2 < std.mem.count(u8, actual, "\n");
        }

        /// Whether `a` and `b` hold the same rows, each without its last
        /// spaces, with blank rows left out.
        fn sameTextRows(a: []const u8, b: []const u8) bool {
            var a_rows = std.mem.splitScalar(u8, a, '\n');
            var b_rows = std.mem.splitScalar(u8, b, '\n');
            while (true) {
                const a_row = nextTextRow(&a_rows);
                const b_row = nextTextRow(&b_rows);
                if (a_row == null or b_row == null) return a_row == null and b_row == null;
                if (!std.mem.eql(u8, a_row.?, b_row.?)) return false;
            }
        }

        fn nextTextRow(rows: *std.mem.SplitIterator(u8, .scalar)) ?[]const u8 {
            while (rows.next()) |row| {
                const text = std.mem.trimEnd(u8, row, " ");
                if (text.len > 0) return text;
            }
            return null;
        }
    };
    var prng = std.Random.DefaultPrng.init(0x4266);
    const random = prng.random();
    var differences: usize = 0;
    var orphan_rule_differences: usize = 0;
    for (0..200) |index| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        try text.append(alloc, '\n');
        const count = 3 + random.uintLessThan(usize, 12);
        for (0..count) |_| try text.appendSlice(alloc, pieces[random.uintLessThan(usize, pieces.len)]);
        for (1..25) |cols_usize| {
            const cols: u16 = @intCast(cols_usize);
            const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(alloc, test_plain_styles, text.items, cols);
            defer alloc.free(expected);
            const actual = try pagedRecordRowsForTest(alloc, text.items, cols);
            defer alloc.free(actual);
            const orphan_rule_case = for (orphan_rule_cases) |case| {
                if (case.index == index and case.cols == cols) break true;
            } else false;
            if (orphan_rule_case) {
                errdefer std.debug.print("orphan rule case index {d} cols {d} text {any}\n", .{ index, cols, text.items });
                try std.testing.expect(!std.mem.eql(u8, expected, actual));
                try std.testing.expect(try OrphanRule.actsBeforeHeldRows(alloc, text.items, cols, expected, actual));
                orphan_rule_differences += 1;
            } else if (!std.mem.eql(u8, expected, actual)) {
                differences += 1;
                std.debug.print("DIFF index {d} cols {d} text {any}\n", .{ index, cols, text.items });
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), differences);
    try std.testing.expectEqual(orphan_rule_cases.len, orphan_rule_differences);
}

test "a paged command record draws tabs among escapes as the shared wrap draws the decoded line" {
    // Tabs that draw nothing at a row's end, and move with the next word,
    // between SGR and OSC 8 escapes. The command decoder drops a whole
    // escape and writes a cut one as text, so the record and the shared
    // wrap each take the decoded line, as Ctrl+O does.
    const alloc = std.testing.allocator;
    const lines = [_][]const u8{
        "aaaa bbbb \x1b[1m\t\t\x1b[0mcc dd\t\tee ff",
        "word \x1b]8;;https://example.com/\x1b\\\t\tlink\x1b]8;;\x1b\\ tail\t\tmore words",
        "ab cd\x1b[31m\t\x1b[0m\x1b]8;;https://example.com/\x1b\\\t\x1b]8;;\x1b\\ef gh\t\tij",
        "xx \x1b[\t\tyy zz\t\x1b]8;;cut",
    };
    const Decoded = struct {
        alloc: Allocator,
        text: std.ArrayList(u8) = .empty,
        projector: ?*PagedLiteralCommandRecord = null,

        pub fn appendText(self: *@This(), bytes: []const u8) !void {
            if (self.projector) |projector| return projector.append(self.alloc, bytes);
            try self.text.appendSlice(self.alloc, bytes);
        }

        pub fn finishLine(_: *@This()) !void {}

        pub fn replaceLine(_: *@This()) !void {}
    };
    for (lines) |line| {
        var decoded = Decoded{ .alloc = alloc };
        defer decoded.text.deinit(alloc);
        var text_decoder: command_output_content.Decoder = .{};
        try text_decoder.append(line, &decoded);
        try text_decoder.finish(&decoded);
        try std.testing.expect(std.mem.findScalar(u8, decoded.text.items, 0x1b) == null);
        for (1..25) |cols_usize| {
            const cols: u16 = @intCast(cols_usize);
            errdefer std.debug.print("line {any} at {d} columns\n", .{ line, cols });
            const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(alloc, test_plain_styles, decoded.text.items, cols);
            defer alloc.free(expected);
            var walker = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
            defer walker.deinit();
            var projector = PagedLiteralCommandRecord{ .walker = &walker, .styles = test_plain_styles, .streaming = true };
            defer projector.deinit(alloc);
            var sink = Decoded{ .alloc = alloc, .projector = &projector };
            var record_decoder: command_output_content.Decoder = .{};
            try record_decoder.append(line, &sink);
            try record_decoder.finish(&sink);
            try projector.finish(alloc);
            const actual = try walker.toOwnedSlice();
            defer alloc.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }
}

/// Hands a paged record the text that `command_output_content.Decoder`
/// decodes from a stored record, one codepoint at a time, as Ctrl+O's
/// readers do.
const PagedRecordDecodedSink = struct {
    alloc: Allocator,
    projector: *PagedLiteralCommandRecord,

    pub fn appendText(self: *@This(), bytes: []const u8) !void {
        try self.projector.append(self.alloc, bytes);
    }

    pub fn finishLine(_: *@This()) !void {}

    pub fn replaceLine(_: *@This()) !void {}
};

// The command decoder hands a record its text one codepoint at a time, so
// past the exact limit a run of tabs at the row's last column came one tab
// at a time, and the row kept an entry for each tab: a long line of tabs
// held memory in proportion to its length, though it draws one row. With a
// zero-width character between each two tabs, each tab kept an entry of its
// own, 24 bytes for a tab byte.
test "a paged command record keeps no entry for the tabs past a row's end, alone or among zero-width characters" {
    const alloc = std.testing.allocator;
    // Each shape comes after `abc`, with the zero-width character it holds.
    const shapes = [_]struct { unit: []const u8, count: usize, zero_width: []const u8 }{
        .{ .unit = "\t", .count = 1024 * 1024, .zero_width = "" },
        .{ .unit = "\t\u{200b}", .count = 16 * 1024, .zero_width = "\u{200b}" },
        .{ .unit = "\t\u{301}", .count = 16 * 1024, .zero_width = "\u{301}" },
        .{ .unit = "\t\t\t\u{fe0f}", .count = 16 * 1024, .zero_width = "\u{fe0f}" },
        .{ .unit = "\t\u{200d}\t", .count = 16 * 1024, .zero_width = "\u{200d}" },
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (shapes) |shape| for ([_]u16{ 1, 10, 80 }) |cols| {
        errdefer std.debug.print("shape {any} at {d} columns\n", .{ shape.unit, cols });
        text.clearRetainingCapacity();
        try text.appendSlice(alloc, "abc");
        for (0..shape.count) |_| try text.appendSlice(alloc, shape.unit);
        var walker = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
        defer walker.deinit();
        var projector = PagedLiteralCommandRecord{ .walker = &walker, .styles = test_plain_styles };
        defer projector.deinit(alloc);
        errdefer std.debug.print("{d} tab entries in the row\n", .{projector.row_tabs.items.len});
        var sink = PagedRecordDecodedSink{ .alloc = alloc, .projector = &projector };
        // One byte at a time, as `StreamProjectionReader.projectNext` read it.
        var decoder: command_output_content.Decoder = .{};
        for (text.items) |byte| try decoder.append(&.{byte}, &sink);
        // Only the tabs that draw spaces have entries, at most one for each
        // tab stop of a row.
        try std.testing.expect(projector.row_tabs.items.len <= projector.tabRunLimit());
        try std.testing.expect(projector.pending_tabs.items.len <= projector.tabRunLimit());
        // The tabs that draw nothing stay in the row's bytes, at most
        // `tabRunLimit` in a run.
        var tab_run: usize = 0;
        for (projector.row.items) |byte| {
            tab_run = if (byte == '\t') tab_run + 1 else 0;
            try std.testing.expect(tab_run <= projector.tabRunLimit());
        }
        try decoder.finish(&sink);
        try projector.finish(alloc);
        const actual = try walker.toOwnedSlice();
        defer alloc.free(actual);
        // It draws what the shared wrap draws, which bounds each run of
        // zero-width characters across the tabs that draw nothing.
        const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(alloc, test_plain_styles, text.items, cols);
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, actual);
        if (shape.zero_width.len > 0) try std.testing.expectEqual(shape.count, std.mem.count(u8, actual, shape.zero_width));
    };
}

// At its end a record hands the rows it holds to the shared renderer, which
// keeps 56 bytes for each tab in them. With the tabs past a row's end in the
// row's bytes, a line of tabs and zero-width characters was one held row as
// long as the line, so its end took 20 to 27 bytes for each byte of it: 111 MB
// for 4 MiB of tabs, each followed by U+0301.
test "a paged command record takes no more memory through its end for 4 MiB of tabs among zero-width characters than for 1 MiB" {
    const shapes = [_][]const u8{ "\t\u{200b}", "\t\u{301}", "\t\t\t\u{fe0f}", "\t\u{200d}\t" };
    // As Ctrl+O's readers hand the decoder a stored record.
    const piece_bytes = command_record_piece_bytes;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (shapes) |unit| {
        errdefer std.debug.print("shape {any}\n", .{unit});
        var peaks: [2]usize = undefined;
        for ([_]usize{ 1, 4 }, &peaks) |mib, *peak| {
            text.clearRetainingCapacity();
            try text.appendSlice(std.testing.allocator, "abc");
            while (text.items.len < mib * 1024 * 1024) try text.appendSlice(std.testing.allocator, unit);
            var counted: testing_allocator.LiveBytes = .{ .child = std.testing.allocator };
            const alloc = counted.allocator();
            var walker = ProjectionRowWalker.initMeasure(80, null);
            var projector = PagedLiteralCommandRecord{ .walker = &walker, .styles = test_plain_styles };
            defer projector.deinit(alloc);
            var sink = PagedRecordDecodedSink{ .alloc = alloc, .projector = &projector };
            var decoder: command_output_content.Decoder = .{};
            var at: usize = 0;
            while (at < text.items.len) : (at += piece_bytes) try decoder.append(text.items[at..@min(at + piece_bytes, text.items.len)], &sink);
            try decoder.finish(&sink);
            try projector.finish(alloc);
            peak.* = counted.peak;
        }
        // The two rows it holds, its first 16 KiB, and the shared renderer's
        // work on the rows: the same bound for any length of the line.
        errdefer std.debug.print("peak {d} bytes for 1 MiB, {d} for 4 MiB\n", .{ peaks[0], peaks[1] });
        for (peaks) |peak| try std.testing.expect(peak < 128 * 1024);
    }
}

test "a paged command record ends a row of zero-width characters where the shared wrap does" {
    // The rows the record holds go through the shared renderer, which ends a
    // run at the same place, also across tabs that draw nothing.
    const alloc = std.testing.allocator;
    const zero_width = text_utils.repeat("\u{200b}", 100);
    const marks = text_utils.repeat("\u{301}", 200);
    const tabbed = text_utils.repeat("\t\u{200b}", 100);
    const tails = [_][]const u8{
        "ab cd " ++ zero_width ++ " ef gh",
        "\nab" ++ zero_width ++ zero_width ++ "cd ef",
        "\nword " ++ marks ++ "\n" ++ zero_width,
        "\nab\t" ++ zero_width ++ "cd",
        "\n" ++ zero_width ++ " x " ++ marks ++ " y z",
        "\nabc def" ++ marks ++ marks ++ marks,
        "\nab" ++ tabbed ++ tabbed ++ "cd ef",
        "\nab cd" ++ tabbed ++ "\n" ++ tabbed ++ " ef",
    };
    for (tails) |tail| for (1..25) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        errdefer std.debug.print("tail {any} at {d} columns\n", .{ tail, cols });
        const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(alloc, test_plain_styles, tail, cols);
        defer alloc.free(expected);
        const actual = try pagedRecordRowsForTest(alloc, tail, cols);
        defer alloc.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    };
}

test "a paged command record keeps a space a break on a row that the zero-width bound starts" {
    const alloc = std.testing.allocator;
    const units = [_][]const u8{ "\u{200b}", "\t\u{200b}", "\t\u{301}", "\t\t\t\u{fe0f}", "\t\u{200d}\t" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var widths: [26]u16 = undefined;
    for (widths[0..24], 1..) |*cols, width| cols.* = @intCast(width);
    widths[24] = 40;
    widths[25] = 80;
    for (units) |unit| for ([_]usize{ 100, 200, 600 }) |count| for ([_][]const u8{ "a", "ab cd" }) |prefix| for ([_][]const u8{ " TAILMARK", " x y" }) |suffix| for (widths) |cols| {
        text.clearRetainingCapacity();
        try text.appendSlice(alloc, prefix);
        for (0..count) |_| try text.appendSlice(alloc, unit);
        try text.appendSlice(alloc, suffix);
        errdefer std.debug.print("{d} of {f} after {s}, then {s}, at {d} columns\n", .{ count, std.zig.fmtString(unit), prefix, suffix, cols });
        const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(alloc, test_plain_styles, text.items, cols);
        defer alloc.free(expected);
        const actual = try pagedRecordRowsForTest(alloc, text.items, cols);
        defer alloc.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
        // One codepoint at a time, as the command decoder hands it on.
        var walker = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
        defer walker.deinit();
        var projector = PagedLiteralCommandRecord{ .walker = &walker, .styles = test_plain_styles, .streaming = true };
        defer projector.deinit(alloc);
        var sink = PagedRecordDecodedSink{ .alloc = alloc, .projector = &projector };
        var decoder: command_output_content.Decoder = .{};
        for (text.items) |byte| try decoder.append(&.{byte}, &sink);
        try decoder.finish(&sink);
        try projector.finish(alloc);
        const decoded = try walker.toOwnedSlice();
        defer alloc.free(decoded);
        try std.testing.expectEqualStrings(expected, decoded);
    };
}

test "a paged command record measures a character that comes in pieces as one character" {
    // The command decoder hands a record its text one codepoint at a time,
    // so past the exact limit a keycap's base came alone and its zero-width
    // rest after it: the record counted one column for it where the shared
    // wrap counts two, and broke its rows elsewhere.
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    while (text.items.len <= command_record_exact_bytes) try text.appendSlice(
        alloc,
        "ab 1\u{fe0f}\u{20e3} #\u{fe0f}\u{20e3} \u{2764}\u{fe0f}x \u{1f1ef}\u{1f1f5} \u{1f469}\u{200d}\u{1f4bb} e\u{301} 日本 " ++
            // A run of marks longer than the carry after a wide
            // character, and after a character that fits.
            "日" ++ text_utils.repeat("\u{301}", 30) ++ " x" ++ text_utils.repeat("\u{301}", 30) ++ " " ++
            // Marks after a tab after a wide character, which the
            // decoder hands on apart from it.
            "日\t" ++ text_utils.repeat("\u{301}", 3) ++ "\t\u{302} ",
    );
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const DecodedText = struct {
        projector: *PagedLiteralCommandRecord,
        alloc: Allocator,

        pub fn appendText(self: *@This(), bytes: []const u8) !void {
            try self.projector.append(self.alloc, bytes);
        }

        pub fn finishLine(_: *@This()) !void {}

        pub fn replaceLine(_: *@This()) !void {}
    };
    for ([_]u16{ 1, 2, 3, 5, 7, 10, 16, 40, 80 }) |cols| {
        errdefer std.debug.print("{d} columns\n", .{cols});
        const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(
            alloc,
            plain,
            text.items,
            cols,
        );
        defer alloc.free(expected);
        var walker = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
        defer walker.deinit();
        var projector = PagedLiteralCommandRecord{ .walker = &walker, .styles = plain };
        defer projector.deinit(alloc);
        var decoder: command_output_content.Decoder = .{};
        var sink = DecodedText{ .projector = &projector, .alloc = alloc };
        try decoder.append(text.items, &sink);
        try decoder.finish(&sink);
        try projector.finish(alloc);
        const actual = try walker.toOwnedSlice();
        defer alloc.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
        // A character drawn as `?` takes its marks with it, and the marks
        // after its tabs too.
        if (cols == 1) {
            try std.testing.expect(std.mem.find(u8, actual, "?\u{301}") == null);
            try std.testing.expect(std.mem.find(u8, actual, "\u{302}") == null);
        }
    }
}

test "a paged command record keeps the marks a line starts with after a line that ends in a ? character" {
    // Each line ends its record, and `reset` clears `drops_marks`, so after a
    // line past the exact limit that ends in a character drawn as `?` with
    // its marks, the next long line keeps the marks it starts with.
    const alloc = std.testing.allocator;
    const long = command_record_exact_bytes + 1024;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendNTimes(alloc, 'a', long);
    try text.appendSlice(alloc, "\u{65e5}\u{301}\n\u{301}");
    try text.appendNTimes(alloc, 'b', long);
    try text.append(alloc, '\n');
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const Lines = struct {
        projector: *PagedLiteralCommandRecord,
        alloc: Allocator,

        pub fn appendText(self: *@This(), bytes: []const u8) !void {
            try self.projector.append(self.alloc, bytes);
        }

        /// A line ends its record, as `StreamProjectionReader.completeRecord`
        /// ends it.
        pub fn finishLine(self: *@This()) !void {
            try self.projector.finish(self.alloc);
            self.projector.reset();
        }

        pub fn replaceLine(_: *@This()) !void {}
    };
    for ([_]u16{ 1, 80 }) |cols| {
        errdefer std.debug.print("{d} columns\n", .{cols});
        var walker = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
        defer walker.deinit();
        var projector = PagedLiteralCommandRecord{ .walker = &walker, .styles = plain };
        defer projector.deinit(alloc);
        var decoder: command_output_content.Decoder = .{};
        var sink = Lines{ .projector = &projector, .alloc = alloc };
        try decoder.append(text.items, &sink);
        try decoder.finish(&sink);
        const actual = try walker.toOwnedSlice();
        defer alloc.free(actual);
        // At 1 column the `?` takes the first line's mark, and the second
        // line keeps its own.
        const marks: usize = if (cols == 1) 1 else 2;
        try std.testing.expectEqual(marks, std.mem.count(u8, actual, "\u{301}"));
    }
}

// A paged command record counts work for the marks it drops after a `?`, as
// the rows count them, and renders the text it holds with checkpoints, so a
// key pressed meanwhile stops it (R2.1).
test "a pending key stops a paged command record while it drops the marks after a ?" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        pending: bool = true,
        polls: usize = 0,

        fn inputPending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (!self.pending) return false;
            self.polls += 1;
            return true;
        }
    };
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    // More marks than the checkpoint's work between two polls.
    const marks = try alloc.alloc(u8, 2 * build_checkpoint.work_quota * "\u{301}".len);
    defer alloc.free(marks);
    for (0..marks.len / 2) |index| @memcpy(marks[2 * index ..][0..2], "\u{301}");
    const Case = enum { one_piece, next_piece, exact_record };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {t}\n", .{case});
        var probe = Probe{};
        var checkpoint = BuildCheckpoint.init(&probe, Probe.inputPending);
        // At 1 column the record draws a wide character as `?`.
        var walker = ProjectionRowWalker.initMeasure(1, &checkpoint);
        var projector = PagedLiteralCommandRecord{ .walker = &walker, .styles = plain };
        defer projector.deinit(alloc);
        const result = switch (case) {
            // Past the exact limit, the record walks the text itself, and
            // the marks come in the piece of the `?`.
            .one_piece => blk: {
                const text = try std.mem.concat(alloc, u8, &.{ "\u{65e5}", marks, "x" });
                defer alloc.free(text);
                break :blk projector.append(alloc, text);
            },
            // The marks start the piece after the `?` and its tab.
            .next_piece => blk: {
                probe.pending = false;
                const lead = try alloc.alloc(u8, command_record_exact_bytes + 1);
                defer alloc.free(lead);
                @memset(lead, 'a');
                try projector.append(alloc, lead);
                try projector.append(alloc, "\u{65e5}\t");
                probe.pending = true;
                break :blk projector.append(alloc, marks);
            },
            // Within the exact limit, the record's end renders it whole.
            .exact_record => blk: {
                try projector.append(alloc, "\u{65e5}");
                try projector.append(alloc, marks[0 .. command_record_exact_bytes - "\u{65e5}x".len]);
                try projector.append(alloc, "x");
                break :blk projector.finish(alloc);
            },
        };
        try std.testing.expectError(error.InputPending, result);
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
}

test "a pending key stops each Ctrl+O command record in memory while it renders" {
    const alloc = std.testing.allocator;
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    // More units than the checkpoint's work between two polls.
    const record = try alloc.alloc(u8, 4 * build_checkpoint.work_quota);
    defer alloc.free(record);
    @memset(record, 'x');
    const result = try std.mem.concat(alloc, u8, &.{ "exit_code=0\n<stdout>\n", record, "\n</stdout>\n" });
    defer alloc.free(result);
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{ .entry_id = 1 }};
    defer blocks[0].deinit(alloc);
    try blocks[0].lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, record) });
    blocks[0].total_lines = 1;
    blocks[0].retained_text_bytes = record.len;
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("│ compact\n"),
        .class = .command_output,
    } }};
    const Site = enum { block_at_its_entry, marked_block, block, active_prefix, inline_result };
    for (std.enums.values(Site)) |site| {
        errdefer std.debug.print("site {t}\n", .{site});
        var probe = PendingInputProbe{};
        var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
        var builder = ProjectionBuilder.init(alloc, plain, 80);
        defer builder.deinit();
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const stopped: anyerror!void = switch (site) {
            .block_at_its_entry => blk: {
                var projection = buildProjectionWithDiffResolverInterruptible(alloc, &entries, &.{}, &blocks, plain, 80, null, null, &checkpoint) catch |err| break :blk err;
                projection.deinit(alloc);
                break :blk {};
            },
            .marked_block => if (appendCommandBlockMarked(&builder, 1, alloc, blocks[0], plain, 80, &checkpoint)) |_| {} else |err| err,
            .block => if (appendCommandBlock(&out.writer, alloc, blocks[0], plain, 80, &checkpoint)) |_| {} else |err| err,
            .active_prefix => appendStableActiveCommandPrefix(&builder, 1, alloc, blocks[0], plain, 80, &checkpoint),
            .inline_result => if (appendInlineCommandResultRangeWithBuilder(&out.writer, null, 0, alloc, plain, result, 80, 0, std.math.maxInt(usize), &checkpoint)) |_| {} else |err| err,
        };
        try std.testing.expectError(error.InputPending, stopped);
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
}

// The Ctrl+O build reflows a diff and wraps a notice's gray rows with
// checkpoints, so a pending key never waits for a large one (R2.1).
test "a pending key stops the Ctrl+O build while it reflows a diff or wraps a notice's rows" {
    const alloc = std.testing.allocator;
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    // More diff lines, and more bytes of notice, than the checkpoint's work
    // between two polls.
    var diff: std.ArrayList(u8) = .empty;
    defer diff.deinit(alloc);
    for (0..build_checkpoint.work_quota) |index| try diff.print(alloc, "  │ {d} + line {d} of the change\n", .{ index + 1, index });
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    for (0..build_checkpoint.work_quota) |index| try body.print(alloc, "word {d} ", .{index});
    const Case = enum { diff, notice };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {t}\n", .{case});
        const entries = [_]transcript_blocks.TranscriptEntry{switch (case) {
            .diff => .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = diff.items, .class = .diff_block } },
            .notice => .{ .semantic_notice = .{ .id = 1, .topic = "", .tone = .warning, .body = body.items, .visibility = .compact_and_full } },
        }};
        var probe = PendingInputProbe{};
        var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
        // A build that does not stop frees its projection before the check,
        // so the check reads no freed memory.
        const stopped: anyerror!void = if (buildProjectionWithDiffResolverInterruptible(alloc, &entries, &.{}, &.{}, plain, 80, null, null, &checkpoint)) |projection| blk: {
            var owned = projection;
            owned.deinit(alloc);
            break :blk {};
        } else |err| err;
        try std.testing.expectError(error.InputPending, stopped);
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
}

// A notice's passes that write its links as text and make it
// terminal-safe, and the pass that takes the styles out of a turn's totals,
// count the text they read, not only the gray rows after them, so text that
// draws no row, such as trailing line breaks or styles alone, never keeps a
// pending key waiting (R2.1).
test "a pending key stops the Ctrl+O build while it reads a notice's text or a turn's totals" {
    const alloc = std.testing.allocator;
    // More bytes than the checkpoint's work between two polls, none of
    // which draws a row.
    const breaks = try alloc.alloc(u8, 4 * build_checkpoint.work_quota);
    defer alloc.free(breaks);
    @memset(breaks, '\n');
    var styles_only: std.ArrayList(u8) = .empty;
    defer styles_only.deinit(alloc);
    for (0..build_checkpoint.work_quota) |_| try styles_only.appendSlice(alloc, "\x1b[0m");
    const Case = enum { notice_body, notice_detail, turn_totals };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {t}\n", .{case});
        const entries = [_]transcript_blocks.TranscriptEntry{switch (case) {
            .notice_body => .{ .semantic_notice = .{ .id = 1, .topic = "", .tone = .warning, .body = breaks, .visibility = .compact_and_full } },
            .notice_detail => .{ .semantic_notice = .{ .id = 1, .topic = "", .tone = .warning, .body = "", .detail = breaks, .visibility = .compact_and_full } },
            .turn_totals => .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = styles_only.items, .class = .turn_summary } },
        }};
        var probe = PendingInputProbe{};
        var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
        const stopped: anyerror!void = if (buildProjectionWithDiffResolverInterruptible(alloc, &entries, &.{}, &.{}, test_plain_styles, 80, null, null, &checkpoint)) |projection| blk: {
            var owned = projection;
            owned.deinit(alloc);
            break :blk {};
        } else |err| err;
        try std.testing.expectError(error.InputPending, stopped);
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
}

// Ctrl+O polls before it makes all of a tool's output terminal-safe, so a
// pending key never waits for that pass over a large output (R2.1).
test "Ctrl+O polls for a pending key before it makes all of a large tool output terminal-safe" {
    const test_alloc = std.testing.allocator;
    // Letters, wide and four-byte characters, controls, tabs, and line
    // breaks, so the pieces the pass reads split each kind of character.
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(test_alloc);
    while (raw.items.len < 16 * build_checkpoint.work_quota) try raw.appendSlice(test_alloc, "ab日本\x1b[31m\t🚀\x07c\n");
    const Probe = struct {
        pending: bool,
        counted: *testing_allocator.LiveBytes,
        live_at_first_poll: ?usize = null,

        fn inputPending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.live_at_first_poll == null) self.live_at_first_poll = self.counted.live;
            return self.pending;
        }
    };
    var counted: testing_allocator.LiveBytes = .{ .child = test_alloc };
    const alloc = counted.allocator();
    var stopped_out: std.Io.Writer.Allocating = .init(test_alloc);
    defer stopped_out.deinit();
    var pending = Probe{ .pending = true, .counted = &counted };
    var stopping = BuildCheckpoint.init(&pending, Probe.inputPending);
    try std.testing.expectError(
        error.InputPending,
        appendTerminalSafeToolOutputInterruptible(&stopped_out.writer, alloc, test_plain_styles, raw.items, 80, &stopping),
    );
    // The key stops it before it holds the output's terminal-safe copy.
    try std.testing.expect(pending.live_at_first_poll.? < raw.items.len / 4);

    // With no key pending it draws what it draws with no checkpoint.
    var polled: std.Io.Writer.Allocating = .init(test_alloc);
    defer polled.deinit();
    var idle = Probe{ .pending = false, .counted = &counted };
    var polling = BuildCheckpoint.init(&idle, Probe.inputPending);
    try appendTerminalSafeToolOutputInterruptible(&polled.writer, alloc, test_plain_styles, raw.items, 80, &polling);
    var unpolled: std.Io.Writer.Allocating = .init(test_alloc);
    defer unpolled.deinit();
    try appendTerminalSafeToolOutput(&unpolled.writer, alloc, test_plain_styles, raw.items, 80);
    try std.testing.expectEqualStrings(unpolled.written(), polled.written());
}

/// Polls with no key pending, and keeps the most bytes `out` grew by before
/// a poll, between two polls, or after the last.
const OutputGrowthProbe = struct {
    out: *std.Io.Writer.Allocating,
    last_len: usize = 0,
    widest_growth: usize = 0,

    fn inputPending(context: *anyopaque) bool {
        const self: *OutputGrowthProbe = @ptrCast(@alignCast(context));
        self.noteGrowth();
        return false;
    }

    fn noteGrowth(self: *OutputGrowthProbe) void {
        const len = self.out.written().len;
        self.widest_growth = @max(self.widest_growth, len - self.last_len);
        self.last_len = len;
    }
};

// Ctrl+O polls while it writes the wrapped rows of a tool's output, and of a
// notice line, so a pending key never waits for all of them (R2.1).
test "Ctrl+O polls for input while it writes the wrapped rows of a tool output or a notice line" {
    const alloc = std.testing.allocator;
    const quota = build_checkpoint.work_quota;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var index: usize = 0;
    while (text.items.len < 16 * quota) : (index += 1) try text.print(alloc, "word{d} ", .{index});
    const Case = enum { tool_output, notice_line };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {t}\n", .{case});
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var probe = OutputGrowthProbe{ .out = &out };
        var checkpoint = BuildCheckpoint.init(&probe, OutputGrowthProbe.inputPending);
        switch (case) {
            .tool_output => try appendTerminalSafeToolOutputInterruptible(&out.writer, alloc, test_plain_styles, text.items, 80, &checkpoint),
            .notice_line => {
                var builder = ProjectionBuilder.init(alloc, test_plain_styles, 80);
                defer builder.deinit();
                // The gray rows read only the screen's width and the build.
                var context = ProjectionComposeContext{
                    .alloc = alloc,
                    .builder = &builder,
                    .entries = &.{},
                    .source_index = undefined,
                    .entry_actions = &.{},
                    .anchor_entry_id = null,
                    .emitted_command_blocks = &.{},
                    .full_diff_resolver = null,
                    .cols = 80,
                    .checkpoint = &checkpoint,
                };
                try context.appendGrayRows(&out, text.items);
            },
        }
        probe.noteGrowth();
        errdefer std.debug.print("widest growth {d} bytes of {d}\n", .{ probe.widest_growth, out.written().len });
        try std.testing.expect(probe.widest_growth <= 2 * quota);
    }
}

// When a saved result itself is gone, Ctrl+O polls before it makes all of its
// preview terminal-safe, so a pending key never waits for that pass (R2.1).
test "Ctrl+O polls for a pending key before it makes all of an unavailable result's preview terminal-safe" {
    const test_alloc = std.testing.allocator;
    var preview: std.ArrayList(u8) = .empty;
    defer preview.deinit(test_alloc);
    while (preview.items.len < 16 * build_checkpoint.work_quota) try preview.appendSlice(test_alloc, "ab日本\x1b[31m\t🚀\x07c\n");
    const Probe = struct {
        counted: *testing_allocator.LiveBytes,
        live_at_first_poll: ?usize = null,

        fn inputPending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.live_at_first_poll == null) self.live_at_first_poll = self.counted.live;
            return true;
        }
    };
    var counted: testing_allocator.LiveBytes = .{ .child = test_alloc };
    const alloc = counted.allocator();
    var pending = Probe{ .counted = &counted };
    var stopping = BuildCheckpoint.init(&pending, Probe.inputPending);
    var walker = ProjectionRowWalker.initWindow(alloc, 80, 0, std.math.maxInt(u16), &stopping);
    defer walker.deinit();
    const stored: StoredResult = .{ .handle = "gone", .preview = preview.items };
    try std.testing.expectError(error.InputPending, appendStoredResultFallback(alloc, &walker, test_plain_styles, stored));
    // The key stops it before it holds the preview's terminal-safe copy.
    try std.testing.expect(pending.live_at_first_poll.? < preview.items.len / 4);
}

test "a pending key stops a paged command record while it renders the rows it holds" {
    const alloc = std.testing.allocator;
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var walker = ProjectionRowWalker.initWindow(alloc, 80, 0, std.math.maxInt(u16), null);
    defer walker.deinit();
    var projector = PagedLiteralCommandRecord{ .walker = &walker, .styles = plain };
    defer projector.deinit(alloc);
    // Past the exact limit, so the record walks its text and holds its rows.
    const lead = try alloc.alloc(u8, command_record_exact_bytes + 1);
    defer alloc.free(lead);
    @memset(lead, 'a');
    try projector.append(alloc, lead);
    // Visible units that each take a full run of marks, more units in all
    // than the checkpoint's work between two polls.
    const marked = "a" ++ text_utils.repeat("\u{301}", assistant_wrap.literal_command_zero_width_row_byte_limit / "\u{301}".len);
    for (0..70) |_| try projector.append(alloc, marked);
    try std.testing.expect(projector.pending_valid);
    // From here a key is pending, with a full quota of work before the first
    // poll. The walker counts what it writes as work too, so the stop must
    // come before any of the held rows reaches it.
    var probe = PendingInputProbe{};
    var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
    walker.build_checkpoint = &checkpoint;
    const written = walker.window.?.writer.written().len;
    try std.testing.expectError(error.InputPending, projector.finish(alloc));
    try std.testing.expectEqual(@as(usize, 1), probe.polls);
    try std.testing.expectEqual(written, walker.window.?.writer.written().len);
}

test "a pending key stops a paged command record in a long run of tabs past the row's end" {
    const alloc = std.testing.allocator;
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    for ([_][]const u8{ "x", "\u{65e5}" }) |lead| {
        errdefer std.debug.print("lead {f}\n", .{std.zig.fmtString(lead)});
        var probe = PendingInputProbe{};
        var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
        // At 1 column the lead fills the row, and the wide one draws as `?`.
        var walker = ProjectionRowWalker.initMeasure(1, &checkpoint);
        var projector = PagedLiteralCommandRecord{ .walker = &walker, .styles = plain };
        defer projector.deinit(alloc);
        // Past the exact limit, and more tabs than the checkpoint's work
        // between two polls.
        const text = try alloc.alloc(u8, command_record_exact_bytes + 1);
        defer alloc.free(text);
        @memset(text, '\t');
        @memcpy(text[0..lead.len], lead);
        try std.testing.expectError(error.InputPending, projector.append(alloc, text));
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
}

test "a paged command record measures each row it emits as the screen draws it, joined across the tabs that draw nothing" {
    const alloc = std.testing.allocator;
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for ([_][]const u8{ "1\t\u{fe0f}\u{20e3}", "\u{2764}\t\u{fe0f}" }) |joined| for ([_]u16{ 1, 6, 80 }) |cols| {
        errdefer std.debug.print("{f} at {d} columns\n", .{ std.zig.fmtString(joined), cols });
        var measure = ProjectionRowWalker.initMeasure(cols, null);
        var paged = PagedLiteralCommandRecord{ .walker = &measure, .styles = plain };
        defer paged.deinit(alloc);
        // Each line puts the base at its row's last column, where the tab
        // draws nothing, and goes on past the row with no space, so the
        // record holds the row and emits it when the next row starts. Past
        // the exact limit, so the record walks its text.
        const content_cols = paged.contentCols();
        text.clearRetainingCapacity();
        while (text.items.len <= command_record_exact_bytes) {
            try text.appendNTimes(alloc, 'x', content_cols - 1);
            try text.appendSlice(alloc, joined);
            try text.appendNTimes(alloc, 'y', content_cols + 3);
            try text.append(alloc, '\n');
        }
        // The last row holds text, so the terminal touches each row the
        // walker counts.
        text.shrinkRetainingCapacity(text.items.len - 1);
        try paged.append(alloc, text.items);
        try paged.finish(alloc);
        // The shared wrap of the whole record, as the walker measures it.
        const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(alloc, plain, text.items, cols);
        defer alloc.free(expected);
        var shared = ProjectionRowWalker.initMeasure(cols, null);
        _ = try shared.append(expected);
        try std.testing.expectEqual(shared.totalRows(), measure.totalRows());
        // The rows are the bytes the walker draws for the shared wrap, with a
        // `?` for a wide character at one column, and fx's terminal engine
        // draws them on as many rows as the walker counts.
        var shared_window = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
        defer shared_window.deinit();
        _ = try shared_window.append(expected);
        const shared_rows = try shared_window.toOwnedSlice();
        defer alloc.free(shared_rows);
        var window = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
        defer window.deinit();
        var drawn = PagedLiteralCommandRecord{ .walker = &window, .styles = plain };
        defer drawn.deinit(alloc);
        try drawn.append(alloc, text.items);
        try drawn.finish(alloc);
        const rows = try window.toOwnedSlice();
        defer alloc.free(rows);
        try std.testing.expectEqualStrings(shared_rows, rows);
        var grid = try vt_emulator.Grid.init(alloc, cols, @intCast(window.totalRows() + 2));
        defer grid.deinit();
        var stats: vt_emulator.FeedStats = .{};
        try grid.feedWithStats(rows, &stats);
        try std.testing.expectEqual(window.totalRows(), stats.max_row_touched);
    };
}

test "a paged command record steps over a run of tabs past the row's end at once" {
    const alloc = std.testing.allocator;
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    // The run ends its line, and each tail starts a line of its own.
    const tails = [_][]const u8{ "", "\nxyz", "\nxyz abc", "\nabc\n\tdef", "\n\u{65e5}\t\u{301}x" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for ([_][]const u8{ "", "abc" }) |lead| for (tails) |tail| for ([_]u16{ 1, 2, 3, 4, 10, 20, 80 }) |cols| {
        errdefer std.debug.print("lead {f}, tail {f}, {d} columns\n", .{ std.zig.fmtString(lead), std.zig.fmtString(tail), cols });
        var steps: [2]usize = undefined;
        // Past the exact limit both times, so the record walks its text.
        for ([_]usize{ command_record_exact_bytes + 1, 10 * command_record_exact_bytes }, 0..) |tab_count, index| {
            text.clearRetainingCapacity();
            try text.appendSlice(alloc, lead);
            try text.appendNTimes(alloc, '\t', tab_count);
            try text.appendSlice(alloc, tail);
            var walker = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
            defer walker.deinit();
            var projector = PagedLiteralCommandRecord{ .walker = &walker, .styles = plain };
            defer projector.deinit(alloc);
            const before = test_paged_record_steps;
            try projector.append(alloc, text.items);
            try projector.finish(alloc);
            steps[index] = test_paged_record_steps - before;
            // It draws what the shared wrap draws.
            const actual = try walker.toOwnedSlice();
            defer alloc.free(actual);
            const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(alloc, plain, text.items, cols);
            defer alloc.free(expected);
            try std.testing.expectEqualStrings(expected, actual);
        }
        errdefer std.debug.print("{d} steps for the shorter run, {d} for the longer\n", .{ steps[0], steps[1] });
        try std.testing.expectEqual(steps[0], steps[1]);
    };
}

test "a paged command record draws the same rows from pieces as from the whole record" {
    const alloc = std.testing.allocator;
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    // Past the exact limit, so the record walks its text, and the line ends
    // before the pieces under test.
    const lead = try alloc.alloc(u8, command_record_exact_bytes + 1);
    defer alloc.free(lead);
    @memset(lead, 'a');
    lead[lead.len - 1] = '\n';
    // At one column a wide letter draws as `?`, and its marks, also after
    // its tabs, go with it.
    const tails = [_][]const u8{
        "\u{65e5}\t\t\t\u{301}x",
        "x\u{65e5}\u{301}\u{302}\t\t\u{301}y z",
        "ab \u{65e5}" ++ text_utils.repeat("\t", 40) ++ "\u{301}\u{301}",
        "\u{65e5}\u{65e5} \t\u{301}\n\u{301}end",
    };
    for (tails) |tail| for ([_]u16{ 1, 2, 4, 80 }) |cols| {
        const text = try std.mem.concat(alloc, u8, &.{ lead, tail });
        defer alloc.free(text);
        const expected = try command_output_runtime.renderFullDetailCommandOutputRecord(alloc, plain, text, cols);
        defer alloc.free(expected);
        // The tail in two pieces, cut at each of its bytes, and then one
        // byte at a time.
        var cut: usize = 0;
        while (cut <= tail.len + 1) : (cut += 1) {
            errdefer std.debug.print("tail {f}, {d} columns, cut {d}\n", .{ std.zig.fmtString(tail), cols, cut });
            var walker = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
            defer walker.deinit();
            var projector = PagedLiteralCommandRecord{ .walker = &walker, .styles = plain };
            defer projector.deinit(alloc);
            try projector.append(alloc, lead);
            if (cut <= tail.len) {
                try projector.append(alloc, tail[0..cut]);
                try projector.append(alloc, tail[cut..]);
            } else {
                for (0..tail.len) |index| try projector.append(alloc, tail[index..][0..1]);
            }
            try projector.finish(alloc);
            const actual = try walker.toOwnedSlice();
            defer alloc.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        }
    };
}

// An empty record wraps to nothing, so its wrap ticks nothing, yet a block or
// a result of thousands of empty lines polls while it renders them (R2.1).
test "a pending key stops each Ctrl+O command record in memory in a run of empty lines" {
    const alloc = std.testing.allocator;
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    // More lines than the checkpoint's work between two polls.
    const line_count = 2 * build_checkpoint.work_quota;
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{ .entry_id = 1 }};
    defer blocks[0].deinit(alloc);
    for (0..line_count) |_| try blocks[0].lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, ""), .terminated = true });
    blocks[0].total_lines = line_count;
    const line_breaks = try alloc.alloc(u8, line_count);
    defer alloc.free(line_breaks);
    @memset(line_breaks, '\n');
    const result = try std.mem.concat(alloc, u8, &.{ "exit_code=0\n<stdout>\n", line_breaks, "</stdout>\n" });
    defer alloc.free(result);
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("│ compact\n"),
        .class = .command_output,
    } }};
    const Site = enum { block_at_its_entry, marked_block, block, active_prefix, inline_result };
    for (std.enums.values(Site)) |site| {
        errdefer std.debug.print("site {t}\n", .{site});
        var probe = PendingInputProbe{};
        var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
        var builder = ProjectionBuilder.init(alloc, plain, 80);
        defer builder.deinit();
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const stopped: anyerror!void = switch (site) {
            .block_at_its_entry => blk: {
                var projection = buildProjectionWithDiffResolverInterruptible(alloc, &entries, &.{}, &blocks, plain, 80, null, null, &checkpoint) catch |err| break :blk err;
                projection.deinit(alloc);
                break :blk {};
            },
            .marked_block => if (appendCommandBlockMarked(&builder, 1, alloc, blocks[0], plain, 80, &checkpoint)) |_| {} else |err| err,
            .block => if (appendCommandBlock(&out.writer, alloc, blocks[0], plain, 80, &checkpoint)) |_| {} else |err| err,
            .active_prefix => appendStableActiveCommandPrefix(&builder, 1, alloc, blocks[0], plain, 80, &checkpoint),
            .inline_result => if (appendInlineCommandResultRangeWithBuilder(&out.writer, null, 0, alloc, plain, result, 80, 0, std.math.maxInt(usize), &checkpoint)) |_| {} else |err| err,
        };
        try std.testing.expectError(error.InputPending, stopped);
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
}

// A stored result's fallbacks copy a block's raw entries, after a scan of
// every transcript entry, and write a result that is not a command's output,
// with checkpoints, so a pending key never waits for all of it (R2.1).
test "a pending key stops a command fallback while it copies a block's entries or writes a result" {
    const alloc = std.testing.allocator;
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    // More units than the checkpoint's work between two polls.
    const big = try alloc.alloc(u8, 4 * build_checkpoint.work_quota);
    defer alloc.free(big);
    @memset(big, 'x');
    // The block lists an entry that it holds no line for, so its output
    // comes from the transcript's raw entries.
    var block: command_output_runtime.CommandOutputBlock = .{ .entry_id = 1 };
    defer block.deinit(alloc);
    try block.live_entry_ids.append(alloc, 1);
    try std.testing.expect(!block.canReconstructEntries());
    const Case = enum { many_entries, large_entry, result };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {t}\n", .{case});
        var entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
        defer entries.deinit(alloc);
        var probe = PendingInputProbe{};
        var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
        const stopped: anyerror!void = switch (case) {
            .many_entries, .large_entry => blk: {
                // Entries of other blocks come first, more than the work
                // between two polls.
                if (case == .many_entries) for (0..2 * build_checkpoint.work_quota) |index| try entries.append(alloc, .{ .raw_bytes = .{
                    .id = @intCast(100 + index),
                    .created_at_ms = 0,
                    .bytes = @constCast("│ other\n"),
                    .class = .command_output,
                } });
                try entries.append(alloc, .{ .raw_bytes = .{
                    .id = 1,
                    .created_at_ms = 0,
                    .bytes = if (case == .large_entry) big else @constCast("│ owned\n"),
                    .class = .command_output,
                } });
                const output = retainedCommandBlockOutput(alloc, entries.items, block, plain, 80, &checkpoint) catch |err| break :blk err;
                if (output) |bytes| alloc.free(bytes);
                break :blk {};
            },
            .result => blk: {
                const detail: ToolDetailRecord = .{ .entry_id = 1, .tool_name = @constCast("run_command"), .result = big };
                const output = degradedInlineCommandFallback(alloc, &.{}, &detail, &.{}, null, plain, 80, &checkpoint) catch |err| break :blk err;
                alloc.free(output);
                break :blk {};
            },
        };
        try std.testing.expectError(error.InputPending, stopped);
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
}

test "a result written under the detail indent in pieces is the same as written whole" {
    const alloc = std.testing.allocator;
    const piece = terminal_safe_piece_bytes;
    const text = try std.mem.concat(alloc, u8, &.{
        text_utils.repeat("a", piece - 1), "\u{65e5}",
        text_utils.repeat("b", piece - 3), "\x1b[31mred\x1b[0m\tc\n",
        text_utils.repeat("d", piece - 1), "\n",
        "\u{301}e\r\nf",
    });
    defer alloc.free(text);
    var whole: std.Io.Writer.Allocating = .init(alloc);
    defer whole.deinit();
    var stream = TerminalSafeIndentedWriter{};
    try stream.append(&whole.writer, text);
    try stream.finish(&whole.writer);
    if (!stream.line_start) try whole.writer.writeByte('\n');
    var pieces: std.Io.Writer.Allocating = .init(alloc);
    defer pieces.deinit();
    try appendTerminalSafeIndented(&pieces.writer, text, null);
    try std.testing.expectEqualStrings(whole.written(), pieces.written());
}

// A piece of the indented result is one checkpoint quota, not 4096 bytes by
// its own number, so a smaller quota still polls once for each quota
// (R1.8, R2.1).
test "a result written under the detail indent polls for input once for each checkpoint quota" {
    const alloc = std.testing.allocator;
    const quotas = 8;
    const text = try alloc.alloc(u8, quotas * build_checkpoint.work_quota);
    defer alloc.free(text);
    @memset(text, 'x');
    var probe = PendingAtPollProbe{ .at = std.math.maxInt(usize) };
    var checkpoint = BuildCheckpoint.init(&probe, PendingAtPollProbe.pending);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try appendTerminalSafeIndented(&out.writer, text, &checkpoint);
    try std.testing.expectEqual(@as(usize, quotas), probe.polls);
}

/// Bytes of one stream that a `CommandByteReader` holds, until it moves on.
const TaggedCommandRun = struct {
    stream: command_output_content.Stream,
    bytes: []const u8,
};

/// The most bytes a reader decodes between two takes, so the bytes it takes
/// count as work at least once for each checkpoint quota (R2.1).
const command_record_piece_bytes: usize = build_checkpoint.work_quota;

/// The first bytes of `run` that one decode takes: through its first line
/// end, since a record ends only there, and at most
/// `command_record_piece_bytes`. The decoder ends a line only at a `\n`.
fn commandRecordPiece(run: []const u8) []const u8 {
    const limit = @min(run.len, command_record_piece_bytes);
    const end = if (std.mem.findScalar(u8, run[0..limit], '\n')) |newline| newline + 1 else limit;
    return run[0..end];
}

const CommandByteReader = struct {
    source: CommandFrameReader,
    checkpoint: ?*BuildCheckpoint,
    frame: ?CommandFrame = null,
    frame_offset: usize = 0,

    fn init(
        alloc: Allocator,
        capability: ?*session_child_store.SessionChildCapability,
        stored: StoredResult,
        known_ranges: ?CommandBodyRanges,
        checkpoint: ?*BuildCheckpoint,
    ) !CommandByteReader {
        return .{
            .source = try CommandFrameReader.init(alloc, capability, stored, known_ranges, checkpoint),
            .checkpoint = checkpoint,
        };
    }

    fn deinit(self: *CommandByteReader, alloc: Allocator) void {
        if (self.frame) |frame| alloc.free(frame.payload);
        self.source.deinit();
        self.* = undefined;
    }

    /// The bytes of one stream that come next, as many as the current frame
    /// or replay page holds, without taking them, so a reader takes a run at
    /// once and leaves the rest for its next call (`take`). Null at the end.
    fn peekRun(self: *CommandByteReader, alloc: Allocator) !?TaggedCommandRun {
        if (builtin.is_test) test_command_byte_reader_steps += 1;
        const run = try self.peekWholeRun(alloc) orelse return null;
        if (builtin.is_test and test_command_reader_one_byte) return .{ .stream = run.stream, .bytes = run.bytes[0..1] };
        return run;
    }

    fn peekWholeRun(self: *CommandByteReader, alloc: Allocator) !?TaggedCommandRun {
        if (self.source == .replay) {
            const run = try self.source.replay.peekRun() orelse return null;
            return .{ .stream = run.stream, .bytes = run.bytes };
        }
        while (true) {
            if (self.frame) |frame| {
                if (self.frame_offset < frame.payload.len) {
                    return .{ .stream = frame.stream, .bytes = frame.payload[self.frame_offset..] };
                }
                alloc.free(frame.payload);
                self.frame = null;
                self.frame_offset = 0;
            }
            self.frame = try self.source.next(alloc) orelse return null;
        }
    }

    /// Takes the first `count` bytes of the run that `peekRun` returned. Each
    /// counts as one unit of work, as when the readers took one byte at a
    /// time (R2.1).
    fn take(self: *CommandByteReader, count: usize) !void {
        if (self.source == .replay) {
            self.source.replay.takeRun(count);
        } else {
            self.frame_offset += count;
        }
        try build_checkpoint.consume(self.checkpoint, count);
    }
};

/// The runs the Ctrl+O command readers ask for, for the test that they read a
/// stored record in runs, not one byte at a time.
threadlocal var test_command_byte_reader_steps: usize = 0;
/// The readers take one byte at a time, as before they read runs, for the
/// test that both ways draw the same rows.
threadlocal var test_command_reader_one_byte: bool = false;

const RecordOrderReader = struct {
    bytes: CommandByteReader,
    decoders: [2]command_output_content.Decoder = .{ .{}, .{} },
    open: [2]bool = .{ false, false },
    created: ?command_output_content.Stream = null,
    finished: bool = false,

    fn init(
        alloc: Allocator,
        capability: ?*session_child_store.SessionChildCapability,
        stored: StoredResult,
        known_ranges: ?CommandBodyRanges,
        checkpoint: ?*BuildCheckpoint,
    ) !RecordOrderReader {
        return .{ .bytes = try CommandByteReader.init(alloc, capability, stored, known_ranges, checkpoint) };
    }

    fn deinit(self: *RecordOrderReader, alloc: Allocator) void {
        self.bytes.deinit(alloc);
        self.* = undefined;
    }

    fn nextRecord(self: *RecordOrderReader, alloc: Allocator) !?command_output_content.Stream {
        if (self.finished) return null;
        while (true) {
            const run = try self.bytes.peekRun(alloc) orelse {
                inline for ([_]command_output_content.Stream{ .stdout, .stderr }) |stream| {
                    var sink = RecordOrderSink{ .reader = self, .stream = stream };
                    try self.decoders[@backingInt(stream)].finish(&sink);
                }
                self.finished = true;
                if (self.created) |stream| {
                    self.created = null;
                    return stream;
                }
                return null;
            };
            const index = @backingInt(run.stream);
            // A record opens at its first byte, which stays for the next call.
            if (!self.open[index]) {
                self.open[index] = true;
                return run.stream;
            }
            const piece = commandRecordPiece(run.bytes);
            var sink = RecordOrderSink{ .reader = self, .stream = run.stream };
            try self.decoders[index].append(piece, &sink);
            try self.bytes.take(piece.len);
            if (self.created) |stream| {
                self.created = null;
                return stream;
            }
        }
    }
};

const RecordOrderSink = struct {
    reader: *RecordOrderReader,
    stream: command_output_content.Stream,

    fn ensureOpen(self: *RecordOrderSink) void {
        const index = @backingInt(self.stream);
        if (self.reader.open[index]) return;
        self.reader.open[index] = true;
        self.reader.created = self.stream;
    }

    pub fn appendText(self: *RecordOrderSink, _: []const u8) !void {
        self.ensureOpen();
    }

    pub fn finishLine(self: *RecordOrderSink) !void {
        self.ensureOpen();
        self.reader.open[@backingInt(self.stream)] = false;
    }

    pub fn replaceLine(self: *RecordOrderSink) !void {
        self.ensureOpen();
    }
};

const RecordGeneration = struct {
    final_generation: usize,
    valid: bool,
};

const StreamGenerationReader = struct {
    stream: command_output_content.Stream,
    bytes: CommandByteReader,
    decoder: command_output_content.Decoder = .{},
    open: bool = false,
    generation: usize = 0,
    visible: bool = false,
    terminated: bool = false,
    finished: bool = false,

    fn init(
        alloc: Allocator,
        capability: ?*session_child_store.SessionChildCapability,
        stored: StoredResult,
        known_ranges: ?CommandBodyRanges,
        stream: command_output_content.Stream,
        checkpoint: ?*BuildCheckpoint,
    ) !StreamGenerationReader {
        return .{
            .stream = stream,
            .bytes = try CommandByteReader.init(alloc, capability, stored, known_ranges, checkpoint),
        };
    }

    fn deinit(self: *StreamGenerationReader, alloc: Allocator) void {
        self.bytes.deinit(alloc);
        self.* = undefined;
    }

    fn nextRecord(self: *StreamGenerationReader, alloc: Allocator) !?RecordGeneration {
        if (self.finished) return null;
        while (try self.bytes.peekRun(alloc)) |run| {
            if (run.stream != self.stream) {
                try self.bytes.take(run.bytes.len);
                continue;
            }
            if (!self.open) self.beginRecord();
            self.terminated = false;
            const piece = commandRecordPiece(run.bytes);
            var sink = StreamGenerationSink{ .reader = self };
            try self.decoder.append(piece, &sink);
            try self.bytes.take(piece.len);
            if (self.terminated) return self.takeCompleted(true);
        }
        var sink = StreamGenerationSink{ .reader = self };
        try self.decoder.finish(&sink);
        self.finished = true;
        if (!self.open) return null;
        return self.takeCompleted(false);
    }

    fn beginRecord(self: *StreamGenerationReader) void {
        self.open = true;
        self.generation = 0;
        self.visible = false;
    }

    fn takeCompleted(self: *StreamGenerationReader, terminated: bool) RecordGeneration {
        const result = RecordGeneration{
            .final_generation = self.generation,
            .valid = terminated or self.visible,
        };
        self.open = false;
        self.generation = 0;
        self.visible = false;
        self.terminated = false;
        return result;
    }
};

const StreamGenerationSink = struct {
    reader: *StreamGenerationReader,

    pub fn appendText(self: *StreamGenerationSink, _: []const u8) !void {
        if (!self.reader.open) self.reader.beginRecord();
        self.reader.visible = true;
    }

    pub fn finishLine(self: *StreamGenerationSink) !void {
        if (!self.reader.open) self.reader.beginRecord();
        self.reader.terminated = true;
    }

    pub fn replaceLine(self: *StreamGenerationSink) !void {
        if (!self.reader.open) self.reader.beginRecord();
        self.reader.generation += 1;
        self.reader.visible = false;
    }
};

const StreamProjectionReader = struct {
    stream: command_output_content.Stream,
    bytes: CommandByteReader,
    decoder: command_output_content.Decoder = .{},
    projector: PagedLiteralCommandRecord,
    open: bool = false,
    generation: usize = 0,
    visible: bool = false,
    terminated: bool = false,
    target_generation: usize = 0,
    emit: bool = false,
    finished: bool = false,

    fn init(
        alloc: Allocator,
        capability: ?*session_child_store.SessionChildCapability,
        stored: StoredResult,
        known_ranges: ?CommandBodyRanges,
        stream: command_output_content.Stream,
        walker: *ProjectionRowWalker,
        styles: transcript_blocks.Styles,
    ) !StreamProjectionReader {
        return .{
            .stream = stream,
            .bytes = try CommandByteReader.init(alloc, capability, stored, known_ranges, walker.build_checkpoint),
            .projector = .{ .walker = walker, .styles = styles },
        };
    }

    fn deinit(self: *StreamProjectionReader, alloc: Allocator) void {
        self.projector.deinit(alloc);
        self.bytes.deinit(alloc);
        self.* = undefined;
    }

    fn projectNext(
        self: *StreamProjectionReader,
        alloc: Allocator,
        expected: RecordGeneration,
        should_emit: bool,
    ) !void {
        if (self.finished) return error.CommandProjectionRecordMissing;
        self.target_generation = expected.final_generation;
        self.emit = expected.valid and should_emit;
        self.projector.reset();
        while (try self.bytes.peekRun(alloc)) |run| {
            if (run.stream != self.stream) {
                try self.bytes.take(run.bytes.len);
                continue;
            }
            if (!self.open) self.beginRecord();
            self.terminated = false;
            const piece = commandRecordPiece(run.bytes);
            var sink = StreamProjectionSink{ .reader = self, .alloc = alloc };
            try self.decoder.append(piece, &sink);
            try sink.flush();
            try self.bytes.take(piece.len);
            if (self.terminated) return self.completeRecord(alloc, expected, true);
        }
        var sink = StreamProjectionSink{ .reader = self, .alloc = alloc };
        try self.decoder.finish(&sink);
        try sink.flush();
        self.finished = true;
        if (!self.open) return error.CommandProjectionRecordMissing;
        return self.completeRecord(alloc, expected, false);
    }

    fn beginRecord(self: *StreamProjectionReader) void {
        self.open = true;
        self.generation = 0;
        self.visible = false;
    }

    fn completeRecord(
        self: *StreamProjectionReader,
        alloc: Allocator,
        expected: RecordGeneration,
        terminated: bool,
    ) !void {
        const valid = terminated or self.visible;
        if (self.generation != expected.final_generation or valid != expected.valid) {
            return error.CommandProjectionGenerationMismatch;
        }
        if (self.emit) try self.projector.finish(alloc);
        self.projector.reset();
        self.open = false;
        self.generation = 0;
        self.visible = false;
        self.terminated = false;
    }
};

const StreamProjectionSink = struct {
    reader: *StreamProjectionReader,
    alloc: Allocator,
    /// The decoder hands the text on one codepoint at a time, so the sink
    /// joins the codepoints of a piece and hands the record runs, which it
    /// steps over at once, such as a run of tabs at the row's end.
    /// The reader hands them on after each piece, which ends at the line's
    /// end at the latest (`flush`). The sink holds only text of the record's
    /// last generation, which no `replaceLine` follows.
    held: [command_record_piece_bytes]u8 = undefined,
    held_len: usize = 0,

    pub fn appendText(self: *StreamProjectionSink, bytes: []const u8) !void {
        if (!self.reader.open) self.reader.beginRecord();
        self.reader.visible = true;
        if (!self.reader.emit or self.reader.generation != self.reader.target_generation) return;
        if (bytes.len > self.held.len - self.held_len) try self.flush();
        if (bytes.len > self.held.len) return self.reader.projector.append(self.alloc, bytes);
        @memcpy(self.held[self.held_len..][0..bytes.len], bytes);
        self.held_len += bytes.len;
    }

    /// Hands the record the text the sink holds.
    fn flush(self: *StreamProjectionSink) !void {
        if (self.held_len == 0) return;
        defer self.held_len = 0;
        try self.reader.projector.append(self.alloc, self.held[0..self.held_len]);
    }

    pub fn finishLine(self: *StreamProjectionSink) !void {
        if (!self.reader.open) self.reader.beginRecord();
        self.reader.terminated = true;
    }

    pub fn replaceLine(self: *StreamProjectionSink) !void {
        if (!self.reader.open) self.reader.beginRecord();
        self.reader.generation += 1;
        self.reader.visible = false;
        self.reader.projector.reset();
    }
};

/// A command record's stored output for the reader tests: written through a
/// replay capture in `chunks`, or as a command result's envelope.
const CommandReaderFixture = struct {
    tmp: std.testing.TmpDir,
    session_path: []u8,
    result_dir: []u8,
    replay_capability: session_child_store.SessionChildCapability,
    result_capability: session_child_store.SessionChildCapability,
    capture_arena: std.heap.ArenaAllocator,
    replay: types.CommandOutputReplayDescriptor,
    result_handle: []u8,

    const Chunk = struct { stream: command_output_content.Stream, bytes: []const u8 };

    fn init(alloc: Allocator, chunks: []const Chunk) !*CommandReaderFixture {
        const self = try alloc.create(CommandReaderFixture);
        errdefer alloc.destroy(self);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDir(io_mod.getIo(), "session", std.Io.File.Permissions.fromMode(0o700));
        try self.tmp.dir.createDirPath(io_mod.getIo(), "results");
        var session_dir = try self.tmp.dir.openDir(io_mod.getIo(), "session", .{ .iterate = true, .follow_symlinks = false });
        defer session_dir.close(io_mod.getIo());
        self.session_path = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "session");
        errdefer alloc.free(self.session_path);
        self.result_dir = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "results");
        errdefer alloc.free(self.result_dir);
        self.replay_capability = try session_child_store.SessionChildCapability.initForTesting(alloc, session_dir, self.session_path, .writable, .{});
        errdefer self.replay_capability.deinit();
        self.result_capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, self.result_dir, .tool_results, .writable);
        errdefer self.result_capability.deinit();
        self.capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer self.capture_arena.deinit();

        const capture_alloc = self.capture_arena.allocator();
        const capture = try command_replay_store.Capture.create(capture_alloc, 8, &self.replay_capability);
        for (chunks) |chunk| capture.appendAccepted(capture_alloc, chunk.stream, chunk.bytes);
        const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
        self.replay = switch (replay) {
            .available => |value| value,
            .unavailable => return error.TestExpectedAvailableReplay,
        };

        var envelope: std.ArrayList(u8) = .empty;
        defer envelope.deinit(alloc);
        try envelope.appendSlice(alloc, "exit_code=0\n");
        for ([_]command_output_content.Stream{ .stdout, .stderr }) |stream| {
            try envelope.print(alloc, "<{t}>\n", .{stream});
            for (chunks) |chunk| if (chunk.stream == stream) try envelope.appendSlice(alloc, chunk.bytes);
            try envelope.print(alloc, "\n</{t}>\n", .{stream});
        }
        self.result_handle = try result_store.storeLargeResultManaged(alloc, &self.result_capability, "command-reader", "shell", envelope.items);
        return self;
    }

    /// `text` on stdout, written in chunks of 4 KiB, as a command writes it.
    fn initStdout(alloc: Allocator, text: []const u8) !*CommandReaderFixture {
        var chunks: std.ArrayList(Chunk) = .empty;
        defer chunks.deinit(alloc);
        var at: usize = 0;
        while (at < text.len) : (at += 4096) try chunks.append(alloc, .{ .stream = .stdout, .bytes = text[at..@min(at + 4096, text.len)] });
        return init(alloc, chunks.items);
    }

    fn deinit(self: *CommandReaderFixture, alloc: Allocator) void {
        result_store.deleteManaged(&self.result_capability, self.result_handle) catch {};
        alloc.free(self.result_handle);
        self.replay_capability.delete(.command_artifacts, self.replay.handle) catch {};
        self.capture_arena.deinit();
        self.result_capability.deinit();
        self.replay_capability.deinit();
        alloc.free(self.result_dir);
        alloc.free(self.session_path);
        self.tmp.cleanup();
        alloc.destroy(self);
    }

    const Source = enum { replay, result };

    fn source(self: *CommandReaderFixture, which: Source) struct { *session_child_store.SessionChildCapability, StoredResult } {
        return switch (which) {
            .replay => .{ &self.replay_capability, .{ .kind = .command_replay, .handle = self.replay.handle, .framed_bytes = self.replay.framed_bytes, .preview = null } },
            .result => .{ &self.result_capability, .{ .kind = .command_result, .handle = self.result_handle, .preview = null } },
        };
    }

    /// The rows the merged source draws, and how many it counts.
    fn rows(self: *CommandReaderFixture, alloc: Allocator, which: Source, cols: u16) !struct { bytes: []u8, total: u32, measured: u32, whole: bool } {
        const capability, const stored = self.source(which);
        var walker = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
        defer walker.deinit();
        const whole = try appendMergedCommandSource(alloc, &walker, capability, .{}, stored, null);
        var measure = ProjectionRowWalker.initMeasure(cols, null);
        _ = try appendMergedCommandSource(alloc, &measure, capability, .{}, stored, null);
        return .{ .total = walker.totalRows(), .measured = measure.totalRows(), .whole = whole, .bytes = try walker.toOwnedSlice() };
    }
};

test "the Ctrl+O command readers read a stored record in runs, not one byte at a time" {
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendSlice(alloc, "abc");
    try text.appendNTimes(alloc, '\t', 1024 * 1024);
    try text.appendSlice(alloc, "\nRECORD_END\n");
    const fixture = try CommandReaderFixture.initStdout(alloc, text.items);
    defer fixture.deinit(alloc);
    for (std.enums.values(CommandReaderFixture.Source)) |which| {
        errdefer std.debug.print("source {t}\n", .{which});
        const capability, const stored = fixture.source(which);
        var walker = ProjectionRowWalker.initMeasure(80, null);
        const before = test_command_byte_reader_steps;
        _ = try appendMergedCommandSource(alloc, &walker, capability, .{}, stored, null);
        const steps = test_command_byte_reader_steps - before;
        errdefer std.debug.print("{d} reader steps for {d} bytes\n", .{ steps, text.items.len });
        // Five readers, each a piece of up to `command_record_piece_bytes`
        // at a time.
        try std.testing.expect(steps < text.items.len / 100);
    }
}

// A reader decodes at most `command_record_piece_bytes` between two
// takes, and each take counts its bytes as work, so a long record still polls
// for input once for each quota of work, as when the readers took one byte at
// a time (R2.1).
test "the Ctrl+O command readers poll for input once for each checkpoint quota that they read" {
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendNTimes(alloc, 'x', 64 * build_checkpoint.work_quota);
    try text.append(alloc, '\n');
    const fixture = try CommandReaderFixture.initStdout(alloc, text.items);
    defer fixture.deinit(alloc);
    for (std.enums.values(CommandReaderFixture.Source)) |which| {
        errdefer std.debug.print("source {t}\n", .{which});
        const capability, const stored = fixture.source(which);
        var probe = PendingAtPollProbe{ .at = std.math.maxInt(usize) };
        var checkpoint = BuildCheckpoint.init(&probe, PendingAtPollProbe.pending);
        var reader = try StreamGenerationReader.init(alloc, capability, stored, null, .stdout, &checkpoint);
        defer reader.deinit(alloc);
        const opened = probe.polls;
        while (try reader.nextRecord(alloc)) |_| {}
        const polls = probe.polls - opened;
        errdefer std.debug.print("{d} polls for {d} bytes\n", .{ polls, text.items.len });
        try std.testing.expect(polls + 1 >= text.items.len / build_checkpoint.work_quota);
    }
}

// A reader of one stream reads the other's bytes too, and skips
// them, so a pending key must stop it there (R2.1).
test "a pending key stops a Ctrl+O command reader while it skips the other stream's runs" {
    const alloc = std.testing.allocator;
    const plain = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    // More of the other stream than the work between two polls, written in
    // chunks of 4 KiB, and a short record of the reader's own stream.
    const long = try alloc.alloc(u8, 64 * build_checkpoint.work_quota);
    defer alloc.free(long);
    @memset(long, 'x');
    long[long.len - 1] = '\n';
    for ([_]command_output_content.Stream{ .stdout, .stderr }) |stream| {
        const other: command_output_content.Stream = if (stream == .stdout) .stderr else .stdout;
        var chunks: std.ArrayList(CommandReaderFixture.Chunk) = .empty;
        defer chunks.deinit(alloc);
        var at: usize = 0;
        while (at < long.len) : (at += 4096) try chunks.append(alloc, .{ .stream = other, .bytes = long[at..@min(at + 4096, long.len)] });
        try chunks.append(alloc, .{ .stream = stream, .bytes = "short\n" });
        const fixture = try CommandReaderFixture.init(alloc, chunks.items);
        defer fixture.deinit(alloc);
        for (std.enums.values(CommandReaderFixture.Source)) |which| {
            errdefer std.debug.print("source {t}, {t} reader\n", .{ which, stream });
            const capability, const stored = fixture.source(which);
            // The readers under test take the bodies that a first reader
            // found, as in a Ctrl+O pass, so no scan of their own polls.
            var first = try CommandByteReader.init(alloc, capability, stored, null, null);
            defer first.deinit(alloc);
            const known = first.source.bodyRanges();
            {
                var probe = PendingInputProbe{};
                var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
                var reader = try StreamGenerationReader.init(alloc, capability, stored, known, stream, &checkpoint);
                defer reader.deinit(alloc);
                // Its own record is 6 bytes, so only the skip can poll.
                const stopped: anyerror!void = while (true) {
                    const record = reader.nextRecord(alloc) catch |err| break err;
                    if (record == null) break {};
                };
                try std.testing.expectError(error.InputPending, stopped);
            }
            {
                var probe = PendingInputProbe{};
                var checkpoint = BuildCheckpoint.init(&probe, PendingInputProbe.pending);
                // Nothing draws, so the walker counts no rows as work.
                var walker = ProjectionRowWalker.initMeasure(80, &checkpoint);
                var reader = try StreamProjectionReader.init(alloc, capability, stored, known, stream, &walker, plain);
                defer reader.deinit(alloc);
                const stopped: anyerror!void = while (true) {
                    reader.projectNext(alloc, .{ .final_generation = 0, .valid = true }, false) catch |err| break err;
                };
                try std.testing.expectError(error.InputPending, stopped);
            }
        }
    }
}

test "a Ctrl+O pass scans a command result for its bodies once, and draws the rows it drew" {
    const alloc = std.testing.allocator;
    const chunks = [_]CommandReaderFixture.Chunk{
        .{ .stream = .stdout, .bytes = "out 1\n" },
        .{ .stream = .stderr, .bytes = "err 1\n" },
        .{ .stream = .stdout, .bytes = "out 2 with\ta tab and words that wrap\n" },
        .{ .stream = .stderr, .bytes = "err 2 \u{65e5}\u{301}\r progress\n" },
        .{ .stream = .stdout, .bytes = "out 3 with no line break" },
    };
    const fixture = try CommandReaderFixture.init(alloc, &chunks);
    defer fixture.deinit(alloc);
    const capability, const stored = fixture.source(.result);
    for ([_]u16{ 7, 80 }) |cols| {
        errdefer std.debug.print("{d} columns\n", .{cols});
        var merged = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
        defer merged.deinit();
        const before = test_command_body_scans;
        _ = try appendMergedCommandSource(alloc, &merged, capability, .{}, stored, null);
        try std.testing.expectEqual(@as(usize, 1), test_command_body_scans - before);
        // The bounded source reads the same envelope whole, with one scan.
        var bounded = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
        defer bounded.deinit();
        try std.testing.expect((try appendBoundedCommandSource(alloc, &bounded, capability, .{}, stored)) != .too_large);
        const merged_rows = try merged.toOwnedSlice();
        defer alloc.free(merged_rows);
        const bounded_rows = try bounded.toOwnedSlice();
        defer alloc.free(bounded_rows);
        try std.testing.expectEqualStrings(bounded_rows, merged_rows);
    }
}

// A result too large for the bounded source reaches the merged source only
// after the bounded source scanned it, so the merged source must not scan it
// again.
test "a Ctrl+O pass scans a command result too large for the bounded source once" {
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var line: usize = 0;
    while (text.items.len <= command_projection_scratch_bytes) : (line += 1) {
        try text.print(alloc, "stdout line {d:0>6} with words that wrap\n", .{line});
    }
    const fixture = try CommandReaderFixture.initStdout(alloc, text.items);
    defer fixture.deinit(alloc);
    const capability, const stored = fixture.source(.result);
    var bounded = ProjectionRowWalker.initWindow(alloc, 80, 0, std.math.maxInt(u16), null);
    defer bounded.deinit();
    try std.testing.expect((try appendBoundedCommandSource(alloc, &bounded, capability, .{}, stored)) == .too_large);

    var pass = ProjectionRowWalker.initWindow(alloc, 80, 0, std.math.maxInt(u16), null);
    defer pass.deinit();
    const before = test_command_body_scans;
    try std.testing.expect(try appendCommandStoredResultContent(alloc, &pass, capability, .{}, stored));
    try std.testing.expectEqual(@as(usize, 1), test_command_body_scans - before);
    var merged = ProjectionRowWalker.initWindow(alloc, 80, 0, std.math.maxInt(u16), null);
    defer merged.deinit();
    try std.testing.expect(try appendMergedCommandSource(alloc, &merged, capability, .{}, stored, null));
    const pass_rows = try pass.toOwnedSlice();
    defer alloc.free(pass_rows);
    const merged_rows = try merged.toOwnedSlice();
    defer alloc.free(merged_rows);
    try std.testing.expect(std.mem.find(u8, pass_rows, "stdout line 000000") != null);
    try std.testing.expectEqualStrings(merged_rows, pass_rows);
}

test "the Ctrl+O command readers draw a cut escape at a record's end" {
    const alloc = std.testing.allocator;
    const fixture = try CommandReaderFixture.initStdout(alloc, "abc\x1b[31");
    defer fixture.deinit(alloc);
    for (std.enums.values(CommandReaderFixture.Source)) |which| {
        errdefer std.debug.print("source {t}\n", .{which});
        const rows = try fixture.rows(alloc, which, 80);
        defer alloc.free(rows.bytes);
        errdefer std.debug.print("rows {any}\n", .{rows.bytes});
        try std.testing.expect(std.mem.find(u8, rows.bytes, "abc") != null);
        try std.testing.expect(std.mem.find(u8, rows.bytes, "[31") != null);
    }
}

test "a Ctrl+O command reader hands on all of a piece that decodes to more text than its sink holds" {
    const alloc = std.testing.allocator;
    // A NUL draws as `\x00`, a C1 control as `\u{0085}`, and a byte that is
    // no UTF-8 as `\xff`: 2,000 bytes in one piece draw about 8,000.
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    for (0..1500) |index| try line.appendSlice(alloc, switch (index % 3) {
        0 => "\x00",
        1 => "\xc2\x85",
        else => "\xff",
    });
    try line.appendSlice(alloc, "\nnext line\n");
    try std.testing.expect(line.items.len <= command_record_piece_bytes);
    const chunks = [_]CommandReaderFixture.Chunk{.{ .stream = .stdout, .bytes = line.items }};
    const fixture = try CommandReaderFixture.init(alloc, &chunks);
    defer fixture.deinit(alloc);
    for (std.enums.values(CommandReaderFixture.Source)) |which| for ([_]u16{ 7, 80 }) |cols| {
        errdefer std.debug.print("source {t}, {d} columns\n", .{ which, cols });
        const capability, const stored = fixture.source(which);
        var merged = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
        defer merged.deinit();
        _ = try appendMergedCommandSource(alloc, &merged, capability, .{}, stored, null);
        // The bounded source decodes the record whole, past any sink.
        var bounded = ProjectionRowWalker.initWindow(alloc, cols, 0, std.math.maxInt(u16), null);
        defer bounded.deinit();
        try std.testing.expect((try appendBoundedCommandSource(alloc, &bounded, capability, .{}, stored)) != .too_large);
        const merged_rows = try merged.toOwnedSlice();
        defer alloc.free(merged_rows);
        const bounded_rows = try bounded.toOwnedSlice();
        defer alloc.free(bounded_rows);
        try std.testing.expect(bounded_rows.len > command_record_piece_bytes);
        try std.testing.expectEqualStrings(bounded_rows, merged_rows);
    };
}

test "the Ctrl+O command readers draw the same rows from runs as from one byte at a time" {
    const alloc = std.testing.allocator;
    defer test_command_reader_one_byte = false;
    var prng = std.Random.DefaultPrng.init(0x4309);
    const random = prng.random();
    const atoms = [_][]const u8{ "ab", "cd ", " ", "word ", "\t", "\t\t", "\x1b[31m", "\x1b[0m", "\x1b]8;;https://example.com/\x1b\\", "\x1b]8;;\x1b\\", "\u{65e5}", "e\u{301}", "\r", "\r\n", "\n", "\n", "\x1b[" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var chunks: std.ArrayList(CommandReaderFixture.Chunk) = .empty;
    defer chunks.deinit(alloc);
    for (0..12) |case| {
        text.clearRetainingCapacity();
        chunks.clearRetainingCapacity();
        const size = random.intRangeAtMost(usize, 1, 40_000);
        while (text.items.len < size) {
            if (random.uintLessThan(u8, 40) == 0) {
                // A run of tabs that crosses page and frame edges.
                try text.appendNTimes(alloc, '\t', random.intRangeAtMost(usize, 100, 20_000));
            } else {
                try text.appendSlice(alloc, atoms[random.uintLessThan(usize, atoms.len)]);
            }
        }
        var at: usize = 0;
        while (at < text.items.len) {
            const len = @min(random.intRangeAtMost(usize, 1, 9_000), text.items.len - at);
            const stream: command_output_content.Stream = if (random.uintLessThan(u8, 4) == 0) .stderr else .stdout;
            try chunks.append(alloc, .{ .stream = stream, .bytes = text.items[at..][0..len] });
            at += len;
        }
        const fixture = try CommandReaderFixture.init(alloc, chunks.items);
        defer fixture.deinit(alloc);
        for (std.enums.values(CommandReaderFixture.Source)) |which| for ([_]u16{ 1, 7, 80 }) |cols| {
            errdefer std.debug.print("case {d}, source {t}, {d} columns\n", .{ case, which, cols });
            test_command_reader_one_byte = true;
            const one_byte = try fixture.rows(alloc, which, cols);
            defer alloc.free(one_byte.bytes);
            test_command_reader_one_byte = false;
            const runs = try fixture.rows(alloc, which, cols);
            defer alloc.free(runs.bytes);
            try std.testing.expectEqualStrings(one_byte.bytes, runs.bytes);
            try std.testing.expectEqual(one_byte.total, runs.total);
            try std.testing.expectEqual(one_byte.measured, runs.measured);
            try std.testing.expectEqual(one_byte.whole, runs.whole);
        };
    }
}

fn appendMergedCommandSource(
    alloc: Allocator,
    walker: *ProjectionRowWalker,
    capability: ?*session_child_store.SessionChildCapability,
    styles: transcript_blocks.Styles,
    stored: StoredResult,
    known_ranges: ?CommandBodyRanges,
) !bool {
    var order = try RecordOrderReader.init(alloc, capability, stored, known_ranges, walker.build_checkpoint);
    defer order.deinit(alloc);
    // The first open found where a command result's bodies are, or took them
    // from the bounded source, and the other readers take them from it rather
    // than scan the whole result again.
    const body_ranges = order.bytes.source.bodyRanges();
    // Each reader holds an open file, and the next one's open can fail, so
    // each takes its own defer as soon as it opens.
    var stdout_generation = try StreamGenerationReader.init(alloc, capability, stored, body_ranges, .stdout, walker.build_checkpoint);
    defer stdout_generation.deinit(alloc);
    var stderr_generation = try StreamGenerationReader.init(alloc, capability, stored, body_ranges, .stderr, walker.build_checkpoint);
    defer stderr_generation.deinit(alloc);
    const generations = [2]*StreamGenerationReader{ &stdout_generation, &stderr_generation };
    var stdout_projection = try StreamProjectionReader.init(alloc, capability, stored, body_ranges, .stdout, walker, styles);
    defer stdout_projection.deinit(alloc);
    var stderr_projection = try StreamProjectionReader.init(alloc, capability, stored, body_ranges, .stderr, walker, styles);
    defer stderr_projection.deinit(alloc);
    const projections = [2]*StreamProjectionReader{ &stdout_projection, &stderr_projection };

    var record_ordinal: usize = 0;
    while (try order.nextRecord(alloc)) |stream| {
        const index = @backingInt(stream);
        const generation = try generations[index].nextRecord(alloc) orelse
            return error.CommandProjectionRecordMissing;
        const in_range = record_ordinal >= stored.start_record and
            (stored.end_record == null or record_ordinal < stored.end_record.?);
        const emit = generation.valid and in_range;
        if (emit) try walker.recordCommandLine(stored.owner_entry_id, record_ordinal);
        projections[index].projectNext(alloc, generation, emit) catch |err| switch (err) {
            error.WindowFilled => return false,
            else => |other| return other,
        };
        if (generation.valid) record_ordinal += 1;
    }
    if (record_ordinal < stored.start_record) return error.CommandProjectionRecordMissing;
    if (stored.end_record) |end_record| {
        if (record_ordinal < end_record) return error.CommandProjectionRecordMissing;
    }
    return true;
}

const StoredResultSourceStream = struct {
    reader: StoredResultReader,
    range: StoredResultRange,
    offset: usize,
    terminal_safe: TerminalSafeIndentedWriter = .{},

    fn init(
        alloc: Allocator,
        capability: ?*session_child_store.SessionChildCapability,
        stored: StoredResult,
    ) !StoredResultSourceStream {
        var reader = try openStoredResultReader(alloc, capability, stored);
        errdefer reader.deinit();
        const range = try storedResultPresentationRange(alloc, &reader);
        return .{
            .reader = reader,
            .range = range,
            .offset = range.start,
            .terminal_safe = .{ .prefix = stored.line_prefix },
        };
    }

    fn deinit(self: *StoredResultSourceStream) void {
        self.reader.deinit();
        self.* = undefined;
    }

    fn hasMore(self: StoredResultSourceStream) bool {
        return self.offset < self.range.end;
    }

    fn readNextPage(
        self: *StoredResultSourceStream,
        alloc: Allocator,
    ) ![]u8 {
        std.debug.assert(self.hasMore());
        const page = try self.reader.readPage(
            alloc,
            self.offset,
            @min(result_store.full_read_chunk_bytes, self.range.end - self.offset),
        );
        errdefer alloc.free(page);
        if (page.len == 0) return error.UnexpectedEndOfResult;
        self.offset += page.len;
        return page;
    }

    fn appendPage(
        self: *StoredResultSourceStream,
        writer: *std.Io.Writer,
        page: []const u8,
    ) !void {
        try self.terminal_safe.append(writer, page);
    }

    fn appendTail(
        self: *StoredResultSourceStream,
        tail: *std.Io.Writer.Allocating,
    ) !void {
        try self.terminal_safe.finish(&tail.writer);
    }
};

fn storedResultPresentationRange(
    alloc: Allocator,
    reader: *StoredResultReader,
) !StoredResultRange {
    switch (reader.*) {
        .command_artifact => return .{ .start = 0, .end = reader.size() },
        .command_replay => return error.InvalidReplayPageRead,
        .tool_result, .command_result => {},
    }

    const probe_len = @min(reader.size(), result_store.read_default_bytes);
    const prefix = try reader.readPage(alloc, 0, probe_len);
    defer alloc.free(prefix);
    const start = contentEnvelopeStart(prefix) orelse return .{ .start = 0, .end = reader.size() };

    const suffix_len = @min(reader.size(), tool_result_display.max_content_suffix_bytes);
    const suffix_start = reader.size() - suffix_len;
    const suffix = try reader.readPage(alloc, suffix_start, suffix_len);
    defer alloc.free(suffix);
    const suffix_end = tool_result_display.contentEnvelopeSuffixEnd(suffix) orelse
        return .{ .start = 0, .end = reader.size() };
    const end = suffix_start + suffix_end;
    return if (end >= start) .{ .start = start, .end = end } else .{ .start = 0, .end = reader.size() };
}

fn contentEnvelopeStart(body: []const u8) ?usize {
    var start: usize = 0;
    if (std.mem.startsWith(u8, body, "<path>")) {
        const path_close = std.mem.find(u8, body, "</path>") orelse return null;
        start = path_close + "</path>".len;
        while (start < body.len and (body[start] == '\n' or body[start] == '\r')) : (start += 1) {}
    }
    if (!std.mem.startsWith(u8, body[start..], "<content>")) return null;
    start += "<content>".len;
    while (start < body.len and (body[start] == '\n' or body[start] == '\r')) : (start += 1) {}
    return start;
}

/// Hands a text that comes in pieces on to a reader that measures its
/// characters, without the units at the end of each piece that the next piece
/// could still change (`display_width.finalUnitsEnd`). It holds those back and
/// puts them before the next piece, so no character is split between two
/// calls. The stored result pages and the command record's codepoints come
/// through one.
const UnitCarry = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// How many of `bytes` the last call handed on.
    handed: usize = 0,

    fn deinit(self: *UnitCarry, alloc: Allocator) void {
        self.bytes.deinit(alloc);
        self.* = undefined;
    }

    /// The held bytes and `piece` up to the units a later piece could still
    /// change, which it holds. The slice is valid until the next call.
    fn take(self: *UnitCarry, alloc: Allocator, piece: []const u8) ![]const u8 {
        try self.keep(alloc, piece);
        self.handed = display_width.finalUnitsEnd(self.bytes.items);
        return self.bytes.items[0..self.handed];
    }

    /// The held bytes and all of `piece`, since the text ends with it. The
    /// slice is valid until the next call.
    fn finish(self: *UnitCarry, alloc: Allocator, piece: []const u8) ![]const u8 {
        try self.keep(alloc, piece);
        self.handed = self.bytes.items.len;
        return self.bytes.items;
    }

    fn reset(self: *UnitCarry) void {
        self.bytes.clearRetainingCapacity();
        self.handed = 0;
    }

    fn keep(self: *UnitCarry, alloc: Allocator, piece: []const u8) !void {
        const held = self.bytes.items.len - self.handed;
        @memmove(self.bytes.items[0..held], self.bytes.items[self.handed..]);
        self.bytes.items.len = held;
        self.handed = 0;
        try self.bytes.appendSlice(alloc, piece);
    }
};

/// How much text `TerminalSafeIndentedWriter.appendCounted` writes between two
/// counts of its work, in bytes: one checkpoint quota.
const terminal_safe_piece_bytes: usize = build_checkpoint.work_quota;

/// Writes terminal-safe tool detail while retaining LF as the line boundary.
/// Other controls still go through the shared terminal-safe encoder.
const TerminalSafeIndentedWriter = struct {
    encoder: text_utils.IncrementalTerminalSafeEncoder = .{},
    line_start: bool = true,
    prefix: []const u8 = "  ",
    line_suffix: []const u8 = "",

    fn append(
        self: *TerminalSafeIndentedWriter,
        writer: *std.Io.Writer,
        raw: []const u8,
    ) !void {
        var start: usize = 0;
        while (start < raw.len) {
            var separator = start;
            while (separator < raw.len and raw[separator] != '\n' and raw[separator] != '\t') : (separator += 1) {}
            if (separator == raw.len) break;

            try self.writePrefix(writer);
            try self.encoder.append(writer, raw[start..separator]);
            try self.encoder.finish(writer);
            if (raw[separator] == '\n') {
                try writer.writeAll(self.line_suffix);
                try writer.writeByte('\n');
                self.line_start = true;
            } else {
                try writer.writeAll("    ");
            }
            start = separator + 1;
        }
        if (start < raw.len) {
            try self.writePrefix(writer);
            try self.encoder.append(writer, raw[start..]);
        }
    }

    /// `append` a piece of `terminal_safe_piece_bytes` at a time, each piece
    /// counted as work for `checkpoint`, so a pending key stops a long text
    /// (R2.1). The encoder carries a letter or an escape that a piece cuts
    /// into the next.
    fn appendCounted(
        self: *TerminalSafeIndentedWriter,
        writer: *std.Io.Writer,
        raw: []const u8,
        checkpoint: ?*BuildCheckpoint,
    ) !void {
        var start: usize = 0;
        while (start < raw.len) {
            const end = @min(raw.len, start + terminal_safe_piece_bytes);
            try build_checkpoint.consume(checkpoint, end - start);
            try self.append(writer, raw[start..end]);
            start = end;
        }
    }

    fn finish(self: *TerminalSafeIndentedWriter, writer: *std.Io.Writer) !void {
        if (!self.line_start) {
            try self.encoder.finish(writer);
            try writer.writeAll(self.line_suffix);
        }
    }

    fn writePrefix(self: *TerminalSafeIndentedWriter, writer: *std.Io.Writer) !void {
        if (!self.line_start) return;
        try writer.writeAll(self.prefix);
        self.line_start = false;
    }
};

fn appendStoredResultContent(
    alloc: Allocator,
    walker: *ProjectionRowWalker,
    capability: ?*session_child_store.SessionChildCapability,
    styles: transcript_blocks.Styles,
    stored: StoredResult,
) !bool {
    if (stored.kind != .tool_result) {
        if (!try appendCommandStoredResultContent(
            alloc,
            walker,
            capability,
            styles,
            stored,
        )) return false;
        if (stored.required_replay_unavailable) {
            return appendPermanentCommandUnavailable(walker, styles);
        }
        return true;
    }
    var source = try StoredResultSourceStream.init(alloc, capability, stored);
    defer source.deinit();
    const styled_prefix = try styledSecondaryLinePrefix(alloc, styles, stored.line_prefix);
    defer alloc.free(styled_prefix);
    source.terminal_safe.prefix = styled_prefix;
    source.terminal_safe.line_suffix = styles.reset_style;
    var carry: UnitCarry = .{};
    defer carry.deinit(alloc);
    // The pages are pieces of one text, so a character drawn as `?` at the
    // end of one takes its marks off the start of the next.
    walker.beginText();
    while (source.hasMore()) {
        const page = try source.readNextPage(alloc);
        defer alloc.free(page);
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try source.appendPage(&encoded.writer, page);
        if (!try walker.appendTextPiece(try carry.take(alloc, encoded.written()), styled_prefix)) return false;
    }
    var tail: std.Io.Writer.Allocating = .init(alloc);
    defer tail.deinit();
    try source.appendTail(&tail);
    return walker.appendTextPiece(try carry.finish(alloc, tail.written()), styled_prefix);
}

fn styledSecondaryLinePrefix(
    alloc: Allocator,
    styles: transcript_blocks.Styles,
    line_prefix: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try writeSecondaryLinePrefix(&out.writer, styles, line_prefix);
    return out.toOwnedSlice();
}

/// The blank indent before every row of a tool's detail: its arguments, its
/// time and result. Ctrl+O draws no rails (`assistant_wrap.full_detail_indent`).
const detail_indent_bytes: [assistant_wrap.full_detail_indent]u8 = @splat(' ');
const detail_indent: []const u8 = &detail_indent_bytes;

fn writeSecondaryLinePrefix(
    writer: *std.Io.Writer,
    styles: transcript_blocks.Styles,
    line_prefix: []const u8,
) !void {
    try writer.writeAll(styles.dim_style);
    try writer.writeAll(line_prefix);
}

fn writeDetailLine(
    writer: *std.Io.Writer,
    styles: transcript_blocks.Styles,
    text: []const u8,
) !void {
    try writer.writeAll(styles.dim_style);
    try writer.writeAll(detail_indent);
    try writer.writeAll(text);
    try writer.writeAll(styles.reset_style);
    try writer.writeByte('\n');
}

fn writeSecondaryPrefixedLine(
    writer: *std.Io.Writer,
    styles: transcript_blocks.Styles,
    prefix: []const u8,
    text: []const u8,
) !void {
    try writeSecondaryLinePrefix(writer, styles, prefix);
    try writer.writeAll(text);
    try writer.writeAll(styles.reset_style);
    try writer.writeByte('\n');
}

fn appendStoredResultFallback(
    alloc: Allocator,
    walker: *ProjectionRowWalker,
    styles: transcript_blocks.Styles,
    stored: StoredResult,
) !bool {
    const styled_prefix = try styledSecondaryLinePrefix(alloc, styles, stored.line_prefix);
    defer alloc.free(styled_prefix);
    if (stored.retained_command_complete and !stored.required_replay_unavailable) {
        if (stored.retained_command_fallback) |retained| {
            return walker.append(retained);
        }
        return true;
    }
    if (stored.required_replay_unavailable) {
        if (stored.retained_command_fallback) |retained| {
            if (!try walker.append(retained)) return false;
        } else {
            const fallback = try storedResultFallbackBytes(
                alloc,
                styles,
                stored,
                styled_prefix,
                walker.build_checkpoint,
            );
            defer alloc.free(fallback);
            if (!try walker.appendWithSoftWrapPrefix(fallback, styled_prefix)) return false;
        }
        return appendPermanentCommandUnavailable(walker, styles);
    }
    const fallback = try storedResultFallbackBytes(
        alloc,
        styles,
        stored,
        styled_prefix,
        walker.build_checkpoint,
    );
    defer alloc.free(fallback);
    if (!try walker.appendWithSoftWrapPrefix(fallback, styled_prefix)) return false;
    if (stored.retained_command_fallback) |retained| return walker.append(retained);
    return true;
}

fn appendPermanentCommandUnavailable(
    walker: *ProjectionRowWalker,
    styles: transcript_blocks.Styles,
) !bool {
    if (!try walker.append(styles.dim_style)) return false;
    if (!try walker.append(detail_indent)) return false;
    if (!try walker.append("… full output unavailable")) return false;
    if (!try walker.append(styles.reset_style)) return false;
    return walker.append("\n");
}

fn openStoredResultReader(
    alloc: Allocator,
    capability: ?*session_child_store.SessionChildCapability,
    stored: StoredResult,
) !StoredResultReader {
    var reader: StoredResultReader = undefined;
    try openStoredResultReaderInto(&reader, alloc, capability, stored);
    return reader;
}

// noinline keeps the comptime-known error returns behind a call boundary;
// inlined into a `!StoredResultReader` result location they each materialize
// a union-sized (~8KB) error-union constant.
noinline fn openStoredResultReaderInto(
    out: *StoredResultReader,
    alloc: Allocator,
    capability: ?*session_child_store.SessionChildCapability,
    stored: StoredResult,
) !void {
    const managed = capability orelse return error.ResultHandleUnavailable;
    switch (stored.kind) {
        .tool_result => out.* = .{ .tool_result = try result_store.openReaderManaged(alloc, managed, stored.handle) },
        .command_result => out.* = .{ .command_result = try result_store.openReaderManaged(alloc, managed, stored.handle) },
        .command_artifact => {
            var file = try managed.openFileReadOnly(alloc, .command_artifacts, stored.handle);
            errdefer file.deinit();
            const stat = try file.stat();
            const size = std.math.cast(usize, stat.size) orelse return error.ResultTooLarge;
            out.* = .{ .command_artifact = .{ .file = file, .size = size } };
        },
        .command_replay => out.* = .{ .command_replay = try command_replay_store.Reader.open(
            alloc,
            managed,
            .{ .handle = stored.handle, .framed_bytes = stored.framed_bytes },
        ) },
    }
}

fn activateStoredResultFallback(stored: *StoredResult, err: anyerror) bool {
    if (stored.kind == .command_replay) {
        stored.required_replay_unavailable = true;
        if (stored.fallback_artifact_handle) |artifact_handle| {
            debug_trace.logf(
                "full_transcript",
                "command_replay_unavailable handle_bytes={d} err={s}; using command artifact fallback",
                .{ stored.handle.len, @errorName(err) },
            );
            stored.kind = .command_artifact;
            stored.handle = artifact_handle;
            stored.fallback_artifact_handle = null;
            return true;
        }
        if (stored.fallback_handle) |result_handle| {
            debug_trace.logf(
                "full_transcript",
                "command_replay_unavailable handle_bytes={d} err={s}; using stored result fallback",
                .{ stored.handle.len, @errorName(err) },
            );
            stored.kind = .command_result;
            stored.handle = result_handle;
            stored.fallback_handle = null;
            return true;
        }
        return false;
    }
    if (stored.kind != .command_artifact) return false;
    const fallback_handle = stored.fallback_handle orelse return false;
    debug_trace.logf(
        "full_transcript",
        "command_artifact_unavailable handle_bytes={d} err={s}; using stored result fallback",
        .{ stored.handle.len, @errorName(err) },
    );
    stored.kind = .command_result;
    stored.handle = fallback_handle;
    stored.fallback_handle = null;
    return true;
}

const StoredResultDegradation = enum { retry, unavailable };

/// One-way (command artifact, then retained tool result, then unavailable),
/// which bounds the measurement retry and the render restart.
fn degradeStoredResult(stored: *StoredResult, err: anyerror) StoredResultDegradation {
    if (activateStoredResultFallback(stored, err)) return .retry;
    stored.unavailable = true;
    if (err == error.ResultHandleUnavailable and stored.retained_command_complete) {
        stored.required_replay_unavailable = false;
    }
    logStoredResultUnavailable(stored.handle, err);
    return .unavailable;
}

/// The preview a saved result keeps, terminal-safe, for when the result is
/// gone. Its bytes count as work for `checkpoint` as it makes them safe
/// (R2.1). The caller owns the returned bytes.
fn storedResultFallbackBytes(
    alloc: Allocator,
    styles: transcript_blocks.Styles,
    stored: StoredResult,
    styled_prefix: []const u8,
    checkpoint: ?*BuildCheckpoint,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(styles.reset_style);
    var terminal_safe = TerminalSafeIndentedWriter{
        .prefix = styled_prefix,
        .line_suffix = styles.reset_style,
    };
    try terminal_safe.appendCounted(
        &out.writer,
        tool_result_display.contentForDisplay(stored.preview orelse ""),
        checkpoint,
    );
    try terminal_safe.finish(&out.writer);
    if (!terminal_safe.line_start) try out.writer.writeByte('\n');
    try writeSecondaryPrefixedLine(
        &out.writer,
        styles,
        stored.line_prefix,
        "Full saved result unavailable.",
    );
    return out.toOwnedSlice();
}

fn logStoredResultUnavailable(handle: []const u8, err: anyerror) void {
    debug_trace.logf(
        "full_transcript",
        "stored_result_unavailable handle_bytes={d} err={s}",
        .{ handle.len, @errorName(err) },
    );
}

/// Reads the selected Ctrl-O visual window as normal terminal source bytes.
/// The caller sends these bytes through the same prepared-transcript painter
/// that renders compact inline output; this helper never constructs a grid.
/// The window emits only rows the document reaches, so an offset at or past
/// the document end yields an empty window.
fn renderProjectionViewportSource(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
    visible_rows: u16,
    scroll_offset: u32,
) ![]u8 {
    return renderProjectionViewportSourceInterruptible(
        alloc,
        projection,
        capability,
        cols,
        visible_rows,
        scroll_offset,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn renderProjectionViewportSourceInterruptible(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
    visible_rows: u16,
    scroll_offset: u32,
    checkpoint: ?*BuildCheckpoint,
) ![]u8 {
    return renderProjectionViewportSourceWithSelection(
        alloc,
        projection,
        capability,
        cols,
        visible_rows,
        .{ .fixed_offset = scroll_offset },
        checkpoint,
        std.math.maxInt(usize),
    );
}

pub fn renderProjectionViewportSourceBoundedInterruptible(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
    visible_rows: u16,
    scroll_offset: u32,
    max_bytes: usize,
    checkpoint: ?*BuildCheckpoint,
) ![]u8 {
    return renderProjectionViewportSourceWithSelection(
        alloc,
        projection,
        capability,
        cols,
        visible_rows,
        .{ .fixed_offset = scroll_offset },
        checkpoint,
        max_bytes,
    );
}

/// Measures the projection, lets the selector pick the scroll offset against
/// that same-walk measurement, and reads the selected window. A stored segment
/// degrading during the window walk restarts the whole pipeline, so the
/// emitted window always matches the document the offset was selected for.
fn renderProjectionViewportSourceWithSelector(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
    visible_rows: u16,
    offset_selector: ViewportOffsetSelector,
) ![]u8 {
    return renderProjectionViewportSourceWithSelectorInterruptible(
        alloc,
        projection,
        capability,
        cols,
        visible_rows,
        offset_selector,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn renderProjectionViewportSourceWithSelectorInterruptible(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
    visible_rows: u16,
    offset_selector: ViewportOffsetSelector,
    checkpoint: ?*BuildCheckpoint,
) ![]u8 {
    return renderProjectionViewportSourceWithSelection(
        alloc,
        projection,
        capability,
        cols,
        visible_rows,
        .{ .selector = offset_selector },
        checkpoint,
        std.math.maxInt(usize),
    );
}

const ViewportSelection = union(enum) {
    fixed_offset: u32,
    selector: ViewportOffsetSelector,
};

fn renderProjectionViewportSourceWithSelection(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
    visible_rows: u16,
    selection: ViewportSelection,
    checkpoint: ?*BuildCheckpoint,
    max_bytes: usize,
) ![]u8 {
    if (cols == 0 or visible_rows == 0) return error.InvalidViewport;
    while (true) {
        const offset = switch (selection) {
            .fixed_offset => |fixed_offset| fixed_offset,
            .selector => |selector| blk: {
                const measurement = try measureProjectionForPageCacheInterruptible(
                    alloc,
                    projection,
                    capability,
                    cols,
                    checkpoint,
                    selector.priority_bookmark,
                );
                break :blk selector.select_offset(selector.context, measurement, visible_rows);
            },
        };
        return renderProjectionWindow(alloc, projection, capability, cols, visible_rows, offset, checkpoint, max_bytes) catch |err| switch (err) {
            error.StoredSegmentDegraded => continue,
            else => |other| return other,
        };
    }
}

fn renderProjectionWindow(
    alloc: Allocator,
    projection: *Projection,
    capability: ?*session_child_store.SessionChildCapability,
    cols: u16,
    visible_rows: u16,
    scroll_offset: u32,
    checkpoint: ?*BuildCheckpoint,
    max_bytes: usize,
) ![]u8 {
    const start = projection.windowStart(cols, scroll_offset);
    debug_trace.logf(
        "full_transcript_cache",
        "window cols={d} offset={d} visible={d} segments={d} checkpoints={d} start_segment={d} start_row={d}",
        .{
            cols,
            scroll_offset,
            visible_rows,
            projection.segments.items.len,
            projection.measured_segment_checkpoints.items.len,
            start.segment_index,
            start.checkpoint.row,
        },
    );
    var walker = ProjectionRowWalker.initWindowAt(
        alloc,
        cols,
        scroll_offset,
        visible_rows,
        start.checkpoint,
        checkpoint,
    );
    defer walker.deinit();
    walker.max_output_bytes = max_bytes;
    _ = try walkProjectionSegments(
        alloc,
        projection,
        capability,
        &walker,
        start.segment_index,
        0,
        null,
        null,
    );
    return walker.toOwnedSlice();
}

const LifecycleContext = struct {
    pub fn hash(_: LifecycleContext, id: types.ToolLifecycleId) u64 {
        return id.hash();
    }

    pub fn eql(_: LifecycleContext, lhs: types.ToolLifecycleId, rhs: types.ToolLifecycleId) bool {
        return lhs.eql(rhs);
    }
};

const CommandLifecycleIndex = std.HashMapUnmanaged(
    types.ToolLifecycleId,
    usize,
    LifecycleContext,
    std.hash_map.default_max_load_percentage,
);

const SourceEntryAssociation = struct {
    entry_index: ?usize = null,
    detail_index: ?usize = null,
    command_block_index: ?usize = null,
    command_source_owned: bool = false,
    command_line: ?transcript_presentation.CommandLineBookmark = null,
    diff_owner_detail_index: ?usize = null,
};

const ProjectionSourceIndex = struct {
    details: []const ToolDetailRecord,
    command_blocks: []const command_output_runtime.CommandOutputBlock,
    by_entry: std.AutoHashMapUnmanaged(u32, SourceEntryAssociation) = .empty,
    command_by_lifecycle: CommandLifecycleIndex = .empty,
    detail_by_lifecycle: CommandLifecycleIndex = .empty,
    detail_by_command_block: []?usize,
    command_block_inline_at_detail: []bool,
    diff_entry_indices_by_detail: []std.ArrayList(usize),

    fn build(
        alloc: Allocator,
        entries: []const transcript_blocks.TranscriptEntry,
        details: []const ToolDetailRecord,
        command_blocks: []const command_output_runtime.CommandOutputBlock,
        full_diff_resolver: ?FullDiffResolver,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !ProjectionSourceIndex {
        var index = ProjectionSourceIndex{
            .details = details,
            .command_blocks = command_blocks,
            .detail_by_command_block = &.{},
            .command_block_inline_at_detail = &.{},
            .diff_entry_indices_by_detail = &.{},
        };
        errdefer index.deinit(alloc);
        index.detail_by_command_block = try alloc.alloc(?usize, command_blocks.len);
        @memset(index.detail_by_command_block, null);
        index.command_block_inline_at_detail = try alloc.alloc(bool, command_blocks.len);
        @memset(index.command_block_inline_at_detail, false);
        index.diff_entry_indices_by_detail = try alloc.alloc(std.ArrayList(usize), details.len);
        @memset(index.diff_entry_indices_by_detail, .empty);

        for (entries, 0..) |entry, entry_index| {
            try build_checkpoint.tick(checkpoint);
            const association = try index.entryAssociation(alloc, entry.id());
            if (association.entry_index == null) association.entry_index = entry_index;
        }

        for (command_blocks, 0..) |block, block_index| {
            try build_checkpoint.tick(checkpoint);
            if (block.lifecycle_id) |lifecycle_id| {
                const result = try index.command_by_lifecycle.getOrPut(alloc, lifecycle_id);
                if (!result.found_existing) result.value_ptr.* = block_index;
            }
            if (block.entry_id) |entry_id| try index.addCommandEntry(alloc, entry_id, block_index);
            for (block.pruned_ranges.items) |range| {
                try build_checkpoint.tick(checkpoint);
                try index.addCommandEntry(alloc, range.anchor_entry_id, block_index);
            }
            for (block.live_entry_ids.items) |entry_id| {
                try build_checkpoint.tick(checkpoint);
                try index.addCommandEntry(alloc, entry_id, block_index);
            }
            for (block.source_entry_ids.items) |entry_id| {
                try build_checkpoint.tick(checkpoint);
                try index.addCommandEntry(alloc, entry_id, block_index);
            }
        }

        for (details, 0..) |*detail, detail_index| {
            try build_checkpoint.tick(checkpoint);
            const association = try index.entryAssociation(alloc, detail.entry_id);
            if (association.detail_index == null) association.detail_index = detail_index;
            if (detail.lifecycle_id) |lifecycle_id| {
                if (association.entry_index != null) {
                    const result = try index.detail_by_lifecycle.getOrPut(alloc, lifecycle_id);
                    if (!result.found_existing) result.value_ptr.* = detail_index;
                }
            }

            const block_index = index.commandBlockIndexForDetail(detail);
            if (block_index) |value| {
                if (index.detail_by_command_block[value] == null) {
                    index.detail_by_command_block[value] = detail_index;
                }
            }

            const has_stored_result = storedResultForDetail(detail) != null;
            if (detail.command_output_entry_id) |entry_id| {
                const output_block_index = index.commandBlockIndexForEntry(entry_id);
                if (output_block_index == null or
                    commandSourceIsOwned(detail, command_blocks[output_block_index.?], has_stored_result))
                {
                    try index.markCommandSourceOwned(alloc, entry_id);
                }
            }
            if (block_index) |value| {
                const block = command_blocks[value];
                for (block.lines.items, 0..) |line, line_index| {
                    try build_checkpoint.tick(checkpoint);
                    if (!line.visible) continue;
                    const line_entry_id = commandLineEntryId(block, line_index) orelse continue;
                    const record_ordinal = commandLineRecordOrdinal(block, line_index);
                    if (record_ordinal <= std.math.maxInt(u32)) {
                        try index.setCommandLine(alloc, line_entry_id, .{
                            .owner_entry_id = detail.entry_id,
                            .record_ordinal = @intCast(record_ordinal),
                        });
                    }
                }
                if (!commandSourceIsOwned(detail, block, has_stored_result)) continue;
                for (block.source_entry_ids.items) |entry_id| {
                    try build_checkpoint.tick(checkpoint);
                    try index.markCommandSourceOwned(alloc, entry_id);
                }
                for (block.live_entry_ids.items) |entry_id| {
                    try build_checkpoint.tick(checkpoint);
                    try index.markCommandSourceOwned(alloc, entry_id);
                }
            }
        }

        if (command_blocks.len > 0 and entries.len > 0) {
            const first_pos = try alloc.alloc(?usize, command_blocks.len);
            defer alloc.free(first_pos);
            const last_pos = try alloc.alloc(usize, command_blocks.len);
            defer alloc.free(last_pos);
            @memset(first_pos, null);
            @memset(last_pos, 0);

            for (entries, 0..) |entry, entry_index| {
                try build_checkpoint.tick(checkpoint);
                const block_index = index.commandBlockIndexForEntry(entry.id()) orelse continue;
                if (first_pos[block_index] == null) first_pos[block_index] = entry_index;
                last_pos[block_index] = entry_index;
            }

            for (command_blocks, 0..) |block, block_index| {
                try build_checkpoint.tick(checkpoint);
                if (block.tail_trimmed or !commandBlockHasRenderableOutput(block)) continue;
                if (!block.canReconstructEntries() and !block.retention_overflow) continue;
                const detail_index = index.detail_by_command_block[block_index] orelse continue;
                const detail_pos = index.entryIndex(details[detail_index].entry_id) orelse continue;
                const first = first_pos[block_index] orelse continue;
                if (first != detail_pos + 1) {
                    index.command_block_inline_at_detail[block_index] = true;
                    continue;
                }
                const last = last_pos[block_index];
                var pos = first + 1;
                while (pos < last) : (pos += 1) {
                    try build_checkpoint.tick(checkpoint);
                    const candidate = entries[pos];
                    if (index.detailForEntry(candidate.id()) != null) {
                        index.command_block_inline_at_detail[block_index] = true;
                        break;
                    }
                    if (index.commandBlockIndexForEntry(candidate.id())) |other_block| {
                        if (other_block != block_index) {
                            index.command_block_inline_at_detail[block_index] = true;
                            break;
                        }
                    }
                    if (candidate == .raw_bytes and candidate.raw_bytes.class == .diff_block) {
                        index.command_block_inline_at_detail[block_index] = true;
                        break;
                    }
                }
            }
        }

        if (full_diff_resolver) |resolver| {
            if (resolver.lifecycle_for_marker != null) {
                for (entries, 0..) |entry, entry_index| {
                    try build_checkpoint.tick(checkpoint);
                    const raw = switch (entry) {
                        .raw_bytes => |value| value,
                        else => continue,
                    };
                    if (raw.class != .diff_block) continue;
                    const marker_id = diff_mod.markedDiffBlockId(raw.bytes) orelse continue;
                    const lifecycle_id = resolver.lifecycleForMarker(marker_id) orelse continue;
                    const owner_detail_index = index.detail_by_lifecycle.get(lifecycle_id) orelse continue;
                    try index.diff_entry_indices_by_detail[owner_detail_index].append(alloc, entry_index);
                    const association = try index.entryAssociation(alloc, entry.id());
                    association.diff_owner_detail_index = owner_detail_index;
                }
            }
        }

        return index;
    }

    fn deinit(self: *ProjectionSourceIndex, alloc: Allocator) void {
        for (self.diff_entry_indices_by_detail) |*list| list.deinit(alloc);
        alloc.free(self.diff_entry_indices_by_detail);
        alloc.free(self.command_block_inline_at_detail);
        alloc.free(self.detail_by_command_block);
        self.detail_by_lifecycle.deinit(alloc);
        self.command_by_lifecycle.deinit(alloc);
        self.by_entry.deinit(alloc);
        self.* = undefined;
    }

    fn entryIndex(self: *const ProjectionSourceIndex, entry_id: u32) ?usize {
        return (self.by_entry.get(entry_id) orelse return null).entry_index;
    }

    fn detailIndexForEntry(self: *const ProjectionSourceIndex, entry_id: u32) ?usize {
        return (self.by_entry.get(entry_id) orelse return null).detail_index;
    }

    fn commandBlockRendersInlineAtDetail(self: *const ProjectionSourceIndex, block_index: usize) bool {
        return self.command_block_inline_at_detail[block_index];
    }

    fn diffOwnedByDetail(self: *const ProjectionSourceIndex, entry_id: u32) bool {
        return (self.by_entry.get(entry_id) orelse return false).diff_owner_detail_index != null;
    }

    fn diffEntriesForDetailIndex(self: *const ProjectionSourceIndex, detail_index: usize) []const usize {
        return self.diff_entry_indices_by_detail[detail_index].items;
    }

    fn entryAssociation(
        self: *ProjectionSourceIndex,
        alloc: Allocator,
        entry_id: u32,
    ) !*SourceEntryAssociation {
        const result = try self.by_entry.getOrPut(alloc, entry_id);
        if (!result.found_existing) result.value_ptr.* = .{};
        return result.value_ptr;
    }

    fn addCommandEntry(
        self: *ProjectionSourceIndex,
        alloc: Allocator,
        entry_id: u32,
        block_index: usize,
    ) !void {
        const association = try self.entryAssociation(alloc, entry_id);
        if (association.command_block_index == null) association.command_block_index = block_index;
    }

    fn markCommandSourceOwned(
        self: *ProjectionSourceIndex,
        alloc: Allocator,
        entry_id: u32,
    ) !void {
        const association = try self.entryAssociation(alloc, entry_id);
        association.command_source_owned = true;
    }

    fn setCommandLine(
        self: *ProjectionSourceIndex,
        alloc: Allocator,
        entry_id: u32,
        command_line: transcript_presentation.CommandLineBookmark,
    ) !void {
        const association = try self.entryAssociation(alloc, entry_id);
        if (association.command_line == null) association.command_line = command_line;
    }

    fn commandLineForEntry(
        self: *const ProjectionSourceIndex,
        entry_id: u32,
    ) ?transcript_presentation.CommandLineBookmark {
        return (self.by_entry.get(entry_id) orelse return null).command_line;
    }

    fn detailForEntry(self: *const ProjectionSourceIndex, entry_id: u32) ?*const ToolDetailRecord {
        const detail_index = (self.by_entry.get(entry_id) orelse return null).detail_index orelse return null;
        return &self.details[detail_index];
    }

    fn commandBlockIndexForEntry(self: *const ProjectionSourceIndex, entry_id: u32) ?usize {
        return (self.by_entry.get(entry_id) orelse return null).command_block_index;
    }

    fn renderableCommandBlockIndexForEntry(self: *const ProjectionSourceIndex, entry_id: u32) ?usize {
        const block_index = self.commandBlockIndexForEntry(entry_id) orelse return null;
        const block = self.command_blocks[block_index];
        if (block.tail_trimmed or !commandBlockHasRenderableOutput(block)) return null;
        return if (block.canReconstructEntries() or block.retention_overflow) block_index else null;
    }

    fn commandBlockIndexForLifecycle(
        self: *const ProjectionSourceIndex,
        lifecycle_id: types.ToolLifecycleId,
    ) ?usize {
        return self.command_by_lifecycle.get(lifecycle_id);
    }

    fn commandBlockIndexForDetail(
        self: *const ProjectionSourceIndex,
        detail: *const ToolDetailRecord,
    ) ?usize {
        if (detail.command_output_entry_id) |entry_id| {
            if (self.commandBlockIndexForEntry(entry_id)) |block_index| return block_index;
        }
        const lifecycle_id = detail.lifecycle_id orelse return null;
        return self.commandBlockIndexForLifecycle(lifecycle_id);
    }

    fn detailForCommandBlock(
        self: *const ProjectionSourceIndex,
        block_index: usize,
    ) ?*const ToolDetailRecord {
        const detail_index = self.detail_by_command_block[block_index] orelse return null;
        return &self.details[detail_index];
    }

    fn commandSourceOwned(self: *const ProjectionSourceIndex, entry_id: u32) bool {
        return (self.by_entry.get(entry_id) orelse return false).command_source_owned;
    }
};

fn commandSourceIsOwned(
    detail: *const ToolDetailRecord,
    block: command_output_runtime.CommandOutputBlock,
    has_stored_result: bool,
) bool {
    return block.canReconstructEntries() or
        has_stored_result or
        isActivePartialCommand(detail, block);
}

const ProjectionComposeContext = struct {
    alloc: Allocator,
    builder: *ProjectionBuilder,
    entries: []const transcript_blocks.TranscriptEntry,
    source_index: *const ProjectionSourceIndex,
    entry_actions: []const transcript_blocks.EntryRenderAction,
    anchor_entry_id: ?u32,
    emitted_command_blocks: []bool,
    full_diff_resolver: ?FullDiffResolver,
    cols: u16,
    entry_index: usize = 0,
    checkpoint: ?*BuildCheckpoint,

    fn fromOpaque(context: *anyopaque) *ProjectionComposeContext {
        return @ptrCast(@alignCast(context));
    }

    fn skipEntry(
        context: *anyopaque,
        entry: transcript_blocks.TranscriptEntry,
        entry_index: usize,
    ) bool {
        const self = fromOpaque(context);
        self.entry_index = entry_index;
        if (self.entryAction(entry) == .hide) return true;
        if (self.source_index.diffOwnedByDetail(entry.id())) return true;
        if (self.source_index.renderableCommandBlockIndexForEntry(entry.id())) |block_index| {
            return self.source_index.commandBlockRendersInlineAtDetail(block_index);
        }
        if (self.source_index.commandSourceOwned(entry.id())) return true;
        return false;
    }

    /// A model call's line sits on the row under the text the call wrote;
    /// a failed call's line, and one after tools, stands apart.
    fn attachesBelow(_: *anyopaque, entry: transcript_blocks.TranscriptEntry, previous: transcript_blocks.TranscriptBlockKind) bool {
        const notice = switch (entry) {
            .semantic_notice => |value| value,
            else => return false,
        };
        if (notice.tone != .neutral or !std.mem.eql(u8, notice.topic, full_transcript_metadata.model_call_topic)) return false;
        return switch (previous) {
            .assistant_turn, .assistant_table, .assistant_code_block, .assistant_thematic_rule => true,
            else => false,
        };
    }

    fn overrideKind(context: *anyopaque, entry: transcript_blocks.TranscriptEntry) ?transcript_blocks.TranscriptBlockKind {
        const self = fromOpaque(context);
        if (self.diffForEntry(entry) != null) return .diff_block;
        if (self.source_index.renderableCommandBlockIndexForEntry(entry.id()) != null) return .command_output;
        return switch (self.entryAction(entry)) {
            .override => |value| value.kind,
            .hide => null,
            // Notices and turn totals draw as gray lines that lead with
            // their time (`appendOverride`).
            .keep => switch (entry) {
                .semantic_notice => |notice| transcript_blocks.blockKindForNoticeTone(notice.tone),
                .raw_bytes => |raw| if (raw.class == .turn_summary) .turn_summary else null,
                else => null,
            },
        };
    }

    fn appendOverride(
        context: *anyopaque,
        entry: transcript_blocks.TranscriptEntry,
        out: *std.Io.Writer.Allocating,
    ) !bool {
        const self = fromOpaque(context);
        if (self.diffForEntry(entry)) |diff| {
            const reflowed = try transcript_blocks.reflowDiffBlockInterruptible(self.alloc, diff, self.cols, self.checkpoint);
            defer self.alloc.free(reflowed);
            try out.writer.writeAll(reflowed);
            return std.mem.endsWith(u8, reflowed, "\n");
        }
        if (self.source_index.renderableCommandBlockIndexForEntry(entry.id())) |index| {
            return appendCommandBlockAtEntry(self, out, index, entry.id());
        }
        return switch (self.entryAction(entry)) {
            .override => |value| blk: {
                try out.writer.writeAll(value.bytes);
                break :blk std.mem.endsWith(u8, value.bytes, "\n");
            },
            .hide => false,
            .keep => switch (entry) {
                .semantic_notice => |notice| self.appendNoticeLines(out, notice),
                .raw_bytes => |raw| self.appendTurnTotals(out, raw),
                else => false,
            },
        };
    }

    /// A notice as one gray line led by its time, `Error` first for an
    /// error: `11:20:32 · update ready: ctrl+g to reload`. A model call's
    /// record is its own text, already formatted
    /// (`full_transcript_metadata.writeModelCallText`). Later lines of the
    /// text go under the detail indent.
    fn appendNoticeLines(
        self: *ProjectionComposeContext,
        out: *std.Io.Writer.Allocating,
        notice: transcript_blocks.TranscriptEntry.SemanticNoticeEntry,
    ) !bool {
        // The topic is notice text too, so it goes through the same
        // conversion as the body and the detail.
        const shows_topic = notice.topic.len > 0 and !std.mem.eql(u8, notice.topic, full_transcript_metadata.model_call_topic);
        const topic = try transcript_blocks.noticeLinksAsText(self.alloc, if (shows_topic) notice.topic else "", self.checkpoint);
        defer self.alloc.free(topic);
        const body = try transcript_blocks.noticeLinksAsText(self.alloc, notice.body, self.checkpoint);
        defer self.alloc.free(body);
        const detail = try transcript_blocks.noticeLinksAsText(self.alloc, notice.detail, self.checkpoint);
        defer self.alloc.free(detail);
        var safe: std.Io.Writer.Allocating = .init(self.alloc);
        defer safe.deinit();
        var encoder = TerminalSafeIndentedWriter{ .prefix = "" };
        if (shows_topic) {
            try encoder.appendCounted(&safe.writer, topic, self.checkpoint);
            try encoder.append(&safe.writer, ": ");
        }
        try encoder.appendCounted(&safe.writer, body, self.checkpoint);
        if (detail.len > 0) {
            try encoder.append(&safe.writer, "\n");
            try encoder.appendCounted(&safe.writer, detail, self.checkpoint);
        }
        try encoder.finish(&safe.writer);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, safe.written(), "\n"), '\n');

        var head: std.Io.Writer.Allocating = .init(self.alloc);
        defer head.deinit();
        try head.writer.writeAll("  ");
        if (notice.tone == .@"error") try head.writer.writeAll("Error · ");
        var clock_buf: [32]u8 = undefined;
        if (full_transcript_metadata.formatLineTime(&clock_buf, notice.created_at_ms, self.previousTimeMs())) |clock| {
            try head.writer.print("{s} · ", .{clock});
        }
        try head.writer.writeAll(lines.first());
        try self.appendGrayRows(out, head.written());
        while (lines.next()) |line| {
            var row: std.Io.Writer.Allocating = .init(self.alloc);
            defer row.deinit();
            try row.writer.print("{s}{s}", .{ detail_indent, line });
            try out.writer.writeByte('\n');
            try self.appendGrayRows(out, row.written());
        }
        return false;
    }

    /// A turn's totals: `Turn · 10:44:51 · 2m 44s (↑33.5k ↓1.2k)`, with the
    /// time the turn ended.
    fn appendTurnTotals(
        self: *ProjectionComposeContext,
        out: *std.Io.Writer.Allocating,
        raw: transcript_blocks.TranscriptEntry.RawBytesEntry,
    ) !bool {
        if (raw.class != .turn_summary) return false;
        // The summary's own padding sits inside its styling.
        var summary: std.Io.Writer.Allocating = .init(self.alloc);
        defer summary.deinit();
        try writeWithoutSgr(&summary.writer, raw.bytes, self.checkpoint);
        var line: std.Io.Writer.Allocating = .init(self.alloc);
        defer line.deinit();
        try line.writer.writeAll("  Turn · ");
        var clock_buf: [32]u8 = undefined;
        if (full_transcript_metadata.formatLineTime(&clock_buf, raw.created_at_ms, self.previousTimeMs())) |clock| {
            try line.writer.print("{s} · ", .{clock});
        }
        try line.writer.writeAll(std.mem.trim(u8, summary.written(), " \n"));
        try self.appendGrayRows(out, std.mem.trimEnd(u8, line.written(), " ·"));
        return false;
    }

    /// The time of the nearest entry before this one that has one, looking
    /// back a bounded way, for a line's date (`formatLineTime`).
    fn previousTimeMs(self: *const ProjectionComposeContext) ?i64 {
        var index = self.entry_index;
        var looked: usize = 0;
        while (index > 0 and looked < 64) : (looked += 1) {
            index -= 1;
            const at = self.entries[index].createdAtMs();
            if (at > 0) return at;
        }
        return null;
    }

    /// Word-wraps `text` to the screen, later rows under the detail indent,
    /// each row gray on its own. Each row it writes counts as work for the
    /// build's checkpoint (R2.1).
    fn appendGrayRows(self: *ProjectionComposeContext, out: *std.Io.Writer.Allocating, text: []const u8) !void {
        const wrapped = try transcript_blocks.wrapFullToolStatusInterruptible(self.alloc, text, self.cols, detail_indent, self.checkpoint);
        defer self.alloc.free(wrapped);
        const styles = self.builder.styles();
        var rows = std.mem.splitScalar(u8, wrapped, '\n');
        var first = true;
        while (rows.next()) |row| {
            try build_checkpoint.consume(self.checkpoint, row.len + 1);
            if (!first) try out.writer.writeByte('\n');
            first = false;
            try out.writer.print("{s}{s}{s}", .{ styles.dim_style, row, styles.reset_style });
        }
    }

    fn beforeEntry(
        context: *anyopaque,
        entry_id: u32,
        out: *std.Io.Writer.Allocating,
    ) !void {
        _ = out;
        const self = fromOpaque(context);
        std.debug.assert(self.entries[self.entry_index].id() == entry_id);
        if (self.source_index.diffOwnedByDetail(entry_id)) return;
        if (self.source_index.commandBlockIndexForEntry(entry_id)) |block_index| {
            if (self.source_index.commandBlockRendersInlineAtDetail(block_index)) return;
        }
        const renderable_command_block = self.source_index.renderableCommandBlockIndexForEntry(entry_id) != null;
        const skipped_owned_command_entry =
            !renderable_command_block and
            self.source_index.commandSourceOwned(entry_id);
        if (!skipped_owned_command_entry) {
            const command_line = if (renderable_command_block)
                null
            else
                self.source_index.commandLineForEntry(entry_id);
            try self.builder.markEntryWithCommandLine(entry_id, command_line);
        }
        if (self.anchor_entry_id != null and self.anchor_entry_id.? == entry_id) {
            try self.builder.markAnchor();
        }
    }

    fn metadataCreatedAtMs(
        self: *const ProjectionComposeContext,
        entry: transcript_blocks.TranscriptEntry,
    ) i64 {
        switch (entry) {
            .raw_bytes => |raw| if (raw.class == .tool_status) {
                if (self.source_index.detailForEntry(entry.id())) |detail| {
                    if (detail.created_at_ms > 0) return detail.created_at_ms;
                }
            },
            else => {},
        }
        return entry.createdAtMs();
    }

    fn appendDetail(
        context: *anyopaque,
        entry_id: u32,
        out: *std.Io.Writer.Allocating,
    ) !transcript_blocks.FullDetailAppend {
        const self = fromOpaque(context);
        const entry = self.entries[self.entry_index];
        std.debug.assert(entry.id() == entry_id);
        if (entry == .user_turn) return self.appendPromptTime(out, entry.createdAtMs());
        const detail_index = self.source_index.detailIndexForEntry(entry_id) orelse return .{};
        var clock_buf: [32]u8 = undefined;
        return appendDetailContent(
            self,
            out,
            detail_index,
            full_transcript_metadata.formatLineTime(&clock_buf, self.metadataCreatedAtMs(entry), self.previousTimeMs()),
        );
    }

    /// The date and time a message was sent, gray, on the line under it.
    fn appendPromptTime(
        self: *ProjectionComposeContext,
        out: *std.Io.Writer.Allocating,
        created_at_ms: i64,
    ) !transcript_blocks.FullDetailAppend {
        var time_buf: [32]u8 = undefined;
        const time = full_transcript_metadata.formatDateClock(&time_buf, created_at_ms) orelse return .{};
        const styles = self.builder.styles();
        try out.writer.print("\n{s}  {s}{s}", .{ styles.dim_style, time, styles.reset_style });
        return .{ .attached = true, .ends_with_newline = false };
    }

    fn entryAction(self: *const ProjectionComposeContext, entry: transcript_blocks.TranscriptEntry) transcript_blocks.EntryRenderAction {
        std.debug.assert(self.entries[self.entry_index].id() == entry.id());
        return self.entry_actions[self.entry_index];
    }

    fn diffForEntry(
        self: *const ProjectionComposeContext,
        entry: transcript_blocks.TranscriptEntry,
    ) ?[]const u8 {
        if (self.fullDiffForEntry(entry)) |full| return full;
        const raw = switch (entry) {
            .raw_bytes => |value| value,
            else => return null,
        };
        if (raw.class != .diff_block) return null;
        return markedDiffContent(raw.bytes) orelse raw.bytes;
    }

    fn fullDiffForEntry(
        self: *const ProjectionComposeContext,
        entry: transcript_blocks.TranscriptEntry,
    ) ?[]const u8 {
        const resolver = self.full_diff_resolver orelse return null;
        const raw = switch (entry) {
            .raw_bytes => |value| value,
            else => return null,
        };
        if (raw.class != .diff_block) return null;
        const id = diff_mod.markedDiffBlockId(raw.bytes) orelse return null;
        return resolver.full_for_marker(resolver.context, id);
    }
};

/// `bytes` with its SGR escapes left out.
/// Counts the bytes each step reads as work for `checkpoint` (R2.1).
fn writeWithoutSgr(writer: *std.Io.Writer, bytes: []const u8, checkpoint: ?*BuildCheckpoint) !void {
    var index: usize = 0;
    while (index < bytes.len) {
        const step_start = index;
        if (bytes[index] == 0x1b and index + 1 < bytes.len and bytes[index + 1] == '[') {
            var end = index + 2;
            while (end < bytes.len and !std.ascii.isAlphabetic(bytes[end])) end += 1;
            index = @min(end + 1, bytes.len);
        } else {
            try writer.writeByte(bytes[index]);
            index += 1;
        }
        try build_checkpoint.consume(checkpoint, index - step_start);
    }
}

fn markedDiffContent(bytes: []const u8) ?[]const u8 {
    _ = diff_mod.markedDiffBlockId(bytes) orelse return null;
    const start_marker_end = std.mem.findScalarPos(
        u8,
        bytes,
        diff_mod.diff_block_start_prefix.len,
        0x07,
    ) orelse return null;
    const content_start = start_marker_end + 1;
    const content_end = std.mem.findLast(u8, bytes, diff_mod.diff_block_end_prefix) orelse
        return null;
    if (content_end < content_start) return null;
    return bytes[content_start..content_end];
}

fn isCapturedCommandDetail(detail: *const ToolDetailRecord) bool {
    return detail.isCapturedCommand();
}

fn commandBlockHasVisibleLines(block: command_output_runtime.CommandOutputBlock) bool {
    for (block.lines.items) |line| {
        if (line.visible) return true;
    }
    return false;
}

fn commandBlockHasRenderableOutput(block: command_output_runtime.CommandOutputBlock) bool {
    return block.retention_overflow or block.pruned_ranges.items.len > 0 or commandBlockHasVisibleLines(block);
}

/// True only when the block retains at least one visible line and every
/// recorded line in memory, excluding 0-output placeholder blocks.
fn commandBlockHasFullOutputInMemory(block: command_output_runtime.CommandOutputBlock) bool {
    return !block.retention_overflow and
        !block.tail_trimmed and
        block.canReconstructEntries() and
        block.total_lines > 0 and
        block.lines.items.len >= block.total_lines and
        commandBlockHasVisibleLines(block);
}

fn isActivePartialCommand(
    detail: *const ToolDetailRecord,
    block: command_output_runtime.CommandOutputBlock,
) bool {
    return isCapturedCommandDetail(detail) and
        detail.outcome == null and
        storedResultForDetail(detail) == null and
        block.retention_overflow;
}

fn commandLineEntryId(
    block: command_output_runtime.CommandOutputBlock,
    line_index: usize,
) ?u32 {
    const line = block.lines.items[line_index];
    if (line.entry_id) |entry_id| return entry_id;
    if (line_index < block.source_entry_ids.items.len) return block.source_entry_ids.items[line_index];
    if (line_index < block.live_entry_ids.items.len) return block.live_entry_ids.items[line_index];
    return block.entry_id;
}

fn commandLineRecordOrdinal(
    block: command_output_runtime.CommandOutputBlock,
    line_index: usize,
) usize {
    const ordinal = block.lines.items[line_index].record_ordinal;
    // Hand-built legacy/test blocks predate explicit ordinals and leave every
    // line at the default zero. Runtime-ingested records are strictly ordered.
    if (line_index > 0 and ordinal == 0) return line_index;
    return ordinal;
}

fn commandDeferredAnchorEntryId(
    block: command_output_runtime.CommandOutputBlock,
) ?u32 {
    var best_end: usize = 0;
    var best_entry_id: ?u32 = null;
    for (block.lines.items, 0..) |_, line_index| {
        const entry_id = commandLineEntryId(block, line_index) orelse continue;
        const record_end = commandLineRecordOrdinal(block, line_index) +| 1;
        if (best_entry_id == null or record_end >= best_end) {
            best_end = record_end;
            best_entry_id = entry_id;
        }
    }
    for (block.pruned_ranges.items) |range| {
        if (best_entry_id == null or range.end_record >= best_end) {
            best_end = range.end_record;
            best_entry_id = range.anchor_entry_id;
        }
    }
    if (best_entry_id) |entry_id| return entry_id;
    if (block.source_entry_ids.items.len > 0) return block.source_entry_ids.items[block.source_entry_ids.items.len - 1];
    if (block.live_entry_ids.items.len > 0) return block.live_entry_ids.items[block.live_entry_ids.items.len - 1];
    return block.entry_id;
}

fn stableCommandRecordCount(block: command_output_runtime.CommandOutputBlock) usize {
    if (!block.retention_overflow) return block.lines.items.len;
    return @min(
        block.overflow_line_index orelse block.lines.items.len,
        block.lines.items.len,
    );
}

fn appendDeferredCommandRange(
    context: *ProjectionComposeContext,
    out: *std.Io.Writer.Allocating,
    detail: *const ToolDetailRecord,
    start_record: usize,
    end_record: usize,
) !bool {
    if (start_record >= end_record) return true;
    const styles = context.builder.styles();
    if (storedResultForDetail(detail)) |stored_value| {
        var stored = stored_value;
        stored.owner_entry_id = detail.entry_id;
        stored.start_record = start_record;
        stored.end_record = end_record;
        stored.retained_command_fallback = try context.alloc.alloc(u8, 0);
        try context.builder.appendStoredResult(stored);
        return true;
    }
    if (detail.result) |result| {
        std.debug.assert(out == context.builder.staticOut());
        const parsed = try appendInlineCommandResultRangeWithBuilder(
            &out.writer,
            context.builder,
            detail.entry_id,
            context.alloc,
            styles,
            result,
            context.cols,
            start_record,
            end_record,
            context.checkpoint,
        );
        if (parsed) return true;
    }
    try appendPermanentCommandUnavailableToWriter(&out.writer, styles);
    return true;
}

fn terminalStoredCommandSource(detail: *const ToolDetailRecord) ?StoredResult {
    const stored = storedResultForDetail(detail) orelse return null;
    if (stored.kind == .tool_result or stored.handle.len == 0) return null;
    return stored;
}

fn appendOpenEndedStoredCommandTail(
    context: *ProjectionComposeContext,
    stored_value: StoredResult,
    owner_entry_id: u32,
    start_record: usize,
    retained_command_complete: bool,
) !void {
    var stored = stored_value;
    stored.owner_entry_id = owner_entry_id;
    stored.start_record = start_record;
    stored.end_record = null;
    stored.retained_command_complete = retained_command_complete;
    stored.retained_command_fallback = try context.alloc.alloc(u8, 0);
    try context.builder.appendStoredResult(stored);
}

fn prunedRangeCoveringRecord(
    block: command_output_runtime.CommandOutputBlock,
    record_ordinal: usize,
) ?command_output_runtime.CommandOutputPrunedRange {
    for (block.pruned_ranges.items) |range| {
        if (record_ordinal >= range.start_record and
            record_ordinal < range.end_record) return range;
    }
    return null;
}

fn nextPrunedRangeStart(
    block: command_output_runtime.CommandOutputBlock,
    start_record: usize,
    end_record: usize,
) ?usize {
    var next: ?usize = null;
    for (block.pruned_ranges.items) |range| {
        if (range.start_record <= start_record or range.start_record >= end_record) continue;
        next = if (next) |current| @min(current, range.start_record) else range.start_record;
    }
    return next;
}

fn appendDeferredCommandGap(
    context: *ProjectionComposeContext,
    out: *std.Io.Writer.Allocating,
    detail: *const ToolDetailRecord,
    block: command_output_runtime.CommandOutputBlock,
    start_record: usize,
    end_record: usize,
) !bool {
    var cursor = start_record;
    var ends_with_newline = true;
    while (cursor < end_record) {
        if (prunedRangeCoveringRecord(block, cursor)) |range| {
            cursor = @min(range.end_record, end_record);
            continue;
        }
        const next_range = nextPrunedRangeStart(block, cursor, end_record) orelse end_record;
        ends_with_newline = try appendDeferredCommandRange(
            context,
            out,
            detail,
            cursor,
            next_range,
        );
        cursor = next_range;
    }
    return ends_with_newline;
}

fn representedCommandRecordEnd(
    block: command_output_runtime.CommandOutputBlock,
    stable_count: usize,
) usize {
    var end_record: usize = 0;
    for (block.lines.items[0..stable_count], 0..) |_, line_index| {
        end_record = @max(end_record, commandLineRecordOrdinal(block, line_index) +| 1);
    }
    for (block.pruned_ranges.items) |range| {
        end_record = @max(end_record, range.end_record);
    }
    return end_record;
}

fn appendCommandBlockAtEntry(
    context: *ProjectionComposeContext,
    out: *std.Io.Writer.Allocating,
    block_index: usize,
    entry_id: u32,
) !bool {
    const block = context.source_index.command_blocks[block_index];
    const styles = context.builder.styles();
    const detail = context.source_index.detailForCommandBlock(block_index);
    const active_partial = if (detail) |command_detail|
        isActivePartialCommand(command_detail, block)
    else
        false;
    const terminal_source = if (detail) |command_detail|
        !active_partial and
            (storedResultForDetail(command_detail) != null or command_detail.result != null)
    else
        false;
    const has_full_in_memory = commandBlockHasFullOutputInMemory(block);
    const stored_terminal_source = if (detail) |command_detail|
        if (!active_partial) terminalStoredCommandSource(command_detail) else null
    else
        null;
    var ends_with_newline = false;
    if (terminal_source) {
        for (block.pruned_ranges.items) |range| {
            if (range.anchor_entry_id != entry_id) continue;
            ends_with_newline = try appendDeferredCommandRange(
                context,
                out,
                detail.?,
                range.start_record,
                range.end_record,
            );
        }
    }
    const stable_count = stableCommandRecordCount(block);
    for (block.lines.items[0..stable_count], 0..) |line, line_index| {
        if (!line.visible) continue;
        if (commandLineEntryId(block, line_index) != entry_id) continue;
        const prior_ordinal = if (line_index == 0)
            0
        else
            commandLineRecordOrdinal(block, line_index - 1) +| 1;
        const record_ordinal = commandLineRecordOrdinal(block, line_index);
        if (record_ordinal < prior_ordinal) return error.CommandProjectionOrdinalMismatch;
        if (terminal_source and record_ordinal > prior_ordinal) {
            ends_with_newline = try appendDeferredCommandGap(
                context,
                out,
                detail.?,
                block,
                prior_ordinal,
                record_ordinal,
            );
        }
        std.debug.assert(out == context.builder.staticOut());
        if (detail) |command_detail| {
            try context.builder.markCommandLine(command_detail.entry_id, record_ordinal);
        }
        const rendered = try command_output_runtime.renderFullDetailCommandOutputRecordInterruptible(
            context.alloc,
            styles,
            line.text,
            context.cols,
            context.checkpoint,
        );
        defer context.alloc.free(rendered);
        try out.writer.writeAll(rendered);
        ends_with_newline = std.mem.endsWith(u8, rendered, "\n");
    }

    const anchor_entry_id = commandDeferredAnchorEntryId(block) orelse return ends_with_newline;
    if (anchor_entry_id != entry_id or context.emitted_command_blocks[block_index]) {
        return ends_with_newline;
    }
    context.emitted_command_blocks[block_index] = true;
    if (detail) |command_detail| {
        if (active_partial) {
            try writeDetailLine(
                &out.writer,
                styles,
                "… full output available when command finishes",
            );
            ends_with_newline = true;
        } else {
            if (block.retention_overflow) {
                const suffix_start = representedCommandRecordEnd(block, stable_count);
                if (suffix_start < block.total_lines) {
                    ends_with_newline = try appendDeferredCommandGap(
                        context,
                        out,
                        command_detail,
                        block,
                        suffix_start,
                        block.total_lines,
                    );
                }
            }
            if (stored_terminal_source) |stored| {
                const complete_without_artifact = has_full_in_memory and
                    command_detail.command_artifact_handle == null;
                try appendOpenEndedStoredCommandTail(
                    context,
                    stored,
                    command_detail.entry_id,
                    block.total_lines,
                    complete_without_artifact,
                );
                ends_with_newline = true;
            }
        }
        if (command_detail.command_process_presentation) |presentation| {
            try appendCommandProcessPresentation(
                &out.writer,
                context.alloc,
                styles,
                presentation,
                context.cols,
            );
            ends_with_newline = true;
        }
    }
    return ends_with_newline;
}

/// Renders an entire `CommandOutputBlock` directly under its owning tool call
/// when the block's `.command_output` entries are detached from the call's
/// status row in `notebook.entries` (for example, pending parallel calls whose
/// status rows were created before execution).
fn appendOwnedCommandBlockInline(
    context: *ProjectionComposeContext,
    out: *std.Io.Writer.Allocating,
    block_index: usize,
    detail: *const ToolDetailRecord,
) !bool {
    const block = context.source_index.command_blocks[block_index];
    const styles = context.builder.styles();
    const active_partial = isActivePartialCommand(detail, block);
    const terminal_source = !active_partial and
        (storedResultForDetail(detail) != null or detail.result != null);
    const has_full_in_memory = commandBlockHasFullOutputInMemory(block);
    const stored_terminal_source = if (!active_partial) terminalStoredCommandSource(detail) else null;

    context.emitted_command_blocks[block_index] = true;
    var ends_with_newline = true;
    const stable_count = stableCommandRecordCount(block);
    for (block.lines.items[0..stable_count], 0..) |line, line_index| {
        const prior_ordinal = if (line_index == 0)
            0
        else
            commandLineRecordOrdinal(block, line_index - 1) +| 1;
        const record_ordinal = commandLineRecordOrdinal(block, line_index);
        if (record_ordinal < prior_ordinal) return error.CommandProjectionOrdinalMismatch;
        if (terminal_source and record_ordinal > prior_ordinal) {
            ends_with_newline = try appendDeferredCommandRange(
                context,
                out,
                detail,
                prior_ordinal,
                record_ordinal,
            );
        }
        if (!line.visible) continue;
        std.debug.assert(out == context.builder.staticOut());
        if (commandLineEntryId(block, line_index)) |line_entry_id| {
            if (context.anchor_entry_id != null and context.anchor_entry_id.? == line_entry_id) {
                try context.builder.markAnchor();
            }
        }
        try context.builder.markCommandLine(detail.entry_id, record_ordinal);
        const rendered = try command_output_runtime.renderFullDetailCommandOutputRecordInterruptible(
            context.alloc,
            styles,
            line.text,
            context.cols,
            context.checkpoint,
        );
        defer context.alloc.free(rendered);
        try out.writer.writeAll(rendered);
        ends_with_newline = std.mem.endsWith(u8, rendered, "\n");
    }

    if (active_partial) {
        try writeDetailLine(
            &out.writer,
            styles,
            "… full output available when command finishes",
        );
        ends_with_newline = true;
    } else {
        const tail_start = if (stable_count == 0)
            0
        else
            commandLineRecordOrdinal(block, stable_count - 1) +| 1;
        var tail_end = representedCommandRecordEnd(block, stable_count);
        if (block.retention_overflow) tail_end = @max(tail_end, block.total_lines);
        if (terminal_source and tail_start < tail_end) {
            ends_with_newline = try appendDeferredCommandRange(
                context,
                out,
                detail,
                tail_start,
                tail_end,
            );
        }
        if (stored_terminal_source) |stored| {
            const complete_without_artifact = has_full_in_memory and
                detail.command_artifact_handle == null;
            try appendOpenEndedStoredCommandTail(
                context,
                stored,
                detail.entry_id,
                @max(tail_end, block.total_lines),
                complete_without_artifact,
            );
            ends_with_newline = true;
        }
    }
    if (detail.command_process_presentation) |presentation| {
        try appendCommandProcessPresentation(
            &out.writer,
            context.alloc,
            styles,
            presentation,
            context.cols,
        );
        ends_with_newline = true;
    }
    return ends_with_newline;
}

fn appendCommandBlockMarked(
    builder: *ProjectionBuilder,
    owner_entry_id: u32,
    alloc: Allocator,
    block: command_output_runtime.CommandOutputBlock,
    styles: transcript_blocks.Styles,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
) !bool {
    var ends_with_newline = false;
    for (block.lines.items, 0..) |line, line_index| {
        if (!line.visible) continue;
        try builder.markCommandLine(owner_entry_id, commandLineRecordOrdinal(block, line_index));
        const rendered = try command_output_runtime.renderFullDetailCommandOutputRecordInterruptible(
            alloc,
            styles,
            line.text,
            cols,
            checkpoint,
        );
        defer alloc.free(rendered);
        try builder.staticOut().writer.writeAll(rendered);
        ends_with_newline = std.mem.endsWith(u8, rendered, "\n");
    }
    return ends_with_newline;
}

fn appendCommandBlock(
    writer: *std.Io.Writer,
    alloc: Allocator,
    block: command_output_runtime.CommandOutputBlock,
    styles: transcript_blocks.Styles,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
) !bool {
    var ends_with_newline = false;
    for (block.lines.items) |line| {
        if (!line.visible) continue;
        const rendered = try command_output_runtime.renderFullDetailCommandOutputRecordInterruptible(
            alloc,
            styles,
            line.text,
            cols,
            checkpoint,
        );
        defer alloc.free(rendered);
        try writer.writeAll(rendered);
        ends_with_newline = std.mem.endsWith(u8, rendered, "\n");
    }
    return ends_with_newline;
}

fn appendStableActiveCommandPrefix(
    builder: *ProjectionBuilder,
    owner_entry_id: u32,
    alloc: Allocator,
    block: command_output_runtime.CommandOutputBlock,
    styles: transcript_blocks.Styles,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
) !void {
    const stable_end = @min(block.overflow_line_index orelse block.lines.items.len, block.lines.items.len);
    for (block.lines.items[0..stable_end], 0..) |line, line_index| {
        if (!line.visible) continue;
        try builder.markCommandLine(owner_entry_id, commandLineRecordOrdinal(block, line_index));
        const rendered = try command_output_runtime.renderFullDetailCommandOutputRecordInterruptible(
            alloc,
            styles,
            line.text,
            cols,
            checkpoint,
        );
        defer alloc.free(rendered);
        try builder.staticOut().writer.writeAll(rendered);
    }
    try writeDetailLine(
        &builder.staticOut().writer,
        styles,
        "… full output available when command finishes",
    );
}

/// Writes the raw entries that `block` owns. A transcript can hold thousands
/// of entries and a block up to 1 MiB, so each entry it looks at and each byte
/// it writes count as work (R2.1).
fn appendRetainedCommandEntries(
    writer: *std.Io.Writer,
    entries: []const transcript_blocks.TranscriptEntry,
    block: command_output_runtime.CommandOutputBlock,
    checkpoint: ?*BuildCheckpoint,
) !bool {
    var ends_with_newline = false;
    for (entries) |entry| {
        try build_checkpoint.tick(checkpoint);
        const raw = switch (entry) {
            .raw_bytes => |value| value,
            else => continue,
        };
        if (!command_output_runtime.commandBlockOwnsEntry(block, raw.id)) continue;
        try build_checkpoint.consume(checkpoint, raw.bytes.len);
        try writer.writeAll(raw.bytes);
        ends_with_newline = std.mem.endsWith(u8, raw.bytes, "\n");
    }
    return ends_with_newline;
}

fn storedResultForDetail(detail: *const ToolDetailRecord) ?StoredResult {
    if (detail.command_output_replay) |replay| switch (replay) {
        .available => |descriptor| return .{
            .kind = .command_replay,
            .handle = descriptor.handle,
            .framed_bytes = descriptor.framed_bytes,
            .preview = detail.result,
            .fallback_artifact_handle = detail.command_artifact_handle,
            .fallback_handle = detail.result_handle,
        },
        .unavailable => {
            if (detail.command_artifact_handle) |handle| {
                return .{
                    .kind = .command_artifact,
                    .handle = handle,
                    .preview = detail.result,
                    .fallback_handle = detail.result_handle,
                    .required_replay_unavailable = true,
                };
            }
            if (detail.result_handle) |handle| {
                return .{
                    .kind = .command_result,
                    .handle = handle,
                    .preview = detail.result,
                    .required_replay_unavailable = true,
                };
            }
            return .{
                .kind = .command_replay,
                .handle = "",
                .preview = detail.result,
                .unavailable = true,
                .required_replay_unavailable = true,
            };
        },
    };
    if (detail.command_artifact_handle) |handle| {
        return .{
            .kind = .command_artifact,
            .handle = handle,
            .preview = detail.result,
            .fallback_handle = detail.result_handle,
        };
    }
    if (detail.result_handle) |handle| {
        return .{
            .kind = if (isCapturedCommandDetail(detail)) .command_result else .tool_result,
            .handle = handle,
            .preview = detail.result,
        };
    }
    return null;
}

fn appendTerminalSafeToolOutput(
    writer: *std.Io.Writer,
    alloc: Allocator,
    styles: transcript_blocks.Styles,
    raw: []const u8,
    cols: u16,
) !void {
    return appendTerminalSafeToolOutputInterruptible(
        writer,
        alloc,
        styles,
        raw,
        cols,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn appendTerminalSafeToolOutputInterruptible(
    writer: *std.Io.Writer,
    alloc: Allocator,
    styles: transcript_blocks.Styles,
    raw: []const u8,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
) !void {
    if (raw.len == 0) return;
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    var encoder = TerminalSafeIndentedWriter{ .prefix = "" };
    try encoder.appendCounted(&encoded.writer, raw, checkpoint);
    try encoder.finish(&encoded.writer);

    const bytes = encoded.written();
    const ends_with_newline = std.mem.endsWith(u8, bytes, "\n");
    const wrap_source = bytes[0 .. bytes.len - @intFromBool(ends_with_newline)];
    const wrapped = try assistant_wrap.wrapLiteralToolOutputInterruptible(
        alloc,
        wrap_source,
        cols,
        checkpoint,
    );
    defer alloc.free(wrapped);
    var row_start: usize = 0;
    while (row_start < wrapped.len) {
        const newline_offset = std.mem.findScalar(u8, wrapped[row_start..], '\n');
        const row_end = if (newline_offset) |offset| row_start + offset else wrapped.len;
        const row = wrapped[row_start..row_end];
        try build_checkpoint.consume(checkpoint, row.len + 1);
        try writer.writeAll(styles.dim_style);
        try writer.writeAll(row);
        try writer.writeAll(styles.reset_style);
        if (newline_offset == null) break;
        try writer.writeByte('\n');
        row_start = row_end + 1;
    }
    if (wrapped.len > 0 or ends_with_newline) try writer.writeByte('\n');
}

/// Whether `needle` occurs in the plain text of a styled heading as a whole
/// token: with no letter or digit right before or after it, so a short value
/// such as `chars: "y"` doesn't match inside `python3`. Truncation past the
/// buffer reports not-visible, which keeps the argument row (the safe
/// direction).
fn containsIgnoringSgr(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return false;
    var plain_buf: [4096]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < haystack.len and n < plain_buf.len) {
        const next = display_width.ansiSequenceEnd(haystack, i);
        if (next != i) {
            i = next;
            continue;
        }
        plain_buf[n] = haystack[i];
        n += 1;
        i += 1;
    }
    const plain = plain_buf[0..n];
    var from: usize = 0;
    while (std.mem.findPos(u8, plain, from, needle)) |at| : (from = at + 1) {
        const end = at + needle.len;
        const open_before = at == 0 or !std.ascii.isAlphanumeric(plain[at - 1]);
        const open_after = end == plain.len or !std.ascii.isAlphanumeric(plain[end]);
        if (open_before and open_after) return true;
    }
    return false;
}

/// The heading Ctrl+O draws for `detail`'s call: the first line of its
/// expanded line (`tool_group_projection.formatExpandedChild`), which wraps
/// rather than clips, names a web search by its words, and shows a command
/// the status cut short in full from its record. In `alloc`; null for a
/// call with no status line.
fn expandedToolHeading(
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    detail: *const ToolDetailRecord,
) !?[]u8 {
    for (entries) |entry| {
        if (entry.id() != detail.entry_id) continue;
        switch (entry) {
            .raw_bytes => |raw| if (raw.class != .tool_status) return null,
            else => return null,
        }
        return try tool_group_projection.formatExpandedChild(alloc, entry, detail);
    }
    return null;
}

/// Whether the call's Ctrl+O `heading` (`expandedToolHeading`) already shows
/// `value` whole, so an argument row would only repeat it. Only the
/// heading's first line counts, and a value counts only as a whole token
/// (`containsIgnoringSgr`).
fn argumentVisibleInToolHeading(
    heading: ?[]const u8,
    detail: *const ToolDetailRecord,
    value: []const u8,
) bool {
    if (value.len == 0) return false;
    if (detail.command_display) |command| if (std.mem.eql(u8, command, value)) return true;
    const text = heading orelse return false;
    const heading_end = std.mem.findAny(u8, text, "\r\n") orelse text.len;
    return containsIgnoringSgr(text[0..heading_end], value);
}

/// A fetch's arguments, and a toolbox run's that can carry one, as ACP and
/// `fx ask` show them (`execution_memory.redactFetchArgumentsJson`): each
/// `url`, at any depth, as `url_reader.writeDisplay` shows it, and none of
/// one that is not a string or of arguments no reader can tell a URL in
/// (RULES.md R4.8), whether toolbox carries the run or refuses it. Other
/// calls' arguments show as written. The record keeps the call's own
/// arguments. The result is `arguments_json` or lives in `scratch`.
fn shownArgumentsJson(scratch: Allocator, detail: *const ToolDetailRecord, arguments_json: []const u8) Allocator.Error![]const u8 {
    return (try execution_memory.redactFetchArgumentsJson(scratch, detail.tool_name, arguments_json)) orelse arguments_json;
}

/// One `arguments:` row that shows `arguments_json` as it was written.
fn appendArgumentsAsText(
    writer: *std.Io.Writer,
    alloc: Allocator,
    styles: transcript_blocks.Styles,
    arguments_json: []const u8,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
) !void {
    var row: std.Io.Writer.Allocating = .init(alloc);
    defer row.deinit();
    try row.writer.writeAll("arguments: ");
    try row.writer.writeAll(arguments_json);
    try appendTerminalSafeToolOutputInterruptible(writer, alloc, styles, row.written(), cols, checkpoint);
}

fn appendFullSemanticArguments(
    writer: *std.Io.Writer,
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    detail: *const ToolDetailRecord,
    styles: transcript_blocks.Styles,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
) !bool {
    // A call that streams in already has its whole arguments for the compact
    // row, but Ctrl+O shows them only once the call starts.
    if (detail.streaming) return false;
    const own_arguments_json = detail.arguments_json orelse return false;
    if (own_arguments_json.len == 0) return false;
    var shown_state = std.heap.ArenaAllocator.init(alloc);
    defer shown_state.deinit();
    const arguments_json = try shownArgumentsJson(shown_state.allocator(), detail, own_arguments_json);
    // The rows below write parsed values back with std.json.Stringify, which
    // aborts past `json_depth.stringify_max_depth` levels in safe builds.
    if (json_depth.exceedsDepth(arguments_json, json_depth.stringify_max_depth)) {
        try appendArgumentsAsText(writer, alloc, styles, arguments_json, cols, checkpoint);
        return true;
    }
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch {
        try appendArgumentsAsText(writer, alloc, styles, arguments_json, cols, checkpoint);
        return true;
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => {
            var fallback: std.Io.Writer.Allocating = .init(alloc);
            defer fallback.deinit();
            try fallback.writer.writeAll("arguments: ");
            try text_utils.writeJsonCompact(parsed.value, &fallback.writer);
            try appendTerminalSafeToolOutputInterruptible(
                writer,
                alloc,
                styles,
                fallback.written(),
                cols,
                checkpoint,
            );
            return true;
        },
    };

    const heading = try expandedToolHeading(alloc, entries, detail);
    defer if (heading) |text| alloc.free(text);
    var appended = false;
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const value = entry.value_ptr.*;
        if (isCapturedCommandDetail(detail) and
            std.mem.eql(u8, entry.key_ptr.*, "action") and
            value == .string and
            std.mem.eql(u8, value.string, "exec")) continue;
        if (value == .string and argumentVisibleInToolHeading(heading, detail, value.string)) continue;

        var line: std.Io.Writer.Allocating = .init(alloc);
        defer line.deinit();
        try line.writer.print("{s}: ", .{entry.key_ptr.*});
        switch (value) {
            .string => |text| try line.writer.writeAll(text),
            else => try text_utils.writeJsonCompact(value, &line.writer),
        }
        try appendTerminalSafeToolOutputInterruptible(
            writer,
            alloc,
            styles,
            line.written(),
            cols,
            checkpoint,
        );
        appended = true;
    }
    return appended;
}

fn detailHasAdjacentFullDiff(
    entries: []const transcript_blocks.TranscriptEntry,
    detail: *const ToolDetailRecord,
    source_index: *const ProjectionSourceIndex,
    resolver: FullDiffResolver,
) bool {
    const detail_pos = source_index.entryIndex(detail.entry_id) orelse return false;
    if (detail_pos + 1 >= entries.len) return false;
    const next_entry = entries[detail_pos + 1];
    const raw = switch (next_entry) {
        .raw_bytes => |candidate| candidate,
        else => return false,
    };
    if (raw.class != .diff_block) return false;
    if (source_index.diffOwnedByDetail(next_entry.id())) return false;
    const id = diff_mod.markedDiffBlockId(raw.bytes) orelse return false;
    if (resolver.lifecycleForMarker(id)) |diff_lifecycle| {
        const detail_lifecycle = detail.lifecycle_id orelse return false;
        if (!diff_lifecycle.eql(detail_lifecycle)) return false;
    }
    return resolver.full_for_marker(resolver.context, id) != null;
}

/// A tool's detail under its line: the arguments the line doesn't show, the
/// time it happened (`clock`), its whole result, and any diff blocks owned by
/// this call's lifecycle.
fn appendDetailContent(
    context: *ProjectionComposeContext,
    out: *std.Io.Writer.Allocating,
    detail_index: usize,
    clock: ?[]const u8,
) !transcript_blocks.FullDetailAppend {
    const builder = context.builder;
    const entries = context.entries;
    const source_index = context.source_index;
    const detail = &source_index.details[detail_index];
    const full_diff_resolver = context.full_diff_resolver;
    const checkpoint = context.checkpoint;
    const alloc = builder.alloc;
    const styles = builder.styles();
    const command_blocks = source_index.command_blocks;
    const owned_command_block_index = source_index.commandBlockIndexForDetail(detail);
    const inline_command_block_index: ?usize = if (owned_command_block_index) |block_index|
        if (source_index.commandBlockRendersInlineAtDetail(block_index)) block_index else null
    else
        null;
    const command_block_index = if (owned_command_block_index) |block_index|
        if (command_blocks[block_index].canReconstructEntries()) block_index else null
    else
        null;
    const deferred_command_source = if (inline_command_block_index != null)
        false
    else if (owned_command_block_index) |block_index| blk: {
        const block = command_blocks[block_index];
        if (block.tail_trimmed or !commandBlockHasRenderableOutput(block)) break :blk false;
        break :blk (block.canReconstructEntries() or block.retention_overflow) and
            if (commandDeferredAnchorEntryId(block)) |entry_id|
                source_index.entryIndex(entry_id) != null
            else
                false;
    } else false;
    const owned_diff_entries = source_index.diffEntriesForDetailIndex(detail_index);
    const full_diff_covers_arguments = if (full_diff_resolver) |resolver|
        (if (detail.lifecycle_id) |lifecycle_id|
            resolver.has_full_for_lifecycle(resolver.context, lifecycle_id)
        else
            false) or detailHasAdjacentFullDiff(entries, detail, source_index, resolver)
    else
        false;
    var semantic_arguments: std.Io.Writer.Allocating = .init(alloc);
    defer semantic_arguments.deinit();
    const has_semantic_arguments = !full_diff_covers_arguments and
        try appendFullSemanticArguments(
            &semantic_arguments.writer,
            alloc,
            entries,
            detail,
            styles,
            builder.projection_cols,
            checkpoint,
        );
    const authoritative_stored_result = storedResultForDetail(detail);
    const active_partial = if (owned_command_block_index) |block_index|
        isActivePartialCommand(detail, command_blocks[block_index])
    else
        false;
    const retained_complete_command_block = if (command_block_index) |block_index| blk: {
        const block = command_blocks[block_index];
        const no_stored_command_replay = (detail.command_output_replay == null or
            detail.command_output_replay.? == .unavailable) and
            detail.command_artifact_handle == null;
        break :blk no_stored_command_replay and
            commandBlockHasFullOutputInMemory(block);
    } else false;
    const stored_result = if (deferred_command_source or inline_command_block_index != null or retained_complete_command_block)
        null
    else
        authoritative_stored_result;
    const has_pre_diff_detail = has_semantic_arguments or
        clock != null or
        stored_result != null or
        detail.result != null or
        command_block_index != null or
        active_partial or
        deferred_command_source or
        inline_command_block_index != null;
    if (!has_pre_diff_detail and owned_diff_entries.len == 0) return .{};

    var ends_with_newline = false;
    if (has_pre_diff_detail) {
        try out.writer.writeByte('\n');
        ends_with_newline = has_semantic_arguments or clock != null;
        if (has_semantic_arguments) try out.writer.writeAll(semantic_arguments.written());
        if (clock) |value| try writeDetailLine(&out.writer, styles, value);
        if (inline_command_block_index) |block_index| {
            ends_with_newline = try appendOwnedCommandBlockInline(context, out, block_index, detail);
        } else if (stored_result) |stored_value| {
            var stored = stored_value;
            stored.owner_entry_id = detail.entry_id;
            stored.line_prefix = detail_indent;
            if (isCapturedCommandDetail(detail) and
                (stored.kind == .command_replay or stored.required_replay_unavailable))
            {
                if (owned_command_block_index) |block_index| {
                    const block = command_blocks[block_index];
                    stored.retained_command_complete = detail.command_artifact_handle == null and
                        commandBlockHasFullOutputInMemory(block);
                }
                stored.retained_command_fallback = try degradedInlineCommandFallback(
                    alloc,
                    entries,
                    detail,
                    command_blocks,
                    owned_command_block_index,
                    styles,
                    builder.projection_cols,
                    checkpoint,
                );
            } else if (owned_command_block_index) |block_index| {
                stored.retained_command_fallback = try retainedCommandFallback(
                    alloc,
                    entries,
                    detail,
                    command_blocks,
                    block_index,
                    styles,
                    builder.projection_cols,
                    stored.required_replay_unavailable,
                    checkpoint,
                );
            }
            try builder.appendStoredResult(stored);
            ends_with_newline = stored.kind != .tool_result;
        } else if (deferred_command_source) {
            ends_with_newline = true;
        } else if (active_partial) {
            try appendStableActiveCommandPrefix(
                builder,
                detail.entry_id,
                alloc,
                command_blocks[owned_command_block_index.?],
                styles,
                builder.projection_cols,
                checkpoint,
            );
            ends_with_newline = true;
        } else if (retained_complete_command_block) {
            if (command_block_index) |block_index| {
                ends_with_newline = try appendCommandBlockMarked(
                    builder,
                    detail.entry_id,
                    alloc,
                    command_blocks[block_index],
                    styles,
                    builder.projection_cols,
                    checkpoint,
                );
            }
        } else if (detail.result) |result| {
            if (isCapturedCommandDetail(detail)) {
                std.debug.assert(out == builder.staticOut());
                const parsed = try appendInlineCommandResultMarked(
                    builder,
                    detail.entry_id,
                    alloc,
                    styles,
                    result,
                    builder.projection_cols,
                    checkpoint,
                );
                if (!parsed) {
                    if (command_block_index != null and
                        commandBlockHasVisibleLines(command_blocks[command_block_index.?]))
                    {
                        _ = try appendCommandBlockMarked(
                            builder,
                            detail.entry_id,
                            alloc,
                            command_blocks[command_block_index.?],
                            styles,
                            builder.projection_cols,
                            checkpoint,
                        );
                    } else {
                        try appendTerminalSafeToolOutputInterruptible(
                            &out.writer,
                            alloc,
                            styles,
                            tool_result_display.contentForDisplay(result),
                            builder.projection_cols,
                            checkpoint,
                        );
                    }
                }
            } else {
                const display = tool_result_display.contentForDisplay(result);
                try appendTerminalSafeToolOutputInterruptible(
                    &out.writer,
                    alloc,
                    styles,
                    display,
                    builder.projection_cols,
                    checkpoint,
                );
            }
            ends_with_newline = true;
        }
        if (inline_command_block_index == null and !deferred_command_source and stored_result == null and detail.result == null and !active_partial and !retained_complete_command_block) {
            if (command_block_index) |block_index| {
                ends_with_newline = try appendCommandBlockMarked(
                    builder,
                    detail.entry_id,
                    alloc,
                    command_blocks[block_index],
                    styles,
                    builder.projection_cols,
                    checkpoint,
                );
            }
        }
        if (inline_command_block_index == null and !deferred_command_source) {
            if (detail.command_process_presentation) |presentation| {
                try appendCommandProcessPresentation(
                    &out.writer,
                    alloc,
                    styles,
                    presentation,
                    builder.projection_cols,
                );
                ends_with_newline = true;
            }
        }
    }

    for (owned_diff_entries) |diff_entry_index| {
        const diff_entry = entries[diff_entry_index];
        const diff_bytes = context.diffForEntry(diff_entry) orelse continue;
        try out.writer.splatByteAll('\n', if (ends_with_newline) 1 else 2);
        try builder.markEntryWithCommandLine(diff_entry.id(), null);
        if (context.anchor_entry_id != null and context.anchor_entry_id.? == diff_entry.id()) {
            try builder.markAnchor();
        }
        const reflowed = try transcript_blocks.reflowDiffBlockInterruptible(
            alloc,
            diff_bytes,
            context.cols,
            checkpoint,
        );
        defer alloc.free(reflowed);
        try out.writer.writeAll(reflowed);
        ends_with_newline = std.mem.endsWith(u8, reflowed, "\n");
    }
    return .{ .attached = true, .ends_with_newline = ends_with_newline };
}

/// The output a stored result shows from the command block it owns: the
/// block's retained output, or the degraded inline fallback when the block
/// has none and the required replay is unavailable. Null when neither
/// applies. The caller owns the bytes.
fn retainedCommandFallback(
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    detail: *const ToolDetailRecord,
    command_blocks: []const command_output_runtime.CommandOutputBlock,
    block_index: usize,
    styles: transcript_blocks.Styles,
    cols: u16,
    required_replay_unavailable: bool,
    checkpoint: ?*BuildCheckpoint,
) !?[]u8 {
    const block = command_blocks[block_index];
    if (try retainedCommandBlockOutput(alloc, entries, block, styles, cols, checkpoint)) |output| return output;
    if (!required_replay_unavailable) return null;
    return try degradedInlineCommandFallback(alloc, entries, detail, command_blocks, block_index, styles, cols, checkpoint);
}

/// The block's retained output, or null when it has none. The caller owns
/// the bytes.
fn retainedCommandBlockOutput(
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    block: command_output_runtime.CommandOutputBlock,
    styles: transcript_blocks.Styles,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
) !?[]u8 {
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    _ = if (block.canReconstructEntries() or block.tail_trimmed)
        try appendCommandBlock(&output.writer, alloc, block, styles, cols, checkpoint)
    else
        try appendRetainedCommandEntries(&output.writer, entries, block, checkpoint);
    if (output.written().len == 0) return null;
    return try output.toOwnedSlice();
}

fn degradedInlineCommandFallback(
    alloc: Allocator,
    entries: []const transcript_blocks.TranscriptEntry,
    detail: *const ToolDetailRecord,
    command_blocks: []const command_output_runtime.CommandOutputBlock,
    owned_command_block_index: ?usize,
    styles: transcript_blocks.Styles,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
) ![]u8 {
    var fallback: std.Io.Writer.Allocating = .init(alloc);
    errdefer fallback.deinit();

    if (owned_command_block_index) |block_index| {
        const block = command_blocks[block_index];
        if (commandBlockHasFullOutputInMemory(block)) {
            _ = try appendCommandBlock(&fallback.writer, alloc, block, styles, cols, checkpoint);
            if (fallback.written().len > 0) return fallback.toOwnedSlice();
        }
    }

    if (detail.result) |result| {
        if (try appendInlineCommandResult(
            &fallback.writer,
            alloc,
            styles,
            result,
            cols,
            checkpoint,
        )) return fallback.toOwnedSlice();
    }

    if (owned_command_block_index) |block_index| {
        const block = command_blocks[block_index];
        _ = if (block.canReconstructEntries() or block.tail_trimmed)
            try appendCommandBlock(&fallback.writer, alloc, block, styles, cols, checkpoint)
        else
            try appendRetainedCommandEntries(&fallback.writer, entries, block, checkpoint);
        if (fallback.written().len > 0) return fallback.toOwnedSlice();
    }

    if (detail.result) |result| {
        try appendTerminalSafeIndented(
            &fallback.writer,
            tool_result_display.contentForDisplay(result),
            checkpoint,
        );
    }
    return fallback.toOwnedSlice();
}

fn appendCommandProcessPresentation(
    writer: *std.Io.Writer,
    alloc: Allocator,
    styles: transcript_blocks.Styles,
    presentation: types.CommandProcessPresentation,
    cols: u16,
) !void {
    const text = switch (presentation) {
        .exit_code => |code| try alloc.print("exit code {d}", .{code}),
        .signal => |signal| try alloc.print("signal {d}", .{signal}),
        .timed_out => try alloc.dupe(u8, "timed out"),
        .output_capture_failed => try alloc.dupe(u8, "output capture failed"),
    };
    defer alloc.free(text);
    const rendered = try command_output_runtime.renderFullDetailCommandOutputRecord(
        alloc,
        styles,
        text,
        cols,
    );
    defer alloc.free(rendered);
    try writer.writeAll(rendered);
    if (!std.mem.endsWith(u8, rendered, "\n")) try writer.writeByte('\n');
}

fn appendInlineCommandResult(
    writer: *std.Io.Writer,
    alloc: Allocator,
    styles: transcript_blocks.Styles,
    result: []const u8,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
) !bool {
    return appendInlineCommandResultRangeWithBuilder(
        writer,
        null,
        0,
        alloc,
        styles,
        result,
        cols,
        0,
        std.math.maxInt(usize),
        checkpoint,
    );
}

fn appendInlineCommandResultMarked(
    builder: *ProjectionBuilder,
    owner_entry_id: u32,
    alloc: Allocator,
    styles: transcript_blocks.Styles,
    result: []const u8,
    cols: u16,
    checkpoint: ?*BuildCheckpoint,
) !bool {
    return appendInlineCommandResultRangeWithBuilder(
        &builder.staticOut().writer,
        builder,
        owner_entry_id,
        alloc,
        styles,
        result,
        cols,
        0,
        std.math.maxInt(usize),
        checkpoint,
    );
}

fn appendInlineCommandResultRangeWithBuilder(
    writer: *std.Io.Writer,
    builder: ?*ProjectionBuilder,
    owner_entry_id: u32,
    alloc: Allocator,
    styles: transcript_blocks.Styles,
    result: []const u8,
    cols: u16,
    start_record: usize,
    requested_end_record: usize,
    checkpoint: ?*BuildCheckpoint,
) !bool {
    if (try command_output_content.canonicalizeForegroundResult(alloc, result)) |parsed_value| {
        var parsed = parsed_value;
        defer parsed.deinit(alloc);
        if (requested_end_record != std.math.maxInt(usize) and
            requested_end_record > parsed.records.items.len) return false;
        const end_record = @min(requested_end_record, parsed.records.items.len);
        if (start_record > end_record) return false;
        for (parsed.records.items[start_record..end_record], start_record..) |record, record_ordinal| {
            if (builder) |active_builder| {
                try active_builder.markCommandLine(owner_entry_id, record_ordinal);
            }
            const target_writer = if (builder) |active_builder|
                &active_builder.staticOut().writer
            else
                writer;
            const rendered = try command_output_runtime.renderFullDetailCommandOutputRecordInterruptible(
                alloc,
                styles,
                record.text.items,
                cols,
                checkpoint,
            );
            defer alloc.free(rendered);
            try target_writer.writeAll(rendered);
            if (!std.mem.endsWith(u8, rendered, "\n")) try target_writer.writeByte('\n');
        }
        return true;
    }
    return false;
}

fn appendPermanentCommandUnavailableToWriter(
    writer: *std.Io.Writer,
    styles: transcript_blocks.Styles,
) !void {
    try writeDetailLine(writer, styles, "… full output unavailable");
}

/// Writes `raw` terminal-safe under the detail indent, a piece at a time, and
/// counts each piece as work, so a pending key stops a long result (R2.1).
fn appendTerminalSafeIndented(writer: *std.Io.Writer, raw: []const u8, checkpoint: ?*BuildCheckpoint) !void {
    var stream = TerminalSafeIndentedWriter{};
    try stream.appendCounted(writer, raw, checkpoint);
    try stream.finish(writer);
    if (!stream.line_start) try writer.writeByte('\n');
}

test "containsIgnoringSgr matches arguments inside styled tool headings" {
    const styled = "● Ran\x1b[0m \x1b[38;5;245mprintf \x1b[38;5;250m'hello world'\x1b[39m\x1b[38;5;245m\x1b[0m";
    try std.testing.expect(containsIgnoringSgr(styled, "printf 'hello world'"));
    try std.testing.expect(containsIgnoringSgr(styled, "Ran"));
    try std.testing.expect(!containsIgnoringSgr(styled, "missing"));
    try std.testing.expect(containsIgnoringSgr("plain row", "plain"));
    try std.testing.expect(containsIgnoringSgr("\x1b[38;5;245m", "x") == false);
    // A value inside a longer word is a coincidence, not the value shown.
    try std.testing.expect(!containsIgnoringSgr("Sent input to python3", "y"));
    try std.testing.expect(containsIgnoringSgr("Read src/foo.zig:1-10", "src/foo.zig"));
    try std.testing.expect(containsIgnoringSgr("Sent y then python3", "y"));
}

test "retained complete command block renders output once when detail.result is null" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = @constCast("● Ran command\n"),
        .class = .tool_status,
    } }};
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{ .entry_id = 2 }};
    defer blocks[0].deinit(alloc);
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "DEDUP_CMD_LINE_0"),
        .record_ordinal = 0,
    });
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "DEDUP_CMD_LINE_1"),
        .record_ordinal = 1,
    });
    blocks[0].total_lines = 2;

    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "shell"),
        .result = null,
        .command_output_replay = .unavailable,
        .command_output_entry_id = 2,
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);

    var projection = try buildProjection(
        alloc,
        &entries,
        &details,
        &blocks,
        .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" },
        80,
        null,
    );
    defer projection.deinit(alloc);
    const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
    defer alloc.free(source);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "DEDUP_CMD_LINE_0"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "DEDUP_CMD_LINE_1"));
}

test "zero-line command output block preserves detail.result and unavailable replay notice in Ctrl+O" {
    const alloc = std.testing.allocator;
    const styles: transcript_blocks.Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    // Case A: split/non-deferred 0-line block still renders detail.result.
    {
        const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .tool_status,
        } }};
        var blocks = [_]command_output_runtime.CommandOutputBlock{.{
            .entry_id = 2,
            .total_lines = 0,
        }};
        defer blocks[0].deinit(alloc);
        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .result = try alloc.dupe(u8, "exit_code=1\n<stderr>\nZERO_LINE_IMPORTANT_ERROR\n</stderr>\n"),
            .command_output_replay = null,
            .command_output_entry_id = 2,
            .outcome = .failed,
        }};
        defer details[0].deinit(alloc);

        var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expect(std.mem.find(u8, source, "ZERO_LINE_IMPORTANT_ERROR") != null);
    }

    // Case B: deferred 0-line block with unavailable replay keeps the unavailable notice.
    {
        const entries = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{
                .id = 1,
                .created_at_ms = 0,
                .bytes = @constCast("● Ran command\n"),
                .class = .tool_status,
            } },
            .{ .raw_bytes = .{
                .id = 2,
                .created_at_ms = 0,
                .bytes = @constCast("│ placeholder\n"),
                .class = .command_output,
            } },
        };
        var blocks = [_]command_output_runtime.CommandOutputBlock{.{
            .entry_id = 2,
            .total_lines = 0,
        }};
        defer blocks[0].deinit(alloc);
        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .result = try alloc.dupe(u8, "exit_code=1\n<stderr>\nZERO_LINE_UNAVAILABLE_ERR\n</stderr>\n"),
            .result_handle = try alloc.dupe(u8, "missing-result.txt"),
            .command_output_replay = .unavailable,
            .command_output_entry_id = 2,
            .outcome = .failed,
        }};
        defer details[0].deinit(alloc);

        var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expect(std.mem.find(u8, source, "… full output unavailable") != null);
    }
}

test "real TranscriptRuntime zero-output placeholder command preserves result and unavailable notice in Ctrl+O" {
    const alloc = std.testing.allocator;
    const transcript_rt = @import("transcript/runtime.zig");
    const styles: transcript_blocks.Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    // Non-deferred (split page: .tool_status only, .command_output entry omitted from page).
    {
        var runtime = transcript_rt.TranscriptRuntime{ .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        } };
        defer runtime.deinit(alloc);

        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "zero-nondeferred" };
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = "{\"action\":\"run\",\"command\":\"false\"}",
        } });
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = .failed, .summary = "Ran false" },
            .result = "exit_code=1\n<stderr>\nREAL_RUNTIME_NONDEFERRED_ERR\n</stderr>\n",
            .result_memory = .{
                .command_process_presentation = .{ .exit_code = 1 },
            },
        } });

        try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
        const block = runtime.notebook.command_output_blocks.items[0];
        try std.testing.expectEqual(@as(usize, 0), block.total_lines);
        try std.testing.expectEqual(@as(usize, 1), block.lines.items.len);
        try std.testing.expect(!block.lines.items[0].visible);

        var split_entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
        defer split_entries.deinit(alloc);
        for (runtime.notebook.entries.items) |entry| {
            if (entry == .raw_bytes and entry.raw_bytes.class == .command_output) continue;
            try split_entries.append(alloc, entry);
        }

        var projection = try buildProjection(
            alloc,
            split_entries.items,
            runtime.notebook.tool_details.items,
            runtime.notebook.command_output_blocks.items,
            styles,
            80,
            null,
        );
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "REAL_RUNTIME_NONDEFERRED_ERR"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "exit code 1"));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, source, "… full output unavailable"));
    }

    // Deferred (both .tool_status and .command_output placeholder in page) with unavailable handle (store-blocked).
    {
        var runtime = transcript_rt.TranscriptRuntime{ .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        } };
        defer runtime.deinit(alloc);
        try runtime.setTranscriptWindowSaved(alloc, false);

        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "zero-unavail" };
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = "{\"action\":\"run\",\"command\":\"false\"}",
        } });
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = .failed, .summary = "Ran false" },
            .result = "exit_code=1\n<stderr>\nREAL_RUNTIME_UNAVAIL_ERR\n</stderr>\n",
            .result_memory = .{
                .output_handle = "missing-result.txt",
                .command_output_replay = .unavailable,
                .command_process_presentation = .{ .exit_code = 1 },
            },
        } });

        var projection = try buildProjection(
            alloc,
            runtime.notebook.entries.items,
            runtime.notebook.tool_details.items,
            runtime.notebook.command_output_blocks.items,
            styles,
            80,
            null,
        );
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "REAL_RUNTIME_UNAVAIL_ERR"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "… full output unavailable"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "exit code 1"));
    }

    // Saved TranscriptRuntime with unavailable replay and inline result (no result_handle).
    {
        var runtime = transcript_rt.TranscriptRuntime{ .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        } };
        defer runtime.deinit(alloc);
        try runtime.setTranscriptWindowSaved(alloc, true);

        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "zero-saved-unavail" };
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = "{\"action\":\"run\",\"command\":\"false\"}",
        } });
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = .failed, .summary = "Ran false" },
            .result = "exit_code=1\n<stderr>\nREAL_RUNTIME_SAVED_ERR\n</stderr>\n",
            .result_memory = .{
                .command_output_replay = .unavailable,
                .command_process_presentation = .{ .exit_code = 1 },
            },
        } });

        var projection = try buildProjection(
            alloc,
            runtime.notebook.entries.items,
            runtime.notebook.tool_details.items,
            runtime.notebook.command_output_blocks.items,
            styles,
            80,
            null,
        );
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "REAL_RUNTIME_SAVED_ERR"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "… full output unavailable"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "exit code 1"));
    }

    // Sibling stored_result check with .available replay missing at read time (activity_kind = .command).
    {
        const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .tool_status,
        } }};
        var blocks = [_]command_output_runtime.CommandOutputBlock{.{
            .entry_id = 2,
            .total_lines = 0,
        }};
        defer blocks[0].deinit(alloc);
        try blocks[0].lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.alloc(u8, 0),
            .entry_id = 2,
            .visible = false,
        });
        try blocks[0].source_entry_ids.append(alloc, 2);

        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .activity_kind = .command,
            .result = null,
            .command_output_replay = .{ .available = .{
                .handle = try alloc.dupe(u8, "missing-replay.bin"),
                .framed_bytes = 64,
            } },
            .command_output_entry_id = 2,
            .command_process_presentation = .{ .exit_code = 1 },
            .outcome = .failed,
        }};
        defer details[0].deinit(alloc);

        var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "… full output unavailable"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "exit code 1"));
    }
}

test "deferred zero-output command block without result_handle preserves detail.result once without duplicating exit status" {
    const alloc = std.testing.allocator;
    const styles: transcript_blocks.Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    // Empty deferred block with canonical detail.result and no handle: no spurious unavailable notice.
    {
        const entries = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{
                .id = 1,
                .created_at_ms = 0,
                .bytes = @constCast("● Ran command\n"),
                .class = .tool_status,
            } },
            .{ .raw_bytes = .{
                .id = 2,
                .created_at_ms = 0,
                .bytes = @constCast(""),
                .class = .command_output,
            } },
        };
        var blocks = [_]command_output_runtime.CommandOutputBlock{.{
            .entry_id = 2,
            .total_lines = 0,
        }};
        defer blocks[0].deinit(alloc);
        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .activity_kind = .command,
            .result = try alloc.dupe(u8, "exit_code=1\n<stderr>\nDEFERRED_ZERO_NO_HANDLE_ERR\n</stderr>\n"),
            .result_handle = null,
            .command_output_replay = null,
            .command_output_entry_id = 2,
            .command_process_presentation = .{ .exit_code = 1 },
            .outcome = .failed,
        }};
        defer details[0].deinit(alloc);

        var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "DEFERRED_ZERO_NO_HANDLE_ERR"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "exit code 1"));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, source, "… full output unavailable"));
    }

    // Real invisible-placeholder deferred block with non-canonical detail.result and unavailable replay.
    {
        const entries = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{
                .id = 1,
                .created_at_ms = 0,
                .bytes = @constCast("● Ran command\n"),
                .class = .tool_status,
            } },
            .{ .raw_bytes = .{
                .id = 2,
                .created_at_ms = 0,
                .bytes = @constCast(""),
                .class = .command_output,
            } },
        };
        var blocks = [_]command_output_runtime.CommandOutputBlock{.{
            .entry_id = 2,
            .total_lines = 0,
        }};
        defer blocks[0].deinit(alloc);
        try blocks[0].lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.alloc(u8, 0),
            .entry_id = 2,
            .visible = false,
        });
        try blocks[0].source_entry_ids.append(alloc, 2);

        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .activity_kind = .command,
            .result = try alloc.dupe(u8, "DEFERRED_ZERO_NONCANONICAL_ERR"),
            .result_handle = null,
            .command_output_replay = .unavailable,
            .command_output_entry_id = 2,
            .command_process_presentation = .{ .exit_code = 1 },
            .outcome = .failed,
        }};
        defer details[0].deinit(alloc);

        var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "DEFERRED_ZERO_NONCANONICAL_ERR"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "… full output unavailable"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "exit code 1"));
    }

    // Truly silent successful command produces no spurious unavailable notice.
    {
        const entries = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{
                .id = 1,
                .created_at_ms = 0,
                .bytes = @constCast("● Ran true\n"),
                .class = .tool_status,
            } },
            .{ .raw_bytes = .{
                .id = 2,
                .created_at_ms = 0,
                .bytes = @constCast(""),
                .class = .command_output,
            } },
        };
        var blocks = [_]command_output_runtime.CommandOutputBlock{.{
            .entry_id = 2,
            .total_lines = 0,
        }};
        defer blocks[0].deinit(alloc);
        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .activity_kind = .command,
            .result = try alloc.dupe(u8, ""),
            .result_handle = null,
            .command_output_replay = null,
            .command_output_entry_id = 2,
            .command_process_presentation = null,
            .outcome = .completed,
        }};
        defer details[0].deinit(alloc);

        var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, source, "… full output unavailable"));
    }
}

const EmptyRetainedBlockReplay = enum { unavailable, available_but_missing };

/// The Ctrl+O page, with no session store, and whether its stored result
/// kept a fallback. The caller owns `source`.
const EmptyRetainedBlockPage = struct {
    source: []u8,
    has_retained_fallback: bool,
};

/// Renders a `shell` detail that is not a captured run and owns an empty
/// retained command block.
fn renderEmptyRetainedBlockDetail(
    alloc: Allocator,
    result: []const u8,
    replay: EmptyRetainedBlockReplay,
) !EmptyRetainedBlockPage {
    const styles: transcript_blocks.Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .tool_status,
        } },
        .{ .raw_bytes = .{
            .id = 2,
            .created_at_ms = 0,
            .bytes = @constCast(""),
            .class = .command_output,
        } },
    };
    var blocks = [_]command_output_runtime.CommandOutputBlock{.{
        .entry_id = 2,
        .total_lines = 0,
    }};
    defer blocks[0].deinit(alloc);
    try blocks[0].lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.alloc(u8, 0),
        .entry_id = 2,
        .visible = false,
    });
    try blocks[0].source_entry_ids.append(alloc, 2);

    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "shell"),
        .activity_kind = .command,
        .command_output_replay = .unavailable,
        .command_output_entry_id = 2,
        .command_process_presentation = .{ .exit_code = 1 },
        .outcome = .failed,
    }};
    defer details[0].deinit(alloc);
    details[0].result = try alloc.dupe(u8, result);
    if (replay == .available_but_missing) {
        details[0].command_output_replay = .{ .available = .{
            .handle = try alloc.dupe(u8, "missing-replay.bin"),
            .framed_bytes = 64,
        } };
    }

    var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
    defer projection.deinit(alloc);
    var has_retained_fallback = false;
    for (projection.segments.items) |segment| switch (segment) {
        .static => {},
        .stored_result => |stored| has_retained_fallback = stored.retained_command_fallback != null,
    };
    return .{
        .source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0),
        .has_retained_fallback = has_retained_fallback,
    };
}

fn projectEmptyRetainedBlockWithUnavailableReplay(alloc: Allocator) !void {
    const page = try renderEmptyRetainedBlockDetail(alloc, "EMPTY_RETAINED_BLOCK_ERR", .unavailable);
    defer alloc.free(page.source);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, page.source, "EMPTY_RETAINED_BLOCK_ERR"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, page.source, "… full output unavailable"));
}

test "an empty retained command block with unavailable replay shows a canonical result's output without its envelope" {
    const alloc = std.testing.allocator;
    const page = try renderEmptyRetainedBlockDetail(
        alloc,
        "exit_code=1\n<stdout>\nCANONICAL_STDOUT_BODY\n</stdout>\n",
        .unavailable,
    );
    defer alloc.free(page.source);

    try std.testing.expect(page.has_retained_fallback);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, page.source, "CANONICAL_STDOUT_BODY"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, page.source, "<stdout>"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, page.source, "Full saved result unavailable."));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, page.source, "… full output unavailable"));
}

test "an empty retained command block with replay available keeps no degraded fallback" {
    const alloc = std.testing.allocator;
    const page = try renderEmptyRetainedBlockDetail(alloc, "REPLAY_PREVIEW_ERR", .available_but_missing);
    defer alloc.free(page.source);

    try std.testing.expect(!page.has_retained_fallback);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, page.source, "REPLAY_PREVIEW_ERR"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, page.source, "Full saved result unavailable."));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, page.source, "… full output unavailable"));
}

test "an empty retained command block with unavailable replay frees its fallback once on every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        projectEmptyRetainedBlockReportingOutOfMemory,
        .{},
    );
}

/// An allocating writer reports a failed allocation as `error.WriteFailed`;
/// the sweep accepts only `error.OutOfMemory`.
fn projectEmptyRetainedBlockReportingOutOfMemory(alloc: Allocator) !void {
    projectEmptyRetainedBlockWithUnavailableReplay(alloc) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "saved TranscriptRuntime zero-output placeholder command with missing result_handle and unavailable replay preserves stderr once" {
    const alloc = std.testing.allocator;
    const transcript_rt = @import("transcript/runtime.zig");
    const styles: transcript_blocks.Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    inline for (.{ true, false }) |enable_window| {
        var runtime = transcript_rt.TranscriptRuntime{ .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        } };
        defer runtime.deinit(alloc);
        if (enable_window) try runtime.setTranscriptWindowSaved(alloc, true);

        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "saved-zero-unavail" };
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = "{\"action\":\"run\",\"command\":\"false\"}",
        } });
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = .failed, .summary = "Ran false" },
            .result = "exit_code=1\n<stderr>\nSAVED_ZERO_MISSING_HANDLE_ERR\n</stderr>\n",
            .result_memory = .{
                .output_handle = "missing-result.txt",
                .command_output_replay = .unavailable,
                .command_process_presentation = .{ .exit_code = 1 },
            },
        } });

        var projection = try buildProjection(
            alloc,
            runtime.notebook.entries.items,
            runtime.notebook.tool_details.items,
            runtime.notebook.command_output_blocks.items,
            styles,
            80,
            null,
        );
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "SAVED_ZERO_MISSING_HANDLE_ERR"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "… full output unavailable"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "exit code 1"));
    }
}

test "counted invisible-only and uncounted visible command blocks preserve detail.result and unavailable notices" {
    const alloc = std.testing.allocator;
    const styles: transcript_blocks.Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    // 1. Counted lines that are all invisible (total_lines = 1, visible = false):
    // both deferred and non-deferred keep detail.result and unavailable notice.
    inline for (.{ true, false }) |deferred| {
        const entries_both = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{
                .id = 1,
                .created_at_ms = 0,
                .bytes = @constCast("● Ran command\n"),
                .class = .tool_status,
            } },
            .{ .raw_bytes = .{
                .id = 2,
                .created_at_ms = 0,
                .bytes = @constCast(""),
                .class = .command_output,
            } },
        };
        const entries: []const transcript_blocks.TranscriptEntry = if (deferred)
            entries_both[0..2]
        else
            entries_both[0..1];

        var blocks = [_]command_output_runtime.CommandOutputBlock{.{
            .entry_id = 2,
            .total_lines = 1,
        }};
        defer blocks[0].deinit(alloc);
        try blocks[0].lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.alloc(u8, 0),
            .entry_id = 2,
            .visible = false,
        });
        try blocks[0].source_entry_ids.append(alloc, 2);

        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .result = try alloc.dupe(u8, "exit_code=1\n<stderr>\nCOUNTED_INVISIBLE_ONLY_ERR\n</stderr>\n"),
            .command_output_replay = .unavailable,
            .command_output_entry_id = 2,
            .command_process_presentation = .{ .exit_code = 1 },
            .outcome = .failed,
        }};
        defer details[0].deinit(alloc);

        var projection = try buildProjection(alloc, entries, &details, &blocks, styles, 80, null);
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "COUNTED_INVISIBLE_ONLY_ERR"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "… full output unavailable"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "exit code 1"));
    }

    // 2. Uncounted visible line (total_lines = 0) with missing .available replay:
    // deferred keeps unavailable notice (appendCommandBlockAtEntry); non-deferred prefers canonical detail.result (degradedInlineCommandFallback).
    {
        const entries = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{
                .id = 1,
                .created_at_ms = 0,
                .bytes = @constCast("● Ran command\n"),
                .class = .tool_status,
            } },
            .{ .raw_bytes = .{
                .id = 2,
                .created_at_ms = 0,
                .bytes = @constCast("UNCOUNTED_VISIBLE\n"),
                .class = .command_output,
            } },
        };
        var blocks = [_]command_output_runtime.CommandOutputBlock{.{
            .entry_id = 2,
            .total_lines = 0,
        }};
        defer blocks[0].deinit(alloc);
        try blocks[0].lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.dupe(u8, "UNCOUNTED_VISIBLE\n"),
            .entry_id = 2,
            .visible = true,
        });
        try blocks[0].source_entry_ids.append(alloc, 2);

        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .result = null,
            .command_output_replay = .{ .available = .{
                .handle = try alloc.dupe(u8, "missing-uncounted-replay.bin"),
                .framed_bytes = 32,
            } },
            .command_output_entry_id = 2,
            .outcome = .completed,
        }};
        defer details[0].deinit(alloc);

        var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "UNCOUNTED_VISIBLE"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "… full output unavailable"));
    }

    {
        const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .tool_status,
        } }};
        var blocks = [_]command_output_runtime.CommandOutputBlock{.{
            .entry_id = 2,
            .total_lines = 0,
        }};
        defer blocks[0].deinit(alloc);
        try blocks[0].lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.dupe(u8, "PARTIAL_UNCOUNTED_HEAD\n"),
            .entry_id = 2,
            .visible = true,
        });
        try blocks[0].source_entry_ids.append(alloc, 2);

        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .result = try alloc.dupe(u8, "exit_code=1\n<stderr>\nCANONICAL_FALLBACK_ERR\n</stderr>\n"),
            .command_output_replay = .{ .available = .{
                .handle = try alloc.dupe(u8, "missing-nondeferred-replay.bin"),
                .framed_bytes = 32,
            } },
            .command_output_entry_id = 2,
            .outcome = .failed,
        }};
        defer details[0].deinit(alloc);

        var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "CANONICAL_FALLBACK_ERR"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "… full output unavailable"));
    }

    // 3. Trimmed partial block with command_output_replay = .unavailable + missing result_handle
    // uses degradedInlineCommandFallback (canonical detail.result) instead of truncated head only.
    {
        const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .tool_status,
        } }};
        var blocks = [_]command_output_runtime.CommandOutputBlock{.{
            .entry_id = 2,
            .total_lines = 10,
            .tail_trimmed = true,
        }};
        defer blocks[0].deinit(alloc);
        try blocks[0].lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.dupe(u8, "TRIMMED_HEAD_ONLY\n"),
            .entry_id = 2,
            .visible = true,
        });
        try blocks[0].source_entry_ids.append(alloc, 2);

        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .result = try alloc.dupe(u8, "exit_code=1\n<stderr>\nTRIMMED_RESULT_STDERR\n</stderr>\n"),
            .result_handle = try alloc.dupe(u8, "missing-trimmed-result.txt"),
            .command_output_replay = .unavailable,
            .command_output_entry_id = 2,
            .outcome = .failed,
        }};
        defer details[0].deinit(alloc);

        var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "TRIMMED_RESULT_STDERR"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "… full output unavailable"));
    }

    // 4. Captured command with non-canonical detail.result and 0-line invisible placeholder
    // (no replay or handle) still renders detail.result instead of calling empty appendCommandBlock.
    {
        const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
            .id = 1,
            .created_at_ms = 0,
            .bytes = @constCast("● Ran command\n"),
            .class = .tool_status,
        } }};
        var blocks = [_]command_output_runtime.CommandOutputBlock{.{
            .entry_id = 2,
            .total_lines = 0,
        }};
        defer blocks[0].deinit(alloc);
        try blocks[0].lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.alloc(u8, 0),
            .entry_id = 2,
            .visible = false,
        });
        try blocks[0].source_entry_ids.append(alloc, 2);

        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .result = try alloc.dupe(u8, "CAPTURED_NONCANONICAL_ZERO_ERR"),
            .command_output_replay = null,
            .command_output_entry_id = 2,
            .command_process_presentation = .{ .exit_code = 1 },
            .outcome = .failed,
        }};
        defer details[0].deinit(alloc);

        var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
        defer projection.deinit(alloc);
        const source = try renderProjectionViewportSource(alloc, &projection, null, 80, 20, 0);
        defer alloc.free(source);

        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "CAPTURED_NONCANONICAL_ZERO_ERR"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "exit code 1"));
    }
}

test "full projection keeps reading line across command completion when header shrinks and live entries trim" {
    const alloc = std.testing.allocator;
    const styles = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(capture_alloc, 8, &capability);
    for (1..81) |idx| {
        const line = try capture_alloc.print("LINE {d:0>3}\n", .{idx});
        capture.appendAccepted(capture_alloc, .stdout, line);
    }
    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
    defer capability.delete(.command_artifacts, descriptor.handle) catch {};

    const command_suffix = "zsh -lc 'echo 1234567890123456789012345678901234567890123456789012345678'";
    const running_header = try alloc.print("● Running {s}\n", .{command_suffix});
    defer alloc.free(running_header);
    const ran_header = try alloc.print("● Ran {s}\n", .{command_suffix});
    defer alloc.free(ran_header);

    var outgoing_entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
    defer {
        for (outgoing_entries.items) |*entry| entry.deinit(alloc);
        outgoing_entries.deinit(alloc);
    }
    try outgoing_entries.append(alloc, .{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, "Prompt\n"),
        .class = .unknown_raw,
    } });
    try outgoing_entries.append(alloc, .{ .raw_bytes = .{
        .id = 7,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, running_header),
        .class = .tool_status,
    } });
    var live_block = command_output_runtime.CommandOutputBlock{
        .entry_id = 8,
        .total_lines = 40,
    };
    defer live_block.deinit(alloc);
    for (1..41) |idx| {
        const entry_id: u32 = @intCast(7 + idx);
        const text = try alloc.print("LINE {d:0>3}\n", .{idx});
        defer alloc.free(text);
        const row_bytes = try alloc.print("    {s}", .{text});
        try outgoing_entries.append(alloc, .{ .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = 0,
            .bytes = row_bytes,
            .class = .command_output,
        } });
        try live_block.lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.dupe(u8, text),
            .record_ordinal = idx - 1,
            .entry_id = entry_id,
            .terminated = true,
        });
        try live_block.live_entry_ids.append(alloc, entry_id);
        try live_block.source_entry_ids.append(alloc, entry_id);
    }
    var outgoing_details = [_]ToolDetailRecord{.{
        .entry_id = 7,
        .tool_name = try alloc.dupe(u8, "shell"),
        .captured_command = true,
        .activity_kind = .command,
        .command_output_entry_id = 8,
    }};
    defer outgoing_details[0].deinit(alloc);
    const outgoing_blocks = [_]command_output_runtime.CommandOutputBlock{live_block};

    var outgoing_projection = try buildProjection(alloc, outgoing_entries.items, &outgoing_details, &outgoing_blocks, styles, 80, null);
    defer outgoing_projection.deinit(alloc);
    const outgoing_measurement = try measureProjection(alloc, &outgoing_projection, null, 80);

    var target_row: ?u32 = null;
    for (outgoing_measurement.item_rows) |item| {
        if (item.entry_id == 28) {
            target_row = item.row;
            break;
        }
    }
    try std.testing.expect(target_row != null);

    var state = transcript_presentation.State{
        .depth = .full,
        .scroll_rows = target_row.?,
        .follow_tail = false,
    };
    const pinned = state.pin_reading_position(outgoing_measurement.item_rows);

    var rebuilt_entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
    defer {
        for (rebuilt_entries.items) |*entry| entry.deinit(alloc);
        rebuilt_entries.deinit(alloc);
    }
    try rebuilt_entries.append(alloc, .{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, "Prompt\n"),
        .class = .unknown_raw,
    } });
    try rebuilt_entries.append(alloc, .{ .raw_bytes = .{
        .id = 7,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, ran_header),
        .class = .tool_status,
    } });
    var finished_block = command_output_runtime.CommandOutputBlock{
        .entry_id = 8,
        .total_lines = 80,
        .tail_trimmed = true,
    };
    defer finished_block.deinit(alloc);
    for (1..6) |idx| {
        const entry_id: u32 = @intCast(7 + idx);
        const text = try alloc.print("LINE {d:0>3}\n", .{idx});
        defer alloc.free(text);
        const row_bytes = try alloc.print("    {s}", .{text});
        try rebuilt_entries.append(alloc, .{ .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = 0,
            .bytes = row_bytes,
            .class = .command_output,
        } });
        try finished_block.lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.dupe(u8, text),
            .record_ordinal = idx - 1,
            .entry_id = entry_id,
            .terminated = true,
        });
        try finished_block.live_entry_ids.append(alloc, entry_id);
        try finished_block.source_entry_ids.append(alloc, entry_id);
    }
    var rebuilt_details = [_]ToolDetailRecord{.{
        .entry_id = 7,
        .tool_name = try alloc.dupe(u8, "shell"),
        .captured_command = true,
        .activity_kind = .command,
        .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay),
        .command_output_entry_id = 8,
        .outcome = .completed,
    }};
    defer rebuilt_details[0].deinit(alloc);
    const rebuilt_blocks = [_]command_output_runtime.CommandOutputBlock{finished_block};

    var rebuilt_projection = try buildProjection(alloc, rebuilt_entries.items, &rebuilt_details, &rebuilt_blocks, styles, 80, null);
    defer rebuilt_projection.deinit(alloc);
    const rebuilt_measurement = try measureProjectionForPageCache(alloc, &rebuilt_projection, &capability, 80);

    const selected = pinned.select_visual_offset(
        rebuilt_measurement.total_rows,
        12,
        rebuilt_measurement.item_rows,
    );
    try std.testing.expect(!selected.state.follow_tail);

    const viewport = try renderProjectionViewportSource(
        alloc,
        &rebuilt_projection,
        &capability,
        80,
        12,
        selected.offset,
    );
    defer alloc.free(viewport);
    var lines = std.mem.splitScalar(u8, viewport, '\n');
    try std.testing.expect(std.mem.find(u8, lines.first(), "LINE 021") != null);
}

test "earlier 66k-line command does not starve later pinned command bookmark rows" {
    const alloc = std.testing.allocator;
    const styles = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "session", std.Io.File.Permissions.fromMode(0o700));
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();

    const cap1 = try command_replay_store.Capture.create(capture_alloc, 2, &capability);
    for (1..66_001) |idx| {
        const line = try capture_alloc.print("BIG1 {d:0>5}\n", .{idx});
        cap1.appendAccepted(capture_alloc, .stdout, line);
    }
    const replay1 = cap1.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const desc1 = switch (replay1) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
    defer capability.delete(.command_artifacts, desc1.handle) catch {};

    const cap2 = try command_replay_store.Capture.create(capture_alloc, 7, &capability);
    for (1..81) |idx| {
        const line = try capture_alloc.print("CMD2_LINE {d:0>3}\n", .{idx});
        cap2.appendAccepted(capture_alloc, .stdout, line);
    }
    const replay2 = cap2.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const desc2 = switch (replay2) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
    defer capability.delete(.command_artifacts, desc2.handle) catch {};

    const cmd2_suffix = "sh -c 'echo 1234567890123456789012345678901234567890123456789012345678'";
    const running_header = try alloc.print("● Running {s}\n", .{cmd2_suffix});
    defer alloc.free(running_header);
    const ran_header = try alloc.print("● Ran {s}\n", .{cmd2_suffix});
    defer alloc.free(ran_header);

    var outgoing_entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
    defer {
        for (outgoing_entries.items) |*entry| entry.deinit(alloc);
        outgoing_entries.deinit(alloc);
    }
    try outgoing_entries.append(alloc, .{ .raw_bytes = .{
        .id = 2,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, "● Ran big-cmd-1\n"),
        .class = .tool_status,
    } });
    try outgoing_entries.append(alloc, .{ .raw_bytes = .{
        .id = 7,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, running_header),
        .class = .tool_status,
    } });
    var live_block = command_output_runtime.CommandOutputBlock{
        .entry_id = 8,
        .total_lines = 40,
    };
    defer live_block.deinit(alloc);
    for (1..41) |idx| {
        const entry_id: u32 = @intCast(7 + idx);
        const text = try alloc.print("CMD2_LINE {d:0>3}\n", .{idx});
        defer alloc.free(text);
        try outgoing_entries.append(alloc, .{ .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = 0,
            .bytes = try alloc.print("    {s}", .{text}),
            .class = .command_output,
        } });
        try live_block.lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.dupe(u8, text),
            .record_ordinal = idx - 1,
            .entry_id = entry_id,
            .terminated = true,
        });
        try live_block.live_entry_ids.append(alloc, entry_id);
        try live_block.source_entry_ids.append(alloc, entry_id);
    }
    var outgoing_details = [_]ToolDetailRecord{
        .{
            .entry_id = 2,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay1),
            .outcome = .completed,
        },
        .{
            .entry_id = 7,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .command_output_entry_id = 8,
        },
    };
    defer for (&outgoing_details) |*d| d.deinit(alloc);
    const outgoing_blocks = [_]command_output_runtime.CommandOutputBlock{live_block};

    var outgoing_projection = try buildProjection(alloc, outgoing_entries.items, &outgoing_details, &outgoing_blocks, styles, 80, null);
    defer outgoing_projection.deinit(alloc);
    const outgoing_measurement = try measureProjectionForPageCache(alloc, &outgoing_projection, &capability, 80);

    var target_row: ?u32 = null;
    for (outgoing_measurement.item_rows) |item| {
        if (item.command_line) |cmd_line| {
            if (cmd_line.owner_entry_id == 7 and cmd_line.record_ordinal == 20) {
                target_row = item.row;
                break;
            }
        }
    }
    try std.testing.expect(target_row != null);

    const state = transcript_presentation.State{
        .depth = .full,
        .scroll_rows = target_row.?,
        .follow_tail = false,
    };
    const pinned = state.pin_reading_position(outgoing_measurement.item_rows);

    var rebuilt_entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
    defer {
        for (rebuilt_entries.items) |*entry| entry.deinit(alloc);
        rebuilt_entries.deinit(alloc);
    }
    try rebuilt_entries.append(alloc, .{ .raw_bytes = .{
        .id = 2,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, "● Ran big-cmd-1\n"),
        .class = .tool_status,
    } });
    try rebuilt_entries.append(alloc, .{ .raw_bytes = .{
        .id = 7,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, ran_header),
        .class = .tool_status,
    } });
    var rebuilt_details = [_]ToolDetailRecord{
        .{
            .entry_id = 2,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay1),
            .outcome = .completed,
        },
        .{
            .entry_id = 7,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay2),
            .outcome = .completed,
        },
    };
    defer for (&rebuilt_details) |*d| d.deinit(alloc);

    var rebuilt_projection = try buildProjection(alloc, rebuilt_entries.items, &rebuilt_details, &.{}, styles, 80, null);
    defer rebuilt_projection.deinit(alloc);
    const rebuilt_measurement = try measureProjectionForPageCache(alloc, &rebuilt_projection, &capability, 80);

    const selected = pinned.select_visual_offset(
        rebuilt_measurement.total_rows,
        12,
        rebuilt_measurement.item_rows,
    );
    const viewport = try renderProjectionViewportSource(
        alloc,
        &rebuilt_projection,
        &capability,
        80,
        12,
        selected.offset,
    );
    defer alloc.free(viewport);
    var lines = std.mem.splitScalar(u8, viewport, '\n');
    try std.testing.expect(std.mem.find(u8, lines.first(), "CMD2_LINE 021") != null);
}

test "full projection keeps reading line across command completion with inline detail result" {
    const alloc = std.testing.allocator;
    const styles = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    const command_suffix = "zsh -lc 'echo 1234567890123456789012345678901234567890123456789012345678'";
    const running_header = try alloc.print("● Running {s}\n", .{command_suffix});
    defer alloc.free(running_header);
    const ran_header = try alloc.print("● Ran {s}\n", .{command_suffix});
    defer alloc.free(ran_header);

    var outgoing_entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
    defer {
        for (outgoing_entries.items) |*entry| entry.deinit(alloc);
        outgoing_entries.deinit(alloc);
    }
    try outgoing_entries.append(alloc, .{ .raw_bytes = .{
        .id = 1,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, "Prompt\n"),
        .class = .unknown_raw,
    } });
    try outgoing_entries.append(alloc, .{ .raw_bytes = .{
        .id = 7,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, running_header),
        .class = .tool_status,
    } });
    var live_block = command_output_runtime.CommandOutputBlock{
        .entry_id = 8,
        .total_lines = 40,
    };
    defer live_block.deinit(alloc);
    var canonical_result: std.Io.Writer.Allocating = .init(alloc);
    defer canonical_result.deinit();
    try canonical_result.writer.writeAll("exit_code=0\n<stdout>\n");
    for (1..41) |idx| {
        const entry_id: u32 = @intCast(7 + idx);
        const text = try alloc.print("INLINE_LINE {d:0>3}\n", .{idx});
        defer alloc.free(text);
        try canonical_result.writer.writeAll(text);
        try outgoing_entries.append(alloc, .{ .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = 0,
            .bytes = try alloc.print("    {s}", .{text}),
            .class = .command_output,
        } });
        try live_block.lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.dupe(u8, text),
            .record_ordinal = idx - 1,
            .entry_id = entry_id,
            .terminated = true,
        });
        try live_block.live_entry_ids.append(alloc, entry_id);
        try live_block.source_entry_ids.append(alloc, entry_id);
    }
    try canonical_result.writer.writeAll("</stdout>\n");

    var outgoing_details = [_]ToolDetailRecord{.{
        .entry_id = 7,
        .tool_name = try alloc.dupe(u8, "shell"),
        .captured_command = true,
        .activity_kind = .command,
        .command_output_entry_id = 8,
    }};
    defer outgoing_details[0].deinit(alloc);
    const outgoing_blocks = [_]command_output_runtime.CommandOutputBlock{live_block};

    var outgoing_projection = try buildProjection(alloc, outgoing_entries.items, &outgoing_details, &outgoing_blocks, styles, 80, null);
    defer outgoing_projection.deinit(alloc);
    const outgoing_measurement = try measureProjection(alloc, &outgoing_projection, null, 80);

    var target_row: ?u32 = null;
    for (outgoing_measurement.item_rows) |item| {
        if (item.entry_id == 28) {
            target_row = item.row;
            break;
        }
    }
    try std.testing.expect(target_row != null);

    const pinned = (transcript_presentation.State{
        .depth = .full,
        .scroll_rows = target_row.?,
        .follow_tail = false,
    }).pin_reading_position(outgoing_measurement.item_rows);

    const rebuilt_entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = @constCast("Prompt\n"), .class = .unknown_raw } },
        .{ .raw_bytes = .{ .id = 7, .created_at_ms = 0, .bytes = ran_header, .class = .tool_status } },
    };

    // Case 1: canonical detail.result rendered via appendInlineCommandResult.
    {
        var rebuilt_details = [_]ToolDetailRecord{.{
            .entry_id = 7,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .result = try alloc.dupe(u8, canonical_result.written()),
            .outcome = .completed,
        }};
        defer rebuilt_details[0].deinit(alloc);
        var rebuilt_projection = try buildProjection(alloc, &rebuilt_entries, &rebuilt_details, &.{}, styles, 80, null);
        defer rebuilt_projection.deinit(alloc);
        const rebuilt_measurement = try measureProjectionForPageCache(alloc, &rebuilt_projection, null, 80);
        const selected = pinned.select_visual_offset(rebuilt_measurement.total_rows, 12, rebuilt_measurement.item_rows);
        const viewport = try renderProjectionViewportSource(alloc, &rebuilt_projection, null, 80, 12, selected.offset);
        defer alloc.free(viewport);
        var lines = std.mem.splitScalar(u8, viewport, '\n');
        try std.testing.expect(std.mem.find(u8, lines.first(), "INLINE_LINE 021") != null);
    }

    // Case 2: non-canonical detail.result falling back to visible retained block lines.
    {
        var trimmed_block = command_output_runtime.CommandOutputBlock{
            .entry_id = 8,
            .total_lines = 80,
            .tail_trimmed = false,
        };
        defer trimmed_block.deinit(alloc);
        for (1..41) |idx| {
            const text = try alloc.print("INLINE_LINE {d:0>3}\n", .{idx});
            try trimmed_block.lines.append(alloc, .{
                .stream = .stdout,
                .text = text,
                .record_ordinal = idx - 1,
                .terminated = true,
            });
        }
        var rebuilt_details = [_]ToolDetailRecord{.{
            .entry_id = 7,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .result = try alloc.dupe(u8, "NONCANONICAL_SUMMARY"),
            .command_output_entry_id = 8,
            .outcome = .completed,
        }};
        defer rebuilt_details[0].deinit(alloc);
        const rebuilt_blocks = [_]command_output_runtime.CommandOutputBlock{trimmed_block};
        var rebuilt_projection = try buildProjection(alloc, &rebuilt_entries, &rebuilt_details, &rebuilt_blocks, styles, 80, null);
        defer rebuilt_projection.deinit(alloc);
        const rebuilt_measurement = try measureProjectionForPageCache(alloc, &rebuilt_projection, null, 80);
        const selected = pinned.select_visual_offset(rebuilt_measurement.total_rows, 12, rebuilt_measurement.item_rows);
        const viewport = try renderProjectionViewportSource(alloc, &rebuilt_projection, null, 80, 12, selected.offset);
        defer alloc.free(viewport);
        var lines = std.mem.splitScalar(u8, viewport, '\n');
        try std.testing.expect(std.mem.find(u8, lines.first(), "INLINE_LINE 021") != null);
    }
}

test "full projection marks command line after deferred command gap" {
    const alloc = std.testing.allocator;
    const styles = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "session", std.Io.File.Permissions.fromMode(0o700));
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(capture_alloc, 7, &capability);
    for (1..21) |idx| {
        const line = try capture_alloc.print("GAP_LINE {d:0>3}\n", .{idx});
        capture.appendAccepted(capture_alloc, .stdout, line);
    }
    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
    defer capability.delete(.command_artifacts, descriptor.handle) catch {};

    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = @constCast("Prompt\n"), .class = .unknown_raw } },
        .{ .raw_bytes = .{ .id = 7, .created_at_ms = 0, .bytes = @constCast("● Ran shell\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 8, .created_at_ms = 0, .bytes = @constCast("    GAP_LINE 001\n"), .class = .command_output } },
        .{ .raw_bytes = .{ .id = 18, .created_at_ms = 0, .bytes = @constCast("    GAP_LINE 011\n"), .class = .command_output } },
    };
    var block = command_output_runtime.CommandOutputBlock{
        .entry_id = 8,
        .total_lines = 20,
        .retention_overflow = true,
    };
    defer block.deinit(alloc);
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "GAP_LINE 001\n"),
        .record_ordinal = 0,
        .entry_id = 8,
        .terminated = true,
    });
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "GAP_LINE 011\n"),
        .record_ordinal = 10,
        .entry_id = 18,
        .terminated = true,
    });
    try block.live_entry_ids.appendSlice(alloc, &.{ 8, 18 });
    try block.source_entry_ids.appendSlice(alloc, &.{ 8, 18 });

    var details = [_]ToolDetailRecord{.{
        .entry_id = 7,
        .tool_name = try alloc.dupe(u8, "shell"),
        .captured_command = true,
        .activity_kind = .command,
        .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay),
        .command_output_entry_id = 8,
        .outcome = .completed,
    }};
    defer details[0].deinit(alloc);
    const blocks = [_]command_output_runtime.CommandOutputBlock{block};

    var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
    defer projection.deinit(alloc);
    const measurement = try measureProjectionForPageCache(alloc, &projection, &capability, 80);

    const selected = (transcript_presentation.State{
        .depth = .full,
        .bookmark_entry_id = 18,
        .bookmark_command_line = .{ .owner_entry_id = 7, .record_ordinal = 10 },
        .bookmark_pending = true,
        .follow_tail = false,
    }).select_visual_offset(measurement.total_rows, 5, measurement.item_rows);

    const viewport = try renderProjectionViewportSource(alloc, &projection, &capability, 80, 5, selected.offset);
    defer alloc.free(viewport);
    var lines = std.mem.splitScalar(u8, viewport, '\n');
    try std.testing.expect(std.mem.find(u8, lines.first(), "GAP_LINE 011") != null);
}

test "projection source index skips invisible command lines when assigning command line bookmarks" {
    const alloc = std.testing.allocator;
    const styles = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 7, .created_at_ms = 0, .bytes = @constCast("● Running shell\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 8, .created_at_ms = 0, .bytes = @constCast("    VISIBLE_LINE\n"), .class = .command_output } },
    };
    var block = command_output_runtime.CommandOutputBlock{
        .entry_id = 8,
        .total_lines = 2,
    };
    defer block.deinit(alloc);
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.alloc(u8, 0),
        .record_ordinal = 0,
        .entry_id = 8,
        .visible = false,
    });
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "VISIBLE_LINE\n"),
        .record_ordinal = 1,
        .entry_id = 8,
        .visible = true,
        .terminated = true,
    });
    try block.live_entry_ids.append(alloc, 8);
    try block.source_entry_ids.append(alloc, 8);

    var details = [_]ToolDetailRecord{.{
        .entry_id = 7,
        .tool_name = try alloc.dupe(u8, "shell"),
        .captured_command = true,
        .activity_kind = .command,
        .command_output_entry_id = 8,
    }};
    defer details[0].deinit(alloc);
    const blocks = [_]command_output_runtime.CommandOutputBlock{block};

    var index = try ProjectionSourceIndex.build(alloc, &entries, &details, &blocks, null, null);
    defer index.deinit(alloc);
    try std.testing.expectEqual(
        @as(?transcript_presentation.CommandLineBookmark, .{ .owner_entry_id = 7, .record_ordinal = 1 }),
        index.commandLineForEntry(8),
    );

    var projection = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
    defer projection.deinit(alloc);
    const measurement = try measureProjection(alloc, &projection, null, 80);
    for (measurement.item_rows) |item| {
        if (item.command_line) |cmd_line| {
            try std.testing.expect(cmd_line.record_ordinal != 0);
        }
    }
}

test "full projection keeps reading line across command completion with >192 KiB merged replay" {
    const alloc = std.testing.allocator;
    const styles = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "session", std.Io.File.Permissions.fromMode(0o700));
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(capture_alloc, 7, &capability);
    var pad: [96]u8 = undefined;
    @memset(&pad, 'm');
    for (1..2501) |idx| {
        const line = try capture_alloc.print("MERGED {d:0>4} {s}\n", .{ idx, pad });
        capture.appendAccepted(capture_alloc, if (idx % 2 == 0) .stderr else .stdout, line);
    }
    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
    defer capability.delete(.command_artifacts, descriptor.handle) catch {};
    try std.testing.expect(descriptor.framed_bytes > command_projection_scratch_bytes);

    const cmd_suffix = "sh -c 'big_merged_command 12345678901234567890123456789012345678901234567890'";
    const running_header = try alloc.print("● Running {s}\n", .{cmd_suffix});
    defer alloc.free(running_header);
    const ran_header = try alloc.print("● Ran {s}\n", .{cmd_suffix});
    defer alloc.free(ran_header);

    var outgoing_entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
    defer {
        for (outgoing_entries.items) |*entry| entry.deinit(alloc);
        outgoing_entries.deinit(alloc);
    }
    try outgoing_entries.append(alloc, .{ .raw_bytes = .{
        .id = 7,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, running_header),
        .class = .tool_status,
    } });
    var live_block = command_output_runtime.CommandOutputBlock{
        .entry_id = 8,
        .total_lines = 40,
    };
    defer live_block.deinit(alloc);
    for (1..41) |idx| {
        const entry_id: u32 = @intCast(7 + idx);
        const text = try alloc.print("MERGED {d:0>4} {s}\n", .{ idx, pad });
        defer alloc.free(text);
        try outgoing_entries.append(alloc, .{ .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = 0,
            .bytes = try alloc.print("    {s}", .{text}),
            .class = .command_output,
        } });
        try live_block.lines.append(alloc, .{
            .stream = if (idx % 2 == 0) .stderr else .stdout,
            .text = try alloc.dupe(u8, text),
            .record_ordinal = idx - 1,
            .entry_id = entry_id,
            .terminated = true,
        });
        try live_block.live_entry_ids.append(alloc, entry_id);
        try live_block.source_entry_ids.append(alloc, entry_id);
    }
    var outgoing_details = [_]ToolDetailRecord{.{
        .entry_id = 7,
        .tool_name = try alloc.dupe(u8, "shell"),
        .captured_command = true,
        .activity_kind = .command,
        .command_output_entry_id = 8,
    }};
    defer outgoing_details[0].deinit(alloc);
    const outgoing_blocks = [_]command_output_runtime.CommandOutputBlock{live_block};

    var outgoing_projection = try buildProjection(alloc, outgoing_entries.items, &outgoing_details, &outgoing_blocks, styles, 160, null);
    defer outgoing_projection.deinit(alloc);
    const outgoing_measurement = try measureProjectionForPageCache(alloc, &outgoing_projection, &capability, 160);

    var target_row: ?u32 = null;
    for (outgoing_measurement.item_rows) |item| {
        if (item.entry_id == 28) {
            target_row = item.row;
            break;
        }
    }
    try std.testing.expect(target_row != null);

    const pinned = (transcript_presentation.State{
        .depth = .full,
        .scroll_rows = target_row.?,
        .follow_tail = false,
    }).pin_reading_position(outgoing_measurement.item_rows);

    const rebuilt_entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 7, .created_at_ms = 0, .bytes = ran_header, .class = .tool_status } },
    };
    var rebuilt_details = [_]ToolDetailRecord{.{
        .entry_id = 7,
        .tool_name = try alloc.dupe(u8, "shell"),
        .captured_command = true,
        .activity_kind = .command,
        .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay),
        .outcome = .completed,
    }};
    defer rebuilt_details[0].deinit(alloc);

    var rebuilt_projection = try buildProjection(alloc, &rebuilt_entries, &rebuilt_details, &.{}, styles, 160, null);
    defer rebuilt_projection.deinit(alloc);
    const rebuilt_measurement = try measureProjectionForPageCacheWithBookmark(
        alloc,
        &rebuilt_projection,
        &capability,
        160,
        pinned.bookmark_command_line,
    );

    const selected = pinned.select_visual_offset(rebuilt_measurement.total_rows, 12, rebuilt_measurement.item_rows);
    const viewport = try renderProjectionViewportSource(alloc, &rebuilt_projection, &capability, 160, 12, selected.offset);
    defer alloc.free(viewport);
    var lines = std.mem.splitScalar(u8, viewport, '\n');
    try std.testing.expect(std.mem.find(u8, lines.first(), "MERGED 0021") != null);
}

test "full projection keeps wrapped command line intra-row across consolidation" {
    const alloc = std.testing.allocator;
    const styles = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "session", std.Io.File.Permissions.fromMode(0o700));
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(capture_alloc, 7, &capability);
    for (1..41) |idx| {
        const line = try capture_alloc.print("WRAP_HEAD_{d:0>3}_012345678901234567890123456789_WRAP_TAIL_{d:0>3}\n", .{ idx, idx });
        capture.appendAccepted(capture_alloc, .stdout, line);
    }
    const replay = capture.retain(capture_alloc) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
    defer capability.delete(.command_artifacts, descriptor.handle) catch {};

    const cmd_suffix = "sh -c 'wrap_test 1234567890123456789012345678901234567890'";
    const running_header = try alloc.print("● Running {s}\n", .{cmd_suffix});
    defer alloc.free(running_header);
    const ran_header = try alloc.print("● Ran {s}\n", .{cmd_suffix});
    defer alloc.free(ran_header);

    var outgoing_entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
    defer {
        for (outgoing_entries.items) |*entry| entry.deinit(alloc);
        outgoing_entries.deinit(alloc);
    }
    try outgoing_entries.append(alloc, .{ .raw_bytes = .{
        .id = 7,
        .created_at_ms = 0,
        .bytes = try alloc.dupe(u8, running_header),
        .class = .tool_status,
    } });
    var live_block = command_output_runtime.CommandOutputBlock{
        .entry_id = 8,
        .total_lines = 20,
    };
    defer live_block.deinit(alloc);
    for (1..21) |idx| {
        const entry_id: u32 = @intCast(7 + idx);
        const text = try alloc.print("WRAP_HEAD_{d:0>3}_012345678901234567890123456789_WRAP_TAIL_{d:0>3}\n", .{ idx, idx });
        defer alloc.free(text);
        try outgoing_entries.append(alloc, .{ .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = 0,
            .bytes = try alloc.print("    {s}", .{text}),
            .class = .command_output,
        } });
        try live_block.lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.dupe(u8, text),
            .record_ordinal = idx - 1,
            .entry_id = entry_id,
            .terminated = true,
        });
        try live_block.live_entry_ids.append(alloc, entry_id);
        try live_block.source_entry_ids.append(alloc, entry_id);
    }
    var outgoing_details = [_]ToolDetailRecord{.{
        .entry_id = 7,
        .tool_name = try alloc.dupe(u8, "shell"),
        .captured_command = true,
        .activity_kind = .command,
        .command_output_entry_id = 8,
    }};
    defer outgoing_details[0].deinit(alloc);
    const outgoing_blocks = [_]command_output_runtime.CommandOutputBlock{live_block};

    var outgoing_projection = try buildProjection(alloc, outgoing_entries.items, &outgoing_details, &outgoing_blocks, styles, 40, null);
    defer outgoing_projection.deinit(alloc);
    const outgoing_measurement = try measureProjection(alloc, &outgoing_projection, null, 40);

    var target_row: ?u32 = null;
    for (outgoing_measurement.item_rows) |item| {
        if (item.entry_id == 18) {
            target_row = item.row + 1; // second wrapped visual row of record 10 (WRAP_TAIL_011)
            break;
        }
    }
    try std.testing.expect(target_row != null);

    const pinned = (transcript_presentation.State{
        .depth = .full,
        .scroll_rows = target_row.?,
        .follow_tail = false,
    }).pin_reading_position(outgoing_measurement.item_rows);
    try std.testing.expectEqual(@as(u32, 1), pinned.bookmark_intra_row);

    const rebuilt_entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 7, .created_at_ms = 0, .bytes = ran_header, .class = .tool_status } },
    };
    var rebuilt_details = [_]ToolDetailRecord{.{
        .entry_id = 7,
        .tool_name = try alloc.dupe(u8, "shell"),
        .captured_command = true,
        .activity_kind = .command,
        .command_output_replay = try types.dupeCommandOutputReplay(alloc, replay),
        .outcome = .completed,
    }};
    defer rebuilt_details[0].deinit(alloc);

    var rebuilt_projection = try buildProjection(alloc, &rebuilt_entries, &rebuilt_details, &.{}, styles, 40, null);
    defer rebuilt_projection.deinit(alloc);
    const rebuilt_measurement = try measureProjectionForPageCacheWithBookmark(
        alloc,
        &rebuilt_projection,
        &capability,
        40,
        pinned.bookmark_command_line,
    );

    const selected = pinned.select_visual_offset(rebuilt_measurement.total_rows, 10, rebuilt_measurement.item_rows);
    try std.testing.expectEqual(@as(u32, 1), selected.state.bookmark_intra_row);
    const viewport = try renderProjectionViewportSource(alloc, &rebuilt_projection, &capability, 40, 10, selected.offset);
    defer alloc.free(viewport);
    var lines = std.mem.splitScalar(u8, viewport, '\n');
    try std.testing.expect(std.mem.find(u8, lines.first(), "WRAP_TAIL_011") != null);
}

test "full projection caps command line bookmarks and prioritizes pinned owner" {
    const alloc = std.testing.allocator;
    const styles = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "session", std.Io.File.Permissions.fromMode(0o700));
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();

    // Case 1: four earlier 17k-line commands (> 65,536 combined) cannot starve a later pinned command.
    var earlier_replays: [4]types.CommandOutputReplay = undefined;
    for (0..4) |cmd_idx| {
        const cap = try command_replay_store.Capture.create(capture_alloc, @intCast(cmd_idx + 1), &capability);
        for (1..17_001) |line_idx| {
            const line = try capture_alloc.print("E{d}_{d:0>5}\n", .{ cmd_idx, line_idx });
            cap.appendAccepted(capture_alloc, .stdout, line);
        }
        earlier_replays[cmd_idx] = cap.retain(capture_alloc) orelse return error.TestExpectedReplay;
    }
    defer for (earlier_replays) |r| switch (r) {
        // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
        .available => |v| capability.delete(.command_artifacts, v.handle) catch {},
        .unavailable => {},
    };

    const tail_cap = try command_replay_store.Capture.create(capture_alloc, 50, &capability);
    for (1..41) |line_idx| {
        const line = try capture_alloc.print("PINNED_CMD5 {d:0>3}\n", .{line_idx});
        tail_cap.appendAccepted(capture_alloc, .stdout, line);
    }
    const tail_replay = tail_cap.retain(capture_alloc) orelse return error.TestExpectedReplay;
    defer switch (tail_replay) {
        // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
        .available => |v| capability.delete(.command_artifacts, v.handle) catch {},
        .unavailable => {},
    };

    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = @constCast("● Ran c1\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .created_at_ms = 0, .bytes = @constCast("● Ran c2\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .created_at_ms = 0, .bytes = @constCast("● Ran c3\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .created_at_ms = 0, .bytes = @constCast("● Ran c4\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 50, .created_at_ms = 0, .bytes = @constCast("● Ran c5\n"), .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = try alloc.dupe(u8, "shell"), .captured_command = true, .activity_kind = .command, .command_output_replay = try types.dupeCommandOutputReplay(alloc, earlier_replays[0]), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = try alloc.dupe(u8, "shell"), .captured_command = true, .activity_kind = .command, .command_output_replay = try types.dupeCommandOutputReplay(alloc, earlier_replays[1]), .outcome = .completed },
        .{ .entry_id = 3, .tool_name = try alloc.dupe(u8, "shell"), .captured_command = true, .activity_kind = .command, .command_output_replay = try types.dupeCommandOutputReplay(alloc, earlier_replays[2]), .outcome = .completed },
        .{ .entry_id = 4, .tool_name = try alloc.dupe(u8, "shell"), .captured_command = true, .activity_kind = .command, .command_output_replay = try types.dupeCommandOutputReplay(alloc, earlier_replays[3]), .outcome = .completed },
        .{ .entry_id = 50, .tool_name = try alloc.dupe(u8, "shell"), .captured_command = true, .activity_kind = .command, .command_output_replay = try types.dupeCommandOutputReplay(alloc, tail_replay), .outcome = .completed },
    };
    defer for (&details) |*d| d.deinit(alloc);

    var projection = try buildProjection(alloc, &entries, &details, &.{}, styles, 80, null);
    defer projection.deinit(alloc);
    const bookmark = transcript_presentation.CommandLineBookmark{
        .owner_entry_id = 50,
        .record_ordinal = 20,
    };
    const measurement = try measureProjectionForPageCacheWithBookmark(alloc, &projection, &capability, 80, bookmark);
    try std.testing.expect(measurement.item_rows.len <= ProjectionRowWalker.max_measured_command_line_rows + entries.len);

    const selected = (transcript_presentation.State{
        .depth = .full,
        .bookmark_entry_id = 50,
        .bookmark_command_line = bookmark,
        .bookmark_pending = true,
        .follow_tail = false,
    }).select_visual_offset(measurement.total_rows, 10, measurement.item_rows);
    const viewport = try renderProjectionViewportSource(alloc, &projection, &capability, 80, 10, selected.offset);
    defer alloc.free(viewport);
    var lines = std.mem.splitScalar(u8, viewport, '\n');
    try std.testing.expect(std.mem.find(u8, lines.first(), "PINNED_CMD5 021") != null);

    // Case 2: a single >65,536-line pinned command still respects the cap and preserves its target ordinal past the cap.
    const big_cap = try command_replay_store.Capture.create(capture_alloc, 60, &capability);
    for (1..66_001) |line_idx| {
        const line = try capture_alloc.print("SINGLE_BIG {d:0>5}\n", .{line_idx});
        big_cap.appendAccepted(capture_alloc, .stdout, line);
    }
    const big_replay = big_cap.retain(capture_alloc) orelse return error.TestExpectedReplay;
    defer switch (big_replay) {
        // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
        .available => |v| capability.delete(.command_artifacts, v.handle) catch {},
        .unavailable => {},
    };
    const big_entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 60, .created_at_ms = 0, .bytes = @constCast("● Ran big\n"), .class = .tool_status } },
    };
    var big_details = [_]ToolDetailRecord{.{
        .entry_id = 60,
        .tool_name = try alloc.dupe(u8, "shell"),
        .captured_command = true,
        .activity_kind = .command,
        .command_output_replay = try types.dupeCommandOutputReplay(alloc, big_replay),
        .outcome = .completed,
    }};
    defer big_details[0].deinit(alloc);

    var big_projection = try buildProjection(alloc, &big_entries, &big_details, &.{}, styles, 80, null);
    defer big_projection.deinit(alloc);
    const high_bookmark = transcript_presentation.CommandLineBookmark{
        .owner_entry_id = 60,
        .record_ordinal = 65_800,
    };
    const big_measurement = try measureProjectionForPageCacheWithBookmark(alloc, &big_projection, &capability, 80, high_bookmark);
    try std.testing.expect(big_measurement.item_rows.len <= ProjectionRowWalker.max_measured_command_line_rows + big_entries.len);

    const big_selected = (transcript_presentation.State{
        .depth = .full,
        .bookmark_entry_id = 60,
        .bookmark_command_line = high_bookmark,
        .bookmark_pending = true,
        .follow_tail = false,
    }).select_visual_offset(big_measurement.total_rows, 10, big_measurement.item_rows);
    const big_viewport = try renderProjectionViewportSource(alloc, &big_projection, &capability, 80, 10, big_selected.offset);
    defer alloc.free(big_viewport);
    var big_lines = std.mem.splitScalar(u8, big_viewport, '\n');
    try std.testing.expect(std.mem.find(u8, big_lines.first(), "SINGLE_BIG 65801") != null);
}

test "viewport selector keeps pinned command line past row cap and refreshes plain measurement cache" {
    const alloc = std.testing.allocator;
    const styles = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "session", std.Io.File.Permissions.fromMode(0o700));
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();

    const makeReplay = struct {
        fn build(
            cap_alloc: Allocator,
            cap: *session_child_store.SessionChildCapability,
            seed: u32,
            line_count: usize,
            prefix: []const u8,
        ) !types.CommandOutputReplay {
            const capture = try command_replay_store.Capture.create(cap_alloc, seed, cap);
            for (1..line_count + 1) |idx| {
                const line = try cap_alloc.print("{s} {d:0>6}\n", .{ prefix, idx });
                capture.appendAccepted(cap_alloc, .stdout, line);
            }
            return capture.retain(cap_alloc) orelse error.TestExpectedReplay;
        }
    }.build;

    const r1 = try makeReplay(capture_alloc, &capability, 301, 20_000, "C1");
    defer switch (r1) {
        // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
        .available => |v| capability.delete(.command_artifacts, v.handle) catch {},
        .unavailable => {},
    };
    const r2 = try makeReplay(capture_alloc, &capability, 302, 20_000, "C2");
    defer switch (r2) {
        // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
        .available => |v| capability.delete(.command_artifacts, v.handle) catch {},
        .unavailable => {},
    };
    const r3 = try makeReplay(capture_alloc, &capability, 303, 20_000, "C3");
    defer switch (r3) {
        // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
        .available => |v| capability.delete(.command_artifacts, v.handle) catch {},
        .unavailable => {},
    };

    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 301, .created_at_ms = 0, .bytes = @constCast("● Ran c1\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 302, .created_at_ms = 0, .bytes = @constCast("● Ran c2\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 303, .created_at_ms = 0, .bytes = @constCast("● Ran c3\n"), .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        .{
            .entry_id = 301,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .command_output_replay = try types.dupeCommandOutputReplay(alloc, r1),
            .outcome = .completed,
        },
        .{
            .entry_id = 302,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .command_output_replay = try types.dupeCommandOutputReplay(alloc, r2),
            .outcome = .completed,
        },
        .{
            .entry_id = 303,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .command_output_replay = try types.dupeCommandOutputReplay(alloc, r3),
            .outcome = .completed,
        },
    };
    defer for (&details) |*d| d.deinit(alloc);

    var projection = try buildProjection(alloc, &entries, &details, &.{}, styles, 80, null);
    defer projection.deinit(alloc);

    // Pre-measuring without command-line bookmarks at the same width must not starve the selector path.
    _ = try measureProjection(alloc, &projection, &capability, 80);

    const Selector = struct {
        fn selectOffset(context: *anyopaque, measurement: ProjectionMeasurement, visible_rows: u16) u32 {
            const bookmark: *const transcript_presentation.CommandLineBookmark = @ptrCast(@alignCast(context));
            return (transcript_presentation.State{
                .depth = .full,
                .bookmark_entry_id = bookmark.owner_entry_id,
                .bookmark_command_line = bookmark.*,
                .bookmark_pending = true,
                .follow_tail = false,
            }).select_visual_offset(measurement.total_rows, visible_rows, measurement.item_rows).offset;
        }
    };
    var bookmark = transcript_presentation.CommandLineBookmark{
        .owner_entry_id = 303,
        .record_ordinal = 10,
    };
    const viewport = try renderProjectionViewportSourceWithSelector(alloc, &projection, &capability, 80, 10, .{
        .context = &bookmark,
        .select_offset = Selector.selectOffset,
        .priority_bookmark = bookmark,
    });
    defer alloc.free(viewport);
    var lines = std.mem.splitScalar(u8, viewport, '\n');
    try std.testing.expect(std.mem.find(u8, lines.first(), "C3 000011") != null);
}

test "full projection shows none of a fetch's arguments that do not parse, as ACP shows them, and other calls' as written" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { tool_name: []const u8, arguments_json: []const u8, row: []const u8 }{
        .{ .tool_name = "web_fetch", .arguments_json = "{\"url\":\"https://user:pw@host:tok_test_C1/x\"", .row = "arguments: \"[redacted URL]\"" },
        .{ .tool_name = "web_fetch", .arguments_json = "{\"url\":\"http://user:tok_test_C2@example.com/p\",", .row = "arguments: \"[redacted URL]\"" },
        .{ .tool_name = "web_fetch", .arguments_json = "[\"https://user:tok_test_C3@example.com/p\"]", .row = "arguments: \"[redacted URL]\"" },
        .{ .tool_name = "read_file", .arguments_json = "{\"path\":\"a.txt\"", .row = "arguments: {\"path\":\"a.txt\"" },
    };
    const styles: transcript_blocks.Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };
    for (cases) |case| {
        const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
            .id = 1,
            .bytes = @constCast("⊘ Failed [redacted URL]\n"),
            .class = .tool_status,
        } }};
        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, case.tool_name),
            .activity_kind = .read,
            .arguments_json = try alloc.dupe(u8, case.arguments_json),
            .outcome = .failed,
        }};
        defer details[0].deinit(alloc);
        var projection = try buildProjection(alloc, &entries, &details, &.{}, styles, 120, null);
        defer projection.deinit(alloc);
        const painted = try paintProjectionRowsForTest(alloc, &projection, 120);
        defer alloc.free(painted);
        errdefer std.debug.print("{s}:\n{s}\n", .{ case.tool_name, painted });
        try std.testing.expect(std.mem.find(u8, painted, "tok_test_") == null);
        try std.testing.expect(std.mem.find(u8, painted, case.row) != null);
    }
}

test "full projection shows a fetch's url that is not a string, its own or a toolbox run's, as [redacted URL]" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { tool_name: []const u8, arguments_json: []const u8, row: []const u8 }{
        .{ .tool_name = "web_fetch", .arguments_json = "{\"url\":[\"https://user:pw@host:tok_test_NONSTR1/x\"]}", .row = "url: [redacted URL]" },
        .{ .tool_name = "web_fetch", .arguments_json = "{\"url\":{\"u\":\"https://user:tok_test_NONSTR2@host/x\"}}", .row = "url: [redacted URL]" },
        .{ .tool_name = "toolbox", .arguments_json = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":[\"https://user:pw@host:tok_test_NONSTR3/x\"]}}", .row = "arguments: {\"url\":\"[redacted URL]\"}" },
        .{ .tool_name = "toolbox", .arguments_json = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":{\"u\":\"https://user:tok_test_NONSTR4@host/x\"}}}", .row = "arguments: {\"url\":\"[redacted URL]\"}" },
    };
    const styles: transcript_blocks.Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };
    for (cases) |case| {
        // Core's status names no URL for a `url` that is not a string
        // (`tool_dispatch.presentationLabelValue`).
        const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
            .id = 1,
            .bytes = @constCast("⊘ Failed web_fetch\n"),
            .class = .tool_status,
        } }};
        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, case.tool_name),
            .activity_kind = .read,
            .arguments_json = try alloc.dupe(u8, case.arguments_json),
            .outcome = .failed,
        }};
        defer details[0].deinit(alloc);
        var projection = try buildProjection(alloc, &entries, &details, &.{}, styles, 120, null);
        defer projection.deinit(alloc);
        const painted = try paintProjectionRowsForTest(alloc, &projection, 120);
        defer alloc.free(painted);
        errdefer std.debug.print("{s}:\n{s}\n", .{ case.arguments_json, painted });
        try std.testing.expect(std.mem.find(u8, painted, "tok_test_") == null);
        try std.testing.expect(std.mem.find(u8, painted, case.row) != null);
    }
}

test "full projection hides a url nested in a fetch's arguments, its own or a toolbox run's, as ACP does" {
    const alloc = std.testing.allocator;
    const top = "\"url\":\"https://example.com\"";
    // The `\u0074` and `\u0075` escapes are JSON for `t` and `u`, so the
    // parsed value holds the plain marker.
    const cases = [_]struct { tool_name: []const u8, arguments_json: []const u8, row: []const u8 }{
        .{ .tool_name = "web_fetch", .arguments_json = "{" ++ top ++ ",\"extra\":{\"url\":[\"https://user:pw@host:tok_test_X1/x\"]}}", .row = "extra: {\"url\":\"[redacted URL]\"}" },
        .{ .tool_name = "web_fetch", .arguments_json = "{" ++ top ++ ",\"extra\":{\"url\":[\"https://\\u0075ser:pw@host:\\u0074ok_test_X2/x\"]}}", .row = "extra: {\"url\":\"[redacted URL]\"}" },
        .{ .tool_name = "web_fetch", .arguments_json = "{" ++ top ++ ",\"extra\":{\"url\":\"https://user:pw@host:tok_test_X3/x\"}}", .row = "extra: {\"url\":\"[redacted URL]\"}" },
        .{ .tool_name = "web_fetch", .arguments_json = "{" ++ top ++ ",\"extra\":[{\"a\":{\"url\":{\"u\":\"https://user:pw@host:tok_test_X4/x\"}}}]}", .row = "extra: [{\"a\":{\"url\":\"[redacted URL]\"}}]" },
        // A nested URL that a reader reads keeps all but its secret.
        .{ .tool_name = "web_fetch", .arguments_json = "{" ++ top ++ ",\"extra\":{\"url\":\"https://example.com/p?token=tok_test_X5&b=1\"}}", .row = "extra: {\"url\":\"https://example.com/p?token=[redacted]&b=1\"}" },
        .{ .tool_name = "toolbox", .arguments_json = "{\"run\":\"web_fetch\",\"arguments\":{" ++ top ++ ",\"extra\":{\"url\":[\"https://user:pw@host:tok_test_X6/x\"]}}}", .row = "arguments: {" ++ top ++ ",\"extra\":{\"url\":\"[redacted URL]\"}}" },
        .{ .tool_name = "toolbox", .arguments_json = "{\"run\":\"web_fetch\",\"arguments\":{" ++ top ++ ",\"extra\":{\"url\":[\"https://\\u0075ser:pw@host:\\u0074ok_test_X7/x\"]}}}", .row = "arguments: {" ++ top ++ ",\"extra\":{\"url\":\"[redacted URL]\"}}" },
        // Arguments the model wrote as JSON text.
        .{ .tool_name = "toolbox", .arguments_json = "{\"run\":\"web_fetch\",\"arguments\":\"{\\\"url\\\":\\\"https://example.com\\\",\\\"extra\\\":{\\\"url\\\":[\\\"https://\\\\u0075ser:pw@host:\\\\u0074ok_test_X8/x\\\"]}}\"}", .row = "arguments: {" ++ top ++ ",\"extra\":{\"url\":\"[redacted URL]\"}}" },
    };
    const styles: transcript_blocks.Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };
    var failed_cases: usize = 0;
    for (cases) |case| {
        const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
            .id = 1,
            .bytes = @constCast("⊘ Denied https://example.com\n"),
            .class = .tool_status,
        } }};
        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, case.tool_name),
            .activity_kind = .read,
            .arguments_json = try alloc.dupe(u8, case.arguments_json),
            .outcome = .denied,
        }};
        defer details[0].deinit(alloc);
        var projection = try buildProjection(alloc, &entries, &details, &.{}, styles, 160, null);
        defer projection.deinit(alloc);
        const painted = try paintProjectionRowsForTest(alloc, &projection, 160);
        defer alloc.free(painted);
        const hidden = std.mem.find(u8, painted, "tok_test_") == null and std.mem.find(u8, painted, "user:pw") == null;
        if (hidden and std.mem.find(u8, painted, case.row) != null) continue;
        failed_cases += 1;
        std.debug.print("case {s} {s} shows:\n{s}\n", .{ case.tool_name, case.arguments_json, painted });
    }
    try std.testing.expectEqual(@as(usize, 0), failed_cases);
}

test "full projection shows a url nested in another tool's arguments as written" {
    const alloc = std.testing.allocator;
    const styles: transcript_blocks.Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .bytes = @constCast("⊘ Failed a.txt\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "read_file"),
        .activity_kind = .read,
        .arguments_json = try alloc.dupe(u8, "{\"path\":\"a.txt\",\"extra\":{\"url\":[\"https://example.com/x\"]}}"),
        .outcome = .failed,
    }};
    defer details[0].deinit(alloc);
    var projection = try buildProjection(alloc, &entries, &details, &.{}, styles, 120, null);
    defer projection.deinit(alloc);
    const painted = try paintProjectionRowsForTest(alloc, &projection, 120);
    defer alloc.free(painted);
    errdefer std.debug.print("{s}\n", .{painted});
    try std.testing.expect(std.mem.find(u8, painted, "extra: {\"url\":[\"https://example.com/x\"]}") != null);
}

/// The rows Ctrl+O shows for one failed call of `tool_name` with `arguments_json`.
fn paintFailedCallArgumentsForTest(alloc: Allocator, tool_name: []const u8, arguments_json: []const u8) ![]u8 {
    const styles: transcript_blocks.Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };
    const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
        .id = 1,
        .bytes = @constCast("⊘ Failed a.txt\n"),
        .class = .tool_status,
    } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, tool_name),
        .activity_kind = .read,
        .arguments_json = try alloc.dupe(u8, arguments_json),
        .outcome = .failed,
    }};
    defer details[0].deinit(alloc);
    var projection = try buildProjection(alloc, &entries, &details, &.{}, styles, 120, null);
    defer projection.deinit(alloc);
    return paintProjectionRowsForTest(alloc, &projection, 120);
}

inline fn nestedObjectsForTest(comptime levels: usize) []const u8 {
    return comptime text_utils.repeat("{\"a\":", levels) ++ "1" ++ text_utils.repeat("}", levels);
}

inline fn nestedSpacedArraysForTest(comptime levels: usize) []const u8 {
    return comptime text_utils.repeat("[ ", levels) ++ "1" ++ text_utils.repeat(" ]", levels);
}

// A row wraps at the space after its key, so these look for the key and the
// value apart. The text holds `"a":` and never `a:`, which only the parsed
// form's row for key `a` shows.
test "full projection shows a call's arguments nested past the stringify limit as text, not a crash" {
    const alloc = std.testing.allocator;
    const past = json_depth.stringify_max_depth + 1;
    const cases = [_]struct { tool_name: []const u8, arguments_json: []const u8, text: []const u8, parsed: []const u8 }{
        .{ .tool_name = "read_file", .arguments_json = nestedObjectsForTest(300), .text = "{\"a\":{\"a\":{\"a\":", .parsed = "a:" },
        .{ .tool_name = "read_file", .arguments_json = nestedObjectsForTest(past), .text = "{\"a\":{\"a\":{\"a\":", .parsed = "a:" },
        .{ .tool_name = "read_file", .arguments_json = nestedSpacedArraysForTest(past), .text = "[ [ [ [", .parsed = "[[[[" },
        .{ .tool_name = "toolbox", .arguments_json = "{\"run\":\"read_file\",\"arguments\":" ++ nestedObjectsForTest(300) ++ "}", .text = "{\"run\":\"read_file\",\"arguments\":{\"a\":{\"a\":", .parsed = "a:" },
    };
    for (cases) |case| {
        const painted = try paintFailedCallArgumentsForTest(alloc, case.tool_name, case.arguments_json);
        defer alloc.free(painted);
        errdefer std.debug.print("{s} {d} bytes:\n{s}\n", .{ case.tool_name, case.arguments_json.len, painted });
        try std.testing.expect(std.mem.find(u8, painted, "arguments:") != null);
        try std.testing.expect(std.mem.find(u8, painted, case.text) != null);
        try std.testing.expect(std.mem.find(u8, painted, case.parsed) == null);
    }
}

test "full projection shows a call's arguments nested exactly to the stringify limit parsed" {
    const alloc = std.testing.allocator;
    const limit = json_depth.stringify_max_depth;
    const object = try paintFailedCallArgumentsForTest(alloc, "read_file", nestedObjectsForTest(limit));
    defer alloc.free(object);
    errdefer std.debug.print("{s}\n", .{object});
    try std.testing.expect(std.mem.find(u8, object, "a:") != null);
    try std.testing.expect(std.mem.find(u8, object, "{\"a\":{\"a\":{\"a\":") != null);
    try std.testing.expect(std.mem.find(u8, object, "arguments:") == null);

    // A value that is not an object shows whole, written back compact.
    const array = try paintFailedCallArgumentsForTest(alloc, "read_file", nestedSpacedArraysForTest(limit));
    defer alloc.free(array);
    errdefer std.debug.print("{s}\n", .{array});
    try std.testing.expect(std.mem.find(u8, array, "arguments:") != null);
    try std.testing.expect(std.mem.find(u8, array, "[[[[") != null);
    try std.testing.expect(std.mem.find(u8, array, "[ [") == null);
}

test "full projection hides the credentials of a toolbox run of web_fetch that toolbox refuses, pads, or nests, as ACP does" {
    const alloc = std.testing.allocator;
    const http_url = "http://alice:hunter2@example.com/a";
    const https_url = "https://alice:hunter2@example.com/p?token=tok_secret_99";
    const runs = [_][]const u8{
        // `note` is a field toolbox refuses, so the run is not carried.
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"" ++ http_url ++ "\"},\"note\":1}",
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"" ++ https_url ++ "\"},\"note\":1}",
        "{\"run\":\"web_fetch\",\"arguments\":\"{\\\"url\\\":\\\"" ++ http_url ++ "\\\"}\",\"note\":1}",
        "{\"run\":\"web_fetch\",\"arguments\":[\"" ++ http_url ++ "\"]}",
        "{\"run\":\"web_fetch\",\"url\":\"" ++ http_url ++ "\"}",
        "{\"run\":\"web_fetch\",\"extra\":{\"url\":\"" ++ https_url ++ "\"}}",
        // Carried, with the spaces toolbox keeps in the run's name.
        "{\"run\":\" web_fetch \",\"arguments\":{\"url\":\"" ++ http_url ++ "\"}}",
        "{\"run\":\"toolbox\",\"arguments\":{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"" ++ http_url ++ "\"}}}",
        "{\"run\":\"toolbox\",\"arguments\":{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"" ++ https_url ++ "\"}},\"note\":1}",
    };
    var failed_cases: usize = 0;
    for (runs) |arguments_json| {
        const painted = try paintFailedCallArgumentsForTest(alloc, "toolbox", arguments_json);
        defer alloc.free(painted);
        const hidden = std.mem.find(u8, painted, "hunter2") == null and std.mem.find(u8, painted, "tok_secret_99") == null;
        const shows_url = std.mem.find(u8, painted, "example.com") != null or std.mem.find(u8, painted, "[redacted URL]") != null;
        if (hidden and shows_url) continue;
        failed_cases += 1;
        std.debug.print("toolbox {s} shows:\n{s}\n", .{ arguments_json, painted });
    }
    try std.testing.expectEqual(@as(usize, 0), failed_cases);
}

test "full projection shows none of a toolbox call's arguments that no reader can tell a run in, as ACP does" {
    const alloc = std.testing.allocator;
    const past = json_depth.stringify_max_depth + 4;
    const deep = text_utils.repeat("{\"a\":", past) ++ "\"https:\\/\\/u:tok_test_D1@example.com\"" ++ text_utils.repeat("}", past);
    const runs = [_][]const u8{
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https:\\/\\/alice:tok_test_C1@example.com\\/a\"}",
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://tok_test_C2@example.com/a\"}",
        "[\"https://tok_test_C3@example.com/a\"]",
        deep,
        "{\"run\":\"toolbox\",\"arguments\":\"{\\\"run\\\":\\\"web_fetch\\\",\\\"arguments\\\":{\\\"url\\\":\\\"https://user:pw@host:tok_test_C4/x\\\"}\"}",
    };
    var failed_cases: usize = 0;
    for (runs) |arguments_json| {
        const painted = try paintFailedCallArgumentsForTest(alloc, "toolbox", arguments_json);
        defer alloc.free(painted);
        if (std.mem.find(u8, painted, "tok_test_") == null and std.mem.find(u8, painted, "[redacted URL]") != null) continue;
        failed_cases += 1;
        std.debug.print("toolbox {s} shows:\n{s}\n", .{ arguments_json, painted });
    }
    try std.testing.expectEqual(@as(usize, 0), failed_cases);
}

test "full projection shows a fetch's URL, its own or a toolbox run's, without a credential's value" {
    const alloc = std.testing.allocator;
    const url = "https://example.com/p?a&token=tok_test_123&b=1#x&y";
    const shown = "https://example.com/p?a&token=[redacted]&b=1#x&y";
    const cases = [_]struct { tool_name: []const u8, arguments_json: []const u8, row: ?[]const u8 }{
        // The heading names the URL, so it gets no row of its own.
        .{ .tool_name = "web_fetch", .arguments_json = "{\"url\":\"" ++ url ++ "\"}", .row = null },
        .{ .tool_name = "toolbox", .arguments_json = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"" ++ url ++ "\"}}", .row = "arguments: {\"url\":\"" ++ shown ++ "\"}" },
    };
    const styles: transcript_blocks.Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };
    for (cases) |case| {
        // Core's status names the URL without the token
        // (`tool_presentation.statusLabelValue`); the record keeps the
        // call's own arguments.
        const entries = [_]transcript_blocks.TranscriptEntry{.{ .raw_bytes = .{
            .id = 1,
            .bytes = @constCast("⊘ Denied " ++ shown ++ "\n"),
            .class = .tool_status,
        } }};
        var details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, case.tool_name),
            .activity_kind = .read,
            .arguments_json = try alloc.dupe(u8, case.arguments_json),
            .outcome = .denied,
        }};
        defer details[0].deinit(alloc);
        var projection = try buildProjection(alloc, &entries, &details, &.{}, styles, 120, null);
        defer projection.deinit(alloc);
        const painted = try paintProjectionRowsForTest(alloc, &projection, 120);
        defer alloc.free(painted);
        errdefer std.debug.print("{s}:\n{s}\n", .{ case.tool_name, painted });
        try std.testing.expect(std.mem.find(u8, painted, "tok_test_123") == null);
        try std.testing.expect(std.mem.find(u8, painted, "Denied " ++ shown) != null);
        if (case.row) |row| try std.testing.expect(std.mem.find(u8, painted, row) != null);
        try std.testing.expect(std.mem.find(u8, painted, "url: ") == null);
        // The record still holds the call's own arguments.
        try std.testing.expect(std.mem.find(u8, details[0].arguments_json.?, url) != null);
    }
}

test "full projection attributes parallel shell outputs and exit codes to each call in call order" {
    const alloc = std.testing.allocator;
    const styles: transcript_blocks.Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    const live_entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 10, .created_at_ms = 0, .bytes = @constCast("● Ran echo OUT-ZERO\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 11, .created_at_ms = 0, .bytes = @constCast("● Exited 1 echo OUT-ONE; exit 1\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 12, .created_at_ms = 0, .bytes = @constCast("● Exited 2 echo OUT-TWO; exit 2\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 13, .created_at_ms = 0, .bytes = @constCast("│ OUT-ZERO\n"), .class = .command_output } },
        .{ .raw_bytes = .{ .id = 14, .created_at_ms = 0, .bytes = @constCast("│ OUT-ONE\n"), .class = .command_output } },
        .{ .raw_bytes = .{ .id = 15, .created_at_ms = 0, .bytes = @constCast("│ OUT-TWO\n"), .class = .command_output } },
    };
    const resumed_entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 10, .created_at_ms = 0, .bytes = @constCast("● Ran echo OUT-ZERO\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 13, .created_at_ms = 0, .bytes = @constCast("│ OUT-ZERO\n"), .class = .command_output } },
        .{ .raw_bytes = .{ .id = 11, .created_at_ms = 0, .bytes = @constCast("● Exited 1 echo OUT-ONE; exit 1\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 14, .created_at_ms = 0, .bytes = @constCast("│ OUT-ONE\n"), .class = .command_output } },
        .{ .raw_bytes = .{ .id = 12, .created_at_ms = 0, .bytes = @constCast("● Exited 2 echo OUT-TWO; exit 2\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 15, .created_at_ms = 0, .bytes = @constCast("│ OUT-TWO\n"), .class = .command_output } },
    };

    var blocks = [_]command_output_runtime.CommandOutputBlock{
        .{ .entry_id = 13, .lifecycle_id = .{ .turn_id = 7, .step_id = 1, .call_id = try alloc.dupe(u8, "call-0") } },
        .{ .entry_id = 14, .lifecycle_id = .{ .turn_id = 7, .step_id = 1, .call_id = try alloc.dupe(u8, "call-1") } },
        .{ .entry_id = 15, .lifecycle_id = .{ .turn_id = 7, .step_id = 1, .call_id = try alloc.dupe(u8, "call-2") } },
    };
    defer for (&blocks) |*block| block.deinit(alloc);
    try blocks[0].live_entry_ids.append(alloc, 13);
    try blocks[0].lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "OUT-ZERO"), .record_ordinal = 0, .entry_id = 13, .terminated = true });
    blocks[0].total_lines = 1;
    try blocks[1].live_entry_ids.append(alloc, 14);
    try blocks[1].lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "OUT-ONE"), .record_ordinal = 0, .entry_id = 14, .terminated = true });
    blocks[1].total_lines = 1;
    try blocks[2].live_entry_ids.append(alloc, 15);
    try blocks[2].lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "OUT-TWO"), .record_ordinal = 0, .entry_id = 15, .terminated = true });
    blocks[2].total_lines = 1;

    var details = [_]ToolDetailRecord{
        .{
            .entry_id = 10,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 7, .step_id = 1, .call_id = try alloc.dupe(u8, "call-0") },
            .command_output_entry_id = 13,
            .outcome = .completed,
        },
        .{
            .entry_id = 11,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 7, .step_id = 1, .call_id = try alloc.dupe(u8, "call-1") },
            .command_output_entry_id = 14,
            .command_process_presentation = .{ .exit_code = 1 },
            .outcome = .failed,
        },
        .{
            .entry_id = 12,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 7, .step_id = 1, .call_id = try alloc.dupe(u8, "call-2") },
            .command_output_entry_id = 15,
            .command_process_presentation = .{ .exit_code = 2 },
            .outcome = .failed,
        },
    };
    defer for (&details) |*detail| detail.deinit(alloc);

    var live_proj = try buildProjection(alloc, &live_entries, &details, &blocks, styles, 80, null);
    defer live_proj.deinit(alloc);
    const live_out = try paintProjectionRowsForTest(alloc, &live_proj, 80);
    defer alloc.free(live_out);

    var resumed_proj = try buildProjection(alloc, &resumed_entries, &details, &blocks, styles, 80, null);
    defer resumed_proj.deinit(alloc);
    const resumed_out = try paintProjectionRowsForTest(alloc, &resumed_proj, 80);
    defer alloc.free(resumed_out);

    errdefer std.debug.print("LIVE:\n{s}\nRESUMED:\n{s}\n", .{ live_out, resumed_out });
    const h0 = std.mem.find(u8, live_out, "● Ran echo OUT-ZERO") orelse return error.TestExpectedHeader0;
    const o0 = std.mem.find(u8, live_out, "    OUT-ZERO") orelse return error.TestExpectedOut0;
    const h1 = std.mem.find(u8, live_out, "● Exited 1 echo OUT-ONE; exit 1") orelse return error.TestExpectedHeader1;
    const o1 = std.mem.find(u8, live_out, "    OUT-ONE") orelse return error.TestExpectedOut1;
    const e1 = std.mem.find(u8, live_out, "    exit code 1") orelse return error.TestExpectedExit1;
    const h2 = std.mem.find(u8, live_out, "● Exited 2 echo OUT-TWO; exit 2") orelse return error.TestExpectedHeader2;
    const o2 = std.mem.find(u8, live_out, "    OUT-TWO") orelse return error.TestExpectedOut2;
    const e2 = std.mem.find(u8, live_out, "    exit code 2") orelse return error.TestExpectedExit2;
    try std.testing.expect(h0 < o0 and o0 < h1);
    try std.testing.expect(h1 < o1 and o1 < e1 and e1 < h2);
    try std.testing.expect(h2 < o2 and o2 < e2);
    try std.testing.expectEqualStrings(resumed_out, live_out);
}

test "full projection attributes live edit diffs to their own file header and preserves following call arguments" {
    const alloc = std.testing.allocator;
    const styles: transcript_blocks.Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const preview_a = try diff_mod.wrapWithMarkers(alloc, 201, "  │ 1 - old a\n  │ 1 + new a\n");
    defer alloc.free(preview_a);
    const preview_b = try diff_mod.wrapWithMarkers(alloc, 202, "  │ 1 - old b\n  │ 1 + new b\n");
    defer alloc.free(preview_b);

    const Resolver = struct {
        const full_a = "  │ 1 - old a\n  │ 1 + FULL_DIFF_A\n";
        const full_b = "  │ 1 - old b\n  │ 1 + FULL_DIFF_B\n";

        fn fullForMarker(_: *anyopaque, id: u32) ?[]const u8 {
            return switch (id) {
                201 => full_a,
                202 => full_b,
                else => null,
            };
        }

        fn hasFullForLifecycle(_: *anyopaque, lifecycle_id: types.ToolLifecycleId) bool {
            return lifecycle_id.turn_id == 9 and lifecycle_id.step_id == 1 and
                (std.mem.eql(u8, lifecycle_id.call_id, "edit-a") or
                    std.mem.eql(u8, lifecycle_id.call_id, "edit-b"));
        }

        fn lifecycleForMarker(_: *anyopaque, id: u32) ?types.ToolLifecycleId {
            return switch (id) {
                201 => .{ .turn_id = 9, .step_id = 1, .call_id = "edit-a" },
                202 => .{ .turn_id = 9, .step_id = 1, .call_id = "edit-b" },
                else => null,
            };
        }
    };
    var resolver_ctx: u8 = 0;
    const resolver: FullDiffResolver = .{
        .context = &resolver_ctx,
        .full_for_marker = Resolver.fullForMarker,
        .has_full_for_lifecycle = Resolver.hasFullForLifecycle,
        .lifecycle_for_marker = Resolver.lifecycleForMarker,
    };

    // (b1) edit a.txt then edit b.txt
    {
        const live_entries = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = @constCast("● Edited a.txt +1 / -1\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .created_at_ms = 0, .bytes = @constCast("● Edited b.txt +1 / -1\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .created_at_ms = 0, .bytes = preview_a, .class = .diff_block } },
            .{ .raw_bytes = .{ .id = 4, .created_at_ms = 0, .bytes = preview_b, .class = .diff_block } },
        };
        const resumed_entries = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = @constCast("● Edited a.txt +1 / -1\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .created_at_ms = 0, .bytes = preview_a, .class = .diff_block } },
            .{ .raw_bytes = .{ .id = 2, .created_at_ms = 0, .bytes = @constCast("● Edited b.txt +1 / -1\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 4, .created_at_ms = 0, .bytes = preview_b, .class = .diff_block } },
        };
        var details = [_]ToolDetailRecord{
            .{
                .entry_id = 1,
                .tool_name = try alloc.dupe(u8, "edit_file"),
                .arguments_json = try alloc.dupe(u8, "{\"path\":\"a.txt\",\"old_string\":\"old a\",\"new_string\":\"new a\"}"),
                .lifecycle_id = .{ .turn_id = 9, .step_id = 1, .call_id = try alloc.dupe(u8, "edit-a") },
                .outcome = .completed,
            },
            .{
                .entry_id = 2,
                .tool_name = try alloc.dupe(u8, "edit_file"),
                .arguments_json = try alloc.dupe(u8, "{\"path\":\"b.txt\",\"old_string\":\"old b\",\"new_string\":\"new b\"}"),
                .lifecycle_id = .{ .turn_id = 9, .step_id = 1, .call_id = try alloc.dupe(u8, "edit-b") },
                .outcome = .completed,
            },
        };
        defer for (&details) |*detail| detail.deinit(alloc);

        var live_proj = try buildProjectionWithResolver(alloc, &live_entries, &details, &.{}, styles, 80, null, resolver);
        defer live_proj.deinit(alloc);
        const live_meas = try measureProjection(alloc, &live_proj, null, 80);
        const live_out = try renderProjectionViewportSource(alloc, &live_proj, null, 80, @intCast(live_meas.total_rows), 0);
        defer alloc.free(live_out);

        var resumed_proj = try buildProjectionWithResolver(alloc, &resumed_entries, &details, &.{}, styles, 80, null, resolver);
        defer resumed_proj.deinit(alloc);
        const resumed_meas = try measureProjection(alloc, &resumed_proj, null, 80);
        const resumed_out = try renderProjectionViewportSource(alloc, &resumed_proj, null, 80, @intCast(resumed_meas.total_rows), 0);
        defer alloc.free(resumed_out);

        errdefer std.debug.print("EDIT+EDIT LIVE:\n{s}\nRESUMED:\n{s}\n", .{ live_out, resumed_out });
        const ha = std.mem.find(u8, live_out, "● Edited a.txt") orelse return error.TestExpectedHeaderA;
        const da = std.mem.find(u8, live_out, "FULL_DIFF_A") orelse return error.TestExpectedDiffA;
        const hb = std.mem.find(u8, live_out, "● Edited b.txt") orelse return error.TestExpectedHeaderB;
        const db = std.mem.find(u8, live_out, "FULL_DIFF_B") orelse return error.TestExpectedDiffB;
        try std.testing.expect(ha < da and da < hb and hb < db);
        try std.testing.expectEqualStrings(resumed_out, live_out);
    }

    // (b2) edit a.txt then read b.txt (with arguments on b.txt that must not be suppressed)
    {
        const live_entries = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = @constCast("● Edited a.txt +1 / -1\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .created_at_ms = 0, .bytes = @constCast("● Read b.txt\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .created_at_ms = 0, .bytes = preview_a, .class = .diff_block } },
        };
        const resumed_entries = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = @constCast("● Edited a.txt +1 / -1\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .created_at_ms = 0, .bytes = preview_a, .class = .diff_block } },
            .{ .raw_bytes = .{ .id = 2, .created_at_ms = 0, .bytes = @constCast("● Read b.txt\n"), .class = .tool_status } },
        };
        var details = [_]ToolDetailRecord{
            .{
                .entry_id = 1,
                .tool_name = try alloc.dupe(u8, "edit_file"),
                .arguments_json = try alloc.dupe(u8, "{\"path\":\"a.txt\",\"old_string\":\"old a\",\"new_string\":\"new a\"}"),
                .lifecycle_id = .{ .turn_id = 9, .step_id = 1, .call_id = try alloc.dupe(u8, "edit-a") },
                .outcome = .completed,
            },
            .{
                .entry_id = 2,
                .tool_name = try alloc.dupe(u8, "read_file"),
                .arguments_json = try alloc.dupe(u8, "{\"path\":\"b.txt\",\"start_line\":2,\"line_count\":5}"),
                .result = try alloc.dupe(u8, "<path>b.txt</path>\n<content>\n2\tb two\n</content>"),
                .lifecycle_id = .{ .turn_id = 9, .step_id = 1, .call_id = try alloc.dupe(u8, "read-b") },
                .outcome = .completed,
            },
        };
        defer for (&details) |*detail| detail.deinit(alloc);

        var live_proj = try buildProjectionWithResolver(alloc, &live_entries, &details, &.{}, styles, 80, null, resolver);
        defer live_proj.deinit(alloc);
        const live_meas = try measureProjection(alloc, &live_proj, null, 80);
        const live_out = try renderProjectionViewportSource(alloc, &live_proj, null, 80, @intCast(live_meas.total_rows), 0);
        defer alloc.free(live_out);

        var resumed_proj = try buildProjectionWithResolver(alloc, &resumed_entries, &details, &.{}, styles, 80, null, resolver);
        defer resumed_proj.deinit(alloc);
        const resumed_meas = try measureProjection(alloc, &resumed_proj, null, 80);
        const resumed_out = try renderProjectionViewportSource(alloc, &resumed_proj, null, 80, @intCast(resumed_meas.total_rows), 0);
        defer alloc.free(resumed_out);

        errdefer std.debug.print("EDIT+READ LIVE:\n{s}\nRESUMED:\n{s}\n", .{ live_out, resumed_out });
        const ha = std.mem.find(u8, live_out, "● Edited a.txt") orelse return error.TestExpectedHeaderA;
        const da = std.mem.find(u8, live_out, "FULL_DIFF_A") orelse return error.TestExpectedDiffA;
        const hb = std.mem.find(u8, live_out, "● Read b.txt") orelse return error.TestExpectedHeaderB;
        const arg_b = std.mem.find(u8, live_out, "start_line: 2") orelse return error.TestExpectedReadBArg;
        const res_b = std.mem.find(u8, live_out, "b two") orelse return error.TestExpectedReadBBody;
        try std.testing.expect(ha < da and da < hb and hb < arg_b and arg_b < res_b);
        try std.testing.expectEqualStrings(resumed_out, live_out);
    }
}

test "full projection attributes interleaved parallel shells, cancelled calls, and mixed edits in call order" {
    const alloc = std.testing.allocator;
    const styles: transcript_blocks.Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const preview_edit = try diff_mod.wrapWithMarkers(alloc, 301, "  │ 1 - before\n  │ 1 + after\n");
    defer alloc.free(preview_edit);

    const Resolver = struct {
        const full_edit = "  │ 1 - before\n  │ 1 + FULL_MIXED_DIFF\n";

        fn fullForMarker(_: *anyopaque, id: u32) ?[]const u8 {
            return if (id == 301) full_edit else null;
        }

        fn hasFullForLifecycle(_: *anyopaque, lifecycle_id: types.ToolLifecycleId) bool {
            return lifecycle_id.turn_id == 12 and lifecycle_id.step_id == 2 and
                std.mem.eql(u8, lifecycle_id.call_id, "mixed-edit");
        }

        fn lifecycleForMarker(_: *anyopaque, id: u32) ?types.ToolLifecycleId {
            return if (id == 301) .{ .turn_id = 12, .step_id = 2, .call_id = "mixed-edit" } else null;
        }
    };
    var resolver_ctx: u8 = 0;
    const resolver: FullDiffResolver = .{
        .context = &resolver_ctx,
        .full_for_marker = Resolver.fullForMarker,
        .has_full_for_lifecycle = Resolver.hasFullForLifecycle,
        .lifecycle_for_marker = Resolver.lifecycleForMarker,
    };

    // Live order: all 4 status rows precede interleaved command output and trailing diff block.
    const live_entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .created_at_ms = 0, .bytes = @constCast("● Ran cmd-one\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .created_at_ms = 0, .bytes = @constCast("● Edited notes.txt +1 / -1\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .created_at_ms = 0, .bytes = @constCast("● Cancelled cmd-cancelled\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .created_at_ms = 0, .bytes = @constCast("● Exited 3 cmd-two\n"), .class = .tool_status } },
        // Interleaved: cmd-two line 0, cmd-one line 0, cmd-cancelled partial, cmd-one line 1, diff, cmd-two line 1.
        .{ .raw_bytes = .{ .id = 5, .created_at_ms = 0, .bytes = @constCast("│ TWO_A\n"), .class = .command_output } },
        .{ .raw_bytes = .{ .id = 6, .created_at_ms = 0, .bytes = @constCast("│ ONE_A\n"), .class = .command_output } },
        .{ .raw_bytes = .{ .id = 7, .created_at_ms = 0, .bytes = @constCast("│ CANCEL_PARTIAL\n"), .class = .command_output } },
        .{ .raw_bytes = .{ .id = 8, .created_at_ms = 0, .bytes = @constCast("│ ONE_B\n"), .class = .command_output } },
        .{ .raw_bytes = .{ .id = 9, .created_at_ms = 0, .bytes = preview_edit, .class = .diff_block } },
        .{ .raw_bytes = .{ .id = 10, .created_at_ms = 0, .bytes = @constCast("│ TWO_B\n"), .class = .command_output } },
    };

    var blocks = [_]command_output_runtime.CommandOutputBlock{
        .{ .entry_id = 6, .lifecycle_id = .{ .turn_id = 12, .step_id = 2, .call_id = try alloc.dupe(u8, "cmd-1") } },
        .{ .entry_id = 7, .lifecycle_id = .{ .turn_id = 12, .step_id = 2, .call_id = try alloc.dupe(u8, "cmd-cancel") } },
        .{ .entry_id = 5, .lifecycle_id = .{ .turn_id = 12, .step_id = 2, .call_id = try alloc.dupe(u8, "cmd-2") } },
    };
    defer for (&blocks) |*block| block.deinit(alloc);
    try blocks[0].live_entry_ids.appendSlice(alloc, &.{ 6, 8 });
    try blocks[0].lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "ONE_A"), .record_ordinal = 0, .entry_id = 6, .terminated = true });
    try blocks[0].lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "ONE_B"), .record_ordinal = 1, .entry_id = 8, .terminated = true });
    blocks[0].total_lines = 2;

    try blocks[1].live_entry_ids.append(alloc, 7);
    try blocks[1].lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "CANCEL_PARTIAL"), .record_ordinal = 0, .entry_id = 7, .terminated = true });
    blocks[1].total_lines = 1;

    try blocks[2].live_entry_ids.appendSlice(alloc, &.{ 5, 10 });
    try blocks[2].lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "TWO_A"), .record_ordinal = 0, .entry_id = 5, .terminated = true });
    try blocks[2].lines.append(alloc, .{ .stream = .stderr, .text = try alloc.dupe(u8, "TWO_B"), .record_ordinal = 1, .entry_id = 10, .terminated = true });
    blocks[2].total_lines = 2;

    var details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 12, .step_id = 2, .call_id = try alloc.dupe(u8, "cmd-1") },
            .command_output_entry_id = 6,
            .outcome = .completed,
        },
        .{
            .entry_id = 2,
            .tool_name = try alloc.dupe(u8, "edit_file"),
            .arguments_json = try alloc.dupe(u8, "{\"path\":\"notes.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}"),
            .lifecycle_id = .{ .turn_id = 12, .step_id = 2, .call_id = try alloc.dupe(u8, "mixed-edit") },
            .outcome = .completed,
        },
        .{
            .entry_id = 3,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 12, .step_id = 2, .call_id = try alloc.dupe(u8, "cmd-cancel") },
            .command_output_entry_id = 7,
            .outcome = .cancelled,
        },
        .{
            .entry_id = 4,
            .tool_name = try alloc.dupe(u8, "shell"),
            .captured_command = true,
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 12, .step_id = 2, .call_id = try alloc.dupe(u8, "cmd-2") },
            .command_output_entry_id = 5,
            .command_process_presentation = .{ .exit_code = 3 },
            .outcome = .failed,
        },
    };
    defer for (&details) |*detail| detail.deinit(alloc);

    var proj = try buildProjectionWithResolver(alloc, &live_entries, &details, &blocks, styles, 80, null, resolver);
    defer proj.deinit(alloc);
    const out = try paintProjectionRowsForTest(alloc, &proj, 80);
    defer alloc.free(out);
    errdefer std.debug.print("MIXED:\n{s}\n", .{out});

    const h1 = std.mem.find(u8, out, "● Ran cmd-one") orelse return error.TestExpectedH1;
    const o1a = std.mem.find(u8, out, "ONE_A") orelse return error.TestExpectedO1A;
    const o1b = std.mem.find(u8, out, "ONE_B") orelse return error.TestExpectedO1B;
    const he = std.mem.find(u8, out, "● Edited notes.txt") orelse return error.TestExpectedHE;
    const de = std.mem.find(u8, out, "FULL_MIXED_DIFF") orelse return error.TestExpectedDE;
    const hc = std.mem.find(u8, out, "● Cancelled cmd-cancelled") orelse return error.TestExpectedHC;
    const oc = std.mem.find(u8, out, "CANCEL_PARTIAL") orelse return error.TestExpectedOC;
    const h2 = std.mem.find(u8, out, "● Exited 3 cmd-two") orelse return error.TestExpectedH2;
    const o2a = std.mem.find(u8, out, "TWO_A") orelse return error.TestExpectedO2A;
    const o2b = std.mem.find(u8, out, "TWO_B") orelse return error.TestExpectedO2B;
    const e2 = std.mem.find(u8, out, "exit code 3") orelse return error.TestExpectedE2;
    try std.testing.expect(h1 < o1a and o1a < o1b and o1b < he);
    try std.testing.expect(he < de and de < hc);
    try std.testing.expect(hc < oc and oc < h2);
    try std.testing.expect(h2 < o2a and o2a < o2b and o2b < e2);
}

test "Ctrl+O unknown tool call orders by step_order instead of late notebook entry position" {
    const alloc = std.testing.allocator;
    const styles = transcript_blocks.Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    // Case 1: u1 (ord 0), u3 (ord 2), u4 (ord 3) had provisional rows created
    // first, followed by u3's command output and late prose, and then u2
    // (unknown tool, ord 1) appended last when the step ran.
    {
        var entries = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = @constCast("● Couldn't run shell\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = @constCast("● Exited 1 echo VALID-1; exit 1\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = @constCast("● Exited 3 echo VALID-2; exit 3\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 4, .bytes = @constCast("VALID-1\n"), .class = .command_output } },
            .{ .raw_bytes = .{ .id = 5, .bytes = @constCast("FINAL_PROSE\n"), .class = .unknown_raw } },
            .{ .raw_bytes = .{ .id = 6, .bytes = @constCast("● Couldn't run no_such_tool\n"), .class = .tool_status } },
        };
        var block = command_output_runtime.CommandOutputBlock{
            .lifecycle_id = .{ .turn_id = 1, .step_id = 1, .call_id = try alloc.dupe(u8, "u3") },
            .entry_id = 4,
        };
        defer block.deinit(alloc);
        try block.live_entry_ids.append(alloc, 4);
        try block.lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "VALID-1"), .record_ordinal = 0, .entry_id = 4, .terminated = true });
        block.total_lines = 1;
        const blocks = [_]command_output_runtime.CommandOutputBlock{block};

        var details = [_]ToolDetailRecord{
            .{
                .entry_id = 1,
                .tool_name = try alloc.dupe(u8, "shell"),
                .outcome = .failed,
                .step_order = .{ .step_id = 1, .ordinal = 0 },
            },
            .{
                .entry_id = 2,
                .tool_name = try alloc.dupe(u8, "shell"),
                .captured_command = true,
                .activity_kind = .command,
                .lifecycle_id = .{ .turn_id = 1, .step_id = 1, .call_id = try alloc.dupe(u8, "u3") },
                .command_output_entry_id = 4,
                .command_process_presentation = .{ .exit_code = 1 },
                .outcome = .failed,
                .step_order = .{ .step_id = 1, .ordinal = 2 },
            },
            .{
                .entry_id = 3,
                .tool_name = try alloc.dupe(u8, "shell"),
                .outcome = .failed,
                .step_order = .{ .step_id = 1, .ordinal = 3 },
            },
            .{
                .entry_id = 6,
                .tool_name = try alloc.dupe(u8, "no_such_tool"),
                .outcome = .failed,
                .result = try alloc.dupe(u8, "Unsupported tool: no_such_tool"),
                .step_order = .{ .step_id = 1, .ordinal = 1 },
            },
        };
        defer for (&details) |*d| d.deinit(alloc);

        var proj = try buildProjection(alloc, &entries, &details, &blocks, styles, 80, null);
        defer proj.deinit(alloc);
        const out = try paintProjectionRowsForTest(alloc, &proj, 80);
        defer alloc.free(out);
        errdefer std.debug.print("CTRL+O ORDER:\n{s}\n", .{out});

        const h1 = std.mem.find(u8, out, "● Couldn't run shell") orelse return error.TestExpectedH1;
        const h2 = std.mem.find(u8, out, "● Couldn't run no_such_tool") orelse return error.TestExpectedH2;
        const h2_err = std.mem.find(u8, out, "Unsupported tool: no_such_tool") orelse return error.TestExpectedH2Err;
        const h3 = std.mem.find(u8, out, "● Exited 1 echo VALID-1; exit 1") orelse return error.TestExpectedH3;
        const h3_out = std.mem.find(u8, out, "VALID-1") orelse return error.TestExpectedH3Out;
        const h3_exit = std.mem.find(u8, out, "exit code 1") orelse return error.TestExpectedH3Exit;
        const h4 = std.mem.find(u8, out, "● Exited 3 echo VALID-2; exit 3") orelse return error.TestExpectedH4;
        const prose = std.mem.find(u8, out, "FINAL_PROSE") orelse return error.TestExpectedProse;
        try std.testing.expect(h1 < h2 and h2 < h2_err and h2_err < h3);
        try std.testing.expect(h3 < h3_out and h3_out < h3_exit and h3_exit < h4);
        try std.testing.expect(h4 < prose);
    }

    // Case 2: Two interleaved unknown tools (ordinals 0 and 2) appended after provisional calls (ordinals 1 and 3).
    {
        var entries = [_]transcript_blocks.TranscriptEntry{
            .{ .raw_bytes = .{ .id = 10, .bytes = @constCast("● Ran first_known\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 11, .bytes = @constCast("● Ran second_known\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 12, .bytes = @constCast("● Couldn't run unk_zero\n"), .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 13, .bytes = @constCast("● Couldn't run unk_two\n"), .class = .tool_status } },
        };
        var details = [_]ToolDetailRecord{
            .{ .entry_id = 10, .tool_name = try alloc.dupe(u8, "shell"), .outcome = .completed, .step_order = .{ .step_id = 2, .ordinal = 1 } },
            .{ .entry_id = 11, .tool_name = try alloc.dupe(u8, "shell"), .outcome = .completed, .step_order = .{ .step_id = 2, .ordinal = 3 } },
            .{ .entry_id = 12, .tool_name = try alloc.dupe(u8, "unk_zero"), .outcome = .failed, .step_order = .{ .step_id = 2, .ordinal = 0 } },
            .{ .entry_id = 13, .tool_name = try alloc.dupe(u8, "unk_two"), .outcome = .failed, .step_order = .{ .step_id = 2, .ordinal = 2 } },
        };
        defer for (&details) |*d| d.deinit(alloc);

        var proj = try buildProjection(alloc, &entries, &details, &.{}, styles, 80, null);
        defer proj.deinit(alloc);
        const out = try paintProjectionRowsForTest(alloc, &proj, 80);
        defer alloc.free(out);
        errdefer std.debug.print("INTERLEAVED:\n{s}\n", .{out});

        const p0 = std.mem.find(u8, out, "● Couldn't run unk_zero") orelse return error.TestExpectedP0;
        const p1 = std.mem.find(u8, out, "● Ran first_known") orelse return error.TestExpectedP1;
        const p2 = std.mem.find(u8, out, "● Couldn't run unk_two") orelse return error.TestExpectedP2;
        const p3 = std.mem.find(u8, out, "● Ran second_known") orelse return error.TestExpectedP3;
        try std.testing.expect(p0 < p1 and p1 < p2 and p2 < p3);
    }
}
