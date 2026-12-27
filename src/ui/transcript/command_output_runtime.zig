// Host contract:
// - fields: command_output_blocks, folded_command_blocks,
//   command_output_display, command_output_render,
//   entries, transcript, transcript_band_dirty, replaceable_last_line,
//   replaceable_start, footer_viewport, viewport_top_row, cursor_row,
//   cursor_col, layout
// - methods: assertCanMutateTranscript, appendRawBytesEntryClassified,
//   attachCommandOutputEntryForLifecycle,
//   writeRecordedCommandOutputChunkAtomic,
//   flushRecordedCommandOutputSummaryAtomic,
//   rebuildTranscriptCacheFromEntries,
//   rebuildTranscriptCacheAfterStructuredRewrite,
//   recomputeCursorFromTranscript, pruneOrphanedCommandState,
//   pruneOrphanedCommandStateAndReport

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const display_width = @import("../../core/shared/display_width.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const sort_utils = @import("../../core/shared/sort_utils.zig");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const command_output_content = @import("../../core/tooling/command_output_content.zig");
const render_engine = @import("../render_engine.zig");
const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const derived = @import("derived/derived.zig");
const replaceable_line = @import("replaceable_line.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const transcript_blocks = render_engine.transcript_blocks;

const Styles = transcript_blocks.Styles;

fn requestTranscriptPaint(shell: anytype, entry_id: ?u32) void {
    const Runtime = @TypeOf(shell.*);
    if (entry_id) |dirty_entry_id| {
        if (comptime @hasDecl(Runtime, "markTranscriptCommandOutputDirtyFrom")) {
            shell.markTranscriptCommandOutputDirtyFrom(dirty_entry_id);
            return;
        }
    }
    if (comptime @hasDecl(Runtime, "markTranscriptCommandOutputDirty")) {
        shell.markTranscriptCommandOutputDirty();
    } else if (comptime @hasDecl(Runtime, "markTranscriptContentDirty")) {
        shell.markTranscriptContentDirty();
    } else if (comptime @hasDecl(Runtime, "markTranscriptDirty")) {
        shell.markTranscriptDirty();
    } else {
        shell.transcript_band_dirty = true;
    }
}

/// The entry that stands for the block: the first one it shows a line on.
pub fn commandBlockEntryId(block: CommandOutputBlock) ?u32 {
    var ids: ShownEntryIds = .{ .block = &block };
    return ids.next();
}

pub fn openCommandOutputDirtyEntryId(shell: anytype) ?u32 {
    const index = shell.notebook.command_output_display.open_command_block orelse return null;
    if (index >= shell.notebook.command_output_blocks.items.len) return null;
    return commandBlockEntryId(shell.notebook.command_output_blocks.items[index]);
}

pub fn commandOutputDirtyEntryIdForLifecycle(
    shell: anytype,
    lifecycle_id: ?types.ToolLifecycleId,
) ?u32 {
    const index = commandOutputBlockIndexForLifecycle(shell, lifecycle_id) orelse
        return null;
    return commandBlockEntryId(shell.notebook.command_output_blocks.items[index]);
}

pub const CommandOutputLine = struct {
    stream: command_output_content.Stream,
    text: []u8,
    record_ordinal: usize = 0,
    entry_id: ?u32 = null,
    terminated: bool = false,
    visible: bool = true,
};

pub const CommandOutputPrunedRange = struct {
    anchor_entry_id: u32,
    start_record: usize,
    end_record: usize,
};

const command_output_line_descriptor_bytes = @sizeOf(CommandOutputLine);
const command_output_entry_descriptor_bytes = @sizeOf(transcript_blocks.TranscriptEntry);
const command_output_source_id_descriptor_bytes = @sizeOf(u32);
const command_output_pruned_range_descriptor_bytes = @sizeOf(CommandOutputPrunedRange);

pub const OverrideRelevance = enum {
    /// Not computed since the block's shown entries last changed.
    unknown,
    /// No shown entry can produce a non-command-output override.
    none,
    /// At least one shown entry may produce an override.
    some,
};

/// Whether the block's ordered id lists have been checked for ascending order.
const IdOrder = enum { unknown, ordered, unordered };

pub const CommandOutputBlock = struct {
    entry_id: ?u32 = null,
    lifecycle_id: ?types.ToolLifecycleId = null,
    total_lines: usize = 0,
    retained_text_bytes: usize = 0,
    lines: std.ArrayList(CommandOutputLine) = .empty,
    decoders: [2]command_output_content.Decoder = .{ .{}, .{} },
    open_line_indices: [2]?usize = .{ null, null },
    overflow_open_records: [2]bool = .{ false, false },
    overflow_record_visible: [2]bool = .{ false, false },
    retention_overflow: bool = false,
    tail_trimmed: bool = false,
    /// First retained record whose text became incomplete at the structured
    /// cap. Records before this index are stable for active Ctrl-O projection.
    overflow_line_index: ?usize = null,
    pruned_ranges: std.ArrayList(CommandOutputPrunedRange) = .empty,
    live_entry_ids: std.ArrayList(u32) = .empty,
    source_entry_ids: std.ArrayList(u32) = .empty,
    /// Whether the block changed after the last sync of its entries, so the
    /// next sync must render it (`noteBlock`, `syncCommandOutputBlockEntriesAt`).
    entries_stale: bool = false,
    /// Cached whether any shown entry can produce a non-command-output override.
    override_relevance: OverrideRelevance = .unknown,
    /// Cached order proof for the block's id lists (`commandBlockOwnsEntry`).
    entry_id_order: IdOrder = .unknown,

    pub fn deinit(self: *CommandOutputBlock, alloc: Allocator) void {
        if (self.lifecycle_id) |id| alloc.free(@constCast(id.call_id));
        for (self.lines.items) |line| alloc.free(line.text);
        self.lines.deinit(alloc);
        self.pruned_ranges.deinit(alloc);
        self.live_entry_ids.deinit(alloc);
        self.source_entry_ids.deinit(alloc);
    }

    pub fn canReconstructEntries(self: CommandOutputBlock) bool {
        return !self.tail_trimmed and
            self.pruned_ranges.items.len == 0 and
            self.lines.items.len >= self.live_entry_ids.items.len and
            self.lines.items.len >= self.source_entry_ids.items.len;
    }
};

pub const FoldedCommandBlock = struct {
    summary_transcript_index: usize = 0,
    summary_entry_id: ?u32 = null,
    lines: std.ArrayList(CommandOutputLine) = .empty,

    pub fn deinit(self: *FoldedCommandBlock, alloc: Allocator) void {
        for (self.lines.items) |line| alloc.free(line.text);
        self.lines.deinit(alloc);
    }
};

pub const CommandOutputRenderPolicy = struct {
    styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    },
};

test "command output render policy has no presentation mode" {
    try std.testing.expect(!@hasField(CommandOutputRenderPolicy, "output_level"));
}

pub const compact_output_row_limit: usize = 5;

const CommandOutputEntryProjection = struct {
    entry_id: u32,
    byte_start: usize,
    byte_end: usize,
};

const CommandOutputProjection = struct {
    bytes: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(CommandOutputEntryProjection) = .empty,

    pub fn deinit(self: *CommandOutputProjection, alloc: Allocator) void {
        self.bytes.deinit(alloc);
        self.entries.deinit(alloc);
        self.* = undefined;
    }

    pub fn bytesForEntry(self: *const CommandOutputProjection, entry_id: u32) ?[]const u8 {
        for (self.entries.items) |entry| {
            if (entry.entry_id != entry_id) continue;
            return self.bytes.items[entry.byte_start..entry.byte_end];
        }
        return null;
    }
};

pub fn foldedBlockRetainedBytes(block: FoldedCommandBlock) usize {
    var total: usize = 0;
    for (block.lines.items) |line| total += line.text.len;
    return total;
}

/// Counts walks over a block's lines in tests, so a test can show that output
/// far below the cap walks none.
threadlocal var retained_bytes_walks: usize = 0;

pub fn commandOutputBlockRetainedBytes(block: CommandOutputBlock) usize {
    if (builtin.is_test) retained_bytes_walks += 1;
    var total = block.retained_text_bytes;
    for (block.lines.items) |line| {
        total +|= command_output_line_descriptor_bytes;
        if (line.entry_id != null) total +|= command_output_entry_descriptor_bytes;
    }
    return total +| retainedIndexBytes(block);
}

/// At least `commandOutputBlockRetainedBytes`, read without a walk over the
/// lines: it counts an entry for every line. A chunk that fits under the cap
/// with this bound fits with the exact count too, so only a block near its cap
/// walks its lines.
fn commandOutputBlockRetainedBytesBound(block: CommandOutputBlock) usize {
    return block.retained_text_bytes +|
        block.lines.items.len *|
            (command_output_line_descriptor_bytes +| command_output_entry_descriptor_bytes) +|
        retainedIndexBytes(block);
}

fn retainedIndexBytes(block: CommandOutputBlock) usize {
    return block.pruned_ranges.items.len *|
        (command_output_pruned_range_descriptor_bytes +| command_output_entry_descriptor_bytes) +|
        (block.live_entry_ids.items.len +| block.source_entry_ids.items.len) *|
            command_output_source_id_descriptor_bytes;
}

fn fitsUnderCap(retained: usize, additional: usize, cap: usize) bool {
    return retained <= cap and additional <= cap - retained;
}

pub fn commandOutputLineRetainedBytes(text_bytes: usize) usize {
    return text_bytes +| command_output_line_descriptor_bytes +|
        command_output_entry_descriptor_bytes +|
        command_output_source_id_descriptor_bytes;
}

const CommandOutputAdmissionSink = struct {
    text_bytes: usize = 0,
    current_record_bytes: usize = 0,
    record_count: usize = 0,
    open: bool = false,

    pub fn beginRecord(self: *CommandOutputAdmissionSink) error{}!void {
        if (self.open) return;
        self.open = true;
        self.current_record_bytes = 0;
        self.record_count +|= 1;
    }

    pub fn appendText(self: *CommandOutputAdmissionSink, bytes: []const u8) error{}!void {
        try self.beginRecord();
        self.text_bytes +|= bytes.len;
        self.current_record_bytes +|= bytes.len;
    }

    pub fn finishLine(self: *CommandOutputAdmissionSink) error{}!void {
        try self.beginRecord();
        self.open = false;
        self.current_record_bytes = 0;
    }

    pub fn replaceLine(self: *CommandOutputAdmissionSink) error{}!void {
        try self.beginRecord();
        self.text_bytes -|= self.current_record_bytes;
        self.current_record_bytes = 0;
    }
};

pub fn commandArtifactHandleFromResult(result: []const u8) ?[]const u8 {
    const prefix = "output_file=";
    var truncated = false;
    var has_stdout_bytes = false;
    var has_stderr_bytes = false;
    var lines = std.mem.splitScalar(u8, result, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.eql(u8, line, "<stdout>") or std.mem.eql(u8, line, "<stderr>")) return null;
        if (std.mem.eql(u8, line, "truncated=true")) {
            truncated = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "stdout_bytes=")) {
            has_stdout_bytes = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "stderr_bytes=")) {
            has_stderr_bytes = true;
            continue;
        }
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        if (!truncated or !has_stdout_bytes or !has_stderr_bytes) return null;

        const path = line[prefix.len..];
        const handle = std.Io.Dir.path.basename(path);
        if (std.mem.startsWith(u8, handle, "fx-command-") and
            std.mem.endsWith(u8, handle, ".log") and
            !std.mem.endsWith(u8, handle, ".stdout.log") and
            !std.mem.endsWith(u8, handle, ".stderr.log"))
        {
            return handle;
        }
        return null;
    }
    return null;
}

pub fn removeFoldedCommandBlock(shell: anytype, alloc: Allocator, index: usize) void {
    var block = shell.notebook.folded_command_blocks.orderedRemove(index);
    block.deinit(alloc);

    if (shell.notebook.command_output_display.open_block) |open| {
        if (open == index) {
            shell.notebook.command_output_display.open_block = null;
        } else if (open > index) {
            shell.notebook.command_output_display.open_block = open - 1;
        }
    }
}

/// Notes that the block at `index` changes, and with it the entries it shows
/// (`derived/derived.zig`). A block's entries go in in the order of their
/// ids, so its lowest id is the first of them. The store keeps an entry's id
/// in a block after it drops the entry, so the lowest id may be gone. A
/// block changes only the overrides of the entries it shows, never an action
/// (`derived/floors.zig`).
/// Notes a change to what the block renders: its rows for the dirty floor,
/// and its entries for the next sync.
fn noteBlock(shell: anytype, index: usize) void {
    const block = &shell.notebook.command_output_blocks.items[index];
    block.entries_stale = true;
    invalidateBlockRelevance(shell, index);
    if (ShownEntryIds.lowest(block)) |id| derived.noteRowsFromLowestEntryId(&shell.notebook, id);
}

/// In test builds, the maps `EntryIndex` built because its entries were out
/// of order.
pub var entry_index_maps_for_test: usize = 0;

/// In test builds, the shown entry ids `ShownEntryIds.next` returned.
pub var shown_entry_ids_walked_for_test: usize = 0;

/// In test builds, the walks over the entries that `EntryIndex.init` made.
threadlocal var entry_index_builds_for_test: usize = 0;

/// Every entry id a block's compact render can show a line on: its first
/// entry, its live and source entries, its lines' own entries, and its
/// pruned ranges' anchors (`renderCompactCommandOutputWithProcessPresentation`).
/// An id may come more than once.
pub const ShownEntryIds = struct {
    block: *const CommandOutputBlock,
    part: Part = .first,
    index: usize = 0,

    const Part = enum { first, live, source, lines, pruned, done };

    pub fn next(self: *ShownEntryIds) ?u32 {
        while (self.part != .done) {
            if (self.index >= self.partLength()) {
                self.part = @fromBackingInt(@intCast(@backingInt(self.part) + 1));
                self.index = 0;
                continue;
            }
            const index = self.index;
            self.index += 1;
            if (self.idAt(index)) |id| {
                if (builtin.is_test) shown_entry_ids_walked_for_test += 1;
                return id;
            }
        }
        return null;
    }

    /// The lowest id the walk yields. Each part but the pruned ranges lists
    /// its entries in the order they went in, so only its first id counts;
    /// a trim can prune any line, so every range counts. A write reads it
    /// for each output chunk, so it does not walk a block's lines.
    pub fn lowest(block: *const CommandOutputBlock) ?u32 {
        var ids: ShownEntryIds = .{ .block = block };
        var found: ?u32 = null;
        while (ids.next()) |id| {
            found = @min(found orelse id, id);
            if (ids.part == .pruned) continue;
            ids.part = @fromBackingInt(@intCast(@backingInt(ids.part) + 1));
            ids.index = 0;
        }
        return found;
    }

    /// The highest id the walk yields, read as `lowest` reads the lowest:
    /// the last id of each part but the pruned ranges, and every range. A
    /// preparation reads it for each block on every frame, so it does not
    /// walk a block's lines.
    pub fn highest(block: *const CommandOutputBlock) ?u32 {
        var ids: ShownEntryIds = .{ .block = block };
        var found: ?u32 = null;
        while (ids.part != .done) : (ids.part = @fromBackingInt(@intCast(@backingInt(ids.part) + 1))) {
            var index = ids.partLength();
            while (index > 0) {
                index -= 1;
                const id = ids.idAt(index) orelse continue;
                found = @max(found orelse id, id);
                if (ids.part != .pruned) break;
            }
        }
        return found;
    }

    fn partLength(self: *const ShownEntryIds) usize {
        return switch (self.part) {
            .first => 1,
            .live => self.block.live_entry_ids.items.len,
            .source => self.block.source_entry_ids.items.len,
            .lines => self.block.lines.items.len,
            .pruned => self.block.pruned_ranges.items.len,
            .done => 0,
        };
    }

    fn idAt(self: *const ShownEntryIds, index: usize) ?u32 {
        return switch (self.part) {
            .first => self.block.entry_id,
            .live => self.block.live_entry_ids.items[index],
            .source => self.block.source_entry_ids.items[index],
            .lines => self.block.lines.items[index].entry_id,
            .pruned => self.block.pruned_ranges.items[index].anchor_entry_id,
            .done => null,
        };
    }
};

const LifecycleIndexContext = struct {
    pub fn hash(_: LifecycleIndexContext, id: types.ToolLifecycleId) u64 {
        return id.hash();
    }

    pub fn eql(_: LifecycleIndexContext, a: types.ToolLifecycleId, b: types.ToolLifecycleId) bool {
        return a.eql(b);
    }
};

/// Owned lookup state for a notebook's command output blocks, when it has
/// one: each block's newest lifecycle id and canonical entry id, and the
/// blocks that may still produce a non-command-output override. Values are
/// block indices. The key slices borrow the blocks' own lifecycle strings;
/// every removal unregisters the block before it frees them.
pub const BlockIndex = struct {
    by_lifecycle: std.HashMapUnmanaged(
        types.ToolLifecycleId,
        usize,
        LifecycleIndexContext,
        std.hash_map.default_max_load_percentage,
    ) = .empty,
    by_entry: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    entry_keys: std.ArrayList(?u32) = .empty,
    candidates: std.ArrayList(usize) = .empty,
    blocks_len: usize = 0,
    valid: bool = true,
    duplicate_lifecycles: bool = false,
    duplicate_entries: bool = false,

    pub fn deinit(self: *BlockIndex, alloc: Allocator) void {
        self.by_lifecycle.deinit(alloc);
        self.by_entry.deinit(alloc);
        self.entry_keys.deinit(alloc);
        self.candidates.deinit(alloc);
        self.* = .{};
    }

    pub fn synced(self: *const BlockIndex, blocks_len: usize) bool {
        return self.valid and self.blocks_len == blocks_len;
    }

    fn reserve(self: *BlockIndex, alloc: Allocator, capacity: usize) !void {
        const count: u32 = @intCast(@min(capacity, std.math.maxInt(u32)));
        try self.by_lifecycle.ensureTotalCapacityContext(alloc, count, .{});
        try self.by_entry.ensureTotalCapacity(alloc, count);
        try self.entry_keys.ensureTotalCapacity(alloc, capacity);
        try self.candidates.ensureTotalCapacity(alloc, capacity);
    }

    pub fn rebuild(self: *BlockIndex, alloc: Allocator, blocks: []const CommandOutputBlock) !void {
        self.valid = false;
        self.duplicate_lifecycles = false;
        self.duplicate_entries = false;
        self.by_lifecycle.clearRetainingCapacity();
        self.by_entry.clearRetainingCapacity();
        self.entry_keys.clearRetainingCapacity();
        self.candidates.clearRetainingCapacity();
        try self.reserve(alloc, blocks.len + 1);
        for (blocks, 0..) |block, index| {
            if (block.lifecycle_id) |id| {
                if (self.by_lifecycle.getContext(id, .{}) != null) self.duplicate_lifecycles = true;
                const result = self.by_lifecycle.getOrPutAssumeCapacityContext(id, .{});
                result.value_ptr.* = index;
            }
            const canonical = commandBlockEntryId(block);
            self.entry_keys.appendAssumeCapacity(canonical);
            if (canonical) |id| {
                if (self.by_entry.get(id) != null) self.duplicate_entries = true;
                self.by_entry.putAssumeCapacity(id, index);
            }
            if (block.override_relevance != .none) self.candidates.appendAssumeCapacity(index);
        }
        self.blocks_len = blocks.len;
        self.valid = true;
    }

    fn candidatePosition(self: *const BlockIndex, block_index: usize) usize {
        var low: usize = 0;
        var high = self.candidates.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.candidates.items[middle] < block_index) low = middle + 1 else high = middle;
        }
        return low;
    }

    fn setCandidateAssumeCapacity(self: *BlockIndex, block_index: usize, present: bool) void {
        const position = self.candidatePosition(block_index);
        const exists = position < self.candidates.items.len and self.candidates.items[position] == block_index;
        if (exists) {
            if (!present) _ = self.candidates.orderedRemove(position);
            return;
        }
        if (!present) return;
        if (self.candidates.items.len >= self.candidates.capacity) {
            self.valid = false;
            return;
        }
        self.candidates.insertAssumeCapacity(position, block_index);
    }

    fn appendBlockAssumeCapacity(self: *BlockIndex, block_index: usize, block: CommandOutputBlock) void {
        if (!self.valid or self.blocks_len != block_index) {
            self.valid = false;
            return;
        }
        if (self.entry_keys.items.len != block_index or self.entry_keys.items.len >= self.entry_keys.capacity) {
            self.valid = false;
            return;
        }
        if (block.lifecycle_id) |id| {
            if (self.by_lifecycle.getContext(id, .{}) != null) self.duplicate_lifecycles = true;
            const result = self.by_lifecycle.getOrPutAssumeCapacityContext(id, .{});
            result.value_ptr.* = block_index;
        }
        const canonical = commandBlockEntryId(block);
        self.entry_keys.appendAssumeCapacity(canonical);
        if (canonical) |id| {
            if (self.by_entry.get(id) != null) self.duplicate_entries = true;
            self.by_entry.putAssumeCapacity(id, block_index);
        }
        self.setCandidateAssumeCapacity(block_index, block.override_relevance != .none);
        self.blocks_len += 1;
    }

    fn removeBlockAssumeCapacity(
        self: *BlockIndex,
        block_index: usize,
        block: CommandOutputBlock,
        blocks: []const CommandOutputBlock,
    ) void {
        if (!self.valid or self.blocks_len != self.entry_keys.items.len or block_index >= self.entry_keys.items.len) {
            self.valid = false;
            return;
        }
        // A duplicate key cannot be removed from a one-value map without
        // hiding a surviving block; drop the index and let the next lookup
        // scan or rebuild.
        if (self.duplicate_lifecycles or self.duplicate_entries) {
            self.valid = false;
            return;
        }
        if (block.lifecycle_id) |id| {
            for (blocks, 0..) |other, other_index| {
                if (other_index == block_index) continue;
                if (other.lifecycle_id) |other_id| {
                    if (other_id.eql(id)) {
                        self.valid = false;
                        return;
                    }
                }
            }
            _ = self.by_lifecycle.removeContext(id, .{});
        }
        if (self.entry_keys.items[block_index]) |id| {
            for (self.entry_keys.items, 0..) |other, other_index| {
                if (other_index == block_index) continue;
                if (other) |other_id| {
                    if (other_id == id) {
                        self.valid = false;
                        return;
                    }
                }
            }
            if (self.by_entry.get(id)) |mapped| {
                if (mapped == block_index) _ = self.by_entry.remove(id);
            }
        }
        _ = self.entry_keys.orderedRemove(block_index);
        var lifecycle_values = self.by_lifecycle.valueIterator();
        while (lifecycle_values.next()) |value| {
            if (value.* > block_index) value.* -= 1;
        }
        var entry_values = self.by_entry.valueIterator();
        while (entry_values.next()) |value| {
            if (value.* > block_index) value.* -= 1;
        }
        var write: usize = 0;
        for (self.candidates.items) |candidate| {
            if (candidate == block_index) continue;
            self.candidates.items[write] = if (candidate > block_index) candidate - 1 else candidate;
            write += 1;
        }
        self.candidates.items.len = write;
        self.blocks_len -= 1;
    }

    fn refreshEntryKeyAssumeCapacity(self: *BlockIndex, block_index: usize, block: CommandOutputBlock) void {
        if (!self.valid or self.blocks_len != self.entry_keys.items.len or block_index >= self.entry_keys.items.len) {
            self.valid = false;
            return;
        }
        if (self.duplicate_entries) {
            self.valid = false;
            return;
        }
        const canonical = commandBlockEntryId(block);
        const old = self.entry_keys.items[block_index];
        if (old == canonical) return;
        if (old) |id| {
            for (self.entry_keys.items, 0..) |other, other_index| {
                if (other_index == block_index) continue;
                if (other) |other_id| {
                    if (other_id == id) {
                        self.valid = false;
                        return;
                    }
                }
            }
            if (self.by_entry.get(id)) |mapped| {
                if (mapped == block_index) _ = self.by_entry.remove(id);
            }
        }
        if (canonical) |id| {
            if (self.by_entry.get(id) != null) {
                self.valid = false;
                return;
            }
            self.by_entry.putAssumeCapacity(id, block_index);
        }
        self.entry_keys.items[block_index] = canonical;
    }
};

/// Whether the host keeps a command output block index in its notebook.
pub fn hasBlockIndex(comptime Shell: type) bool {
    return hasNotebookField(Shell, "command_output_index");
}

fn preparationReadOnly(shell: anytype) bool {
    const Shell = @TypeOf(shell.*);
    if (comptime !@hasField(Shell, "preparation_read_only")) return false;
    return shell.preparation_read_only;
}

/// Rebuilds the block index from the blocks' scalar fields when it is out of
/// sync. Returns false when the host has no index or a read-only preparation
/// cannot rebuild one. Returns true when the index is synced.
pub fn ensureBlockIndex(shell: anytype, alloc: Allocator) !bool {
    if (comptime !hasBlockIndex(@TypeOf(shell.*))) return false;
    const blocks = shell.notebook.command_output_blocks.items;
    const index = &shell.notebook.command_output_index;
    if (index.synced(blocks.len)) return true;
    if (preparationReadOnly(shell)) return false;
    try index.rebuild(alloc, blocks);
    return index.synced(blocks.len);
}

/// Reserves index room for one block the caller is about to append.
pub fn prepareBlockIndexAppend(shell: anytype, alloc: Allocator) !void {
    if (comptime !hasBlockIndex(@TypeOf(shell.*))) return;
    if (!try ensureBlockIndex(shell, alloc)) return;
    const index = &shell.notebook.command_output_index;
    try index.reserve(alloc, shell.notebook.command_output_blocks.items.len + 1);
}

pub fn registerAppendedBlock(shell: anytype, block_index: usize) void {
    if (comptime !hasBlockIndex(@TypeOf(shell.*))) return;
    const index = &shell.notebook.command_output_index;
    if (!index.valid) return;
    if (block_index >= shell.notebook.command_output_blocks.items.len) return;
    index.appendBlockAssumeCapacity(block_index, shell.notebook.command_output_blocks.items[block_index]);
}

/// Updates the canonical entry lookup for a block whose shown ids may have
/// changed. Callers do this after every change to a block's id lists or
/// `entry_id`.
pub fn refreshBlockIndex(shell: anytype, block_index: usize) void {
    if (preparationReadOnly(shell)) return;
    if (comptime !hasBlockIndex(@TypeOf(shell.*))) return;
    const blocks = shell.notebook.command_output_blocks.items;
    const index = &shell.notebook.command_output_index;
    if (!index.synced(blocks.len) or block_index >= blocks.len) {
        index.valid = false;
        return;
    }
    index.refreshEntryKeyAssumeCapacity(block_index, blocks[block_index]);
}

/// Caches whether a block may still produce a non-command-output override,
/// keeping the candidate list in step. A read-only preparation only reads it.
pub fn setBlockRelevance(shell: anytype, block_index: usize, relevance: OverrideRelevance) void {
    if (comptime !hasNotebookField(@TypeOf(shell.*), "command_output_blocks")) return;
    const blocks = shell.notebook.command_output_blocks.items;
    if (block_index >= blocks.len) return;
    if (preparationReadOnly(shell)) return;
    blocks[block_index].override_relevance = relevance;
    if (comptime !hasBlockIndex(@TypeOf(shell.*))) return;
    const index = &shell.notebook.command_output_index;
    if (!index.synced(blocks.len)) return;
    index.setCandidateAssumeCapacity(block_index, relevance != .none);
}

fn invalidateBlockRelevance(shell: anytype, block_index: usize) void {
    if (comptime !hasNotebookField(@TypeOf(shell.*), "command_output_blocks")) return;
    const blocks = shell.notebook.command_output_blocks.items;
    if (block_index >= blocks.len) return;
    if (blocks[block_index].override_relevance != .unknown) {
        setBlockRelevance(shell, block_index, .unknown);
    }
}

/// Notes that an entry's class crossed the `.command_output` boundary, so a
/// block that shows it must be checked again. Rare: entries become command
/// output rows when they are created and are synced back by their block.
pub fn noteEntryClassChange(shell: anytype, entry_id: u32, old_class: transcript_blocks.RawEntryClass, new_class: transcript_blocks.RawEntryClass) void {
    if ((old_class == .command_output) == (new_class == .command_output)) return;
    if (comptime !hasNotebookField(@TypeOf(shell.*), "command_output_blocks")) return;
    const blocks = shell.notebook.command_output_blocks.items;
    if (blocks.len == 0) return;
    if (comptime hasBlockIndex(@TypeOf(shell.*))) {
        const index = &shell.notebook.command_output_index;
        if (index.synced(blocks.len)) {
            if (index.by_entry.get(entry_id)) |block_index| {
                if (block_index < blocks.len and commandBlockOwnsEntry(blocks[block_index], entry_id)) {
                    invalidateBlockRelevance(shell, block_index);
                }
            }
        }
    }
    // Several blocks can show the same entry id, so check every one.
    for (blocks, 0..) |block, block_index| {
        if (!commandBlockOwnsEntry(block, entry_id)) continue;
        invalidateBlockRelevance(shell, block_index);
    }
}

pub fn blockIndexCandidateCount(shell: anytype) ?usize {
    if (comptime !hasBlockIndex(@TypeOf(shell.*))) return null;
    const index = &shell.notebook.command_output_index;
    if (!index.synced(shell.notebook.command_output_blocks.items.len)) return null;
    return index.candidates.items.len;
}

pub fn blockIndexCandidateAt(shell: anytype, position: usize) ?usize {
    if (comptime !hasBlockIndex(@TypeOf(shell.*))) return null;
    const index = &shell.notebook.command_output_index;
    if (!index.synced(shell.notebook.command_output_blocks.items.len)) return null;
    if (position >= index.candidates.items.len) return null;
    return index.candidates.items[position];
}

/// Where each entry from `start` on is, by its id. Entries go in with rising
/// ids, so the walk that finds the lowest id usually finds them in order, and
/// a lookup is then a binary search; a running command's thousands of output
/// rows then cost one comparison each, with no map. Entries out of order, as
/// an insert leaves them, get a map, which keeps an id's first entry. A
/// preparation's override refresh and a decoded output write both find rows
/// with it.
pub const EntryIndex = struct {
    entries: []const transcript_blocks.TranscriptEntry,
    start: usize,
    lowest_id: u32,
    ascending: bool,
    map: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    /// The ids in `entries[start..]` whose class is not `.command_output`.
    /// A block that shows none of them produces no override.
    non_output_set: std.AutoHashMapUnmanaged(u32, void) = .empty,

    pub fn init(
        alloc: Allocator,
        entries: []const transcript_blocks.TranscriptEntry,
        start: usize,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !EntryIndex {
        return initInternal(alloc, entries, start, checkpoint, false);
    }

    /// Also records the ids whose class is not `.command_output`, for
    /// `commandOutputOverridesFrom` to skip blocks that cannot add an override.
    pub fn initForOverrides(
        alloc: Allocator,
        entries: []const transcript_blocks.TranscriptEntry,
        start: usize,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !EntryIndex {
        return initInternal(alloc, entries, start, checkpoint, true);
    }

    fn initInternal(
        alloc: Allocator,
        entries: []const transcript_blocks.TranscriptEntry,
        start: usize,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
        collect_non_output: bool,
    ) !EntryIndex {
        if (builtin.is_test) entry_index_builds_for_test += 1;
        var self: EntryIndex = .{ .entries = entries, .start = start, .lowest_id = std.math.maxInt(u32), .ascending = true };
        errdefer self.non_output_set.deinit(alloc);
        var previous: ?u32 = null;
        for (entries[start..]) |entry| {
            try build_checkpoint.tick(checkpoint);
            const id = entry.id();
            if (previous) |before| {
                if (id <= before) self.ascending = false;
            }
            previous = id;
            self.lowest_id = @min(self.lowest_id, id);
            if (collect_non_output and derived.rawClass(entry) != .command_output) {
                try self.non_output_set.put(alloc, id, {});
            }
        }
        if (self.ascending) return self;
        if (builtin.is_test) entry_index_maps_for_test += 1;
        errdefer self.map.deinit(alloc);
        try self.map.ensureTotalCapacity(alloc, @intCast(@min(entries.len - start, std.math.maxInt(u32))));
        for (entries[start..], start..) |entry, index| {
            try build_checkpoint.tick(checkpoint);
            const result = self.map.getOrPutAssumeCapacity(entry.id());
            if (!result.found_existing) result.value_ptr.* = index;
        }
        return self;
    }

    pub fn deinit(self: *EntryIndex, alloc: Allocator) void {
        self.map.deinit(alloc);
        self.non_output_set.deinit(alloc);
    }

    /// Whether `block` shows any entry from `start` on whose class is not
    /// `.command_output`, the only rows that can take an override.
    pub fn blockShowsNonOutput(self: *const EntryIndex, block: CommandOutputBlock) bool {
        if (self.non_output_set.count() == 0) return false;
        const shown_count = 1 +
            block.live_entry_ids.items.len +
            block.source_entry_ids.items.len +
            block.lines.items.len +
            block.pruned_ranges.items.len;
        if (block.entry_id_order == .ordered and self.non_output_set.count() < shown_count) {
            var keys = self.non_output_set.keyIterator();
            while (keys.next()) |id| {
                if (commandBlockOwnsEntry(block, id.*)) return true;
            }
            return false;
        }
        return commandBlockShowsAnyIdInSet(block, &self.non_output_set);
    }

    pub fn get(self: *const EntryIndex, id: u32) ?usize {
        if (!self.ascending) return self.map.get(id);
        var low = self.start;
        var high = self.entries.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const middle_id = self.entries[middle].id();
            if (middle_id == id) {
                high = middle;
            } else if (middle_id < id) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        if (low < self.entries.len and self.entries[low].id() == id) return low;
        return null;
    }

    /// Whether `block` shows a line on an entry from `start` on. With the
    /// entries in order, a block whose highest id reaches the lowest one may
    /// show none of them only when entries before `start` are out of order;
    /// its render then finds no entry and adds no override.
    pub fn blockShowsAny(self: *const EntryIndex, block: *const CommandOutputBlock) bool {
        if (self.ascending) return true;
        const shown_count = 1 +
            block.live_entry_ids.items.len +
            block.source_entry_ids.items.len +
            block.lines.items.len +
            block.pruned_ranges.items.len;
        if (block.entry_id_order == .ordered and self.map.count() < shown_count) {
            var keys = self.map.keyIterator();
            while (keys.next()) |id| {
                if (commandBlockOwnsEntry(block.*, id.*)) return true;
            }
            return false;
        }
        if (block.entry_id) |id| if (self.map.contains(id)) return true;
        for (block.live_entry_ids.items) |id| if (self.map.contains(id)) return true;
        for (block.source_entry_ids.items) |id| if (self.map.contains(id)) return true;
        for (block.lines.items) |line| {
            const id = line.entry_id orelse continue;
            if (self.map.contains(id)) return true;
        }
        for (block.pruned_ranges.items) |range| {
            if (self.map.contains(range.anchor_entry_id)) return true;
        }
        return false;
    }
};

pub fn removeCommandOutputBlock(shell: anytype, alloc: Allocator, index: usize) void {
    if (index >= shell.notebook.command_output_blocks.items.len) return;
    noteBlock(shell, index);
    if (comptime hasBlockIndex(@TypeOf(shell.*))) {
        const blocks = shell.notebook.command_output_blocks.items;
        const block_index = &shell.notebook.command_output_index;
        if (block_index.synced(blocks.len)) {
            block_index.removeBlockAssumeCapacity(index, blocks[index], blocks);
        } else {
            block_index.valid = false;
        }
    }
    var block = shell.notebook.command_output_blocks.orderedRemove(index);
    block.deinit(alloc);

    if (shell.notebook.command_output_display.open_command_block) |open| {
        if (open == index) {
            shell.notebook.command_output_display.open_command_block = null;
        } else if (open > index) {
            shell.notebook.command_output_display.open_command_block = open - 1;
        }
    }
}

pub fn resetCommandOutputDisplay(shell: anytype, alloc: Allocator, reason: []const u8) void {
    if (shell.notebook.command_output_display.open_command_block) |index| {
        if (index < shell.notebook.command_output_blocks.items.len and shell.notebook.command_output_blocks.items[index].entry_id == null) {
            debug_trace.logf("command_output", "dropping buffered command output lines={d} reason={s}", .{ shell.notebook.command_output_blocks.items[index].total_lines, reason });
            removeCommandOutputBlock(shell, alloc, index);
        }
    }
    shell.notebook.command_output_display = .{};
}

pub fn setCommandOutputRenderPolicy(shell: anytype, styles: Styles) void {
    shell.command_output_render = .{
        .styles = styles,
    };
}

const PreparedCanonicalRecord = struct {
    text: []u8,
    placeholder: []u8,
};

const PreparedCanonicalBatch = struct {
    block_index: usize,
    stream: command_output_content.Stream,
    total_record_count: usize,
    records: std.ArrayList(PreparedCanonicalRecord) = .empty,

    fn deinit(self: *PreparedCanonicalBatch, alloc: Allocator) void {
        for (self.records.items) |record| {
            alloc.free(record.text);
            alloc.free(record.placeholder);
        }
        self.records.deinit(alloc);
        self.* = undefined;
    }
};

/// One owner-level decision for both direct and recorded command-output writes.
/// Prepared canonical buffers remain owned by this value until apply transfers
/// them into the transcript block.
const PreparedCommandOutputMutation = union(enum) {
    decode,
    overflow_fragment: usize,
    count_only: struct {
        block_index: usize,
        record_count: usize,
        open: bool,
    },
    canonical_batch: PreparedCanonicalBatch,

    pub fn deinit(self: *PreparedCommandOutputMutation, alloc: Allocator) void {
        switch (self.*) {
            .canonical_batch => |*batch| batch.deinit(alloc),
            .decode, .overflow_fragment, .count_only => {},
        }
        self.* = undefined;
    }

    pub fn requiresRecordedShadow(self: PreparedCommandOutputMutation) bool {
        return switch (self) {
            .decode => true,
            .overflow_fragment, .count_only, .canonical_batch => false,
        };
    }
};

pub fn prepareCommandOutputMutation(
    shell: anytype,
    alloc: Allocator,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
) !PreparedCommandOutputMutation {
    const block_index = commandOutputBlockIndexForLifecycle(
        shell,
        lifecycle_id,
    ) orelse
        return .decode;
    const block = &shell.notebook.command_output_blocks.items[block_index];

    const stream_index = commandStreamIndex(stream);
    if (record and
        block.overflow_open_records[stream_index] and
        block.decoders[stream_index].isIdle() and
        std.mem.findAny(u8, text, "\r\n\x1b") == null)
    {
        return .{ .overflow_fragment = block_index };
    }

    if (record and
        block.retention_overflow and
        block.open_line_indices[stream_index] == null and
        block.decoders[stream_index].isIdle() and
        text.len > 0 and isCountOnlyCommandOutput(text))
    {
        // A pipe read can end mid-record. Its first line may already have
        // been counted, and a trailing fragment starts the next one.
        const open = text[text.len - 1] != '\n';
        const lines = std.mem.count(u8, text, "\n") + @as(usize, @intFromBool(open));
        return .{ .count_only = .{
            .block_index = block_index,
            .record_count = lines - @intFromBool(block.overflow_open_records[stream_index]),
            .open = open,
        } };
    }

    if (!record or
        block.total_lines < compact_output_row_limit + 1 or
        block.open_line_indices[stream_index] != null or
        block.overflow_open_records[stream_index])
    {
        return .decode;
    }

    var canonical: command_output_content.CanonicalOutput = .{};
    defer canonical.deinit(alloc);
    try canonical.append(
        alloc,
        switch (stream) {
            .stdout => .stdout,
            .stderr => .stderr,
        },
        text,
    );
    if (canonical.records.items.len == 0) return .decode;
    for (canonical.records.items) |canonical_record| {
        if (!canonical_record.terminated) return .decode;
    }

    const retained_count = if (block.retention_overflow)
        0
    else
        canonicalRecordsWithinCap(shell, block.*, canonical.records.items);

    var batch = PreparedCanonicalBatch{
        .block_index = block_index,
        .stream = stream,
        .total_record_count = canonical.records.items.len,
    };
    errdefer batch.deinit(alloc);
    try batch.records.ensureTotalCapacityPrecise(alloc, retained_count);
    for (canonical.records.items[0..retained_count]) |canonical_record| {
        const owned_text = try alloc.dupe(u8, canonical_record.text.items);
        errdefer alloc.free(owned_text);
        const placeholder = try alloc.alloc(u8, 0);
        batch.records.appendAssumeCapacity(.{
            .text = owned_text,
            .placeholder = placeholder,
        });
    }
    return .{ .canonical_batch = batch };
}

/// How many of `records`, from the first, the block keeps under its cap.
fn canonicalRecordsWithinCap(
    shell: anytype,
    block: CommandOutputBlock,
    records: []const command_output_content.CanonicalRecord,
) usize {
    const cap = commandOutputRetentionCap(shell);
    if (cap == std.math.maxInt(usize)) return records.len;
    var batch_bytes: usize = 0;
    for (records) |record| batch_bytes +|= commandOutputLineRetainedBytes(record.text.items.len);
    if (fitsUnderCap(commandOutputBlockRetainedBytesBound(block), batch_bytes, cap)) return records.len;

    var retained = commandOutputBlockRetainedBytes(block);
    for (records, 0..) |record, index| {
        const footprint = commandOutputLineRetainedBytes(record.text.items.len);
        if (!fitsUnderCap(retained, footprint, cap)) return index;
        retained += footprint;
    }
    return records.len;
}

fn isCountOnlyCommandOutput(text: []const u8) bool {
    for (text) |byte| {
        if (byte == '\n' or byte == '\t' or (byte >= 0x20 and byte < 0x7f)) continue;
        return false;
    }
    return true;
}

pub fn applyPreparedCommandOutputMutation(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    mutation: *PreparedCommandOutputMutation,
) !?u32 {
    return applyPreparedCommandOutputMutationAt(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        record,
        mutation,
        null,
    );
}

fn applyPreparedCommandOutputMutationAt(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    mutation: *PreparedCommandOutputMutation,
    created_at_ms: ?i64,
) !?u32 {
    return switch (mutation.*) {
        .decode => applyDecodedCommandOutputMutation(
            shell,
            alloc,
            metrics,
            styles,
            lifecycle_id,
            stream,
            text,
            record,
            created_at_ms,
        ),
        .overflow_fragment => |block_index| blk: {
            std.debug.assert(block_index < shell.notebook.command_output_blocks.items.len);
            const visible = &shell.notebook.command_output_blocks.items[block_index]
                .overflow_record_visible[commandStreamIndex(stream)];
            if (!visible.*) noteBlock(shell, block_index);
            visible.* = true;
            requestTranscriptPaint(
                shell,
                commandBlockEntryId(shell.notebook.command_output_blocks.items[block_index]),
            );
            break :blk null;
        },
        .count_only => |prepared| blk: {
            std.debug.assert(prepared.block_index < shell.notebook.command_output_blocks.items.len);
            noteBlock(shell, prepared.block_index);
            const block = &shell.notebook.command_output_blocks.items[prepared.block_index];
            block.total_lines +|= prepared.record_count;
            const index = commandStreamIndex(stream);
            block.overflow_open_records[index] = prepared.open;
            block.overflow_record_visible[index] = prepared.open;
            requestTranscriptPaint(
                shell,
                commandBlockEntryId(shell.notebook.command_output_blocks.items[prepared.block_index]),
            );
            break :blk null;
        },
        .canonical_batch => |*batch| applyCanonicalCommandOutputBatch(
            shell,
            alloc,
            styles,
            batch,
            created_at_ms,
        ),
    };
}

fn applyDecodedCommandOutputMutation(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    created_at_ms: ?i64,
) !?u32 {
    const entry_id = try decodeCommandOutput(shell, alloc, metrics, styles, lifecycle_id, stream, text, record, created_at_ms, null);
    requestDecodedOutputPaint(shell, entry_id);
    return entry_id;
}

fn requestDecodedOutputPaint(shell: anytype, first_entry_id: ?u32) void {
    const block_index = shell.notebook.command_output_display.open_command_block.?;
    requestTranscriptPaint(
        shell,
        first_entry_id orelse commandBlockEntryId(shell.notebook.command_output_blocks.items[block_index]),
    );
}

/// Applies a recorded write that needs the decoder to the live notebook, with
/// no copy of it. It saves what the write can change, decodes, and prepares
/// the new bytes of the block's entries before it swaps them in, so a failed
/// allocation leaves the notebook as it was
/// (`tests/tla/incremental_transcript/IncrementalTranscript.tla` `Atomic`).
/// Appending `.command_output` entries preserves any shown assistant tail on
/// both success and rollback.
pub fn applyDecodedCommandOutputInPlace(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    created_at_ms: ?i64,
) !?u32 {
    var undo = DecodeUndo.capture(shell, commandOutputBlockIndexForLifecycle(shell, lifecycle_id), stream);
    var applied = false;
    defer undo.finish(shell, alloc, applied);
    const entry_id = try decodeCommandOutput(shell, alloc, metrics, styles, lifecycle_id, stream, text, true, created_at_ms, &undo);
    const block_index = shell.notebook.command_output_display.open_command_block.?;
    var updates = try prepareBlockEntryUpdates(shell, alloc, block_index);
    defer updates.deinit(alloc);
    applied = true;
    applyBlockEntryUpdates(shell, alloc, &updates);
    invalidateBlockRelevance(shell, block_index);
    requestDecodedOutputPaint(shell, entry_id);
    return entry_id;
}

/// What a decoded write can change, saved before it: the write only appends
/// entries, blocks, lines, and entry ids, edits the open line of its stream
/// and the block's own fields, and ends the replaceable line when it appends. The open line's text is kept, not
/// copied: the sink hands it here instead of freeing it.
const DecodeUndo = struct {
    entries_len: usize,
    next_entry_id: u32,
    replaceable: replaceable_line.Saved,
    blocks_len: usize,
    display: transcript_blocks.CommandOutputDisplayState,
    render: CommandOutputRenderPolicy,
    notes: derived.Notes,
    block: ?SavedBlock,

    const SavedBlock = struct {
        index: usize,
        /// A copy of the block's fields; its lists are only measured.
        fields: CommandOutputBlock,
        open_line: ?SavedLine,
    };

    const SavedLine = struct {
        index: usize,
        line: CommandOutputLine,
        /// The sink replaced the line's text and left the old text here.
        released: bool = false,
    };

    fn capture(shell: anytype, block_index: ?usize, stream: command_output_content.Stream) DecodeUndo {
        const notebook = &shell.notebook;
        var undo: DecodeUndo = .{
            .entries_len = notebook.entries.items.len,
            .next_entry_id = notebook.next_entry_id,
            .replaceable = replaceable_line.save(notebook),
            .blocks_len = notebook.command_output_blocks.items.len,
            .display = notebook.command_output_display,
            .render = shell.command_output_render,
            .notes = derived.savedNotes(notebook),
            .block = null,
        };
        const index = block_index orelse return undo;
        const block = notebook.command_output_blocks.items[index];
        const open_line: ?SavedLine = if (block.open_line_indices[commandStreamIndex(stream)]) |line_index|
            .{ .index = line_index, .line = block.lines.items[line_index] }
        else
            null;
        undo.block = .{ .index = index, .fields = block, .open_line = open_line };
        return undo;
    }

    /// Takes `text` instead of letting the sink free it, when it is the open
    /// line's saved text.
    fn keepsText(self: *DecodeUndo, text: []u8) bool {
        const saved = &(self.block orelse return false);
        const line = &(saved.open_line orelse return false);
        if (text.ptr != line.line.text.ptr or text.len != line.line.text.len) return false;
        line.released = true;
        return true;
    }

    fn finish(self: *DecodeUndo, shell: anytype, alloc: Allocator, applied: bool) void {
        if (!applied) return self.restore(shell, alloc);
        const saved = self.block orelse return;
        const line = saved.open_line orelse return;
        if (line.released) alloc.free(line.line.text);
    }

    fn restore(self: *DecodeUndo, shell: anytype, alloc: Allocator) void {
        const notebook = &shell.notebook;
        if (self.block) |saved| {
            restoreBlock(&notebook.command_output_blocks.items[saved.index], alloc, saved);
            refreshBlockIndex(shell, saved.index);
            setBlockRelevance(shell, saved.index, saved.fields.override_relevance);
        }
        while (notebook.command_output_blocks.items.len > self.blocks_len) {
            const added_index = notebook.command_output_blocks.items.len - 1;
            if (comptime hasBlockIndex(@TypeOf(shell.*))) {
                const block_index = &shell.notebook.command_output_index;
                if (block_index.synced(notebook.command_output_blocks.items.len)) {
                    block_index.removeBlockAssumeCapacity(added_index, notebook.command_output_blocks.items[added_index], notebook.command_output_blocks.items);
                } else {
                    block_index.valid = false;
                }
            }
            var added = notebook.command_output_blocks.pop().?;
            added.deinit(alloc);
        }
        for (notebook.entries.items[self.entries_len..]) |*entry| entry.deinit(alloc);
        notebook.entries.shrinkRetainingCapacity(self.entries_len);
        notebook.next_entry_id = self.next_entry_id;
        replaceable_line.restore(notebook, self.replaceable);
        notebook.command_output_display = self.display;
        shell.command_output_render = self.render;
        derived.restoreNotes(notebook, self.notes);
    }

    fn restoreBlock(block: *CommandOutputBlock, alloc: Allocator, saved: SavedBlock) void {
        const lines_len = saved.fields.lines.items.len;
        for (block.lines.items[lines_len..]) |line| alloc.free(line.text);
        block.lines.shrinkRetainingCapacity(lines_len);
        if (saved.open_line) |line| {
            if (line.released) alloc.free(block.lines.items[line.index].text);
            block.lines.items[line.index] = line.line;
        }
        block.live_entry_ids.shrinkRetainingCapacity(saved.fields.live_entry_ids.items.len);
        block.entry_id = saved.fields.entry_id;
        block.total_lines = saved.fields.total_lines;
        block.retained_text_bytes = saved.fields.retained_text_bytes;
        block.decoders = saved.fields.decoders;
        block.open_line_indices = saved.fields.open_line_indices;
        block.overflow_open_records = saved.fields.overflow_open_records;
        block.overflow_record_visible = saved.fields.overflow_record_visible;
        block.retention_overflow = saved.fields.retention_overflow;
        block.tail_trimmed = saved.fields.tail_trimmed;
        block.overflow_line_index = saved.fields.overflow_line_index;
        block.entries_stale = saved.fields.entries_stale;
        block.override_relevance = saved.fields.override_relevance;
        block.entry_id_order = saved.fields.entry_id_order;
    }
};

const EntryUpdate = struct {
    index: usize,
    bytes: []u8,
};

const EntryUpdates = struct {
    items: std.ArrayList(EntryUpdate) = .empty,

    fn deinit(self: *EntryUpdates, alloc: Allocator) void {
        for (self.items.items) |update| alloc.free(update.bytes);
        self.items.deinit(alloc);
    }
};

/// The new bytes of the block's entries whose compact rows changed, as
/// `syncCommandOutputBlockEntries` writes them, for this block alone. The
/// caller owns the result.
fn prepareBlockEntryUpdates(shell: anytype, alloc: Allocator, block_index: usize) !EntryUpdates {
    if (builtin.is_test) block_syncs_for_test += 1;
    const block = shell.notebook.command_output_blocks.items[block_index];
    var projection = try renderCompactCommandOutputWithProcessPresentation(
        alloc,
        block,
        shell.command_output_render,
        commandOutputCols(shell),
        processPresentationForBlock(shell, block),
    );
    defer projection.deinit(alloc);
    var updates: EntryUpdates = .{};
    errdefer updates.deinit(alloc);
    if (projection.entries.items.len == 0) return updates;

    const entries = shell.notebook.entries.items;
    // A pruned range's anchor can sit before the block's first line.
    var first = lastEntryIndexWithId(entries, projection.entries.items[0].entry_id) orelse 0;
    for (block.pruned_ranges.items) |range| {
        first = @min(first, lastEntryIndexWithId(entries, range.anchor_entry_id) orelse 0);
    }
    var index_of = EntryIndex.init(alloc, entries, first, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
    defer index_of.deinit(alloc);
    for (projection.entries.items) |shown| {
        const index = index_of.get(shown.entry_id) orelse continue;
        if (entries[index] != .raw_bytes) continue;
        const desired = projection.bytes.items[shown.byte_start..shown.byte_end];
        if (std.mem.eql(u8, entries[index].raw_bytes.bytes, desired)) continue;
        const bytes = try alloc.dupe(u8, desired);
        updates.items.append(alloc, .{ .index = index, .bytes = bytes }) catch |err| {
            alloc.free(bytes);
            return err;
        };
    }
    return updates;
}

fn lastEntryIndexWithId(entries: []const transcript_blocks.TranscriptEntry, entry_id: u32) ?usize {
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (entries[index].id() == entry_id) return index;
    }
    return null;
}

fn applyBlockEntryUpdates(shell: anytype, alloc: Allocator, updates: *EntryUpdates) void {
    for (updates.items.items) |update| {
        var raw = &shell.notebook.entries.items[update.index].raw_bytes;
        if (raw.class != .command_output) derived.noteMoved(&shell.notebook, update.index);
        raw.class = .command_output;
        derived.noteRowsAt(&shell.notebook, update.index);
        alloc.free(raw.bytes);
        raw.bytes = update.bytes;
    }
    updates.items.clearRetainingCapacity();
}

fn decodeCommandOutput(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    created_at_ms: ?i64,
    undo: ?*DecodeUndo,
) !?u32 {
    setCommandOutputRenderPolicy(shell, styles);

    const command_block_index = try ensureOpenCommandOutputBlock(shell, alloc, lifecycle_id);
    const Shell = @TypeOf(shell.*);
    var sink = CommandOutputRecordSink(Shell){
        .shell = shell,
        .alloc = alloc,
        .block_index = command_block_index,
        .stream = stream,
        .record = record,
        .created_at_ms = created_at_ms,
        .undo = undo,
    };
    defer sink.pending_bytes.deinit(alloc);
    const content_stream: command_output_content.Stream = switch (stream) {
        .stdout => .stdout,
        .stderr => .stderr,
    };
    try sink.beginRecord();
    try shell.notebook.command_output_blocks.items[command_block_index]
        .decoders[streamIndex(content_stream)]
        .append(text, &sink);
    try sink.flushPending();
    _ = metrics;
    return sink.first_entry_id;
}

fn applyCanonicalCommandOutputBatch(
    shell: anytype,
    alloc: Allocator,
    styles: Styles,
    batch: *PreparedCanonicalBatch,
    created_at_ms: ?i64,
) !?u32 {
    const retained_count = batch.records.items.len;
    try shell.notebook.command_output_blocks.items[batch.block_index]
        .lines.ensureUnusedCapacity(alloc, retained_count);
    try shell.notebook.command_output_blocks.items[batch.block_index]
        .live_entry_ids.ensureUnusedCapacity(alloc, retained_count);
    try shell.notebook.entries.ensureUnusedCapacity(alloc, retained_count);

    setCommandOutputRenderPolicy(shell, styles);
    noteBlock(shell, batch.block_index);
    derived.noteAppend(&shell.notebook, .command_output);
    var block = &shell.notebook.command_output_blocks.items[batch.block_index];
    var first_entry_id: ?u32 = null;
    const first_record_ordinal = block.total_lines;
    for (batch.records.items, 0..) |prepared_record, record_index| {
        const entry_id = shell.notebook.next_entry_id;
        shell.notebook.next_entry_id +%= 1;
        shell.notebook.entries.appendAssumeCapacity(.{ .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = created_at_ms orelse io_mod.milliTimestamp(),
            .bytes = prepared_record.placeholder,
            .class = .command_output,
        } });
        const previous_live = block.live_entry_ids.last();
        const previous_line = if (block.lines.items.len > 0) block.lines.items[block.lines.items.len - 1].entry_id else null;
        const had_lines = block.lines.items.len > 0;
        block.lines.appendAssumeCapacity(.{
            .stream = batch.stream,
            .text = prepared_record.text,
            .record_ordinal = first_record_ordinal +| record_index,
            .entry_id = entry_id,
            .terminated = true,
        });
        block.live_entry_ids.appendAssumeCapacity(entry_id);
        if (block.entry_id_order == .ordered) {
            if (previous_live) |previous| {
                if (previous > entry_id) block.entry_id_order = .unknown;
            }
            if (had_lines and (previous_line == null or previous_line.? > entry_id)) {
                block.entry_id_order = .unknown;
            }
        }
        block.retained_text_bytes +|= prepared_record.text.len;
        if (first_entry_id == null) first_entry_id = entry_id;
    }
    batch.records.clearRetainingCapacity();
    if (retained_count > 0) replaceable_line.end(&shell.notebook);
    refreshBlockIndex(shell, batch.block_index);

    const dropped_count = batch.total_record_count - retained_count;
    block.total_lines +|= batch.total_record_count;
    if (dropped_count > 0 and !block.retention_overflow) {
        block.retention_overflow = true;
        block.overflow_line_index = block.lines.items.len;
        debug_trace.logf(
            "command_output",
            "command output retention cap reached retained={d} cap={d}; subsequent records count only",
            .{ retainedCommandOutputBytes(shell, batch.block_index), commandOutputRetentionCap(shell) },
        );
    }
    requestTranscriptPaint(
        shell,
        first_entry_id orelse commandBlockEntryId(block.*),
    );
    return first_entry_id;
}

pub fn writeCommandOutputChunk(shell: anytype, alloc: Allocator, metrics: *Metrics, styles: Styles, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
    return writeCommandOutputChunkForLifecycle(
        shell,
        alloc,
        metrics,
        styles,
        null,
        stream,
        text,
        record,
    );
}

pub fn writeCommandOutputChunkForLifecycle(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
) !void {
    if (text.len == 0) return;
    const Runtime = @TypeOf(shell.*);
    if (record and comptime @hasDecl(Runtime, "writeRecordedCommandOutputChunkAtomic")) {
        const entry_id = try shell.writeRecordedCommandOutputChunkAtomic(
            alloc,
            metrics,
            styles,
            lifecycle_id,
            stream,
            text,
        );
        if (entry_id != null and comptime @hasDecl(Runtime, "forgetShimmer")) {
            shell.forgetShimmer();
        }
        return;
    }

    _ = try writeCommandOutputChunkUncommitted(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        record,
    );
}

pub fn writeCommandOutputChunkUncommitted(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
) !?u32 {
    return writeCommandOutputChunkAt(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        record,
        null,
    );
}

fn writeCommandOutputChunkAt(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    created_at_ms: ?i64,
) !?u32 {
    var mutation = try prepareCommandOutputMutation(
        shell,
        alloc,
        lifecycle_id,
        stream,
        text,
        record,
    );
    defer mutation.deinit(alloc);
    return applyPreparedCommandOutputMutationAt(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        record,
        &mutation,
        created_at_ms,
    );
}

pub fn writeCommandOutputChunkDetached(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    created_at_ms: i64,
) !?u32 {
    return writeCommandOutputChunkAt(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        record,
        created_at_ms,
    );
}

pub fn flushCommandOutputSummary(shell: anytype, alloc: Allocator, metrics: *Metrics, styles: Styles, record: bool) !void {
    return flushCommandOutputSummaryForLifecycle(
        shell,
        alloc,
        metrics,
        styles,
        null,
        record,
    );
}

pub fn flushCommandOutputSummaryForLifecycle(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    record: bool,
) !void {
    const Runtime = @TypeOf(shell.*);
    if (record and comptime @hasDecl(Runtime, "flushRecordedCommandOutputSummaryAtomic")) {
        if (commandOutputBlockIndexForLifecycle(shell, lifecycle_id) != null) {
            return shell.flushRecordedCommandOutputSummaryAtomic(
                alloc,
                metrics,
                styles,
                lifecycle_id,
            );
        }
    }

    _ = try flushCommandOutputSummaryUncommitted(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        record,
    );
}

pub fn openCommandOutputLifecycleId(
    shell: anytype,
) ?types.ToolLifecycleId {
    const index = shell.notebook.command_output_display.open_command_block orelse return null;
    if (index >= shell.notebook.command_output_blocks.items.len) return null;
    return shell.notebook.command_output_blocks.items[index].lifecycle_id;
}

pub fn flushCommandOutputSummaryUncommitted(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    record: bool,
) !bool {
    _ = metrics;
    setCommandOutputRenderPolicy(shell, styles);

    const block_index = commandOutputBlockIndexForLifecycle(
        shell,
        lifecycle_id,
    ) orelse return false;
    const was_displayed = shell.notebook.command_output_display.open_command_block == block_index;
    try finishCommandOutputBlock(
        shell,
        alloc,
        block_index,
        record,
        null,
    );
    var retention_changed = false;
    if (record) {
        // Completion makes the block pruneable; retention must not treat
        // a terminal count-only block as still active.
        if (was_displayed) {
            shell.notebook.command_output_display.open_command_block = null;
        }
        retention_changed = try consolidateCommandOutputBlock(
            shell,
            alloc,
            block_index,
        );
    } else {
        removeCommandOutputBlock(shell, alloc, block_index);
    }
    if (was_displayed) shell.notebook.command_output_display = .{};
    return retention_changed;
}

/// Finish one detached historical command block without rebuilding or
/// retaining the growing transcript. A resume projection synchronizes all
/// command entries once during finalization.
pub fn flushCommandOutputSummaryDetached(
    shell: anytype,
    alloc: Allocator,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    created_at_ms: i64,
) !void {
    setCommandOutputRenderPolicy(shell, styles);
    const block_index = commandOutputBlockIndexForLifecycle(
        shell,
        lifecycle_id,
    ) orelse return;
    const was_displayed = shell.notebook.command_output_display.open_command_block == block_index;
    try finishCommandOutputBlock(shell, alloc, block_index, true, created_at_ms);
    if (was_displayed) shell.notebook.command_output_display.open_command_block = null;
    try sealCommandOutputBlock(shell, alloc, block_index);
    if (was_displayed) {
        shell.notebook.command_output_display = .{};
        markCommandOutputStateDirty(shell);
    }
    // The block's entries wait for the resume's finish step to sync them.
    markCommandEntriesUnsynced(shell);
}

/// Notes that some block's entries may not show what it renders, with no
/// block marked stale for it, so the next sync syncs every block.
fn markCommandEntriesUnsynced(shell: anytype) void {
    if (comptime hasNotebookField(@TypeOf(shell.*), "command_entries_sync_key")) shell.notebook.command_entries_sync_key = null;
}

/// The columns command output renders at before the first layout.
const fallback_command_output_cols: u16 = 80;

fn commandOutputCols(shell: anytype) u16 {
    return if (shell.layout.cols > 0) shell.layout.cols else fallback_command_output_cols;
}

/// What every block's entries were last rendered for: the columns and the
/// styles. A change to either changes every block's render.
fn commandEntriesSyncKey(shell: anytype) u64 {
    var hasher = std.hash.Wyhash.init(0);
    std.hash.autoHash(&hasher, commandOutputCols(shell));
    std.hash.autoHashStrat(&hasher, shell.command_output_render, .Deep);
    return hasher.final();
}

fn noteCommandEntriesSynced(shell: anytype) void {
    if (comptime hasNotebookField(@TypeOf(shell.*), "command_entries_sync_key")) shell.notebook.command_entries_sync_key = commandEntriesSyncKey(shell);
}

/// Whether every block not marked stale shows what it renders now, so a
/// sync needs to render only the stale blocks.
fn commandEntriesSynced(shell: anytype) bool {
    if (comptime !hasNotebookField(@TypeOf(shell.*), "command_entries_sync_key")) return false;
    const key = shell.notebook.command_entries_sync_key orelse return false;
    return key == commandEntriesSyncKey(shell);
}

pub fn commandOutputEntriesSynced(shell: anytype) bool {
    return commandEntriesSynced(shell);
}

/// Finishes and seals a recorded command block for the in-place summary
/// completion path. The caller holds a rollback snapshot of the block and
/// entries; only the active block changes until the cache rebuild.
pub fn finishCommandOutputBlockForFlush(shell: anytype, alloc: Allocator, block_index: usize) !void {
    try finishCommandOutputBlock(shell, alloc, block_index, true, null);
}

pub fn sealCommandOutputBlockForFlush(shell: anytype, alloc: Allocator, block_index: usize) !void {
    try sealCommandOutputBlock(shell, alloc, block_index);
}

fn finishCommandOutputBlock(
    shell: anytype,
    alloc: Allocator,
    block_index: usize,
    record: bool,
    created_at_ms: ?i64,
) !void {
    const Shell = @TypeOf(shell.*);
    inline for ([_]command_output_content.Stream{ .stdout, .stderr }) |stream| {
        // The decoder's finish changes the block as it goes, with no undo;
        // the sink notes the block before its first change.
        var sink = CommandOutputRecordSink(Shell){
            .shell = shell,
            .alloc = alloc,
            .block_index = block_index,
            .stream = stream,
            .record = record,
            .created_at_ms = created_at_ms,
        };
        defer sink.pending_bytes.deinit(alloc);
        const content_stream: command_output_content.Stream = switch (stream) {
            .stdout => .stdout,
            .stderr => .stderr,
        };
        try shell.notebook.command_output_blocks.items[block_index]
            .decoders[streamIndex(content_stream)]
            .finish(&sink);
        try sink.flushPending();
        const stream_index = commandStreamIndex(stream);
        try discardEmptyProvisionalRecord(
            shell,
            alloc,
            block_index,
            stream_index,
        );
        closeOpenRecord(shell, block_index, stream_index);
    }
}

/// Ends the stream's open record, and notes the block only when it had one.
fn closeOpenRecord(shell: anytype, block_index: usize, stream_index: usize) void {
    var block = &shell.notebook.command_output_blocks.items[block_index];
    const has_open_record = block.open_line_indices[stream_index] != null or
        block.overflow_open_records[stream_index] or
        block.overflow_record_visible[stream_index];
    if (!has_open_record) return;
    noteBlock(shell, block_index);
    block.open_line_indices[stream_index] = null;
    if (block.overflow_open_records[stream_index] and
        !block.overflow_record_visible[stream_index])
    {
        block.total_lines -|= 1;
    }
    block.overflow_open_records[stream_index] = false;
    block.overflow_record_visible[stream_index] = false;
}

fn discardEmptyProvisionalRecord(
    shell: anytype,
    alloc: Allocator,
    block_index: usize,
    stream_index: usize,
) !void {
    var block = &shell.notebook.command_output_blocks.items[block_index];
    const line_index = block.open_line_indices[stream_index] orelse return;
    const line = block.lines.items[line_index];
    if (line.visible or line.terminated or line.text.len > 0) return;
    noteBlock(shell, block_index);

    if (line.entry_id) |entry_id| {
        const ids = [_]u32{entry_id};
        removeRawEntriesByIds(shell, alloc, &ids);
        removeEntryId(&block.live_entry_ids, entry_id);
        removeEntryId(&block.source_entry_ids, entry_id);
    }
    alloc.free(line.text);
    _ = block.lines.orderedRemove(line_index);
    block.total_lines -|= 1;
    for (&block.open_line_indices) |*open_index| {
        if (open_index.*) |open| {
            if (open == line_index) {
                open_index.* = null;
            } else if (open > line_index) {
                open_index.* = open - 1;
            }
        }
    }
    if (block.overflow_line_index) |overflow_index| {
        block.overflow_line_index = if (overflow_index == line_index)
            null
        else if (overflow_index > line_index)
            overflow_index - 1
        else
            overflow_index;
    }
    refreshBlockIndex(shell, block_index);
}

/// The ids a trim takes out of a block's two id lists: one use of each id
/// for each dropped line, sorted, with a flag for each use and list.
const IdRemovals = struct {
    ids: []u32,
    taken: std.EnumArray(IdList, []bool),

    const IdList = enum { live, source };

    fn init(alloc: Allocator, dropped: []const ?u32) !IdRemovals {
        var count: usize = 0;
        for (dropped) |id| count += @intFromBool(id != null);
        const ids = try alloc.alloc(u32, count);
        errdefer alloc.free(ids);
        const live_taken = try alloc.alloc(bool, count);
        errdefer alloc.free(live_taken);
        const source_taken = try alloc.alloc(bool, count);
        var filled: usize = 0;
        for (dropped) |maybe_id| if (maybe_id) |id| {
            ids[filled] = id;
            filled += 1;
        };
        sort_utils.sort(u32, ids, {}, std.sort.asc(u32));
        @memset(live_taken, false);
        @memset(source_taken, false);
        return .{ .ids = ids, .taken = .init(.{ .live = live_taken, .source = source_taken }) };
    }

    fn deinit(self: *IdRemovals, alloc: Allocator) void {
        alloc.free(self.ids);
        for (self.taken.values) |taken| alloc.free(taken);
    }

    /// Takes one use of `id` for list `which`, when one is left.
    fn take(self: *IdRemovals, id: u32, which: IdList) bool {
        const taken = self.taken.get(which);
        var low: usize = 0;
        var high = self.ids.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.ids[middle] < id) low = middle + 1 else high = middle;
        }
        while (low < self.ids.len and self.ids[low] == id) : (low += 1) {
            if (taken[low]) continue;
            taken[low] = true;
            return true;
        }
        return false;
    }
};

/// Removes from `ids`, in one pass, the first uses of each id that
/// `removals` holds for list `which`: what calling `removeEntryId` once for
/// each use does, without a scan and a shift for each call. It allocates
/// nothing.
fn removeEachIdsFirstUses(ids: *std.ArrayList(u32), removals: *IdRemovals, which: IdRemovals.IdList) void {
    if (removals.ids.len == 0) return;
    var kept: usize = 0;
    for (ids.items) |id| {
        if (builtin.is_test) id_list_steps_for_test += 1;
        if (removals.take(id, which)) continue;
        ids.items[kept] = id;
        kept += 1;
    }
    ids.shrinkRetainingCapacity(kept);
}

/// Id list elements read or moved by `removeEachIdsFirstUses` and
/// `removeEntryId`, in tests.
pub threadlocal var id_list_steps_for_test: usize = 0;

fn removeEntryId(ids: *std.ArrayList(u32), entry_id: u32) void {
    for (ids.items, 0..) |candidate, index| {
        if (builtin.is_test) id_list_steps_for_test += 1;
        if (candidate != entry_id) continue;
        // The removal shifts every id after it.
        if (builtin.is_test) id_list_steps_for_test += ids.items.len - index - 1;
        _ = ids.orderedRemove(index);
        return;
    }
}

pub fn trimRetainedCommandOutputLine(
    shell: anytype,
    alloc: Allocator,
    block_index: usize,
    line_index: usize,
) !bool {
    var block = &shell.notebook.command_output_blocks.items[block_index];
    for (block.open_line_indices) |open_index| {
        if (open_index == line_index) return false;
    }
    const line = block.lines.items[line_index];
    const entry_id = line.entry_id;
    var empty_anchor_bytes: ?[]u8 = null;
    errdefer if (empty_anchor_bytes) |bytes| alloc.free(bytes);
    if (entry_id != null and rawEntryIndex(shell, entry_id.?) != null) {
        try block.pruned_ranges.ensureUnusedCapacity(alloc, 1);
        empty_anchor_bytes = try alloc.alloc(u8, 0);
    }
    noteBlock(shell, block_index);

    std.debug.assert(block.retained_text_bytes >= line.text.len);
    block.retained_text_bytes -= line.text.len;
    alloc.free(line.text);
    _ = block.lines.orderedRemove(line_index);
    for (&block.open_line_indices) |*open_index| {
        if (open_index.*) |open| {
            if (open > line_index) open_index.* = open - 1;
        }
    }
    if (entry_id) |id| {
        removeEntryId(&block.live_entry_ids, id);
        removeEntryId(&block.source_entry_ids, id);
        if (empty_anchor_bytes) |bytes| {
            const entry_index = rawEntryIndex(shell, id).?;
            var raw = &shell.notebook.entries.items[entry_index].raw_bytes;
            const class_changed = raw.class != .command_output;
            alloc.free(raw.bytes);
            raw.bytes = bytes;
            if (class_changed) {
                derived.noteMoved(&shell.notebook, entry_index);
                invalidateBlockRelevance(shell, block_index);
            }
            raw.class = .command_output;
            empty_anchor_bytes = null;
            block.pruned_ranges.appendAssumeCapacity(.{
                .anchor_entry_id = id,
                .start_record = line.record_ordinal,
                .end_record = line.record_ordinal +| 1,
            });
        }
    }
    _ = coalesceCommandOutputPrunedRanges(shell, alloc, block_index);
    block.retention_overflow = true;
    block.overflow_line_index = if (block.overflow_line_index) |overflow_index|
        @min(overflow_index, line_index)
    else
        line_index;
    if (block.lines.items.len == 0 and block.pruned_ranges.items.len > 0) {
        markCommandOutputStateDirty(shell);
    }
    refreshBlockIndex(shell, block_index);
    return true;
}

fn ensureOpenCommandOutputBlock(
    shell: anytype,
    alloc: Allocator,
    lifecycle_id: ?types.ToolLifecycleId,
) !usize {
    if (commandOutputBlockIndexForLifecycle(shell, lifecycle_id)) |index| {
        if (shell.notebook.command_output_display.open_command_block != index) {
            debug_trace.logf(
                "command_output",
                "switching command output display to matching lifecycle",
                .{},
            );
        }
        if (shell.notebook.command_output_display.open_command_block) |previous| {
            if (previous != index) markCommandOutputStateDirty(shell);
        }
        shell.notebook.command_output_display.open_command_block = index;
        return index;
    }
    try prepareBlockIndexAppend(shell, alloc);
    const owned_lifecycle_id = try dupeLifecycleId(alloc, lifecycle_id);
    errdefer if (owned_lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    try shell.notebook.command_output_blocks.append(alloc, .{
        .lifecycle_id = owned_lifecycle_id,
        .override_relevance = .none,
        .entry_id_order = .ordered,
    });
    const index = shell.notebook.command_output_blocks.items.len - 1;
    registerAppendedBlock(shell, index);
    if (shell.notebook.command_output_display.open_command_block != null) {
        markCommandOutputStateDirty(shell);
    }
    shell.notebook.command_output_display.open_command_block = index;
    return index;
}

/// The oldest (first) block matching `lifecycle_id`. Uses the index only when
/// it is synced and has no duplicate lifecycles; otherwise scans forward to
/// preserve pre-index ordering.
pub fn commandOutputFirstBlockIndexForLifecycle(
    shell: anytype,
    lifecycle_id: ?types.ToolLifecycleId,
) ?usize {
    const id = lifecycle_id orelse return null;
    const blocks = shell.notebook.command_output_blocks.items;
    if (comptime hasBlockIndex(@TypeOf(shell.*))) {
        const index = &shell.notebook.command_output_index;
        if (index.synced(blocks.len) and !index.duplicate_lifecycles) {
            if (index.by_lifecycle.getContext(id, .{})) |block_index| {
                if (block_index < blocks.len and sameLifecycleId(blocks[block_index].lifecycle_id, id)) {
                    return block_index;
                }
            }
        }
    }
    for (blocks, 0..) |block, index| {
        if (sameLifecycleId(block.lifecycle_id, id)) return index;
    }
    return null;
}

pub fn commandOutputBlockIndexForLifecycle(
    shell: anytype,
    lifecycle_id: ?types.ToolLifecycleId,
) ?usize {
    if (shell.notebook.command_output_display.open_command_block) |index| {
        if (index < shell.notebook.command_output_blocks.items.len and sameLifecycleId(
            shell.notebook.command_output_blocks.items[index].lifecycle_id,
            lifecycle_id,
        )) return index;
    }
    if (lifecycle_id == null) return null;
    const blocks = shell.notebook.command_output_blocks.items;
    if (comptime hasBlockIndex(@TypeOf(shell.*))) {
        const index = &shell.notebook.command_output_index;
        if (index.synced(blocks.len) and !index.duplicate_lifecycles) {
            if (index.by_lifecycle.getContext(lifecycle_id.?, .{})) |block_index| {
                if (block_index < blocks.len and sameLifecycleId(blocks[block_index].lifecycle_id, lifecycle_id)) {
                    return block_index;
                }
            }
        }
    }
    var index = blocks.len;
    while (index > 0) {
        index -= 1;
        if (sameLifecycleId(blocks[index].lifecycle_id, lifecycle_id)) return index;
    }
    return null;
}

fn CommandOutputRecordSink(comptime Shell: type) type {
    return struct {
        shell: *Shell,
        alloc: Allocator,
        block_index: usize,
        stream: command_output_content.Stream,
        record: bool,
        created_at_ms: ?i64,
        first_entry_id: ?u32 = null,
        // During one decode only this sink adds descriptors. Text remains
        // live on the block because a carriage return can replace it.
        descriptor_bytes_held: ?usize = null,
        pending_line_index: ?usize = null,
        pending_bytes: std.ArrayList(u8) = .empty,
        undo: ?*DecodeUndo = null,
        block_noted: bool = false,

        const Self = @This();
        const RecordTarget = union(enum) {
            retained: usize,
            dropped,
        };

        pub fn appendText(self: *Self, bytes: []const u8) !void {
            if (bytes.len == 0) return;
            const target = try self.ensureOpenRecord();
            switch (target) {
                .dropped => {
                    const visible = &self.shell.notebook.command_output_blocks.items[self.block_index]
                        .overflow_record_visible[commandStreamIndex(self.stream)];
                    if (!visible.*) self.noteChange();
                    visible.* = true;
                    return;
                },
                .retained => |line_index| {
                    var block = &self.shell.notebook.command_output_blocks.items[self.block_index];
                    const stream_index = commandStreamIndex(self.stream);
                    if (!block.lines.items[line_index].visible) self.noteChange();
                    block.lines.items[line_index].visible = true;
                    if (block.overflow_open_records[stream_index]) return;
                    if (self.pending_line_index != null and
                        self.pending_line_index.? != line_index)
                    {
                        try self.flushPending();
                    }
                    self.pending_line_index = line_index;
                    const pending_len = try std.math.add(
                        usize,
                        self.pending_bytes.items.len,
                        bytes.len,
                    );
                    if (!self.canRetain(pending_len)) {
                        try self.flushPending();
                        self.noteChange();
                        self.traceOverflowTransition(block.retention_overflow);
                        block.retention_overflow = true;
                        block.overflow_line_index = if (block.overflow_line_index) |index|
                            @min(index, line_index)
                        else
                            line_index;
                        block.overflow_open_records[stream_index] = true;
                        return;
                    }
                    try self.pending_bytes.appendSlice(self.alloc, bytes);
                },
            }
        }

        pub fn finishLine(self: *Self) !void {
            const target = try self.ensureOpenRecord();
            const stream_index = commandStreamIndex(self.stream);
            try self.flushPending();
            // An open record always ends here: a retained one clears its line
            // index, and a dropped one its overflow mark.
            self.noteChange();
            switch (target) {
                .retained => |line_index| {
                    const line = &self.shell.notebook.command_output_blocks.items[self.block_index]
                        .lines.items[line_index];
                    line.visible = true;
                    line.terminated = true;
                },
                .dropped => {
                    self.shell.notebook.command_output_blocks.items[self.block_index]
                        .overflow_record_visible[stream_index] = true;
                },
            }
            var block = &self.shell.notebook.command_output_blocks.items[self.block_index];
            block.open_line_indices[stream_index] = null;
            block.overflow_open_records[stream_index] = false;
            block.overflow_record_visible[stream_index] = false;
        }

        pub fn replaceLine(self: *Self) !void {
            const stream_index = commandStreamIndex(self.stream);
            var block = &self.shell.notebook.command_output_blocks.items[self.block_index];
            const line_index = block.open_line_indices[stream_index] orelse {
                // A descriptor-capped record has no retained line to clear,
                // but it is still the same logical record after a bare CR.
                // Keep the open marker so the replacement bytes do not count
                // a second record.
                if (block.overflow_record_visible[stream_index]) self.noteChange();
                block.overflow_record_visible[stream_index] = false;
                return;
            };
            if (self.pending_line_index == line_index) {
                self.pending_bytes.clearRetainingCapacity();
                self.pending_line_index = null;
            } else {
                try self.flushPending();
            }
            const old_text = block.lines.items[line_index].text;
            const replacement = try self.alloc.alloc(u8, 0);
            self.noteChange();
            block.lines.items[line_index].text = replacement;
            self.releaseText(old_text);
            block.lines.items[line_index].terminated = false;
            block.retained_text_bytes -|= old_text.len;
            block.overflow_open_records[stream_index] = false;
            block.overflow_record_visible[stream_index] = false;
            if (block.overflow_line_index == line_index and
                block.total_lines == block.lines.items.len)
            {
                block.overflow_line_index = null;
                block.retention_overflow = false;
            }
        }

        fn ensureOpenRecord(self: *Self) !RecordTarget {
            const stream_index = commandStreamIndex(self.stream);
            var block = &self.shell.notebook.command_output_blocks.items[self.block_index];
            if (block.open_line_indices[stream_index]) |line_index| {
                return .{ .retained = line_index };
            }
            if (block.overflow_open_records[stream_index]) return .dropped;

            const record_ordinal = block.total_lines;
            const total_lines = try std.math.add(usize, block.total_lines, 1);
            self.noteChange();
            block.total_lines = total_lines;
            const entry_descriptor_bytes: usize = if (self.record)
                command_output_entry_descriptor_bytes +|
                    command_output_source_id_descriptor_bytes
            else
                0;
            const descriptor_bytes = command_output_line_descriptor_bytes +|
                entry_descriptor_bytes;
            if (!self.canRetain(descriptor_bytes)) {
                self.traceOverflowTransition(block.retention_overflow);
                block.retention_overflow = true;
                if (block.overflow_line_index == null) {
                    block.overflow_line_index = block.lines.items.len;
                }
                block.overflow_open_records[stream_index] = true;
                block.overflow_record_visible[stream_index] = false;
                return .dropped;
            }

            var entry_id: ?u32 = null;
            if (self.record) {
                const placeholder = try self.alloc.alloc(u8, 0);
                var placeholder_owned = true;
                errdefer if (placeholder_owned) self.alloc.free(placeholder);
                entry_id = if (self.created_at_ms) |created_at_ms|
                    try self.shell.appendRawBytesEntryClassifiedAt(
                        self.alloc,
                        placeholder,
                        .command_output,
                        created_at_ms,
                    )
                else
                    try self.shell.appendRawBytesEntryClassified(
                        self.alloc,
                        placeholder,
                        .command_output,
                    );
                placeholder_owned = false;
                const previous_live = block.live_entry_ids.last();
                try block.live_entry_ids.append(self.alloc, entry_id.?);
                if (block.entry_id_order == .ordered) {
                    if (previous_live) |previous| {
                        if (previous > entry_id.?) block.entry_id_order = .unknown;
                    }
                }
                if (self.first_entry_id == null) self.first_entry_id = entry_id;
            }

            const line_text = try self.alloc.alloc(u8, 0);
            var line_text_owned = true;
            errdefer if (line_text_owned) self.alloc.free(line_text);
            const previous_line_entry = if (block.lines.items.len > 0) block.lines.items[block.lines.items.len - 1].entry_id else null;
            const had_lines = block.lines.items.len > 0;
            try block.lines.append(self.alloc, .{
                .stream = self.stream,
                .text = line_text,
                .record_ordinal = record_ordinal,
                .entry_id = entry_id,
                .visible = false,
            });
            if (block.entry_id_order == .ordered) {
                if (entry_id == null) {
                    block.entry_id_order = .unknown;
                } else if (had_lines and previous_line_entry != null and previous_line_entry.? > entry_id.?) {
                    block.entry_id_order = .unknown;
                }
            }
            if (self.descriptor_bytes_held) |held| self.descriptor_bytes_held = held +| descriptor_bytes;
            line_text_owned = false;
            const line_index = block.lines.items.len - 1;
            block.open_line_indices[stream_index] = line_index;
            refreshBlockIndex(self.shell, self.block_index);
            return .{ .retained = line_index };
        }

        fn beginRecord(self: *Self) !void {
            _ = try self.ensureOpenRecord();
        }

        fn flushPending(self: *Self) !void {
            const line_index = self.pending_line_index orelse return;
            defer {
                self.pending_bytes.clearRetainingCapacity();
                self.pending_line_index = null;
            }
            if (self.pending_bytes.items.len == 0) return;
            var block = &self.shell.notebook.command_output_blocks.items[self.block_index];
            const old_text = block.lines.items[line_index].text;
            const replacement = try self.alloc.alloc(
                u8,
                try std.math.add(usize, old_text.len, self.pending_bytes.items.len),
            );
            @memcpy(replacement[0..old_text.len], old_text);
            @memcpy(replacement[old_text.len..], self.pending_bytes.items);
            self.noteChange();
            self.releaseText(old_text);
            block.lines.items[line_index].text = replacement;
            block.retained_text_bytes = try std.math.add(
                usize,
                block.retained_text_bytes,
                self.pending_bytes.items.len,
            );
        }

        /// Notes the block before the sink's first change to it, so a decode
        /// that changes nothing, or fails before it does, leaves the dirty
        /// floor as it was
        /// (`tests/tla/incremental_transcript/IncrementalTranscript.tla`
        /// `Fail`).
        fn noteChange(self: *Self) void {
            if (self.block_noted) return;
            self.block_noted = true;
            noteBlock(self.shell, self.block_index);
        }

        fn releaseText(self: *Self, text: []u8) void {
            if (self.undo) |undo| if (undo.keepsText(text)) return;
            self.alloc.free(text);
        }

        fn canRetain(self: *Self, additional_bytes: usize) bool {
            const cap = commandOutputRetentionCap(self.shell);
            if (cap == std.math.maxInt(usize)) return true;
            const block = &self.shell.notebook.command_output_blocks.items[self.block_index];
            if (self.descriptor_bytes_held == null) {
                const bound = commandOutputBlockRetainedBytesBound(block.*);
                if (fitsUnderCap(bound, additional_bytes, cap)) return true;
                self.descriptor_bytes_held = commandOutputBlockRetainedBytes(block.*) - block.retained_text_bytes;
            }
            const retained = self.descriptor_bytes_held.? +| block.retained_text_bytes;
            return fitsUnderCap(retained, additional_bytes, cap);
        }

        fn traceOverflowTransition(self: *Self, already_overflowed: bool) void {
            if (already_overflowed) return;
            const cap = commandOutputRetentionCap(self.shell);
            const retained = retainedCommandOutputBytes(self.shell, self.block_index);
            debug_trace.logf(
                "command_output",
                "command output retention cap reached retained={d} cap={d}; subsequent records count only",
                .{ retained, cap },
            );
        }
    };
}

/// True when `Shell` keeps its transcript content in a `notebook` field that
/// has `name`.
fn hasNotebookField(comptime Shell: type, comptime name: []const u8) bool {
    if (!@hasField(Shell, "notebook")) return false;
    return @hasField(@FieldType(Shell, "notebook"), name);
}

fn commandOutputRetentionCap(shell: anytype) usize {
    const Shell = @TypeOf(shell.*);
    return if (comptime hasNotebookField(Shell, "command_output_block_cap"))
        shell.notebook.command_output_block_cap
    else
        std.math.maxInt(usize);
}

/// What one command's output holds in memory. Each command is bounded on its
/// own: the transcript window holds a whole compaction cycle, so the
/// transcript's total is not the measure.
fn retainedCommandOutputBytes(shell: anytype, block_index: usize) usize {
    if (commandOutputRetentionCap(shell) == std.math.maxInt(usize)) return 0;
    return commandOutputBlockRetainedBytes(shell.notebook.command_output_blocks.items[block_index]);
}

test "command output admission measures only its own command" {
    const Shell = struct {
        notebook: struct {
            command_output_block_cap: usize = 1000,
            command_output_blocks: std.ArrayList(CommandOutputBlock) = .empty,
        } = .{},
    };
    var shell: Shell = .{};
    defer shell.notebook.command_output_blocks.deinit(std.testing.allocator);
    try shell.notebook.command_output_blocks.append(std.testing.allocator, .{ .retained_text_bytes = 100 });
    try shell.notebook.command_output_blocks.append(std.testing.allocator, .{});

    // An earlier command's output does not count against a new one.
    try std.testing.expectEqual(@as(usize, 100), retainedCommandOutputBytes(&shell, 0));
    try std.testing.expectEqual(@as(usize, 0), retainedCommandOutputBytes(&shell, 1));
    // Unbounded, nothing is measured.
    shell.notebook.command_output_block_cap = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(usize, 0), retainedCommandOutputBytes(&shell, 0));
}

fn commandStreamIndex(stream: command_output_content.Stream) usize {
    return switch (stream) {
        .stdout => 0,
        .stderr => 1,
    };
}

fn streamIndex(stream: command_output_content.Stream) usize {
    return switch (stream) {
        .stdout => 0,
        .stderr => 1,
    };
}

pub fn sameLifecycleId(
    lhs: ?types.ToolLifecycleId,
    rhs: ?types.ToolLifecycleId,
) bool {
    if (lhs) |left| {
        const right = rhs orelse return false;
        return left.eql(right);
    }
    return rhs == null;
}

fn dupeLifecycleId(
    alloc: Allocator,
    lifecycle_id: ?types.ToolLifecycleId,
) !?types.ToolLifecycleId {
    const id = lifecycle_id orelse return null;
    return .{
        .turn_id = id.turn_id,
        .step_id = id.step_id,
        .call_id = try alloc.dupe(u8, id.call_id),
    };
}

fn consolidateCommandOutputBlock(
    shell: anytype,
    alloc: Allocator,
    index: usize,
) !bool {
    try shell.assertCanMutateTranscript();

    try sealCommandOutputBlock(shell, alloc, index);

    _ = try syncCommandOutputBlockEntriesAt(shell, alloc, index);

    if (comptime @hasDecl(@TypeOf(shell.*), "rebuildTranscriptCacheAfterStructuredRewrite")) {
        try shell.rebuildTranscriptCacheAfterStructuredRewrite(
            alloc,
            "command output consolidation",
        );
    } else {
        try shell.rebuildTranscriptCacheFromEntries(alloc, "command output consolidation");
    }
    shell.recomputeCursorFromTranscript();
    requestTranscriptPaint(shell, null);
    if (comptime @hasDecl(@TypeOf(shell.*), "pruneOrphanedCommandStateAndReport")) {
        return shell.pruneOrphanedCommandStateAndReport(alloc);
    }
    try shell.pruneOrphanedCommandState(alloc);
    return false;
}

fn sealCommandOutputBlock(
    shell: anytype,
    alloc: Allocator,
    index: usize,
) !void {
    var block = &shell.notebook.command_output_blocks.items[index];
    try block.source_entry_ids.ensureUnusedCapacity(alloc, block.live_entry_ids.items.len);
    const entry_id = firstHeldSourceEntryId(shell, block.*) orelse
        firstHeldEntryId(shell, block.live_entry_ids.items) orelse
        firstHeldPrunedAnchor(shell, block.*);
    if (block.live_entry_ids.items.len > 0 or block.entry_id != entry_id) noteBlock(shell, index);
    if (block.entry_id_order == .ordered and
        block.source_entry_ids.items.len > 0 and
        block.live_entry_ids.items.len > 0 and
        block.source_entry_ids.items[block.source_entry_ids.items.len - 1] > block.live_entry_ids.items[0])
    {
        block.entry_id_order = .unknown;
    }
    block.source_entry_ids.appendSliceAssumeCapacity(block.live_entry_ids.items);
    block.live_entry_ids.clearRetainingCapacity();
    block.entry_id = entry_id;
    refreshBlockIndex(shell, index);
    if (entry_id) |id| {
        if (comptime @hasDecl(@TypeOf(shell.*), "attachCommandOutputEntryForLifecycle")) {
            shell.attachCommandOutputEntryForLifecycle(block.lifecycle_id, id);
        }
    }
    if (entry_id) |retained_entry_id| {
        if (comptime @hasDecl(@TypeOf(shell.*), "fullTranscriptAnchorEntryId") and
            @hasDecl(@TypeOf(shell.*), "retargetFullTranscriptAnchor"))
        {
            if (shell.fullTranscriptAnchorEntryId()) |full_anchor_entry_id| {
                if (containsEntryId(block.source_entry_ids.items, full_anchor_entry_id) and
                    rawEntryIndex(shell, full_anchor_entry_id) == null)
                {
                    shell.retargetFullTranscriptAnchor(retained_entry_id);
                }
            }
        }
    }
}

fn firstHeldSourceEntryId(shell: anytype, block: CommandOutputBlock) ?u32 {
    return firstHeldEntryId(shell, block.source_entry_ids.items);
}

fn firstHeldEntryId(shell: anytype, entry_ids: []const u32) ?u32 {
    for (entry_ids) |entry_id| {
        if (rawEntryIndex(shell, entry_id) != null) return entry_id;
    }
    return null;
}

/// A block whose lines were all pruned shows its rows only on its pruned
/// ranges' anchors, so one of them stands for it.
fn firstHeldPrunedAnchor(shell: anytype, block: CommandOutputBlock) ?u32 {
    for (block.pruned_ranges.items) |range| {
        if (rawEntryIndex(shell, range.anchor_entry_id) != null) return range.anchor_entry_id;
    }
    return null;
}

fn rawEntryIndex(shell: anytype, id: u32) ?usize {
    for (shell.notebook.entries.items, 0..) |entry, index| {
        if (entry == .raw_bytes and entry.raw_bytes.id == id) return index;
    }
    return null;
}

fn markCommandOutputStateDirty(shell: anytype) void {
    if (comptime hasNotebookField(@TypeOf(shell.*), "command_output_state_clean")) {
        shell.notebook.command_output_state_clean = false;
    }
}

fn removeRawEntriesByIds(shell: anytype, alloc: Allocator, ids: []const u32) void {
    if (ids.len == 0) return;
    markCommandOutputStateDirty(shell);

    var i: usize = 0;
    while (i < shell.notebook.entries.items.len) {
        const entry = shell.notebook.entries.items[i];
        if (entry == .raw_bytes and containsEntryId(ids, entry.raw_bytes.id)) {
            derived.noteMoved(&shell.notebook, i);
            var removed = shell.notebook.entries.orderedRemove(i);
            removed.deinit(alloc);
            replaceable_line.end(&shell.notebook);
            continue;
        }
        i += 1;
    }
}

fn containsEntryId(ids: []const u32, id: u32) bool {
    for (ids) |candidate| {
        if (candidate == id) return true;
    }
    return false;
}

pub fn isPrunedRangeAnchor(block: CommandOutputBlock, entry_id: u32) bool {
    for (block.pruned_ranges.items) |range| {
        if (range.anchor_entry_id == entry_id) return true;
    }
    return false;
}

fn sortedContains(ids: []const u32, entry_id: u32) bool {
    var low: usize = 0;
    var high = ids.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (ids[middle] < entry_id) {
            low = middle + 1;
        } else if (ids[middle] > entry_id) {
            high = middle;
        } else {
            return true;
        }
    }
    return false;
}

fn sortedLineContains(block: CommandOutputBlock, entry_id: u32) bool {
    var low: usize = 0;
    var high = block.lines.items.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const middle_id = block.lines.items[middle].entry_id orelse {
            // A known-ordered block has no null line entry; a hand-built one
            // that claims order anyway still gets a correct linear answer.
            for (block.lines.items) |line| {
                if (line.entry_id) |id| if (id == entry_id) return true;
            }
            return false;
        };
        if (middle_id < entry_id) {
            low = middle + 1;
        } else if (middle_id > entry_id) {
            high = middle;
        } else {
            return true;
        }
    }
    return false;
}

/// Whether any id `block` shows is in `ids`. Used where the caller scans the
/// block's rows once; ordered membership covers every shown field.
fn commandBlockShowsAnyIdInSet(
    block: CommandOutputBlock,
    ids: *const std.AutoHashMapUnmanaged(u32, void),
) bool {
    if (block.entry_id) |id| if (ids.contains(id)) return true;
    for (block.live_entry_ids.items) |id| if (ids.contains(id)) return true;
    for (block.source_entry_ids.items) |id| if (ids.contains(id)) return true;
    for (block.lines.items) |line| {
        const id = line.entry_id orelse continue;
        if (ids.contains(id)) return true;
    }
    for (block.pruned_ranges.items) |range| {
        if (ids.contains(range.anchor_entry_id)) return true;
    }
    return false;
}

/// Whether `block` shows a line or pruned row on `entry_id`. Blocks built by
/// the command output runtime keep their id lists ascending, so the arrays
/// use binary search; pruned anchors stay linear because a trim can prune any
/// record. A hand-built block whose order is not proven (`entry_id_order` not
/// `.ordered`) falls back to walking every shown id.
pub fn commandBlockOwnsEntry(block: CommandOutputBlock, entry_id: u32) bool {
    if (block.entry_id == entry_id) return true;
    if (block.entry_id_order != .ordered) {
        var ids: ShownEntryIds = .{ .block = &block };
        while (ids.next()) |id| if (id == entry_id) return true;
        return false;
    }
    if (sortedContains(block.live_entry_ids.items, entry_id)) return true;
    if (sortedContains(block.source_entry_ids.items, entry_id)) return true;
    if (sortedLineContains(block, entry_id)) return true;
    for (block.pruned_ranges.items) |range| {
        if (range.anchor_entry_id == entry_id) return true;
    }
    return false;
}

/// Whether `detail` names one of `block`'s entries as its command output.
pub fn commandBlockOwnsDetailOutput(block: CommandOutputBlock, detail: transcript_blocks.ToolDetailRecord) bool {
    const entry_id = detail.command_output_entry_id orelse return false;
    return commandBlockOwnsEntry(block, entry_id);
}

/// Whether `detail` is `block`'s tool detail: the one with the block's
/// lifecycle, or, for a block that no lifecycle owns, one that names an
/// entry of the block as its output.
pub fn isCommandBlockDetail(block: CommandOutputBlock, detail: transcript_blocks.ToolDetailRecord) bool {
    if (block.lifecycle_id) |lifecycle_id| return sameLifecycleId(detail.lifecycle_id, lifecycle_id);
    return commandBlockOwnsDetailOutput(block, detail);
}

fn commandEntriesShareRun(
    shell: anytype,
    block: CommandOutputBlock,
    lhs_entry_id: u32,
    rhs_entry_id: u32,
) bool {
    const lhs_index = rawEntryIndex(shell, lhs_entry_id) orelse return false;
    const rhs_index = rawEntryIndex(shell, rhs_entry_id) orelse return false;
    const start = @min(lhs_index, rhs_index);
    const end = @max(lhs_index, rhs_index);
    for (shell.notebook.entries.items[start + 1 .. end]) |entry| {
        if (!commandBlockOwnsEntry(block, entry.id())) return false;
    }
    return true;
}

fn retargetCommandOutputEntryIdentity(
    shell: anytype,
    block_index: usize,
    removed_entry_id: u32,
    retained_entry_id: u32,
) void {
    noteBlock(shell, block_index);
    var block = &shell.notebook.command_output_blocks.items[block_index];
    if (block.entry_id == removed_entry_id) block.entry_id = retained_entry_id;
    refreshBlockIndex(shell, block_index);
    const Shell = @TypeOf(shell.*);
    if (comptime hasNotebookField(Shell, "tool_details")) {
        for (shell.notebook.tool_details.items) |*detail| {
            if (detail.command_output_entry_id == removed_entry_id) {
                derived.noteEntryId(&shell.notebook, detail.entry_id);
                detail.command_output_entry_id = retained_entry_id;
            }
        }
    }
    if (comptime @hasDecl(Shell, "fullTranscriptAnchorEntryId") and
        @hasDecl(Shell, "retargetFullTranscriptAnchor"))
    {
        if (shell.fullTranscriptAnchorEntryId() == removed_entry_id) {
            shell.retargetFullTranscriptAnchor(retained_entry_id);
        }
    }
}

pub fn coalesceCommandOutputPrunedRanges(
    shell: anytype,
    alloc: Allocator,
    block_index: usize,
) bool {
    var changed = false;
    var left_index: usize = 0;
    while (left_index < shell.notebook.command_output_blocks.items[block_index].pruned_ranges.items.len) {
        var right_index = left_index + 1;
        while (right_index < shell.notebook.command_output_blocks.items[block_index].pruned_ranges.items.len) {
            const block = shell.notebook.command_output_blocks.items[block_index];
            const left = block.pruned_ranges.items[left_index];
            const right = block.pruned_ranges.items[right_index];
            const ordinal_adjacent = left.end_record == right.start_record or
                right.end_record == left.start_record;
            if (!ordinal_adjacent or !commandEntriesShareRun(
                shell,
                block,
                left.anchor_entry_id,
                right.anchor_entry_id,
            )) {
                right_index += 1;
                continue;
            }

            const keep_right = block.entry_id == right.anchor_entry_id and
                block.entry_id != left.anchor_entry_id;
            const retained_entry_id = if (keep_right)
                right.anchor_entry_id
            else
                left.anchor_entry_id;
            const removed_entry_id = if (keep_right)
                left.anchor_entry_id
            else
                right.anchor_entry_id;
            const merged_start = @min(left.start_record, right.start_record);
            const merged_end = @max(left.end_record, right.end_record);

            noteBlock(shell, block_index);
            var mutable_block = &shell.notebook.command_output_blocks.items[block_index];
            mutable_block.pruned_ranges.items[left_index] = .{
                .anchor_entry_id = retained_entry_id,
                .start_record = merged_start,
                .end_record = merged_end,
            };
            _ = mutable_block.pruned_ranges.orderedRemove(right_index);
            const ids = [_]u32{removed_entry_id};
            removeRawEntriesByIds(shell, alloc, &ids);
            retargetCommandOutputEntryIdentity(
                shell,
                block_index,
                removed_entry_id,
                retained_entry_id,
            );
            changed = true;
        }
        left_index += 1;
    }
    return changed;
}

const CompactLinePlan = struct {
    visible_rows: usize = 0,
    hidden: bool = false,
    /// The line's first `visible_rows` rows, from the wrap that counted them,
    /// so the projection draws them without a second wrap. Owned by the plan.
    rows: []u8 = &.{},
};

/// Builds the block-wide compact command projection for the active width.
/// Row admission is physical rather than callback/logical-line based, with at
/// most five rows reserved for command output and its process presentation.
pub fn renderCompactCommandOutput(
    alloc: Allocator,
    block: CommandOutputBlock,
    policy: CommandOutputRenderPolicy,
    cols: u16,
) !CommandOutputProjection {
    return renderCompactCommandOutputWithProcessPresentation(
        alloc,
        block,
        policy,
        cols,
        null,
    );
}

pub fn renderCompactCommandOutputWithProcessPresentation(
    alloc: Allocator,
    block: CommandOutputBlock,
    policy: CommandOutputRenderPolicy,
    cols: u16,
    process_presentation: ?types.CommandProcessPresentation,
) !CommandOutputProjection {
    var projection: CommandOutputProjection = .{};
    errdefer projection.deinit(alloc);

    const plans = try alloc.alloc(CompactLinePlan, block.lines.items.len);
    @memset(plans, .{});
    defer {
        for (plans) |plan| alloc.free(plan.rows);
        alloc.free(plans);
    }

    var remaining_rows: usize = if (cols == 0)
        0
    else
        compact_output_row_limit -| @intFromBool(process_presentation != null);
    var hidden_records = block.total_lines -| block.lines.items.len;
    const final_position = finalCommandOutputPosition(block);

    if (cols > 0) {
        for (block.lines.items, 0..) |line, index| {
            if (!line.visible) continue;
            if (remaining_rows == 0) {
                plans[index].hidden = true;
                hidden_records += 1;
                continue;
            }
            const prefix = try assistant_wrap.wrapLiteralCommandOutputPrefix(
                alloc,
                line.text,
                cols,
                remaining_rows,
            );
            plans[index].rows = prefix.bytes;
            const row_count = hardLineCount(prefix.bytes);
            plans[index].visible_rows = row_count;
            remaining_rows -|= plans[index].visible_rows;
            const retention_prefix_incomplete = block.retention_overflow and
                block.overflow_line_index == index;
            plans[index].hidden = prefix.has_more or retention_prefix_incomplete;
            if (plans[index].hidden) {
                hidden_records += 1;
            }
        }
    }
    const projection_enabled = cols > 0;
    const terminal_hidden_records = if (projection_enabled) hidden_records else 0;
    const terminal_process = if (projection_enabled) process_presentation else null;

    for (block.lines.items, 0..) |_, index| {
        const entry_id = commandOutputLineEntryId(block, index) orelse continue;
        const final_line = if (final_position) |position|
            position == .line and position.line == index
        else
            false;
        const has_content = plans[index].visible_rows > 0 or
            (final_line and (terminal_hidden_records > 0 or terminal_process != null));
        if (has_content and projection.bytes.items.len > 0) {
            try projection.bytes.append(alloc, '\n');
        }
        const byte_start = projection.bytes.items.len;

        if (plans[index].visible_rows > 0) {
            try appendDimmedCommandRows(
                &projection.bytes,
                alloc,
                policy.styles,
                plans[index].rows,
            );
        }
        if (final_line) {
            try appendCompactTerminalRows(
                &projection.bytes,
                alloc,
                policy.styles,
                cols,
                byte_start,
                terminal_process,
                terminal_hidden_records,
            );
        }

        try projection.entries.append(alloc, .{
            .entry_id = entry_id,
            .byte_start = byte_start,
            .byte_end = projection.bytes.items.len,
        });
    }

    for (block.pruned_ranges.items, 0..) |range, index| {
        const final_range = if (final_position) |position|
            position == .pruned_range and position.pruned_range == index
        else
            false;
        const has_content = final_range and
            (terminal_hidden_records > 0 or terminal_process != null);
        if (has_content) {
            if (projection.bytes.items.len > 0) try projection.bytes.append(alloc, '\n');
        }
        const byte_start = projection.bytes.items.len;
        if (has_content) {
            try appendCompactTerminalRows(
                &projection.bytes,
                alloc,
                policy.styles,
                cols,
                byte_start,
                terminal_process,
                terminal_hidden_records,
            );
        }
        try projection.entries.append(alloc, .{
            .entry_id = range.anchor_entry_id,
            .byte_start = byte_start,
            .byte_end = projection.bytes.items.len,
        });
    }

    return projection;
}

const CompactFinalPosition = union(enum) {
    line: usize,
    pruned_range: usize,
};

fn finalCommandOutputPosition(block: CommandOutputBlock) ?CompactFinalPosition {
    var best_end: usize = 0;
    var best: ?CompactFinalPosition = null;
    for (block.lines.items, 0..) |line, index| {
        if (commandOutputLineEntryId(block, index) == null) continue;
        const ordinal = if (index > 0 and line.record_ordinal == 0)
            index
        else
            line.record_ordinal;
        const record_end = ordinal +| 1;
        if (best == null or record_end >= best_end) {
            best_end = record_end;
            best = .{ .line = index };
        }
    }
    for (block.pruned_ranges.items, 0..) |range, index| {
        if (best == null or range.end_record >= best_end) {
            best_end = range.end_record;
            best = .{ .pruned_range = index };
        }
    }
    return best;
}

fn appendCompactTerminalRows(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    styles: Styles,
    cols: u16,
    entry_start: usize,
    process_presentation: ?types.CommandProcessPresentation,
    hidden_records: usize,
) !void {
    if (process_presentation) |presentation| {
        if (out.items.len > entry_start) try out.append(alloc, '\n');
        const status = try processStatusRow(alloc, presentation, cols);
        defer alloc.free(status);
        try appendDimmedCommandRows(out, alloc, styles, status);
    }
    if (hidden_records > 0) {
        if (out.items.len > entry_start) try out.append(alloc, '\n');
        const hint = try foldedHint(alloc, hidden_records, cols);
        defer alloc.free(hint);
        try appendDimmedCommandRows(out, alloc, styles, hint);
    }
}

pub fn processPresentationForBlock(
    shell: anytype,
    block: CommandOutputBlock,
) ?types.CommandProcessPresentation {
    const Shell = @TypeOf(shell.*);
    if (comptime !hasNotebookField(Shell, "tool_details")) return null;
    for (shell.notebook.tool_details.items) |detail| {
        if (detailPresentsOnBlock(block, detail)) return detail.command_process_presentation;
    }
    return null;
}

/// Whether `block`'s render can show `detail`'s process presentation.
fn detailPresentsOnBlock(block: CommandOutputBlock, detail: transcript_blocks.ToolDetailRecord) bool {
    if (!detail.isCapturedCommand()) return false;
    if (detail.lifecycle_id != null and block.lifecycle_id != null and
        sameLifecycleId(detail.lifecycle_id, block.lifecycle_id)) return true;
    return commandBlockOwnsDetailOutput(block, detail);
}

/// Marks stale each block whose render can show `detail`'s process
/// presentation, for a change to the detail that can change it. Several
/// blocks can present the same detail (a duplicate lifecycle or a legacy
/// block with no lifecycle that owns the output entry), so every one is
/// checked.
pub fn noteDetailPresentationChange(shell: anytype, detail: transcript_blocks.ToolDetailRecord) void {
    const blocks = shell.notebook.command_output_blocks.items;
    if (blocks.len == 0) return;
    for (blocks) |*block| {
        if (detailPresentsOnBlock(block.*, detail)) block.entries_stale = true;
    }
}

/// The block whose canonical entry is `entry_id`, from the notebook's index
/// when it is synced, otherwise from the canonical field alone.
pub fn commandOutputBlockIndexForEntryId(shell: anytype, entry_id: u32) ?usize {
    const blocks = shell.notebook.command_output_blocks.items;
    if (comptime hasBlockIndex(@TypeOf(shell.*))) {
        const index = &shell.notebook.command_output_index;
        if (index.synced(blocks.len) and !index.duplicate_entries) {
            if (index.by_entry.get(entry_id)) |block_index| {
                if (block_index < blocks.len and blocks[block_index].entry_id == entry_id) return block_index;
            }
        }
    }
    for (blocks, 0..) |block, index| {
        if (block.entry_id == entry_id) return index;
    }
    return null;
}

/// Marks the block at `index` stale, for a change made outside this file.
pub fn noteBlockEntriesStale(shell: anytype, index: usize) void {
    shell.notebook.command_output_blocks.items[index].entries_stale = true;
}

fn commandOutputLineEntryId(block: CommandOutputBlock, index: usize) ?u32 {
    if (block.lines.items[index].entry_id) |entry_id| return entry_id;
    if (index < block.source_entry_ids.items.len) return block.source_entry_ids.items[index];
    if (index < block.live_entry_ids.items.len) return block.live_entry_ids.items[index];
    if (index == 0) return block.entry_id;
    return null;
}

fn hardLineCount(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    return std.mem.count(u8, bytes, "\n") + 1;
}

fn appendDimmedCommandRows(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    styles: Styles,
    bytes: []const u8,
) !void {
    if (bytes.len == 0) return;

    var row_start: usize = 0;
    while (row_start < bytes.len) {
        const newline_offset = std.mem.findScalar(u8, bytes[row_start..], '\n');
        const row_end = if (newline_offset) |offset| row_start + offset else bytes.len;
        const row = bytes[row_start..row_end];
        try out.appendSlice(alloc, styles.dim_style);
        try out.appendSlice(alloc, row);
        try out.appendSlice(alloc, styles.reset_style);
        if (newline_offset == null) break;
        try out.append(alloc, '\n');
        row_start = row_end + 1;
    }
}

test "dimmed command rows frame physical lines independently" {
    const alloc = std.testing.allocator;
    const styles = Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "<reset>",
        .dim_style = "<dim>",
        .red_style = "",
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try appendDimmedCommandRows(&out, alloc, styles, "│ one");
    try std.testing.expectEqualStrings("<dim>│ one<reset>", out.items);

    out.clearRetainingCapacity();
    try appendDimmedCommandRows(&out, alloc, styles, "│ one\n\n│ three\n");
    try std.testing.expectEqualStrings(
        "<dim>│ one<reset>\n" ++
            "<dim><reset>\n" ++
            "<dim>│ three<reset>\n",
        out.items,
    );
}

fn foldedHint(alloc: Allocator, hidden_records: usize, cols: u16) ![]u8 {
    const noun = if (hidden_records == 1) "line" else "lines";
    // Each hint is freed from its own print on, so a print that fails frees
    // the ones before it.
    const long = try alloc.print("│ … {d} {s} more (ctrl+o to view)", .{ hidden_records, noun });
    defer alloc.free(long);
    const medium = try alloc.print("│ … {d} more (ctrl+o)", .{hidden_records});
    defer alloc.free(medium);
    const short = try alloc.print("│ … {d} more", .{hidden_records});
    defer alloc.free(short);
    const candidates = [_][]const u8{ long, medium, short };

    for (candidates) |candidate| {
        if (display_width.visibleWidthIgnoringAnsi(candidate) <= cols) {
            return alloc.dupe(u8, candidate);
        }
    }
    return alloc.dupe(
        u8,
        display_width.prefixByWidthIgnoringAnsi(candidates[candidates.len - 1], cols),
    );
}

test "foldedHint frees the hints it printed when a later print fails" {
    const Fold = struct {
        fn hintAndFree(alloc: Allocator, hidden_records: usize, cols: u16) !void {
            alloc.free(try foldedHint(alloc, hidden_records, cols));
        }
    };
    // A width for each hint, and one too narrow for any.
    for ([_]u16{ 80, 20, 12, 4 }) |cols| {
        try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Fold.hintAndFree, .{ @as(usize, 12), cols });
    }
}

fn processStatusRow(
    alloc: Allocator,
    presentation: types.CommandProcessPresentation,
    cols: u16,
) ![]u8 {
    const full = switch (presentation) {
        .exit_code => |code| try alloc.print("│ exit code {d}", .{code}),
        .signal => |signal| try alloc.print("│ signal {d}", .{signal}),
        .timed_out => try alloc.dupe(u8, "│ timed out"),
        .output_capture_failed => try alloc.dupe(u8, "│ output capture failed"),
    };
    defer alloc.free(full);
    return alloc.dupe(u8, display_width.prefixByWidthIgnoringAnsi(full, cols));
}

/// Width-aware, uncapped projection for one retained logical command record.
/// Both streams deliberately share the same neutral style; callers preserve
/// stream order separately.
fn renderFullCommandOutputRecord(
    alloc: Allocator,
    styles: Styles,
    text: []const u8,
    cols: u16,
) ![]u8 {
    const wrapped = try assistant_wrap.wrapLiteralCommandOutput(alloc, text, cols);
    defer alloc.free(wrapped);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendDimmedCommandRows(&out, alloc, styles, wrapped);
    try out.append(alloc, '\n');
    return out.toOwnedSlice(alloc);
}

/// One retained command record as Ctrl+O shows it: every row dimmed under
/// the blank tool detail indent, with no rail.
pub fn renderFullDetailCommandOutputRecord(
    alloc: Allocator,
    styles: Styles,
    text: []const u8,
    cols: u16,
) ![]u8 {
    return renderFullDetailCommandOutputRecordInterruptible(alloc, styles, text, cols, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

/// `renderFullDetailCommandOutputRecord` that polls `checkpoint` while it
/// wraps, so a pending key stops a long record (RULES H3).
pub fn renderFullDetailCommandOutputRecordInterruptible(
    alloc: Allocator,
    styles: Styles,
    text: []const u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    return renderFullDetailCommandRowsInterruptible(alloc, styles, text, cols, checkpoint, false);
}

/// `renderFullDetailCommandOutputRecordInterruptible` for the last rows of
/// a record's line, whose first row goes on from a row with the line's word
/// on it when `first_row_has_word` is set
/// (`assistant_wrap.wrapLiteralToolOutputFromRowInterruptible`).
pub fn renderFullDetailCommandRowsInterruptible(
    alloc: Allocator,
    styles: Styles,
    text: []const u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    first_row_has_word: bool,
) ![]u8 {
    // The record counts as work even when it is empty, which its wrap does
    // not count, so thousands of empty lines still poll (RULES H3).
    try build_checkpoint.tick(checkpoint);
    const wrapped = try assistant_wrap.wrapLiteralToolOutputFromRowInterruptible(alloc, text, cols, checkpoint, first_row_has_word);
    defer alloc.free(wrapped);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendDimmedCommandRows(&out, alloc, styles, wrapped);
    try out.append(alloc, '\n');
    return out.toOwnedSlice(alloc);
}

test "compact and full command output style every wrapped row" {
    const alloc = std.testing.allocator;
    const text = "paragraph words\n\n\tvalue";
    const styles = Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "<reset>",
        .dim_style = "<dim>",
        .red_style = "",
    };
    const expected_rows =
        "<dim>│ paragraph<reset>\n" ++
        "<dim>│ words<reset>\n" ++
        "<dim>│ <reset>\n" ++
        "<dim>│       value<reset>";

    var block: CommandOutputBlock = .{ .total_lines = 1 };
    defer block.deinit(alloc);
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, text),
        .entry_id = 10,
        .terminated = true,
    });

    var compact = try renderCompactCommandOutput(alloc, block, .{
        .styles = styles,
    }, 16);
    defer compact.deinit(alloc);
    try std.testing.expectEqualStrings(expected_rows, compact.bytes.items);

    const full = try renderFullCommandOutputRecord(alloc, styles, text, 16);
    defer alloc.free(full);
    try std.testing.expectEqualStrings(expected_rows ++ "\n", full);

    // Ctrl+O's rows have no rail, only the detail indent; the tab still
    // stops at the eighth column.
    const full_detail = try renderFullDetailCommandOutputRecord(alloc, styles, text, 16);
    defer alloc.free(full_detail);
    try std.testing.expectEqualStrings(
        "<dim>    paragraph<reset>\n" ++
            "<dim>    words<reset>\n" ++
            "<dim>    <reset>\n" ++
            "<dim>        value<reset>\n",
        full_detail,
    );
}

test "compact command output caps physical rows" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{};
    defer block.deinit(alloc);

    for (0..7) |index| {
        const text = try alloc.print("line-{d}", .{index + 1});
        try block.lines.append(alloc, .{
            .stream = .stdout,
            .text = text,
            .entry_id = @intCast(index + 10),
            .terminated = true,
        });
    }
    block.total_lines = block.lines.items.len;
    block.retained_text_bytes = 42;

    const styles = Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var compact = try renderCompactCommandOutput(alloc, block, .{
        .styles = styles,
    }, 40);
    defer compact.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, compact.bytes.items, "\n") + 1);
    try std.testing.expect(std.mem.find(u8, compact.bytes.items, "│ line-5") != null);
    try std.testing.expect(std.mem.find(u8, compact.bytes.items, "│ line-6") == null);
    try std.testing.expect(std.mem.find(u8, compact.bytes.items, "│ … 2 lines more (ctrl+o to view)") != null);
}

test "compact command output stays bounded at one and two columns" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{ .total_lines = 1 };
    defer block.deinit(alloc);
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "abcdefghijklmnopqrst"),
        .entry_id = 10,
    });
    const styles = Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    for ([_]u16{ 1, 2 }) |cols| {
        var projection = try renderCompactCommandOutput(alloc, block, .{
            .styles = styles,
        }, cols);
        defer projection.deinit(alloc);

        try std.testing.expectEqual(
            @as(usize, compact_output_row_limit + 1),
            hardLineCount(projection.bytes.items),
        );
        var rows = std.mem.splitScalar(u8, projection.bytes.items, '\n');
        while (rows.next()) |row| {
            try std.testing.expect(
                display_width.visibleWidthIgnoringAnsi(row) <= cols,
            );
        }
    }
}

// The projection wraps each line once for both its row count and its rows:
// a line that ends no row, such as a long run of tabs, costs a whole wrap
// each time.
test "compact command output wraps each line once" {
    const alloc = std.testing.allocator;
    const text_utils = @import("../../core/shared/text_utils.zig");
    const styles = Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    // Each line fits in the rows the projection shows, so it draws no hint,
    // whose text it measures too.
    const texts = [_][]const u8{
        text_utils.repeat("abcdefghij", 12),
        text_utils.repeat("abcdefghij", 3) ++ text_utils.repeat("\t", 4000),
    };
    for (texts) |text| for ([_]u16{ 40, 80 }) |cols| {
        errdefer std.debug.print("{d} bytes at {d} columns\n", .{ text.len, cols });
        var block: CommandOutputBlock = .{ .total_lines = 1 };
        defer block.deinit(alloc);
        try block.lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, text), .entry_id = 10 });

        const wrap_start = display_width.unitReadsForTest();
        var prefix = try assistant_wrap.wrapLiteralCommandOutputPrefix(alloc, text, cols, compact_output_row_limit);
        try std.testing.expect(!prefix.has_more);
        prefix.deinit(alloc);
        const one_wrap = display_width.unitReadsForTest() - wrap_start;

        const projection_start = display_width.unitReadsForTest();
        var compact = try renderCompactCommandOutput(alloc, block, .{ .styles = styles }, cols);
        defer compact.deinit(alloc);
        const projection_reads = display_width.unitReadsForTest() - projection_start;
        try std.testing.expect(std.mem.find(u8, compact.bytes.items, "…") == null);
        try std.testing.expectEqual(one_wrap, projection_reads);
    };
}

test "compact zero width prefix matches the first five full rows" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{ .total_lines = 1 };
    defer block.deinit(alloc);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    try text.append(alloc, 'a');
    for (0..2000) |_| try text.appendSlice(alloc, "\xcc\x81");
    const line_text = try text.toOwnedSlice(alloc);
    var line_text_owned = true;
    errdefer if (line_text_owned) alloc.free(line_text);
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = line_text,
        .entry_id = 10,
    });
    line_text_owned = false;

    const styles = Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var compact = try renderCompactCommandOutput(alloc, block, .{
        .styles = styles,
    }, 4);
    defer compact.deinit(alloc);
    const full = try renderFullCommandOutputRecord(
        alloc,
        styles,
        block.lines.items[0].text,
        4,
    );
    defer alloc.free(full);

    try std.testing.expectEqual(@as(usize, 6), hardLineCount(compact.bytes.items));
    var compact_rows = std.mem.splitScalar(u8, compact.bytes.items, '\n');
    var full_rows = std.mem.splitScalar(u8, full, '\n');
    for (0..compact_output_row_limit) |_| {
        try std.testing.expectEqualStrings(full_rows.next().?, compact_rows.next().?);
    }
    const hint = compact_rows.next() orelse return error.TestExpectedHint;
    try std.testing.expect(std.mem.find(u8, hint, "…") != null);
    try std.testing.expect(compact_rows.next() == null);
    try std.testing.expectEqual(
        @as(usize, compact_output_row_limit *
            (assistant_wrap.literal_command_zero_width_row_byte_limit / 2)),
        std.mem.count(u8, compact.bytes.items, "\xcc\x81"),
    );
}

test "compact command output draws the full rows of a ? that drops its marks" {
    const alloc = std.testing.allocator;
    const marks = @import("../../core/shared/text_utils.zig").repeat("\u{301}", 1024);
    const styles = Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    for ([_][]const u8{ "\u{65e5}" ++ marks, "\u{65e5}" ++ marks ++ "abc" }) |text| for ([_]u16{ 1, 3 }) |cols| {
        errdefer std.debug.print("{d} marks then {d} bytes at {d} columns\n", .{ 1024, text.len - "\u{65e5}".len - marks.len, cols });
        var block: CommandOutputBlock = .{ .total_lines = 1 };
        defer block.deinit(alloc);
        try block.lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, text), .entry_id = 10 });
        var compact = try renderCompactCommandOutput(alloc, block, .{ .styles = styles }, cols);
        defer compact.deinit(alloc);
        const full = try renderFullCommandOutputRecord(alloc, styles, text, cols);
        defer alloc.free(full);
        errdefer std.debug.print("compact {f}\nfull {f}\n", .{ std.zig.fmtString(compact.bytes.items), std.zig.fmtString(full) });
        // Every row fits in the compact output, so it draws them all and
        // says no more lines are hidden.
        try std.testing.expectEqualStrings(std.mem.trimEnd(u8, full, "\n"), compact.bytes.items);
    };
}

test "full detail and compact views draw an unfinished escape's C1 control as text" {
    const alloc = std.testing.allocator;
    const vt_emulator = @import("../../core/terminal/engine.zig");
    const styles = Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var canonical: command_output_content.CanonicalOutput = .{};
    defer canonical.deinit(alloc);
    try canonical.append(alloc, .stdout, "title \x1b[\xc2\x9d0;1234\x01 csi \x1b[\xc2\x9b?25\x01 end\n");
    try canonical.finish(alloc);
    try std.testing.expectEqual(@as(usize, 1), canonical.records.items.len);
    const text = canonical.records.items[0].text.items;

    var block: CommandOutputBlock = .{ .total_lines = 1 };
    defer block.deinit(alloc);
    try block.lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, text), .entry_id = 10 });
    const cols: u16 = 120;
    var compact = try renderCompactCommandOutput(alloc, block, .{ .styles = styles }, cols);
    defer compact.deinit(alloc);
    const full = try renderFullDetailCommandOutputRecord(alloc, styles, text, cols);
    defer alloc.free(full);

    for ([_][]const u8{ compact.bytes.items, full }) |drawn| {
        errdefer std.debug.print("drawn {f}\n", .{std.zig.fmtString(drawn)});
        for (drawn[0..drawn.len -| 1], drawn[1..]) |lead, next| {
            try std.testing.expect(!(lead == 0xc2 and next >= 0x80 and next <= 0x9f));
        }
        var grid = try vt_emulator.Grid.init(alloc, cols, 4);
        defer grid.deinit();
        try grid.feed(drawn);
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try grid.rowTextTrimmed(1, &row);
        errdefer std.debug.print("row {f}\n", .{std.zig.fmtString(row.items)});
        try std.testing.expect(std.mem.find(u8, row.items, "title \\x1b[\\u{009d}0;1234\\x01 csi \\x1b[\\u{009b}?25\\x01 end") != null);
    }
}

test "compact incomplete retained record shows one hidden line" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{
        .total_lines = 1,
        .retention_overflow = true,
        .overflow_line_index = 0,
    };
    defer block.deinit(alloc);
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "retained prefix"),
        .entry_id = 10,
    });

    var compact = try renderCompactCommandOutput(alloc, block, .{
        .styles = .{
            .system_notice_label_style = "",
            .system_notice_text_style = "",
            .reset_style = "",
            .dim_style = "",
            .red_style = "",
        },
    }, 80);
    defer compact.deinit(alloc);

    try std.testing.expectEqualStrings(
        "│ retained prefix\n│ … 1 line more (ctrl+o to view)",
        compact.bytes.items,
    );
}

test "compact hint stays at the final owned source entry" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{ .total_lines = 2 };
    defer block.deinit(alloc);
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "one two three four five six seven eight nine ten"),
        .entry_id = 10,
    });
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "later hidden record"),
        .record_ordinal = 1,
        .entry_id = 30,
    });

    var projection = try renderCompactCommandOutput(alloc, block, .{
        .styles = .{
            .system_notice_label_style = "",
            .system_notice_text_style = "",
            .reset_style = "",
            .dim_style = "",
            .red_style = "",
        },
    }, 12);
    defer projection.deinit(alloc);

    const first = projection.bytesForEntry(10).?;
    const final = projection.bytesForEntry(30).?;
    try std.testing.expect(std.mem.find(u8, first, "ctrl+o") == null);
    try std.testing.expect(std.mem.find(u8, final, "│ … 2 more") != null);
}

test "compact process row consumes payload budget before final hint" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{ .total_lines = 6 };
    defer block.deinit(alloc);
    for (0..6) |index| {
        try block.lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.print("line-{d}", .{index + 1}),
            .record_ordinal = index,
            .entry_id = @intCast(index + 1),
        });
    }

    var projection = try renderCompactCommandOutputWithProcessPresentation(
        alloc,
        block,
        .{
            .styles = .{
                .system_notice_label_style = "",
                .system_notice_text_style = "",
                .reset_style = "",
                .dim_style = "",
                .red_style = "",
            },
        },
        80,
        .{ .exit_code = 7 },
    );
    defer projection.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 6), hardLineCount(projection.bytes.items));
    try std.testing.expect(std.mem.find(u8, projection.bytes.items, "│ line-4") != null);
    try std.testing.expect(std.mem.find(u8, projection.bytes.items, "│ line-5") == null);
    const final = projection.bytesForEntry(6).?;
    const status_index = std.mem.find(u8, final, "│ exit code 7") orelse
        return error.TestExpectedStatus;
    const hint_index = std.mem.find(u8, final, "│ … 2 lines more") orelse
        return error.TestExpectedHint;
    try std.testing.expect(status_index < hint_index);
}

test "compact process row names timeout and output capture causes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        presentation: types.CommandProcessPresentation,
        expected: []const u8,
    }{
        .{ .presentation = .timed_out, .expected = "│ timed out" },
        .{ .presentation = .output_capture_failed, .expected = "│ output capture failed" },
    };
    for (cases) |case| {
        const row = try processStatusRow(alloc, case.presentation, 80);
        defer alloc.free(row);
        try std.testing.expectEqualStrings(case.expected, row);
    }
}

pub fn trimFinishedCommandOutputBlock(shell: anytype, alloc: Allocator, index: usize) !bool {
    if (index >= shell.notebook.command_output_blocks.items.len) return false;
    var block = &shell.notebook.command_output_blocks.items[index];
    var visible_seen: usize = 0;
    var keep_end: usize = block.lines.items.len;
    for (block.lines.items, 0..) |line, line_index| {
        if (line.visible) {
            visible_seen += 1;
            if (visible_seen >= compact_output_row_limit) {
                keep_end = line_index + 1;
                break;
            }
        }
    }
    if (keep_end == 0 or keep_end >= block.lines.items.len) return false;

    var entry_index = try EntryIndex.init(alloc, shell.notebook.entries.items, 0, null);
    defer entry_index.deinit(alloc);

    const tail_entry_ids = try alloc.alloc(?u32, block.lines.items.len - keep_end);
    defer alloc.free(tail_entry_ids);
    for (keep_end..block.lines.items.len, 0..) |line_index, offset| {
        tail_entry_ids[offset] = commandOutputLineEntryId(block.*, line_index);
    }
    // Every allocation comes before the block changes.
    var removals = try IdRemovals.init(alloc, tail_entry_ids);
    defer removals.deinit(alloc);

    noteBlock(shell, index);
    for (block.lines.items[keep_end..], tail_entry_ids) |line, entry_id| {
        std.debug.assert(block.retained_text_bytes >= line.text.len);
        block.retained_text_bytes -= line.text.len;
        alloc.free(line.text);
        const id = entry_id orelse continue;
        const entry_idx = entry_index.get(id) orelse continue;
        if (shell.notebook.entries.items[entry_idx] != .raw_bytes) continue;
        var raw = &shell.notebook.entries.items[entry_idx].raw_bytes;
        raw.tail_trimmed = true;
        raw.trimmed_rows +|= 1;
        if (raw.bytes.len == 0) continue;
        alloc.free(raw.bytes);
        raw.bytes = &.{};
    }
    removeEachIdsFirstUses(&block.live_entry_ids, &removals, .live);
    removeEachIdsFirstUses(&block.source_entry_ids, &removals, .source);
    for (&block.open_line_indices) |*open_index| {
        if (open_index.*) |open| {
            if (open >= keep_end) open_index.* = null;
        }
    }
    if (block.overflow_line_index) |overflow_index| {
        if (overflow_index >= keep_end) block.overflow_line_index = null;
    }
    block.tail_trimmed = true;
    block.lines.shrinkAndFree(alloc, keep_end);
    block.live_entry_ids.shrinkAndFree(alloc, block.live_entry_ids.items.len);
    block.source_entry_ids.shrinkAndFree(alloc, block.source_entry_ids.items.len);
    invalidateBlockRelevance(shell, index);
    refreshBlockIndex(shell, index);
    // The trim changed entries' bytes only, so the index still holds.
    _ = try syncBlockEntriesAt(shell, alloc, index, &entry_index);
    if (comptime @hasDecl(@TypeOf(shell.*), "rebuildTranscriptCacheAfterStructuredRewrite")) {
        try shell.rebuildTranscriptCacheAfterStructuredRewrite(alloc, "trim finished command output");
    } else {
        try shell.rebuildTranscriptCacheFromEntries(alloc, "trim finished command output");
    }
    shell.recomputeCursorFromTranscript();
    requestTranscriptPaint(shell, commandBlockEntryId(block.*));
    return true;
}

pub fn syncCommandOutputBlockEntries(shell: anytype, alloc: Allocator) !bool {
    // A caller syncs every block after a change it marked on no block, so
    // even an index that fails to build leaves every block to the next sync.
    markCommandEntriesUnsynced(shell);
    if (shell.notebook.command_output_blocks.items.len == 0) {
        noteCommandEntriesSynced(shell);
        return false;
    }
    var entry_index = try EntryIndex.init(alloc, shell.notebook.entries.items, 0, null);
    defer entry_index.deinit(alloc);
    return syncEveryBlockEntries(shell, alloc, &entry_index);
}

fn syncEveryBlockEntries(shell: anytype, alloc: Allocator, entry_index: *const EntryIndex) !bool {
    // A failure part way leaves the blocks it did not reach to the next sync.
    markCommandEntriesUnsynced(shell);
    var changed = false;
    for (0..shell.notebook.command_output_blocks.items.len) |index| {
        changed = try syncBlockEntries(shell, alloc, index, entry_index) or changed;
    }
    noteCommandEntriesSynced(shell);
    return changed;
}

/// `syncCommandOutputBlockEntries` for the block at `index` and every block
/// marked stale (`noteBlock`): every other block's entries already show what
/// it renders, unless the columns or styles changed since the last full sync
/// or a change noted otherwise (`markCommandEntriesUnsynced`), and then it
/// syncs every block. Test builds check that with a full sync.
pub fn syncCommandOutputBlockEntriesAt(shell: anytype, alloc: Allocator, index: usize) !bool {
    var entry_index = try EntryIndex.init(alloc, shell.notebook.entries.items, 0, null);
    defer entry_index.deinit(alloc);
    return syncBlockEntriesAt(shell, alloc, index, &entry_index);
}

/// `syncCommandOutputBlockEntriesAt` with an index of the notebook's entries
/// the caller built and has not moved since.
fn syncBlockEntriesAt(shell: anytype, alloc: Allocator, index: usize, entry_index: *const EntryIndex) !bool {
    if (!commandEntriesSynced(shell)) return syncEveryBlockEntries(shell, alloc, entry_index);
    const blocks = shell.notebook.command_output_blocks.items;
    if (index < blocks.len) blocks[index].entries_stale = true;
    var changed = false;
    for (blocks, 0..) |block, block_index| {
        if (!block.entries_stale) continue;
        changed = try syncBlockEntries(shell, alloc, block_index, entry_index) or changed;
    }
    if (builtin.is_test) {
        const counted = block_syncs_for_test;
        defer block_syncs_for_test = counted;
        const builds = entry_index_builds_for_test;
        defer entry_index_builds_for_test = builds;
        const oracle_alloc: Allocator = if (builtin.is_test) std.testing.allocator else alloc;
        const SavedBlock = struct {
            entries_stale: bool,
            override_relevance: OverrideRelevance,
        };
        const saved_blocks = try oracle_alloc.alloc(SavedBlock, blocks.len);
        defer oracle_alloc.free(saved_blocks);
        for (blocks, 0..) |block, block_index| {
            saved_blocks[block_index] = .{
                .entries_stale = block.entries_stale,
                .override_relevance = block.override_relevance,
            };
        }
        const saved_entries = try oracle_alloc.dupe(transcript_blocks.TranscriptEntry, shell.notebook.entries.items);
        defer oracle_alloc.free(saved_entries);
        const saved_notes = derived.savedNotes(&shell.notebook);
        const saved_key: ?u64 = if (comptime hasNotebookField(@TypeOf(shell.*), "command_entries_sync_key"))
            shell.notebook.command_entries_sync_key
        else
            null;
        var oracle_changed = false;
        defer {
            for (blocks, 0..) |*block, block_index| {
                block.entries_stale = saved_blocks[block_index].entries_stale;
                block.override_relevance = saved_blocks[block_index].override_relevance;
            }
            if (!oracle_changed) {
                for (shell.notebook.entries.items, 0..) |*entry, entry_pos| {
                    if (entry_pos < saved_entries.len) entry.* = saved_entries[entry_pos];
                }
            }
            derived.restoreNotes(&shell.notebook, saved_notes);
            if (comptime hasNotebookField(@TypeOf(shell.*), "command_entries_sync_key")) {
                shell.notebook.command_entries_sync_key = saved_key;
            }
            if (comptime hasBlockIndex(@TypeOf(shell.*))) {
                const block_index_state = &shell.notebook.command_output_index;
                if (block_index_state.synced(blocks.len)) {
                    for (blocks, 0..) |block, block_index| {
                        block_index_state.setCandidateAssumeCapacity(block_index, block.override_relevance != .none);
                    }
                }
            }
        }
        oracle_changed = try syncCommandOutputBlockEntries(shell, oracle_alloc);
        if (oracle_changed) return error.TestOtherBlockOutOfSync;
    }
    return changed;
}

/// Blocks rendered for direct and deferred entry updates, excluding the full sync
/// that checks `syncCommandOutputBlockEntriesAt`.
pub threadlocal var block_syncs_for_test: usize = 0;

fn syncBlockEntries(shell: anytype, alloc: Allocator, index: usize, entry_index: *const EntryIndex) !bool {
    if (builtin.is_test) block_syncs_for_test += 1;
    const block = &shell.notebook.command_output_blocks.items[index];
    var projection = try renderCompactCommandOutputWithProcessPresentation(
        alloc,
        block.*,
        shell.command_output_render,
        commandOutputCols(shell),
        processPresentationForBlock(shell, block.*),
    );
    defer projection.deinit(alloc);
    var changed = false;
    var has_non_raw = false;
    for (block.lines.items, 0..) |_, line_index| {
        const entry_id = commandOutputLineEntryId(block.*, line_index) orelse continue;
        if (entry_index.get(entry_id)) |pos| {
            if (shell.notebook.entries.items[pos] != .raw_bytes) has_non_raw = true;
        }
        changed = try syncCommandOutputEntry(shell, alloc, projection, entry_id, entry_index) or changed;
    }
    for (block.pruned_ranges.items) |range| {
        if (entry_index.get(range.anchor_entry_id)) |pos| {
            if (shell.notebook.entries.items[pos] != .raw_bytes) has_non_raw = true;
        }
        changed = try syncCommandOutputEntry(shell, alloc, projection, range.anchor_entry_id, entry_index) or changed;
    }
    block.entries_stale = false;
    // Only mark `.none` when every shown entry was a raw entry synced to `.command_output`.
    setBlockRelevance(shell, index, if (has_non_raw) .unknown else .none);
    return changed;
}

fn syncCommandOutputEntry(
    shell: anytype,
    alloc: Allocator,
    projection: CommandOutputProjection,
    entry_id: u32,
    entry_index: *const EntryIndex,
) !bool {
    const desired = projection.bytesForEntry(entry_id) orelse "";
    const index = entry_index.get(entry_id) orelse return false;
    if (shell.notebook.entries.items[index] != .raw_bytes) return false;
    var raw = &shell.notebook.entries.items[index].raw_bytes;
    const bytes_change = !std.mem.eql(u8, raw.bytes, desired);
    // The copy is the only step that can fail, so it comes before the
    // entry or its notes change.
    const replacement: ?[]u8 = if (bytes_change) try alloc.dupe(u8, desired) else null;
    if (raw.class != .command_output) derived.noteMoved(&shell.notebook, index);
    raw.class = .command_output;
    const bytes = replacement orelse return false;
    derived.noteRowsAt(&shell.notebook, index);
    alloc.free(raw.bytes);
    raw.bytes = bytes;
    return true;
}

test "a block's change notes the first entry it shows, also one only its line or pruned range shows" {
    const alloc = std.testing.allocator;
    var shell: struct {
        notebook: struct {
            entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
            command_output_blocks: std.ArrayList(CommandOutputBlock) = .empty,
            derived: derived.Derived = .{},
        } = .{},
    } = .{};
    defer {
        for (shell.notebook.command_output_blocks.items) |*block| block.deinit(alloc);
        shell.notebook.command_output_blocks.deinit(alloc);
        shell.notebook.entries.deinit(alloc);
        shell.notebook.derived.deinit();
    }
    for ([_]u32{ 1, 2, 3, 4 }) |id| {
        try shell.notebook.entries.append(alloc, .{ .raw_bytes = .{ .id = id, .bytes = @constCast(""), .class = .command_output } });
    }
    // Shows entry 2 only on its line, and entry 1 only on a pruned range.
    try shell.notebook.command_output_blocks.appendNTimes(alloc, .{}, 2);
    const blocks = shell.notebook.command_output_blocks.items;
    try blocks[0].lines.append(alloc, .{ .stream = .stdout, .text = &.{}, .entry_id = 2 });
    try blocks[0].live_entry_ids.append(alloc, 4);
    try blocks[1].pruned_ranges.append(alloc, .{ .anchor_entry_id = 1, .start_record = 0, .end_record = 1 });
    try blocks[1].source_entry_ids.append(alloc, 3);

    for ([_]usize{ 1, 0 }, 0..) |first, index| {
        shell.notebook.derived.settle();
        noteBlock(&shell, index);
        try std.testing.expectEqual(first, shell.notebook.derived.floor());
    }
}

/// Builds one finished command-output block with its rows and a preceding
/// tool-status detail, the shape `sealCommandOutputBlock` leaves. Lives here
/// because only this module, the store, and the detail door change notebook
/// contents; tests call it to build a long session without recorded writes.
pub fn appendFinishedCommandBlockForTest(
    alloc: Allocator,
    shell: anytype,
    block_index: usize,
    line_count: usize,
) !void {
    if (!builtin.is_test) @compileError("appendFinishedCommandBlockForTest is test-only");
    var block: CommandOutputBlock = .{
        .entry_id_order = .ordered,
    };
    errdefer block.deinit(alloc);
    const status_id = shell.notebook.next_entry_id;
    shell.notebook.next_entry_id +%= 1;
    try shell.notebook.entries.append(alloc, .{ .raw_bytes = .{
        .id = status_id,
        .created_at_ms = 1,
        .bytes = try alloc.print("● Ran probe command {d}\n", .{block_index}),
        .class = .tool_status,
    } });
    for (0..line_count) |line_index| {
        const entry_id = shell.notebook.next_entry_id;
        shell.notebook.next_entry_id +%= 1;
        const text = try alloc.print("cmd {d} output line {d} abcdefghijklmnopqrstuvwxyz\n", .{ block_index, line_index });
        try block.lines.append(alloc, .{
            .stream = .stdout,
            .text = text,
            .record_ordinal = line_index,
            .entry_id = entry_id,
            .terminated = true,
        });
        try block.source_entry_ids.append(alloc, entry_id);
        try shell.notebook.entries.append(alloc, .{ .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = 1,
            .bytes = try alloc.dupe(u8, ""),
            .class = .command_output,
        } });
        block.total_lines += 1;
        block.retained_text_bytes += text.len;
    }
    block.entry_id = block.source_entry_ids.items[0];
    try shell.notebook.tool_details.append(alloc, .{
        .entry_id = status_id,
        .tool_name = try alloc.dupe(u8, "shell"),
        .captured_command = true,
        .command_output_entry_id = block.entry_id,
    });
    try shell.notebook.command_output_blocks.append(alloc, block);
}

test "a block's highest shown id reads each part's last id and every pruned range" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{};
    defer block.deinit(alloc);
    try expectHighest(&block, null);
    block.entry_id = 0;
    try expectHighest(&block, 0);

    // Lines that went in without an entry follow the last one that has one.
    try block.lines.appendSlice(alloc, &.{
        .{ .stream = .stdout, .text = &.{}, .entry_id = 4 },
        .{ .stream = .stdout, .text = &.{}, .entry_id = 6 },
        .{ .stream = .stdout, .text = &.{} },
        .{ .stream = .stderr, .text = &.{} },
    });
    try expectHighest(&block, 6);
    try block.live_entry_ids.appendSlice(alloc, &.{ 2, 3 });
    try block.source_entry_ids.appendSlice(alloc, &.{ 1, 5 });
    try expectHighest(&block, 6);

    // A trim can prune any lines, so the highest anchor need not be the last.
    try block.pruned_ranges.appendSlice(alloc, &.{
        .{ .anchor_entry_id = 7, .start_record = 0, .end_record = 1 },
        .{ .anchor_entry_id = 9, .start_record = 1, .end_record = 2 },
        .{ .anchor_entry_id = 8, .start_record = 2, .end_record = 3 },
    });
    try expectHighest(&block, 9);
}

test "an entry index finds each id from its start, and an id's first entry when ids repeat" {
    const alloc = std.testing.allocator;
    const Case = struct { ids: []const u32, start: usize, mapped: bool, lowest: u32, found: []const ?usize };
    // Each case looks up ids 1 to 6. The first entry sits before the start.
    const cases = [_]Case{
        .{ .ids = &.{ 5, 1, 2, 3 }, .start = 1, .mapped = false, .lowest = 1, .found = &.{ 1, 2, 3, null, null, null } },
        .{ .ids = &.{ 5, 1, 3, 2 }, .start = 1, .mapped = true, .lowest = 1, .found = &.{ 1, 3, 2, null, null, null } },
        .{ .ids = &.{ 5, 1, 2, 2, 6 }, .start = 1, .mapped = true, .lowest = 1, .found = &.{ 1, 2, null, null, null, 4 } },
        .{ .ids = &.{5}, .start = 1, .mapped = false, .lowest = std.math.maxInt(u32), .found = &.{ null, null, null, null, null, null } },
    };
    for (cases) |case| {
        var entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
        defer entries.deinit(alloc);
        for (case.ids) |id| try entries.append(alloc, .{ .raw_bytes = .{ .id = id, .bytes = @constCast(""), .class = .command_output } });
        const maps = entry_index_maps_for_test;
        var index_of = try EntryIndex.init(alloc, entries.items, case.start, null);
        defer index_of.deinit(alloc);
        try std.testing.expectEqual(@intFromBool(case.mapped), entry_index_maps_for_test - maps);
        try std.testing.expectEqual(case.lowest, index_of.lowest_id);
        for (case.found, 1..) |want, id| try std.testing.expectEqual(want, index_of.get(@intCast(id)));
    }
}

/// Expects the whole walk's highest id to be `want`, and `highest` to read it.
fn expectHighest(block: *const CommandOutputBlock, want: ?u32) !void {
    var ids: ShownEntryIds = .{ .block = block };
    var walked: ?u32 = null;
    while (ids.next()) |id| walked = @max(walked orelse id, id);
    try std.testing.expectEqual(want, walked);
    try std.testing.expectEqual(want, ShownEntryIds.highest(block));
}

test "a detail presentation change marks every matching block stale" {
    const alloc = std.testing.allocator;
    const Shell = struct {
        notebook: struct {
            command_output_blocks: std.ArrayList(CommandOutputBlock) = .empty,
        } = .{},
    };
    var shell: Shell = .{};
    defer {
        for (shell.notebook.command_output_blocks.items) |*block| block.deinit(alloc);
        shell.notebook.command_output_blocks.deinit(alloc);
    }
    const Spec = struct { lifecycle: ?[]const u8, entry_id: u32 };
    const specs = [_]Spec{
        .{ .lifecycle = "matching-call", .entry_id = 50 },
        .{ .lifecycle = null, .entry_id = 12 },
        .{ .lifecycle = "other-call", .entry_id = 12 },
        .{ .lifecycle = "other-call", .entry_id = 13 },
        .{ .lifecycle = null, .entry_id = 13 },
    };
    for (specs) |spec| {
        var block = CommandOutputBlock{ .entry_id = spec.entry_id };
        if (spec.lifecycle) |call_id| {
            block.lifecycle_id = .{
                .turn_id = 2,
                .call_id = try alloc.dupe(u8, call_id),
            };
        }
        try shell.notebook.command_output_blocks.append(alloc, block);
    }
    const detail = transcript_blocks.ToolDetailRecord{
        .entry_id = 99,
        .tool_name = @constCast("run_command"),
        .captured_command = true,
        .lifecycle_id = .{ .turn_id = 2, .call_id = "matching-call" },
        .command_output_entry_id = 12,
    };
    noteDetailPresentationChange(&shell, detail);
    for (shell.notebook.command_output_blocks.items, 0..) |block, index| {
        try std.testing.expectEqual(index <= 2, block.entries_stale);
    }
}

test "a block owns every entry it shows, also one only its line shows" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{ .entry_id = 1 };
    defer block.deinit(alloc);
    try block.live_entry_ids.append(alloc, 2);
    try block.source_entry_ids.append(alloc, 3);
    try block.lines.append(alloc, .{ .stream = .stdout, .text = &.{}, .entry_id = 4 });
    try block.pruned_ranges.append(alloc, .{ .anchor_entry_id = 5, .start_record = 0, .end_record = 1 });
    for ([_]u32{ 1, 2, 3, 4, 5 }) |id| try std.testing.expect(commandBlockOwnsEntry(block, id));
    try std.testing.expect(!commandBlockOwnsEntry(block, 6));
}

fn expectOrderedMembershipMatchesWalk(block: CommandOutputBlock, first_id: u32, last_id: u32) !void {
    for (first_id..last_id + 1) |raw_id| {
        const id: u32 = @intCast(raw_id);
        var ids: ShownEntryIds = .{ .block = &block };
        var walked = false;
        while (ids.next()) |shown| {
            if (shown == id) {
                walked = true;
                break;
            }
        }
        try std.testing.expectEqual(walked, commandBlockOwnsEntry(block, id));
    }
}

test "ordered block membership matches the full shown entry walk" {
    const alloc = std.testing.allocator;
    var full: CommandOutputBlock = .{
        .entry_id = 1,
        .entry_id_order = .ordered,
        .override_relevance = .some,
    };
    defer full.deinit(alloc);
    try full.live_entry_ids.appendSlice(alloc, &.{ 2, 5, 8 });
    try full.source_entry_ids.appendSlice(alloc, &.{ 3, 4, 6 });
    try full.lines.appendSlice(alloc, &.{
        .{ .stream = .stdout, .text = &.{}, .entry_id = 2 },
        .{ .stream = .stdout, .text = &.{}, .entry_id = 6 },
        .{ .stream = .stdout, .text = &.{}, .entry_id = 9 },
    });
    // Pruned anchors stay linear: a trim can prune any line, so they need
    // not be in ascending order.
    try full.pruned_ranges.appendSlice(alloc, &.{
        .{ .anchor_entry_id = 12, .start_record = 0, .end_record = 1 },
        .{ .anchor_entry_id = 10, .start_record = 1, .end_record = 2 },
        .{ .anchor_entry_id = 11, .start_record = 2, .end_record = 3 },
    });
    try expectOrderedMembershipMatchesWalk(full, 0, 14);

    var sparse: CommandOutputBlock = .{ .entry_id = 4, .entry_id_order = .ordered };
    defer sparse.deinit(alloc);
    try sparse.live_entry_ids.appendSlice(alloc, &.{ 7, 13 });
    try sparse.source_entry_ids.appendSlice(alloc, &.{9});
    try sparse.lines.appendSlice(alloc, &.{
        .{ .stream = .stderr, .text = &.{}, .entry_id = 13 },
        .{ .stream = .stderr, .text = &.{}, .entry_id = 20 },
    });
    try sparse.pruned_ranges.append(alloc, .{ .anchor_entry_id = 3, .start_record = 0, .end_record = 1 });
    try expectOrderedMembershipMatchesWalk(sparse, 0, 22);

    var unproven: CommandOutputBlock = .{ .entry_id = 6 };
    defer unproven.deinit(alloc);
    try unproven.live_entry_ids.appendSlice(alloc, &.{ 4, 9 });
    try unproven.lines.append(alloc, .{ .stream = .stdout, .text = &.{}, .entry_id = 2 });
    try unproven.lines.append(alloc, .{ .stream = .stdout, .text = &.{} });
    try unproven.pruned_ranges.append(alloc, .{ .anchor_entry_id = 11, .start_record = 0, .end_record = 1 });
    try expectOrderedMembershipMatchesWalk(unproven, 0, 12);
}

test "a block's change notes its first kept entry when the notebook dropped the one it showed first" {
    const alloc = std.testing.allocator;
    var shell: struct {
        notebook: struct {
            entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
            command_output_blocks: std.ArrayList(CommandOutputBlock) = .empty,
            derived: derived.Derived = .{},
        } = .{},
    } = .{};
    defer {
        for (shell.notebook.command_output_blocks.items) |*block| block.deinit(alloc);
        shell.notebook.command_output_blocks.deinit(alloc);
        shell.notebook.entries.deinit(alloc);
        shell.notebook.derived.deinit();
    }
    // Entry 2 went, and the blocks still name it before the entries they
    // keep: a running one in its live entries and lines, a finished one,
    // whose first entry the store moved to entry 3, in its source entries.
    for ([_]u32{ 1, 3, 4 }) |id| {
        try shell.notebook.entries.append(alloc, .{ .raw_bytes = .{ .id = id, .bytes = @constCast(""), .class = .command_output } });
    }
    try shell.notebook.command_output_blocks.appendNTimes(alloc, .{}, 2);
    const blocks = shell.notebook.command_output_blocks.items;
    for ([_]u32{ 2, 3, 4 }) |id| {
        try blocks[0].live_entry_ids.append(alloc, id);
        try blocks[0].lines.append(alloc, .{ .stream = .stdout, .text = &.{}, .entry_id = id });
        try blocks[1].source_entry_ids.append(alloc, id);
    }
    blocks[1].entry_id = 3;

    for (0..blocks.len) |index| {
        shell.notebook.derived.settle();
        noteBlock(&shell, index);
        try std.testing.expectEqual(@as(usize, 1), shell.notebook.derived.floor());
    }
}

test "a command output entry's sync that fails an allocation leaves its class, its bytes, and the dirty floor as they were" {
    // The sync sets the entry's class and notes it as changed only after the
    // copy that can fail.
    const alloc = testing_allocator.no_resize;
    var shell: struct {
        notebook: struct {
            entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
            command_output_blocks: std.ArrayList(CommandOutputBlock) = .empty,
            derived: derived.Derived = .{},
        } = .{},
    } = .{};
    defer {
        for (shell.notebook.entries.items) |*entry| entry.deinit(alloc);
        shell.notebook.entries.deinit(alloc);
        shell.notebook.derived.deinit();
    }
    const old_bytes = try alloc.dupe(u8, "old\n");
    shell.notebook.entries.append(alloc, .{ .raw_bytes = .{ .id = 1, .bytes = old_bytes, .class = .tool_status } }) catch |err| {
        alloc.free(old_bytes);
        return err;
    };
    var projection: CommandOutputProjection = .{};
    defer projection.deinit(alloc);
    try projection.bytes.appendSlice(alloc, "new\n");
    try projection.entries.append(alloc, .{ .entry_id = 1, .byte_start = 0, .byte_end = 4 });
    var entry_index = try EntryIndex.init(alloc, shell.notebook.entries.items, 0, null);
    defer entry_index.deinit(alloc);
    shell.notebook.derived.settle();

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, syncCommandOutputEntry(&shell, failing.allocator(), projection, 1, &entry_index));
    const raw = shell.notebook.entries.items[0].raw_bytes;
    try std.testing.expectEqual(transcript_blocks.RawEntryClass.tool_status, raw.class);
    try std.testing.expectEqualStrings("old\n", raw.bytes);
    try std.testing.expectEqual(derived.clean, shell.notebook.derived.floor());
}

test "trimFinishedCommandOutputBlock trims all tail entries when line.entry_id is null" {
    const alloc = std.testing.allocator;
    const MockShell = struct {
        notebook: struct {
            entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
            command_output_blocks: std.ArrayList(CommandOutputBlock) = .empty,
            folded_command_blocks: std.ArrayList(FoldedCommandBlock) = .empty,
            tool_details: std.ArrayList(transcript_blocks.ToolDetailRecord) = .empty,
            command_output_display: transcript_blocks.CommandOutputDisplayState = .{},
            dirty_from_entry_id: ?u32 = null,
        } = .{},
        layout: struct { cols: u16 = 80 } = .{},
        command_output_render: CommandOutputRenderPolicy = .{ .styles = .{} },
        transcript_band_dirty: bool = false,
        rebuilt: usize = 0,
        painted: usize = 0,

        fn deinit(self: *@This()) void {
            for (self.notebook.entries.items) |*entry| entry.deinit(alloc);
            self.notebook.entries.deinit(alloc);
            for (self.notebook.command_output_blocks.items) |*b| b.deinit(alloc);
            self.notebook.command_output_blocks.deinit(alloc);
            self.notebook.folded_command_blocks.deinit(alloc);
            self.notebook.tool_details.deinit(alloc);
        }

        pub fn rebuildTranscriptCacheFromEntries(self: *@This(), _: Allocator, _: []const u8) !void {
            self.rebuilt += 1;
        }

        pub fn recomputeCursorFromTranscript(_: *@This()) void {}

        pub fn requestTranscriptPaint(self: *@This(), _: ?u32) void {
            self.painted += 1;
        }
    };

    var shell = MockShell{};
    defer shell.deinit();

    var block: CommandOutputBlock = .{ .total_lines = 8 };
    for (0..8) |i| {
        const entry_id: u32 = @intCast(i + 1);
        const text = try alloc.print("line-{d}\n", .{i});
        block.retained_text_bytes += text.len;
        try block.lines.append(alloc, .{
            .stream = .stdout,
            .text = text,
            .record_ordinal = i,
            .entry_id = null,
            .terminated = true,
            .visible = true,
        });
        try block.source_entry_ids.append(alloc, entry_id);
        try block.live_entry_ids.append(alloc, entry_id);
        try shell.notebook.entries.append(alloc, .{ .raw_bytes = .{
            .id = entry_id,
            .bytes = try alloc.dupe(u8, "hidden"),
            .class = .command_output,
        } });
    }
    try shell.notebook.command_output_blocks.append(alloc, block);

    try std.testing.expect(try trimFinishedCommandOutputBlock(&shell, alloc, 0));
    const trimmed = &shell.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, compact_output_row_limit), trimmed.lines.items.len);
    try std.testing.expectEqual(@as(usize, compact_output_row_limit), trimmed.live_entry_ids.items.len);
    try std.testing.expectEqual(@as(usize, compact_output_row_limit), trimmed.source_entry_ids.items.len);

    for (0..compact_output_row_limit) |i| {
        try std.testing.expect(!shell.notebook.entries.items[i].raw_bytes.tail_trimmed);
    }
    for (compact_output_row_limit..8) |i| {
        const raw = shell.notebook.entries.items[i].raw_bytes;
        try std.testing.expect(raw.tail_trimmed);
        try std.testing.expectEqual(@as(usize, 0), raw.bytes.len);
    }
}

test "command output admission tracks new descriptors and replaced text in a single decode" {
    const Shell = struct {
        notebook: struct {
            command_output_block_cap: usize = 2 * command_output_line_descriptor_bytes + 4,
            command_output_blocks: std.ArrayList(CommandOutputBlock) = .empty,
        } = .{},
        pub fn appendRawBytesEntryClassified(_: *@This(), _: Allocator, _: []u8, _: anytype) !u32 {
            unreachable;
        }
        pub fn appendRawBytesEntryClassifiedAt(_: *@This(), _: Allocator, _: []u8, _: anytype, _: i64) !u32 {
            unreachable;
        }
    };
    const alloc = std.testing.allocator;
    var shell: Shell = .{};
    defer shell.notebook.command_output_blocks.deinit(alloc);
    try shell.notebook.command_output_blocks.append(alloc, .{});
    const block = &shell.notebook.command_output_blocks.items[0];
    defer block.deinit(alloc);
    var sink = CommandOutputRecordSink(Shell){ .shell = &shell, .alloc = alloc, .block_index = 0, .stream = .stdout, .record = false, .created_at_ms = null };
    defer sink.pending_bytes.deinit(alloc);
    try sink.appendText("ab");
    try sink.finishLine();
    try sink.appendText("cd");
    try sink.flushPending();
    try std.testing.expect(!sink.canRetain(1));
    try sink.replaceLine();
    try std.testing.expect(sink.canRetain(2));
    try std.testing.expect(!sink.canRetain(3));
    try std.testing.expectEqual(commandOutputBlockRetainedBytes(block.*), sink.descriptor_bytes_held.? + block.retained_text_bytes);
}

const FloorTestRuntime = @import("runtime.zig").TranscriptRuntime;

const floor_test_styles: Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };

/// Every entry and command output block of `runtime`, written out so two
/// states compare as text. The caller owns the result.
fn testNotebookText(runtime: *const FloorTestRuntime, alloc: Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    for (runtime.notebook.entries.items) |entry| {
        try writer.print("entry {d}", .{entry.id()});
        if (entry == .raw_bytes) try writer.print(" {t} {} {s}", .{ entry.raw_bytes.class, entry.raw_bytes.tail_trimmed, entry.raw_bytes.bytes });
        try writer.writeByte('\n');
    }
    for (runtime.notebook.command_output_blocks.items) |block| {
        try writer.print("block {?d} total={d} retained={d} open={any} trimmed={} live={any} source={any}\n", .{ block.entry_id, block.total_lines, block.retained_text_bytes, block.open_line_indices, block.tail_trimmed, block.live_entry_ids.items, block.source_entry_ids.items });
        try writer.print("overflow open={any} visible={any} retention={} at={?d}\n", .{ block.overflow_open_records, block.overflow_record_visible, block.retention_overflow, block.overflow_line_index });
        for (block.lines.items) |line| try writer.print("line {s} {} {} {?d}\n", .{ line.text, line.visible, line.terminated, line.entry_id });
        for (block.pruned_ranges.items) |range| try writer.print("pruned {d} {d}..{d}\n", .{ range.anchor_entry_id, range.start_record, range.end_record });
    }
    return out.toOwnedSlice();
}

/// Runs `write` on the notebook `setup` builds, with each of its allocations
/// failing in turn: a write that left the notebook as it was leaves the dirty
/// floor as it was, and a write that changed it, even one that failed after,
/// lowers it (`tests/tla/incremental_transcript/IncrementalTranscript.tla`
/// `Fail` and its `noop-moves-floor` mutant).
fn expectWriteNotesOnlyChanges(
    comptime setup: fn (*FloorTestRuntime, Allocator) anyerror!void,
    comptime write: fn (*FloorTestRuntime, Allocator) anyerror!void,
) !void {
    const alloc = testing_allocator.no_resize;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var runtime: FloorTestRuntime = .{ .layout = .{ .rows = 24, .cols = 72, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
        defer runtime.deinit(alloc);
        try setup(&runtime, alloc);
        runtime.notebook.derived.settle();
        const before = try testNotebookText(&runtime, std.testing.allocator);
        defer std.testing.allocator.free(before);

        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const result = write(&runtime, failing.allocator());
        const after = try testNotebookText(&runtime, std.testing.allocator);
        defer std.testing.allocator.free(after);
        const changed = !std.mem.eql(u8, before, after);
        try std.testing.expectEqual(changed, runtime.notebook.derived.floor() != derived.clean);
        result catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try std.testing.expect(!failing.has_induced_failure);
        return;
    }
}

fn writeTestOutput(runtime: *FloorTestRuntime, alloc: Allocator, text: []const u8) !void {
    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunk(alloc, &metrics, floor_test_styles, .stdout, text, true);
}

fn writeThreeLines(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    try writeTestOutput(runtime, alloc, "one\ntwo\nthree\n");
}

fn writeLineAndPart(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    try writeTestOutput(runtime, alloc, "one\ntw");
}

fn finishOutput(runtime: *FloorTestRuntime, alloc: Allocator, text: []const u8) !void {
    try writeTestOutput(runtime, alloc, text);
    var metrics: Metrics = .{};
    try runtime.flushCommandOutputSummary(alloc, &metrics, floor_test_styles, true);
}

fn finishThreeLines(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    try finishOutput(runtime, alloc, "one\ntwo\nthree\n");
}

fn finishEightLines(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    try finishOutput(runtime, alloc, "1\n2\n3\n4\n5\n6\n7\n8\n");
}

fn trimFinishedBlock(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    _ = try trimFinishedCommandOutputBlock(runtime, alloc, 0);
}

fn trimFirstRetainedLine(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    try std.testing.expect(try trimRetainedCommandOutputLine(runtime, alloc, 0, 0));
}

fn sealFirstBlock(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    try sealCommandOutputBlock(runtime, alloc, 0);
}

fn discardStdoutRecord(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    try discardEmptyProvisionalRecord(runtime, alloc, 0, streamIndex(.stdout));
}

fn discardStderrRecord(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    try discardEmptyProvisionalRecord(runtime, alloc, 0, streamIndex(.stderr));
}

test "a finished block's trim with no line past the compact rows leaves the dirty floor as it was" {
    // The trim notes the block only after its early return.
    try expectWriteNotesOnlyChanges(finishThreeLines, trimFinishedBlock);
}

test "a finished block's trim that fails an allocation leaves the dirty floor as it was" {
    // The trim notes the block only after the allocations
    // that can fail.
    try expectWriteNotesOnlyChanges(finishEightLines, trimFinishedBlock);
}

test "a retained line's trim that fails an allocation leaves the dirty floor as it was" {
    // The trim notes the block only after the allocations
    // that can fail.
    try expectWriteNotesOnlyChanges(writeThreeLines, trimFirstRetainedLine);
}

test "a block's seal that fails an allocation leaves the dirty floor as it was" {
    // The seal notes the block only after the allocation
    // that can fail.
    try expectWriteNotesOnlyChanges(writeThreeLines, sealFirstBlock);
}

test "a discard of a stream with no open record leaves the dirty floor as it was" {
    // The discard notes the block only after its early
    // returns.
    try expectWriteNotesOnlyChanges(writeThreeLines, discardStderrRecord);
}

test "a discard of an open record with text leaves the dirty floor as it was" {
    // The discard notes the block only after its early
    // returns.
    try expectWriteNotesOnlyChanges(writeLineAndPart, discardStdoutRecord);
}

fn writeLineAndPartialCharacter(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    try writeTestOutput(runtime, alloc, "one\n\xe2\x82");
}

fn finishFirstBlock(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    try finishCommandOutputBlock(runtime, alloc, 0, true, null);
}

fn writePartWithNoUndo(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    var metrics: Metrics = .{};
    _ = try writeCommandOutputChunkUncommitted(runtime, alloc, &metrics, floor_test_styles, null, .stdout, "o", true);
}

/// Writes past the block's cap with an open record of a line the block drops,
/// whose fragment already shows.
fn writeVisibleDroppedFragment(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    try writeTestOutput(runtime, alloc, "kept\n");
    runtime.notebook.command_output_block_cap = commandOutputBlockRetainedBytes(runtime.notebook.command_output_blocks.items[0]);
    try writeTestOutput(runtime, alloc, "dropped\rreplacement");
    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expect(block.overflow_open_records[0] and block.overflow_record_visible[0]);
}

fn writeDroppedFragment(runtime: *FloorTestRuntime, alloc: Allocator) !void {
    var metrics: Metrics = .{};
    _ = try writeCommandOutputChunkUncommitted(runtime, alloc, &metrics, floor_test_styles, null, .stdout, "more", true);
}

test "a seal of a block sealed before leaves the dirty floor as it was" {
    // The seal notes nothing when the block has nothing left to move.
    try expectWriteNotesOnlyChanges(finishThreeLines, sealFirstBlock);
}

test "a finish of a block with no open record leaves the dirty floor as it was" {
    // The finish notes the block only when its decoders' finish or a stream
    // changes it.
    try expectWriteNotesOnlyChanges(writeThreeLines, finishFirstBlock);
}

test "a decoded write that fails an allocation before it changes the block leaves the dirty floor as it was" {
    // The write with no undo notes the block only after the sink's first
    // allocation.
    try expectWriteNotesOnlyChanges(writeLineAndPart, writePartWithNoUndo);
}

test "a fragment of a dropped line that already shows leaves the dirty floor as it was" {
    // The fragment notes nothing when its record already shows.
    try expectWriteNotesOnlyChanges(writeVisibleDroppedFragment, writeDroppedFragment);
}

test "a finish of a block whose streams finished already leaves the dirty floor as it was" {
    // The finish notes the block only once it knows that a stream has
    // anything to finish.
    try expectWriteNotesOnlyChanges(finishThreeLines, finishFirstBlock);
}

test "a finish of an open record or held bytes notes the block" {
    try expectWriteNotesOnlyChanges(writeLineAndPart, finishFirstBlock);
    try expectWriteNotesOnlyChanges(writeLineAndPartialCharacter, finishFirstBlock);
}

test "command output far below its cap never walks the block's lines" {
    const alloc = testing_allocator.no_resize;
    var runtime: FloorTestRuntime = .{ .layout = .{ .rows = 24, .cols = 72, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
    defer runtime.deinit(alloc);

    const walks_before = retained_bytes_walks;
    var index: usize = 0;
    while (index < 40) : (index += 1) {
        var buf: [32]u8 = undefined;
        // Whole lines take the canonical batch once the compact view is
        // full; a line split over two chunks goes through the decoder.
        if (index % 3 == 0) {
            try writeTestOutput(&runtime, alloc, "split-");
            try writeTestOutput(&runtime, alloc, try std.mem.print(&buf, "{d}\n", .{index}));
        } else {
            try writeTestOutput(&runtime, alloc, try std.mem.print(&buf, "line-{d}\n", .{index}));
        }
    }

    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 40), block.lines.items.len);
    try std.testing.expect(!block.retention_overflow);
    try std.testing.expectEqual(walks_before, retained_bytes_walks);
}

var bound_test_empty_text: [0]u8 = .{};

/// Each line, with or without an entry, then the index lists.
fn boundTestBlock(alloc: Allocator, block: *CommandOutputBlock) !void {
    for (0..12) |index| {
        try block.lines.append(alloc, .{
            .stream = .stdout,
            .text = &bound_test_empty_text,
            .entry_id = if (index % 4 == 0) null else @intCast(index),
        });
    }
    block.retained_text_bytes = 300;
    try block.pruned_ranges.append(alloc, .{ .anchor_entry_id = 1, .start_record = 0, .end_record = 2 });
    try block.live_entry_ids.appendSlice(alloc, &.{ 1, 2, 3 });
    try block.source_entry_ids.append(alloc, 9);
}

test "the retained-byte bound holds the exact count and decides the same records" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{};
    defer {
        block.lines.deinit(alloc);
        block.pruned_ranges.deinit(alloc);
        block.live_entry_ids.deinit(alloc);
        block.source_entry_ids.deinit(alloc);
    }
    try boundTestBlock(alloc, &block);
    const exact = commandOutputBlockRetainedBytes(block);
    const bound = commandOutputBlockRetainedBytesBound(block);
    try std.testing.expectEqual(exact + 3 * command_output_entry_descriptor_bytes, bound);

    var records: [3]command_output_content.CanonicalRecord = .{ .{ .stream = .stdout }, .{ .stream = .stdout }, .{ .stream = .stdout } };
    defer for (&records) |*record| record.text.deinit(alloc);
    for (&records, [_][]const u8{ "a", "bbbbbbbbbbbbbbbb", "cc" }) |*record, text| try record.text.appendSlice(alloc, text);

    const Shell = struct { notebook: struct { command_output_block_cap: usize } };
    var cap = exact -| 64;
    while (cap < bound + 3 * commandOutputLineRetainedBytes(32)) : (cap += 1) {
        var shell: Shell = .{ .notebook = .{ .command_output_block_cap = cap } };
        var expected: usize = 0;
        var retained = exact;
        for (records) |record| {
            const footprint = commandOutputLineRetainedBytes(record.text.items.len);
            if (retained > cap or footprint > cap - retained) break;
            retained += footprint;
            expected += 1;
        }
        try std.testing.expectEqual(expected, canonicalRecordsWithinCap(&shell, block, &records));
    }
}

test "every line with an entry makes the bound exact" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{};
    defer block.lines.deinit(alloc);
    for (0..5) |index| try block.lines.append(alloc, .{ .stream = .stderr, .text = &bound_test_empty_text, .entry_id = @intCast(index) });
    block.retained_text_bytes = 17;
    try std.testing.expectEqual(commandOutputBlockRetainedBytes(block), commandOutputBlockRetainedBytesBound(block));
}

test "a command's end syncs only its own block's entries" {
    const alloc = testing_allocator.no_resize;
    var runtime: FloorTestRuntime = .{ .layout = .{ .rows = 24, .cols = 72, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
    defer runtime.deinit(alloc);
    for (0..30) |_| try finishThreeLines(&runtime, alloc);
    try writeTestOutput(&runtime, alloc, "one\ntwo\nthree\nfour\nfive\nsix\nseven\n");
    const blocks = runtime.notebook.command_output_blocks.items.len;
    try std.testing.expect(blocks >= 2);

    block_syncs_for_test = 0;
    var metrics: Metrics = .{};
    try runtime.flushCommandOutputSummary(alloc, &metrics, floor_test_styles, true);
    try std.testing.expectEqual(@as(usize, 1), block_syncs_for_test);

    block_syncs_for_test = 0;
    _ = try trimFinishedCommandOutputBlock(&runtime, alloc, runtime.notebook.command_output_blocks.items.len - 1);
    try std.testing.expect(block_syncs_for_test <= 1);
}

const sync_test_layout: types.Layout = .{ .rows = 24, .cols = 72, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 };

fn syncTestLifecycleId(call_id: []const u8) types.ToolLifecycleId {
    return .{ .turn_id = 1, .call_id = call_id };
}

fn writeCommandTestOutput(runtime: *FloorTestRuntime, alloc: Allocator, styles: Styles, call_id: []const u8, text: []const u8) !void {
    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, syncTestLifecycleId(call_id), .stdout, text, true);
}

fn finishCommandTestOutput(runtime: *FloorTestRuntime, alloc: Allocator, call_id: []const u8) !void {
    try writeCommandTestOutput(runtime, alloc, floor_test_styles, call_id, "done\n");
    var metrics: Metrics = .{};
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, floor_test_styles, syncTestLifecycleId(call_id), true);
}

// In tests, the end of "other" checks every block with a full sync and
// fails with `error.TestOtherBlockOutOfSync` when one it skipped was stale.

test "another command's end syncs a live command's lines that came in a batch" {
    const alloc = testing_allocator.no_resize;
    var runtime: FloorTestRuntime = .{ .layout = sync_test_layout };
    defer runtime.deinit(alloc);
    try finishThreeLines(&runtime, alloc);
    try writeCommandTestOutput(&runtime, alloc, floor_test_styles, "live", "1\n2\n3\n4\n5\n6\n");
    try writeCommandTestOutput(&runtime, alloc, floor_test_styles, "live", "7\n8\n");
    try finishCommandTestOutput(&runtime, alloc, "other");
}

test "another command's end syncs a live command's lines it only counted" {
    const alloc = testing_allocator.no_resize;
    var runtime: FloorTestRuntime = .{ .layout = sync_test_layout };
    defer runtime.deinit(alloc);
    try finishThreeLines(&runtime, alloc);
    try writeCommandTestOutput(&runtime, alloc, floor_test_styles, "live", "1\n2\n3\n");
    const live = runtime.notebook.command_output_blocks.items.len - 1;
    runtime.notebook.command_output_block_cap = commandOutputBlockRetainedBytes(runtime.notebook.command_output_blocks.items[live]);
    try writeCommandTestOutput(&runtime, alloc, floor_test_styles, "live", "4\n");
    try std.testing.expect(runtime.notebook.command_output_blocks.items[live].retention_overflow);
    try writeCommandTestOutput(&runtime, alloc, floor_test_styles, "live", "5\n6\n7\n");
    runtime.notebook.command_output_block_cap = std.math.maxInt(usize);
    try finishCommandTestOutput(&runtime, alloc, "other");
}

test "another command's end syncs a live command written at other columns" {
    const alloc = testing_allocator.no_resize;
    var runtime: FloorTestRuntime = .{ .layout = sync_test_layout };
    defer runtime.deinit(alloc);
    try finishThreeLines(&runtime, alloc);
    runtime.layout.cols = 30;
    try writeCommandTestOutput(&runtime, alloc, floor_test_styles, "live", "a line that wraps at thirty columns but fits in seventy-two\n");
    runtime.layout.cols = sync_test_layout.cols;
    try finishCommandTestOutput(&runtime, alloc, "other");
}

test "another command's end syncs a live command written with other styles" {
    const alloc = testing_allocator.no_resize;
    var runtime: FloorTestRuntime = .{ .layout = sync_test_layout };
    defer runtime.deinit(alloc);
    try finishThreeLines(&runtime, alloc);
    var dim_styles = floor_test_styles;
    dim_styles.dim_style = "\x1b[2m";
    try writeCommandTestOutput(&runtime, alloc, dim_styles, "live", "1\n2\n3\n4\n5\n6\n7\n");
    try finishCommandTestOutput(&runtime, alloc, "other");
}

test "another command's end syncs a block a retained line's trim changed" {
    const alloc = testing_allocator.no_resize;
    var runtime: FloorTestRuntime = .{ .layout = sync_test_layout };
    defer runtime.deinit(alloc);
    try finishThreeLines(&runtime, alloc);
    try std.testing.expect(try trimRetainedCommandOutputLine(&runtime, alloc, 0, 0));
    try finishCommandTestOutput(&runtime, alloc, "other");
}

test "a finished command's trim that fails an allocation leaves its block to the next sync" {
    const alloc = testing_allocator.no_resize;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var runtime: FloorTestRuntime = .{ .layout = sync_test_layout };
        defer runtime.deinit(alloc);
        try finishThreeLines(&runtime, alloc);
        try finishEightLines(&runtime, alloc);
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        if (trimFinishedCommandOutputBlock(&runtime, failing.allocator(), 1)) |trimmed| {
            try std.testing.expect(trimmed);
            break;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try finishCommandTestOutput(&runtime, alloc, "other");
    }
}

test "a decoded write under a shown assistant tail syncs only its own block" {
    const transcript_store = @import("store.zig");
    const alloc = testing_allocator.no_resize;
    var runtime: FloorTestRuntime = .{ .layout = sync_test_layout };
    defer runtime.deinit(alloc);
    for (0..4) |_| try finishThreeLines(&runtime, alloc);
    const tail = try alloc.alloc(transcript_blocks.TranscriptEntry, 1);
    var segments: transcript_blocks.AssistantTurnSegments = .{};
    segments.text.appendSlice(alloc, "streaming") catch |err| {
        alloc.free(tail);
        return err;
    };
    tail[0] = .{ .assistant_turn = .{ .id = transcript_store.tail_entry_id, .segments = segments } };
    transcript_store.setAssistantTail(&runtime, alloc, tail);

    block_syncs_for_test = 0;
    try writeCommandTestOutput(&runtime, alloc, floor_test_styles, "live", "one\n");
    try std.testing.expectEqual(@as(usize, 1), block_syncs_for_test);
    const entries = runtime.notebook.entries.items;
    try std.testing.expect(std.mem.find(u8, entries[entries.len - 1].raw_bytes.bytes, "one") != null);
    try std.testing.expect(transcript_store.replyFollows(&runtime));
}

test "a historical command detail syncs only the block it attaches to" {
    const alloc = testing_allocator.no_resize;
    var runtime: FloorTestRuntime = .{ .layout = sync_test_layout };
    defer runtime.deinit(alloc);
    for (0..4) |_| try finishThreeLines(&runtime, alloc);
    const entry_id = try runtime.appendRawTranscriptEntryClassified(alloc, "● Ran false\n", .tool_status);

    block_syncs_for_test = 0;
    try runtime.attachHistoricalToolDetailAfterCommandOutput(
        alloc,
        entry_id,
        .{ .id = "historical-exit", .name = "run_command", .arguments_json = "{\"command\":\"false\"}" },
        .command,
        .{
            .tool_call_id = @constCast("historical-exit"),
            .tool_name = @constCast("run_command"),
            .status = .failure,
            .output = @constCast("exit_code=7\n"),
            .output_bytes = 12,
            .stored_output_bytes = 12,
            .command_process_presentation = .{ .exit_code = 7 },
        },
    );
    try std.testing.expectEqual(@as(usize, 1), block_syncs_for_test);
    const last = runtime.notebook.command_output_blocks.items[runtime.notebook.command_output_blocks.items.len - 1];
    try std.testing.expectEqual(@as(?types.CommandProcessPresentation, .{ .exit_code = 7 }), processPresentationForBlock(&runtime, last));
}

test "a command whose lines come in batches syncs only its own block at its end" {
    const alloc = testing_allocator.no_resize;
    var runtime: FloorTestRuntime = .{ .layout = sync_test_layout };
    defer runtime.deinit(alloc);
    for (0..4) |_| try finishThreeLines(&runtime, alloc);
    try writeCommandTestOutput(&runtime, alloc, floor_test_styles, "live", "1\n2\n3\n4\n5\n6\n");
    try writeCommandTestOutput(&runtime, alloc, floor_test_styles, "live", "7\n8\n");

    block_syncs_for_test = 0;
    var metrics: Metrics = .{};
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, floor_test_styles, syncTestLifecycleId("live"), true);
    try std.testing.expectEqual(@as(usize, 1), block_syncs_for_test);
}

test "a finished command's trim takes its dropped lines' ids out in one pass" {
    const alloc = testing_allocator.no_resize;
    var runtime: FloorTestRuntime = .{ .layout = .{ .rows = 24, .cols = 72, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
    defer runtime.deinit(alloc);
    const line_count = 2_000;
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    for (0..line_count) |index| try text.writer.print("line-{d}\n", .{index});
    try finishOutput(&runtime, alloc, text.written());

    // What removing each dropped line's id one call at a time leaves.
    const block = &runtime.notebook.command_output_blocks.items[0];
    var expected_live: std.ArrayList(u32) = .empty;
    defer expected_live.deinit(std.testing.allocator);
    try expected_live.appendSlice(std.testing.allocator, block.live_entry_ids.items);
    var expected_source: std.ArrayList(u32) = .empty;
    defer expected_source.deinit(std.testing.allocator);
    try expected_source.appendSlice(std.testing.allocator, block.source_entry_ids.items);
    for (compact_output_row_limit..block.lines.items.len) |line_index| {
        const id = commandOutputLineEntryId(block.*, line_index) orelse continue;
        removeEntryId(&expected_live, id);
        removeEntryId(&expected_source, id);
    }

    id_list_steps_for_test = 0;
    try std.testing.expect(try trimFinishedCommandOutputBlock(&runtime, alloc, 0));
    const trimmed = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, compact_output_row_limit), trimmed.lines.items.len);
    try std.testing.expectEqualSlices(u32, expected_live.items, trimmed.live_entry_ids.items);
    try std.testing.expectEqualSlices(u32, expected_source.items, trimmed.source_entry_ids.items);
    // Each list is read once, not shifted once for each dropped line.
    try std.testing.expect(id_list_steps_for_test <= 2 * (line_count + compact_output_row_limit));
}

test "removing ids in one pass matches removing them one at a time" {
    const alloc = std.testing.allocator;
    const start = [_]u32{ 4, 7, 7, 9, 4, 12, 7, 15 };
    var removals = try IdRemovals.init(alloc, &.{ 7, 99, 4, 7 });
    defer removals.deinit(alloc);

    var one_pass: std.ArrayList(u32) = .empty;
    defer one_pass.deinit(alloc);
    try one_pass.appendSlice(alloc, &start);
    removeEachIdsFirstUses(&one_pass, &removals, .live);

    var one_at_a_time: std.ArrayList(u32) = .empty;
    defer one_at_a_time.deinit(alloc);
    try one_at_a_time.appendSlice(alloc, &start);
    for ([_]u32{ 7, 7, 4, 99 }) |id| removeEntryId(&one_at_a_time, id);

    try std.testing.expectEqualSlices(u32, one_at_a_time.items, one_pass.items);
    try std.testing.expectEqualSlices(u32, &.{ 9, 4, 12, 7, 15 }, one_pass.items);
}

test "each id list takes its own uses of a dropped id" {
    const alloc = std.testing.allocator;
    var removals = try IdRemovals.init(alloc, &.{ 7, null, 7 });
    defer removals.deinit(alloc);

    try std.testing.expect(removals.take(7, .live));
    try std.testing.expect(removals.take(7, .live));
    try std.testing.expect(!removals.take(7, .live));
    try std.testing.expect(removals.take(7, .source));
    try std.testing.expect(removals.take(7, .source));
    try std.testing.expect(!removals.take(7, .source));
    try std.testing.expect(!removals.take(8, .source));
}

test "a finished command's trim walks the notebook's entries once" {
    const alloc = testing_allocator.no_resize;
    for ([_]bool{ true, false }) |synced| {
        var runtime: FloorTestRuntime = .{ .layout = .{ .rows = 24, .cols = 72, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
        defer runtime.deinit(alloc);
        try finishThreeLines(&runtime, alloc);
        try finishEightLines(&runtime, alloc);
        // A block other than the trimmed one makes the sync of every block
        // read the index for a block the trim did not build it for.
        if (!synced) markCommandEntriesUnsynced(&runtime);
        try std.testing.expectEqual(synced, commandEntriesSynced(&runtime));

        entry_index_builds_for_test = 0;
        try std.testing.expect(try trimFinishedCommandOutputBlock(&runtime, alloc, 1));
        try std.testing.expectEqual(@as(usize, 1), entry_index_builds_for_test);
        try std.testing.expect(commandEntriesSynced(&runtime));
        try std.testing.expect(!try syncCommandOutputBlockEntries(&runtime, alloc));
    }
}

test "removing a block while block index is unsynced invalidates the index" {
    const alloc = std.testing.allocator;
    var shell: struct {
        notebook: struct {
            entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
            command_output_blocks: std.ArrayList(CommandOutputBlock) = .empty,
            command_output_index: BlockIndex = .{},
            command_output_display: transcript_blocks.CommandOutputDisplayState = .{},
            next_entry_id: u32 = 1,
            replaceable_last_line: bool = false,
            replaceable_start: usize = 0,
        } = .{},
        command_output_render: CommandOutputRenderPolicy = .{},
    } = .{};
    defer {
        shell.notebook.command_output_index.deinit(alloc);
        for (shell.notebook.command_output_blocks.items) |*block| block.deinit(alloc);
        shell.notebook.command_output_blocks.deinit(alloc);
        shell.notebook.entries.deinit(alloc);
    }

    for ([_][]const u8{ "call-a", "call-b" }) |name| {
        const duped = try alloc.dupe(u8, name);
        errdefer alloc.free(duped);
        try shell.notebook.command_output_blocks.append(alloc, .{
            .lifecycle_id = .{ .turn_id = 1, .call_id = duped },
        });
    }
    try std.testing.expect(try ensureBlockIndex(&shell, alloc));
    try std.testing.expect(shell.notebook.command_output_index.synced(2));

    // Direct append leaves the index unsynced while valid stays true.
    {
        const call_c = try alloc.dupe(u8, "call-c");
        errdefer alloc.free(call_c);
        try shell.notebook.command_output_blocks.append(alloc, .{
            .lifecycle_id = .{ .turn_id = 1, .call_id = call_c },
        });
    }
    // Removing block 0 frees call-a and returns blocks.len to 2; the index
    // must not become synced again with a dangling slice in by_lifecycle.
    removeCommandOutputBlock(&shell, alloc, 0);
    try std.testing.expect(!shell.notebook.command_output_index.valid);
    try std.testing.expect(!shell.notebook.command_output_index.synced(shell.notebook.command_output_blocks.items.len));
    // Re-syncing and looking up call-a must return null without touching freed memory.
    try std.testing.expect(try ensureBlockIndex(&shell, alloc));
    try std.testing.expectEqual(@as(?usize, null), commandOutputBlockIndexForLifecycle(&shell, .{ .turn_id = 1, .call_id = "call-a" }));
    try std.testing.expectEqual(@as(?usize, 1), commandOutputBlockIndexForLifecycle(&shell, .{ .turn_id = 1, .call_id = "call-c" }));

    // Same for DecodeUndo.restore popping an unsynced appended block.
    var undo = DecodeUndo.capture(&shell, null, .stdout);
    {
        const call_d = try alloc.dupe(u8, "call-d");
        errdefer alloc.free(call_d);
        try shell.notebook.command_output_blocks.append(alloc, .{
            .lifecycle_id = .{ .turn_id = 1, .call_id = call_d },
        });
    }
    undo.finish(&shell, alloc, false);
    try std.testing.expect(!shell.notebook.command_output_index.valid);
}

test "syncBlockEntries keeps override_relevance non-none for non-raw entries" {
    const alloc = std.testing.allocator;
    var shell: struct {
        notebook: struct {
            entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
            command_output_blocks: std.ArrayList(CommandOutputBlock) = .empty,
            command_output_index: BlockIndex = .{},
            command_output_display: transcript_blocks.CommandOutputDisplayState = .{},
            derived: derived.Derived = .{},
        } = .{},
        layout: struct { cols: u16 = 80 } = .{},
        command_output_render: CommandOutputRenderPolicy = .{},
    } = .{};
    defer {
        shell.notebook.command_output_index.deinit(alloc);
        for (shell.notebook.command_output_blocks.items) |*block| block.deinit(alloc);
        shell.notebook.command_output_blocks.deinit(alloc);
        shell.notebook.entries.deinit(alloc);
        shell.notebook.derived.deinit();
    }

    try shell.notebook.entries.append(alloc, .{ .semantic_notice = .{
        .id = 1,
        .created_at_ms = 0,
        .topic = "info",
        .tone = .neutral,
        .body = "kept notice",
        .visibility = .full_only,
        .detail = "",
        .detail_visibility = .full_only,
        .pending_replacement = false,
    } });
    {
        var block: CommandOutputBlock = .{ .entry_id = 1, .total_lines = 1, .override_relevance = .unknown };
        errdefer block.deinit(alloc);
        {
            const text = try alloc.dupe(u8, "line\n");
            errdefer alloc.free(text);
            try block.lines.append(alloc, .{ .stream = .stdout, .text = text, .entry_id = 1, .terminated = true });
        }
        try shell.notebook.command_output_blocks.append(alloc, block);
    }

    _ = try syncCommandOutputBlockEntriesAt(&shell, alloc, 0);
    try std.testing.expect(shell.notebook.command_output_blocks.items[0].override_relevance != .none);
}
