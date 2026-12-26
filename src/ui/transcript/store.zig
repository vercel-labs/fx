// Host contract:
// - one field, `notebook`, holding the transcript content the store edits:
//   transcript, entries, next_entry_id, last_rendered_cols,
//   transcript_cache_origin_untrimmed, max_transcript_bytes,
//   folded_command_blocks, command_output_blocks, command_output_display,
//   tool_details, full_transcript_content_revision,
//   replaceable_last_line, replaceable_start, transcript_release
// - methods: assertCanMutateTranscript, advanceCursor, invalidateTranscriptAnchor,
//   recomputeCursorFromTranscript, writeTranscriptBytes,
//   writeTranscriptClassified, transcriptWrapCols, resetTranscriptViewport,
//   resetPaintedTranscriptView, adoptTranscriptView, adoptCommittedTranscriptView,
//   transcriptCursorRow, transcriptCursorCol, replaceableRow, setReplaceableRow,
//   committedTranscriptFlow, committedPublicationLimit, commandOutputRender
// - screen state (layout, cursor, viewport, painted rows, replaceable row,
//   commit anchor, render styles, the Ctrl+O view, tool-call collapsing, and
//   the paint band) is reached only through these methods, never as fields.
//   The one exception is requestTranscriptPaint's fallback for hosts without
//   markTranscriptContentDirty, which sets transcript_band_dirty itself.

const std = @import("std");
const builtin = @import("builtin");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const theme_retint = @import("../../core/shared/theme_retint.zig");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const full_transcript_metadata = @import("../../core/output/full_transcript_metadata.zig");
const command_output_content = @import("../../core/tooling/command_output_content.zig");
const command_output_runtime = @import("command_output_runtime.zig");
const render_engine = @import("../render_engine.zig");
const question_resolution = render_engine.question_resolution;
const source_preparation = @import("source_preparation.zig");
const derived = @import("derived/derived.zig");
const tool_group_projection = @import("tool_group_projection.zig");
const replaceable_line = @import("replaceable_line.zig");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const user_message_card = @import("../assistant/user_message_card.zig");
const input_visual_layout = @import("../input/visual_layout.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const transcript_blocks = render_engine.transcript_blocks;
const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");

const AssistantTurnSegments = transcript_blocks.AssistantTurnSegments;
const RawEntryClass = transcript_blocks.RawEntryClass;
const Styles = transcript_blocks.Styles;
const ToolDetailRecord = transcript_blocks.ToolDetailRecord;
const TranscriptEntry = transcript_blocks.TranscriptEntry;
const CommandOutputBlock = command_output_runtime.CommandOutputBlock;
const SkillTokenSpan = input_visual_layout.SkillTokenSpan;

/// The host's wrap width, or 80 columns before the first layout is known.
fn wrapCols(self: anytype) u16 {
    const cols = self.transcriptWrapCols();
    return if (cols > 0) cols else 80;
}

pub const TranscriptSourceRewriteMode = enum {
    strict,
    preserve_same_epoch,
};

pub const LifecycleEntryUpdate = struct {
    entry_id: u32,
    bytes: []const u8,
};

/// True when `Shell` keeps its transcript content in a `notebook` field that
/// has `name`.
fn hasNotebookField(comptime Shell: type, comptime name: []const u8) bool {
    if (!@hasField(Shell, "notebook")) return false;
    return @hasField(@FieldType(Shell, "notebook"), name);
}

/// A read-only preparation view that matches the shadow's preparation state:
/// fresh screen defaults from `adoptTranscriptView`, live notebook content,
/// an empty derived state over the live source, a read-only frozen prefix,
/// no live tail previews, and an invalid commit state.
pub fn readOnlyPreparationView(self: anytype, include_assistant_tail: bool) @TypeOf(self.*) {
    const Runtime = @TypeOf(self.*);
    var view: Runtime = .{};
    if (comptime @hasDecl(Runtime, "adoptTranscriptView")) {
        view.adoptTranscriptView(self);
    } else {
        view = self.*;
    }
    if (comptime @hasField(Runtime, "notebook")) {
        view.notebook = self.notebook;
        if (comptime hasNotebookField(Runtime, "derived")) view.notebook.derived = .{};
    }
    if (comptime @hasField(Runtime, "preparation_read_only")) view.preparation_read_only = true;
    if (comptime @hasField(Runtime, "frozen_prefix")) {
        view.frozen_prefix = if (comptime @hasDecl(Runtime, "borrowedFrozenPrefix"))
            self.borrowedFrozenPrefix().*
        else
            self.frozen_prefix;
        view.frozen_prefix.read_only = true;
    }
    if (comptime @hasField(Runtime, "frozen_prefix_source")) view.frozen_prefix_source = null;
    if (comptime @hasDecl(Runtime, "borrowedDerived")) view.derived_source = self.borrowedDerived();
    if (comptime @hasField(Runtime, "shadow_reply_follows")) view.shadow_reply_follows = replyFollows(self);
    if (comptime @hasField(Runtime, "tail_preview_max_rows")) view.tail_preview_max_rows = null;
    if (comptime @hasField(Runtime, "tail_block_previews")) view.tail_block_previews = .{};
    if (comptime @hasField(Runtime, "has_committed_frame")) view.has_committed_frame = false;
    if (comptime @hasField(Runtime, "transcript_commit_state")) view.transcript_commit_state = .invalid;
    if (comptime @hasField(Runtime, "assistant_tail")) {
        view.assistant_tail = if (include_assistant_tail) self.assistant_tail else .empty;
    }
    if (comptime @hasField(Runtime, "render_requests")) view.render_requests = .{};
    return view;
}

noinline fn requestTranscriptPaint(self: anytype) void {
    const Runtime = @TypeOf(self.*);
    if (comptime @hasDecl(Runtime, "markTranscriptContentDirty")) {
        self.markTranscriptContentDirty();
    } else if (comptime @hasDecl(Runtime, "markTranscriptDirty")) {
        self.markTranscriptDirty();
    } else {
        self.transcript_band_dirty = true;
    }
}

noinline fn requestTranscriptPaintFrom(self: anytype, entry_id: u32) void {
    const Runtime = @TypeOf(self.*);
    if (comptime @hasDecl(Runtime, "markTranscriptContentDirtyFrom")) {
        self.markTranscriptContentDirtyFrom(entry_id);
    } else {
        requestTranscriptPaint(self);
    }
}

fn reconcileTranscriptAnchorAfterSourceChange(
    self: anytype,
    force_rebase: bool,
    reason: []const u8,
    mode: TranscriptSourceRewriteMode,
) void {
    reconcileTranscriptAnchorAfterSourceChangeUsingSource(
        self,
        self.notebook.transcript.items,
        force_rebase,
        reason,
        mode,
    );
}

fn reconcileTranscriptAnchorAfterSourceChangeUsingSource(
    self: anytype,
    reconciliation_source: []const u8,
    force_rebase: bool,
    reason: []const u8,
    mode: TranscriptSourceRewriteMode,
) void {
    const Runtime = @TypeOf(self.*);
    if (comptime @hasDecl(Runtime, "reconcileTranscriptCommitSourceWithRewriteMode")) {
        self.reconcileTranscriptCommitSourceWithRewriteMode(
            reconciliation_source,
            force_rebase,
            reason,
            mode,
        );
    } else if (comptime @hasDecl(Runtime, "reconcileTranscriptCommitSource")) {
        self.reconcileTranscriptCommitSource(
            reconciliation_source,
            force_rebase,
            reason,
        );
    } else if (comptime @hasDecl(Runtime, "stableTranscriptProjectionForFlow") and
        @hasDecl(Runtime, "invalidateTranscriptAnchor"))
    {
        if (force_rebase or
            self.stableTranscriptProjectionForFlow(reconciliation_source) == null)
        {
            self.invalidateTranscriptAnchor(reason);
        }
    }
}

/// Preserve an already committed prefix while an owner-level detached build
/// replaces the transcript state. The complete source is used only for
/// reconciliation; retained entries remain authoritative after publication.
pub fn reconcileDetachedInstallSource(
    self: anytype,
    source: []const u8,
) void {
    if (comptime @hasDecl(@TypeOf(self.*), "committedRetentionIdentity") and @hasDecl(@TypeOf(self.*), "resetTranscriptAnchor")) {
        if (self.committedRetentionIdentity()) |identity| {
            if (identity.publication_entries.len > 0 or self.fullTranscriptActive()) self.resetTranscriptAnchor("resume_projection_install");
        }
    }
    reconcileTranscriptAnchorAfterSourceChangeUsingSource(
        self,
        source,
        false,
        "resume_projection_install",
        .strict,
    );
}

pub fn initBacking(self: anytype, alloc: Allocator) !void {
    try self.notebook.transcript.ensureTotalCapacity(alloc, self.notebook.max_transcript_bytes);
}

pub fn ensurePaintReservation(self: anytype, alloc: Allocator) !void {
    if (self.notebook.transcript.capacity < self.notebook.max_transcript_bytes) {
        try self.notebook.transcript.ensureTotalCapacity(alloc, self.notebook.max_transcript_bytes);
    }
}

pub fn rebuildTranscriptFromRendered(self: anytype, alloc: Allocator, bytes: []const u8, label: []const u8) !void {
    const start = cappedTailStart(bytes, self.notebook.max_transcript_bytes);
    try self.notebook.transcript.ensureTotalCapacity(alloc, bytes.len - start);
    self.notebook.transcript_cache_origin_untrimmed = false;
    self.notebook.transcript.clearRetainingCapacity();
    if (start > 0) {
        debug_trace.logf("transcript_cap", "{s} trimmed {d} leading bytes (bytes.len={d} cap={d})", .{ label, start, bytes.len, self.notebook.max_transcript_bytes });
    }
    self.notebook.transcript.appendSliceAssumeCapacity(bytes[start..]);
    self.notebook.transcript_cache_origin_untrimmed = start == 0;
    self.notebook.last_rendered_cols = wrapCols(self);
}

pub fn retainedStructuredBytes(self: anytype) usize {
    var total: usize = 0;
    for (self.notebook.entries.items) |entry| total += entryRetainedBytes(entry);
    for (self.notebook.folded_command_blocks.items) |block| total += command_output_runtime.foldedBlockRetainedBytes(block);
    for (self.notebook.command_output_blocks.items) |block| total += command_output_runtime.commandOutputBlockRetainedBytes(block);
    return total;
}

fn entryRetainedBytes(entry: TranscriptEntry) usize {
    return switch (entry) {
        .raw_bytes => |e| e.bytes.len + switch (e.turn_recap) {
            .text => |recap| recap.len,
            .uncomputed, .empty => 0,
        },
        .semantic_notice => |e| e.topic.len + e.body.len + e.detail.len,
        .user_turn => |e| blk: {
            var total = e.turn.text.len;
            for (e.turn.images) |img| {
                total += img.path.len;
                total += img.media_type.len;
            }
            for (e.skill_tokens) |token| {
                total += token.name.len;
                total += token.path.len;
            }
            break :blk total;
        },
        .assistant_turn => |e| e.segments.text.items.len,
        .assistant_table => |e| tableRetainedBytes(e.table),
        .assistant_code_block => |e| e.block.language.len + e.block.code.len,
        .assistant_thematic_rule => 0,
        .question_answers => |e| question_resolution.answersRetainedBytes(e.answers),
    };
}

pub fn entrySnapshotRetainedBytes(entry: TranscriptEntry) usize {
    return @sizeOf(TranscriptEntry) +| entryRetainedBytes(entry);
}

fn dupeSkillTokenSpans(alloc: Allocator, skill_tokens: []const SkillTokenSpan) ![]SkillTokenSpan {
    if (skill_tokens.len == 0) return &.{};
    const copy = try alloc.alloc(SkillTokenSpan, skill_tokens.len);
    var filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < filled) : (i += 1) {
            alloc.free(@constCast(copy[i].name));
            alloc.free(@constCast(copy[i].path));
        }
        alloc.free(copy);
    }
    while (filled < skill_tokens.len) : (filled += 1) {
        const name = try alloc.dupe(u8, skill_tokens[filled].name);
        errdefer alloc.free(name);
        copy[filled] = .{
            .raw_start = skill_tokens[filled].raw_start,
            .raw_end = skill_tokens[filled].raw_end,
            .name = name,
            .path = try alloc.dupe(u8, skill_tokens[filled].path),
            .display_source = skill_tokens[filled].display_source,
            .owns_trailing_separator = skill_tokens[filled].owns_trailing_separator,
        };
    }
    return copy;
}

fn freeSkillTokenSpans(alloc: Allocator, skill_tokens: []SkillTokenSpan) void {
    for (skill_tokens) |token| {
        alloc.free(@constCast(token.name));
        alloc.free(@constCast(token.path));
    }
    if (skill_tokens.len > 0) alloc.free(skill_tokens);
}

fn tableRetainedBytes(table: assistant_presentation.TablePayload) usize {
    var total: usize = table.alignments.len * @sizeOf(assistant_presentation.TableColumnAlign);
    for (table.rows) |row| {
        for (row.cells) |cell| total += cell.len;
    }
    return total;
}

pub fn replaceableEntryId(self: anytype) ?u32 {
    if (!self.notebook.replaceable_last_line or self.notebook.entries.items.len == 0) return null;
    const tail = self.notebook.entries.items[self.notebook.entries.items.len - 1];
    return switch (tail) {
        .raw_bytes => |e| e.id,
        else => null,
    };
}

pub fn isLifecyclePinned(self: anytype, entry_id: u32) bool {
    for (self.notebook.entries.items) |entry| {
        if (entry != .raw_bytes or entry.raw_bytes.id != entry_id) continue;
        return entry.raw_bytes.lifecycle_pinned;
    }
    return false;
}

pub fn toolStatusEntryLabel(self: anytype, entry_id: u32) ?[]const u8 {
    for (self.notebook.entries.items) |entry| {
        if (entry != .raw_bytes or entry.raw_bytes.id != entry_id) continue;
        return std.mem.trimEnd(u8, entry.raw_bytes.bytes, "\r\n");
    }
    return null;
}

pub fn lifecyclePinCount(self: anytype) usize {
    var count: usize = 0;
    for (self.notebook.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.lifecycle_pinned) count += 1;
    }
    return count;
}

pub const EntryIdSet = std.AutoHashMapUnmanaged(u32, void);

fn rebuildEntryIdSet(self: anytype, alloc: Allocator, entry_ids: *EntryIdSet) !void {
    entry_ids.clearRetainingCapacity();
    for (self.notebook.entries.items) |entry| {
        try entry_ids.put(alloc, entry.id(), {});
    }
}

fn compactEntriesToRetainedSet(
    self: anytype,
    alloc: Allocator,
    retained_entry_ids: *const EntryIdSet,
) void {
    if (comptime hasNotebookField(@TypeOf(self.*), "command_output_state_clean")) {
        self.notebook.command_output_state_clean = false;
    }
    const count = self.notebook.entries.items.len;
    if (count > 0 and !retained_entry_ids.contains(self.notebook.entries.items[count - 1].id())) replaceable_line.end(&self.notebook);
    var write_index: usize = 0;
    for (self.notebook.entries.items, 0..) |entry, read_index| {
        if (!retained_entry_ids.contains(entry.id())) {
            derived.noteMoved(&self.notebook, write_index);
            var removed = entry;
            removed.deinit(alloc);
            continue;
        }
        if (write_index != read_index) {
            self.notebook.entries.items[write_index] = entry;
        }
        write_index += 1;
    }
    self.notebook.entries.items.len = write_index;
}

fn pruneOrphanedFoldedCommandBlocks(
    self: anytype,
    alloc: Allocator,
    entry_ids: *const EntryIdSet,
) bool {
    var changed = false;
    var i: usize = 0;
    while (i < self.notebook.folded_command_blocks.items.len) {
        const summary_id = self.notebook.folded_command_blocks.items[i].summary_entry_id;
        if (summary_id) |id| {
            if (!entry_ids.contains(id)) {
                command_output_runtime.removeFoldedCommandBlock(self, alloc, i);
                changed = true;
                continue;
            }
        }
        i += 1;
    }
    return changed;
}

/// The first entry `block` still shows a line on: of the ids it names that
/// `entry_ids` holds, the lowest, since a block's entries go in in the order
/// of their ids.
fn firstKeptShownEntryId(
    entry_ids: *const EntryIdSet,
    block: *const command_output_runtime.CommandOutputBlock,
) ?u32 {
    var first: ?u32 = null;
    if (block.entry_id) |id| {
        if (entry_ids.contains(id)) first = id;
    }
    if (block.entry_id_order != .ordered) {
        for (block.live_entry_ids.items) |id| {
            if (entry_ids.contains(id)) first = @min(first orelse id, id);
        }
        for (block.source_entry_ids.items) |id| {
            if (entry_ids.contains(id)) first = @min(first orelse id, id);
        }
        for (block.lines.items) |line| {
            const id = line.entry_id orelse continue;
            if (entry_ids.contains(id)) first = @min(first orelse id, id);
        }
        for (block.pruned_ranges.items) |range| {
            if (entry_ids.contains(range.anchor_entry_id)) first = @min(first orelse range.anchor_entry_id, range.anchor_entry_id);
        }
        return first;
    }
    // Ordered lists are ascending, so their first kept id is their lowest.
    for (block.live_entry_ids.items) |id| {
        if (entry_ids.contains(id)) {
            first = @min(first orelse id, id);
            break;
        }
    }
    for (block.source_entry_ids.items) |id| {
        if (entry_ids.contains(id)) {
            first = @min(first orelse id, id);
            break;
        }
    }
    for (block.lines.items) |line| {
        const id = line.entry_id orelse continue;
        if (entry_ids.contains(id)) {
            first = @min(first orelse id, id);
            break;
        }
    }
    for (block.pruned_ranges.items) |range| {
        if (entry_ids.contains(range.anchor_entry_id)) first = @min(first orelse range.anchor_entry_id, range.anchor_entry_id);
    }
    return first;
}

fn retargetCommandOutputDetails(self: anytype, old_entry_id: u32, new_entry_id: u32) void {
    if (comptime !hasNotebookField(@TypeOf(self.*), "tool_details")) return;
    for (self.notebook.tool_details.items) |*detail| {
        if (detail.command_output_entry_id == old_entry_id) {
            derived.noteEntryId(&self.notebook, detail.entry_id);
            detail.command_output_entry_id = new_entry_id;
        }
    }
}

fn commandOutputBlockPrunedRangeOnlyWithoutDetail(
    self: anytype,
    block: command_output_runtime.CommandOutputBlock,
) bool {
    return block.lines.items.len == 0 and
        block.pruned_ranges.items.len > 0 and
        !commandOutputBlockHasDetail(self, block);
}

fn commandOutputBlockHasDetail(
    self: anytype,
    block: command_output_runtime.CommandOutputBlock,
) bool {
    if (comptime !hasNotebookField(@TypeOf(self.*), "tool_details")) return false;
    for (self.notebook.tool_details.items) |detail| {
        if (command_output_runtime.commandBlockOwnsDetailOutput(block, detail)) return true;
        if (detail.lifecycle_id != null and block.lifecycle_id != null and
            command_output_runtime.sameLifecycleId(detail.lifecycle_id, block.lifecycle_id))
        {
            return true;
        }
    }
    return false;
}

fn removePrunedRangeAnchorEntries(
    self: anytype,
    alloc: Allocator,
    block: command_output_runtime.CommandOutputBlock,
    entry_ids: *EntryIdSet,
) void {
    if (comptime hasNotebookField(@TypeOf(self.*), "command_output_state_clean")) {
        self.notebook.command_output_state_clean = false;
    }
    var entry_index: usize = 0;
    while (entry_index < self.notebook.entries.items.len) {
        const entry_id = self.notebook.entries.items[entry_index].id();
        if (!command_output_runtime.isPrunedRangeAnchor(block, entry_id)) {
            entry_index += 1;
            continue;
        }
        derived.noteMoved(&self.notebook, entry_index);
        var removed = self.notebook.entries.orderedRemove(entry_index);
        _ = entry_ids.remove(entry_id);
        removed.deinit(alloc);
    }
}

fn pruneOrphanedCommandOutputBlocks(
    self: anytype,
    alloc: Allocator,
    entry_ids: *EntryIdSet,
) bool {
    var changed = false;
    var i: usize = 0;
    while (i < self.notebook.command_output_blocks.items.len) {
        if (self.notebook.command_output_blocks.items[i].live_entry_ids.items.len != 0) {
            i += 1;
            continue;
        }
        if (self.notebook.command_output_display.open_command_block) |open| {
            if (open == i) {
                i += 1;
                continue;
            }
        }

        if (commandOutputBlockPrunedRangeOnlyWithoutDetail(
            self,
            self.notebook.command_output_blocks.items[i],
        )) {
            removePrunedRangeAnchorEntries(
                self,
                alloc,
                self.notebook.command_output_blocks.items[i],
                entry_ids,
            );
            command_output_runtime.removeCommandOutputBlock(self, alloc, i);
            changed = true;
            continue;
        }

        const entry_id = self.notebook.command_output_blocks.items[i].entry_id;
        if (entry_id) |id| {
            if (!entry_ids.contains(id)) {
                if (firstKeptShownEntryId(entry_ids, &self.notebook.command_output_blocks.items[i])) |replacement| {
                    derived.noteEntryId(&self.notebook, replacement);
                    self.notebook.command_output_blocks.items[i].entry_id = replacement;
                    command_output_runtime.refreshBlockIndex(self, i);
                    retargetCommandOutputDetails(self, id, replacement);
                    changed = true;
                    i += 1;
                    continue;
                }
                command_output_runtime.removeCommandOutputBlock(self, alloc, i);
                changed = true;
                continue;
            }
        } else {
            if (firstKeptShownEntryId(entry_ids, &self.notebook.command_output_blocks.items[i])) |replacement| {
                derived.noteEntryId(&self.notebook, replacement);
                self.notebook.command_output_blocks.items[i].entry_id = replacement;
                command_output_runtime.refreshBlockIndex(self, i);
                changed = true;
                i += 1;
                continue;
            }
            command_output_runtime.removeCommandOutputBlock(self, alloc, i);
            changed = true;
            continue;
        }
        i += 1;
    }
    return changed;
}

fn coalesceCommandOutputPrunedRanges(self: anytype, alloc: Allocator) bool {
    var changed = false;
    for (0..self.notebook.command_output_blocks.items.len) |block_index| {
        if (command_output_runtime.coalesceCommandOutputPrunedRanges(
            self,
            alloc,
            block_index,
        )) changed = true;
    }
    return changed;
}

test "retention rebase compact group cutoff follows surviving children" {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    for ([_]usize{ 0, 1 }) |removed_index| {
        var runtime = Runtime{ .layout = .{ .cols = 60, .rows = 12, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 }, .collapse_tool_calls = false };
        defer runtime.deinit(alloc);
        for ([_][]const u8{ "● first-child\n", "● second-child\n", "● third-child\n" }) |text| {
            _ = try runtime.appendRawTranscriptEntryClassified(alloc, text, .tool_status);
        }
        var before = try source_preparation.prepareRetentionSource(&runtime, alloc);
        defer before.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, before.bytes, "├ second-child") != null);
        var retained = try cloneRecordedMutationState(&runtime, alloc);
        defer retained.deinit(alloc);
        var ids: EntryIdSet = .empty;
        defer ids.deinit(alloc);
        for (runtime.notebook.entries.items, 0..) |entry, index| if (index != removed_index) {
            try ids.put(alloc, entry.id(), {});
        };
        compactEntriesToRetainedSet(&retained, alloc, &ids);
        var after = try source_preparation.prepareRetentionSource(&retained, alloc);
        defer after.deinit(alloc);
        var mapping = try source_preparation.RetentionRebase.init(alloc, &before, &after);
        defer mapping.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), mapping.line(0));
        const old_cut = std.mem.find(u8, before.bytes, "└ third-child").?;
        const new_cut = std.mem.find(u8, after.bytes, "└ third-child").?;
        try std.testing.expectEqual(new_cut, mapping.byte(old_cut));
        const old_line = std.mem.count(u8, before.bytes[0..old_cut], "\n");
        const new_line = std.mem.count(u8, after.bytes[0..new_cut], "\n");
        try std.testing.expectEqual(new_line, mapping.line(old_line));
        try std.testing.expectEqual(@as(u32, @intCast(new_line)), mapping.visual(@intCast(old_line)));
    }
}

pub fn refreshFoldedCommandSummaryIndices(self: anytype, alloc: Allocator) !void {
    const cols: u16 = wrapCols(self);
    const summary_entry_ids = try alloc.alloc(?u32, self.notebook.folded_command_blocks.items.len);
    defer alloc.free(summary_entry_ids);
    for (self.notebook.folded_command_blocks.items, summary_entry_ids) |block, *entry_id| {
        entry_id.* = block.summary_entry_id;
    }

    var prepared = try transcript_blocks.renderEntriesForPreparation(
        alloc,
        self.notebook.entries.items,
        cols,
        self.commandOutputRender().styles,
        .{ .folded_summary_entry_ids = summary_entry_ids },
    );
    defer prepared.deinit(alloc);
    for (self.notebook.folded_command_blocks.items, prepared.folded_summary_indices) |*block, index| {
        block.summary_transcript_index = index;
    }
}

fn refreshReplaceableStateAfterEntriesRebuild(self: anytype) void {
    refreshReplaceableStateAfterEntriesRebuildWithLength(self, self.notebook.transcript.items.len);
}

fn refreshReplaceableStateAfterEntriesRebuildWithLength(self: anytype, transcript_len: usize) void {
    if (!self.notebook.replaceable_last_line) return;
    if (self.notebook.entries.items.len == 0) return replaceable_line.end(&self.notebook);

    const tail = self.notebook.entries.items[self.notebook.entries.items.len - 1];
    switch (tail) {
        .raw_bytes => |e| {
            if (e.lifecycle_pinned) {
                // A pinned line is never the replace's own line.
                debug_trace.logf("transcript.replaceable_flip", "retention: tail is pinned, entries={d}", .{self.notebook.entries.items.len});
                replaceable_line.end(&self.notebook);
            } else if (e.bytes.len <= transcript_len) {
                self.notebook.replaceable_start = transcript_len - e.bytes.len;
            } else {
                debug_trace.logf("transcript.replaceable_flip", "retention: tail_bytes>transcript, tail={d} transcript={d}", .{ e.bytes.len, transcript_len });
                replaceable_line.end(&self.notebook);
            }
        },
        else => {
            debug_trace.logf("transcript.replaceable_flip", "retention: tail is {s}, entries={d}", .{ @tagName(tail), self.notebook.entries.items.len });
            replaceable_line.end(&self.notebook);
        },
    }
}

/// Every entry in plain mode, as `transcript_blocks.renderEntriesToBytes`
/// renders them, resuming after the frozen prefix when it is still valid.
/// The caller owns the returned bytes.
pub fn renderPlainEntries(self: anytype, alloc: Allocator, cols: u16) ![]u8 {
    const styles = self.command_output_render.styles;
    const plan = source_preparation.planFrozenPrefix(self, .plain, &.{}, cols);
    var captured: ?transcript_blocks.PreparationResume = null;
    defer if (captured) |*value| value.deinit(alloc);
    const bytes = try transcript_blocks.renderEntriesToBytesResumable(
        alloc,
        self.notebook.entries.items,
        cols,
        styles,
        plan.resume_from,
        plan.capture_at,
        if (plan.capture_at != null) &captured else null,
    );
    errdefer alloc.free(bytes);
    if (source_preparation.prefix_oracle and plan.resume_from != null) {
        const oracle_alloc = source_preparation.oracleAllocator(alloc);
        const full = try transcript_blocks.renderEntriesToBytes(oracle_alloc, self.notebook.entries.items, cols, styles);
        defer oracle_alloc.free(full);
        if (!std.mem.eql(u8, full, bytes)) {
            debug_trace.logf(
                "frozen_prefix",
                "oracle mismatch plain entries={d} full_bytes={d} resumed_bytes={d}",
                .{ self.notebook.entries.items.len, full.len, bytes.len },
            );
            return error.TranscriptOracleMismatch;
        }
    }
    if (captured) |value| {
        plan.store.?.store(.plain, plan.capture_key, value, alloc);
        captured = null;
    }
    return bytes;
}

fn rebuildTranscriptCacheFromEntriesMode(
    self: anytype,
    alloc: Allocator,
    label: []const u8,
    mode: TranscriptSourceRewriteMode,
) !void {
    const cols: u16 = wrapCols(self);
    const fresh = try renderPlainEntries(
        self,
        alloc,
        cols,
    );
    defer alloc.free(fresh);
    try rebuildTranscriptFromRendered(self, alloc, fresh, label);
    refreshReplaceableStateAfterEntriesRebuild(self);
    reconcileTranscriptAnchorAfterSourceChange(self, false, label, mode);
}

pub fn rebuildTranscriptCacheFromEntries(self: anytype, alloc: Allocator, label: []const u8) !void {
    return rebuildTranscriptCacheFromEntriesMode(self, alloc, label, .strict);
}

pub fn rebuildTranscriptCacheAfterStructuredRewrite(
    self: anytype,
    alloc: Allocator,
    label: []const u8,
) !void {
    return rebuildTranscriptCacheFromEntriesMode(
        self,
        alloc,
        label,
        .preserve_same_epoch,
    );
}

/// Removes command state no entry refers to any more (the folded and command
/// output blocks of removed entries) and coalesces pruned command ranges; when
/// anything changed, refreshes what depends on them. The transcript window
/// decides which entries are held; this keeps the rest consistent.
pub fn pruneOrphanedCommandState(self: anytype, alloc: Allocator) !void {
    _ = try pruneOrphanedCommandStateAndReport(self, alloc);
}

pub fn pruneOrphanedCommandStateAndReport(self: anytype, alloc: Allocator) !bool {
    if (comptime hasNotebookField(@TypeOf(self.*), "command_output_state_clean")) {
        self.notebook.command_output_state_clean = false;
    }
    var entry_ids: EntryIdSet = .empty;
    defer entry_ids.deinit(alloc);
    try rebuildEntryIdSet(self, alloc, &entry_ids);
    var changed = pruneOrphanedFoldedCommandBlocks(self, alloc, &entry_ids);
    if (pruneOrphanedCommandOutputBlocks(self, alloc, &entry_ids)) changed = true;
    if (coalesceCommandOutputPrunedRanges(self, alloc)) changed = true;
    if (!changed) {
        if (comptime hasNotebookField(@TypeOf(self.*), "command_output_state_clean")) {
            self.notebook.command_output_state_clean = true;
        }
        return false;
    }
    // A pruned detail takes its process row out of its block's render, so
    // the sync comes after it. If any detail was removed, a pruned-range-only
    // block may now be orphaned, so leave `command_output_state_clean` false.
    var details_pruned = false;
    if (comptime @hasDecl(@TypeOf(self.*), "pruneToolDetailsForRetainedEntries")) {
        const details_before = if (comptime hasNotebookField(@TypeOf(self.*), "tool_details"))
            self.notebook.tool_details.items.len
        else
            0;
        try rebuildEntryIdSet(self, alloc, &entry_ids);
        self.pruneToolDetailsForRetainedEntries(alloc, &entry_ids);
        if (comptime hasNotebookField(@TypeOf(self.*), "tool_details")) {
            details_pruned = self.notebook.tool_details.items.len != details_before;
        }
    }
    _ = try command_output_runtime.syncCommandOutputBlockEntries(self, alloc);
    try self.refreshFoldedCommandSummaryIndices(alloc);
    try rebuildTranscriptCacheAfterStructuredRewrite(self, alloc, "structured retention");
    requestTranscriptPaint(self);
    if (comptime hasNotebookField(@TypeOf(self.*), "command_output_state_clean")) {
        self.notebook.command_output_state_clean = !details_pruned;
    }
    return true;
}

fn committedFlowPrefix(self: anytype, bytes: []const u8) bool {
    if (comptime @hasDecl(@TypeOf(self.*), "committedTranscriptFlowBeforeTail")) {
        const flow = self.committedTranscriptFlowBeforeTail() orelse return true;
        return std.mem.startsWith(u8, bytes, flow);
    }
    if (comptime @hasDecl(@TypeOf(self.*), "committedTranscriptFlow")) {
        const flow = self.committedTranscriptFlow() orelse return true;
        return std.mem.startsWith(u8, bytes, flow);
    }
    return true;
}

fn statusGeometryUnchanged(cols: u16, previous: []const u8, next: []const u8) bool {
    if (cols == 0) return false;
    const measure = @import("../render_engine/transcript_measure.zig");
    var previous_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, previous, "\r\n"), '\n');
    var next_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, next, "\r\n"), '\n');
    while (previous_lines.next()) |line| {
        const replacement = next_lines.next() orelse return false;
        if (measure.visualRowsForLine(line, cols) != measure.visualRowsForLine(replacement, cols)) return false;
        const child_cols = @max(@as(u16, 1), cols -| 2);
        if (measure.visualRowsForLine(line, child_cols) != measure.visualRowsForLine(replacement, child_cols)) return false;
    }
    return next_lines.next() == null;
}

const AssistantTailPolicy = enum {
    preserve,
    clear,
};

/// Whether appending a raw entry of `class` ends the live assistant reply.
/// Turn boundaries (`turn_summary`, `turn_cancellation`) close the reply;
/// unrelated command output, tool statuses, diffs, and subagent updates keep
/// a live reply visible.
fn rawEntryClassClearsAssistantTail(class: RawEntryClass) bool {
    return switch (class) {
        .turn_summary, .turn_cancellation => true,
        .welcome,
        .tool_status,
        .command_output,
        .diff_block,
        .question_resolution,
        .subagent_status,
        .unknown_raw,
        => false,
    };
}

fn assistantTailPolicyForRawClass(class: RawEntryClass) AssistantTailPolicy {
    return if (rawEntryClassClearsAssistantTail(class)) .clear else .preserve;
}

/// Removes the entries the transcript window dropped (`transcript_window_shell.zig`),
/// with the same cleanup the byte-cap retention runs after it prunes. Ids no
/// longer present are skipped; a pinned entry is never removed.
/// With a `transcript_commit_state`, the drop runs on a copy and commits only when every step succeeds, so a failed allocation leaves the transcript and its entries as they were.
pub fn dropEntriesAtomic(self: anytype, alloc: Allocator, ids: []const u32) !bool {
    if (ids.len == 0) return false;
    if (comptime @hasField(@TypeOf(self.*), "transcript_commit_state")) {
        var shadow = try cloneRecordedMutationState(self, alloc);
        defer shadow.deinit(alloc);
        const changed = try dropEntries(&shadow, alloc, ids);
        if (changed) try commitAuthoritativeRecordedMutationState(self, &shadow, alloc, "transcript_window_drop", .preserve_same_epoch, .preserve);
        return changed;
    }
    return dropEntries(self, alloc, ids);
}

/// Drops in place, so a failed allocation can leave the runtime half changed.
/// Outside `dropEntriesAtomic`, call it only when the caller discards the runtime on failure.
pub fn dropEntries(self: anytype, alloc: Allocator, ids: []const u32) !bool {
    var entry_ids: EntryIdSet = .empty;
    defer entry_ids.deinit(alloc);
    try rebuildEntryIdSet(self, alloc, &entry_ids);
    var pinned: EntryIdSet = .empty;
    defer pinned.deinit(alloc);
    for (self.notebook.entries.items) |entry| switch (entry) {
        .raw_bytes => |raw| if (raw.lifecycle_pinned) try pinned.put(alloc, raw.id, {}),
        else => {},
    };
    var removed: usize = 0;
    var removed_bytes: usize = 0;
    for (ids) |id| {
        if (pinned.contains(id)) {
            debug_trace.logf("transcript_window", "drop kept pinned entry id={d}", .{id});
            continue;
        }
        if (!entry_ids.remove(id)) continue;
        removed += 1;
    }
    if (removed == 0) return false;
    for (self.notebook.entries.items) |entry| {
        if (!entry_ids.contains(entry.id())) removed_bytes += entryRetainedBytes(entry);
    }
    compactEntriesToRetainedSet(self, alloc, &entry_ids);
    if (coalesceCommandOutputPrunedRanges(self, alloc)) try rebuildEntryIdSet(self, alloc, &entry_ids);
    _ = pruneOrphanedFoldedCommandBlocks(self, alloc, &entry_ids);
    _ = pruneOrphanedCommandOutputBlocks(self, alloc, &entry_ids);
    // A pruned detail takes its process row out of its block's render, so
    // the sync comes after it. If any detail was removed, a pruned-range-only
    // block may now be orphaned, so leave `command_output_state_clean` false.
    var details_pruned = false;
    if (comptime @hasDecl(@TypeOf(self.*), "pruneToolDetailsForRetainedEntries")) {
        const details_before = if (comptime hasNotebookField(@TypeOf(self.*), "tool_details"))
            self.notebook.tool_details.items.len
        else
            0;
        try rebuildEntryIdSet(self, alloc, &entry_ids);
        self.pruneToolDetailsForRetainedEntries(alloc, &entry_ids);
        if (comptime hasNotebookField(@TypeOf(self.*), "tool_details")) {
            details_pruned = self.notebook.tool_details.items.len != details_before;
        }
    }
    _ = try command_output_runtime.syncCommandOutputBlockEntries(self, alloc);
    try self.refreshFoldedCommandSummaryIndices(alloc);
    try rebuildTranscriptCacheAfterStructuredRewrite(self, alloc, "transcript window drop");
    requestTranscriptPaint(self);
    if (comptime hasNotebookField(@TypeOf(self.*), "command_output_state_clean")) {
        self.notebook.command_output_state_clean = !details_pruned;
    }
    debug_trace.logf("transcript_window", "dropped entries={d} bytes={d} retained={d}", .{ removed, removed_bytes, retainedStructuredBytes(self) });
    return true;
}

pub fn clearTranscript(self: anytype, alloc: Allocator) void {
    if (self.notebook.replaceable_last_line) {
        debug_trace.logf("transcript.replaceable_flip", "clearTranscript wipe, entries={d} transcript_bytes={d}", .{ self.notebook.entries.items.len, self.notebook.transcript.items.len });
    }
    const pin_count = lifecyclePinCount(self);
    if (pin_count > 0) {
        debug_trace.logf(
            "transcript_retention",
            "clearing {d} lifecycle pins with transcript reset",
            .{pin_count},
        );
    }
    if (self.assistant_tail.items.len > 0) {
        debug_trace.logf("transcript", "assistant tail dropped at transcript clear entries={d}", .{self.assistant_tail.items.len});
    }
    freeAssistantTail(self, alloc);
    self.notebook.transcript.clearRetainingCapacity();
    self.notebook.transcript_cache_origin_untrimmed = false;
    if (comptime @hasDecl(@TypeOf(self.*), "clearFullTranscriptDetails")) {
        self.clearFullTranscriptDetails(alloc);
    } else if (comptime @hasDecl(@TypeOf(self.*), "closeFullTranscriptState")) {
        self.closeFullTranscriptState();
    }
    derived.noteAt(&self.notebook, 0);
    for (self.notebook.entries.items) |*entry| entry.deinit(alloc);
    self.notebook.entries.clearRetainingCapacity();
    if (comptime @hasField(@TypeOf(self.*), "transcript_window")) {
        if (self.transcript_window) |*window| window.reset(alloc);
        if (comptime @hasDecl(@TypeOf(self.*), "discardTranscriptArchive")) self.discardTranscriptArchive();
    }
    // The notebook now holds a fresh flow, and the terminal holds none of
    // its rows: the flow is unwritten until its first stable commit, which
    // owes the rows above its view (`TranscriptRuntime.flow_unwritten`).
    if (comptime @hasField(@TypeOf(self.*), "flow_unwritten")) self.flow_unwritten = true;
    for (self.notebook.folded_command_blocks.items) |*block| block.deinit(alloc);
    self.notebook.folded_command_blocks.clearRetainingCapacity();
    for (self.notebook.command_output_blocks.items) |*block| block.deinit(alloc);
    self.notebook.command_output_blocks.clearRetainingCapacity();
    if (comptime hasNotebookField(@TypeOf(self.*), "command_output_index")) {
        self.notebook.command_output_index.deinit(alloc);
    }
    if (comptime hasNotebookField(@TypeOf(self.*), "command_output_state_clean")) {
        self.notebook.command_output_state_clean = true;
    }
    const owned_top = self.resetTranscriptViewport();
    if (comptime @hasDecl(@TypeOf(self.*), "invalidateTranscriptAnchor")) {
        if (comptime @hasDecl(@TypeOf(self.*), "resetTranscriptAnchor")) self.resetTranscriptAnchor("clear_transcript_state") else self.invalidateTranscriptAnchor("clear_transcript_state");
    }
    self.notebook.command_output_display = .{};
    replaceable_line.end(&self.notebook);
    self.resetPaintedTranscriptView(owned_top);
    requestTranscriptPaint(self);
}

pub fn resetVisualEpoch(self: anytype, alloc: Allocator, welcome: []const u8) !void {
    return resetVisualEpochBefore(self, alloc, welcome, null);
}

pub fn resetVisualEpochBefore(
    self: anytype,
    alloc: Allocator,
    welcome: []const u8,
    hide_before_entry_id: ?u32,
) !void {
    std.debug.assert(welcome.len > 0);
    try self.assertCanMutateTranscript();

    var replacement_entries: std.ArrayList(TranscriptEntry) = .empty;
    errdefer replacement_entries.deinit(alloc);
    try replacement_entries.ensureTotalCapacity(alloc, self.notebook.entries.items.len + 1);

    // Staging borrows retained payloads until publication; only the new welcome
    // belongs to this scope on failure.
    const welcome_copy = try alloc.dupe(u8, welcome);
    errdefer alloc.free(welcome_copy);
    var replaced_welcome = false;
    var hidden_count: usize = 0;
    var pinned_count: usize = 0;
    for (self.notebook.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.class == .welcome) {
            if (!replaced_welcome) {
                replacement_entries.appendAssumeCapacity(.{ .raw_bytes = .{
                    .id = entry.raw_bytes.id,
                    .created_at_ms = entry.raw_bytes.created_at_ms,
                    .bytes = welcome_copy,
                    .class = .welcome,
                } });
                replaced_welcome = true;
            }
            continue;
        }
        const pinned = switch (entry) {
            .raw_bytes => |raw| raw.lifecycle_pinned,
            .semantic_notice => |notice| notice.pending_replacement,
            else => false,
        };
        const preserve_post_clear = if (hide_before_entry_id) |floor_id|
            entry.id() >= floor_id
        else
            false;
        var retained = entry;
        if (pinned or preserve_post_clear) {
            if (pinned) pinned_count += 1;
        } else {
            retained.hideInline();
            hidden_count += 1;
        }
        replacement_entries.appendAssumeCapacity(retained);
    }
    if (!replaced_welcome) {
        replacement_entries.appendAssumeCapacity(.{ .raw_bytes = .{
            .id = self.notebook.next_entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .bytes = welcome_copy,
            .class = .welcome,
        } });
    }

    const cols: u16 = wrapCols(self);
    const rendered = try transcript_blocks.renderEntriesToBytes(
        alloc,
        replacement_entries.items,
        cols,
        self.commandOutputRender().styles,
    );
    defer alloc.free(rendered);
    const rendered_start = cappedTailStart(rendered, self.notebook.max_transcript_bytes);

    var replacement_transcript: std.ArrayList(u8) = .empty;
    errdefer replacement_transcript.deinit(alloc);
    try replacement_transcript.appendSlice(alloc, rendered[rendered_start..]);

    var old_entries = self.notebook.entries;
    derived.noteAt(&self.notebook, 0);
    self.notebook.entries = replacement_entries;
    replacement_entries = .empty;
    var old_transcript = self.notebook.transcript;
    self.notebook.transcript = replacement_transcript;
    replacement_transcript = .empty;
    self.notebook.transcript_cache_origin_untrimmed = rendered_start == 0;

    for (old_entries.items) |*entry| {
        if (entry.* == .raw_bytes and entry.raw_bytes.class == .welcome) entry.deinit(alloc);
    }
    old_entries.deinit(alloc);
    old_transcript.deinit(alloc);
    debug_trace.logf(
        "transcript.visual_epoch_reset",
        "clear display retained={d} hidden={d} pinned={d}",
        .{ self.notebook.entries.items.len - 1, hidden_count, pinned_count },
    );

    if (!replaced_welcome) self.notebook.next_entry_id +%= 1;
    self.notebook.last_rendered_cols = cols;
    if (comptime @hasDecl(@TypeOf(self.*), "closeFullTranscriptState")) {
        self.closeFullTranscriptState();
    }
    self.notebook.command_output_display = .{};
    if (comptime hasNotebookField(@TypeOf(self.*), "command_output_state_clean")) {
        self.notebook.command_output_state_clean = false;
    }
    replaceable_line.end(&self.notebook);
    self.resetPaintedTranscriptView(null);
    self.recomputeCursorFromTranscript();
    if (comptime @hasDecl(@TypeOf(self.*), "invalidateTranscriptAnchor")) {
        if (comptime @hasDecl(@TypeOf(self.*), "resetTranscriptAnchor")) self.resetTranscriptAnchor("visual_epoch_reset") else self.invalidateTranscriptAnchor("visual_epoch_reset");
    }
    requestTranscriptPaint(self);
}

pub fn appendPinnedToolStatusAtomic(
    self: anytype,
    alloc: Allocator,
    text: []const u8,
) !u32 {
    return appendPinnedLineAtomic(self, alloc, text, .tool_status);
}

/// Appends `text` as a line of `class` that stays live, so it can change in
/// place wherever later lines put it, until its pin is released
/// (`settlePinnedLineAtomic`, `releasePinnedLineAtomic`). Returns its entry id.
/// The line is no replaceable line: a replaceable line before it stays as it
/// is, and a later trailing replace never takes the pinned line.
pub fn appendPinnedLineAtomic(
    self: anytype,
    alloc: Allocator,
    text: []const u8,
    class: RawEntryClass,
) !u32 {
    std.debug.assert(text.len > 0);
    try self.assertCanMutateTranscript();

    var shadow = try cloneMutationState(self, alloc);
    defer shadow.deinit(alloc);

    const owned = try alloc.dupe(u8, text);
    var handed_off = false;
    errdefer if (!handed_off) alloc.free(owned);
    const entry_id = try appendRawBytesEntryClassified(
        &shadow,
        alloc,
        owned,
        class,
    );
    handed_off = true;
    const entry_index = rawEntryIndex(&shadow, entry_id) orelse
        return error.MissingLifecycleTranscriptEntry;
    shadow.notebook.entries.items[entry_index].raw_bytes.lifecycle_pinned = true;
    try pruneOrphanedCommandState(&shadow, alloc);
    try rebuildTranscriptCacheFromEntries(
        &shadow,
        alloc,
        "lifecycle entry create",
    );
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);

    try commitAuthoritativeRecordedMutationState(
        self,
        &shadow,
        alloc,
        pinnedLineAppendReason(class),
        .preserve_same_epoch,
        assistantTailPolicyForRawClass(class),
    );
    return entry_id;
}

/// The trace reason of `appendPinnedLineAtomic` for a line of `class`.
fn pinnedLineAppendReason(class: RawEntryClass) []const u8 {
    return switch (class) {
        .welcome => "atomic_pinned_welcome_append",
        .turn_summary => "atomic_pinned_turn_summary_append",
        .tool_status => "atomic_pinned_tool_status_append",
        .command_output => "atomic_pinned_command_output_append",
        .diff_block => "atomic_pinned_diff_block_append",
        .question_resolution => "atomic_pinned_question_resolution_append",
        .turn_cancellation => "atomic_pinned_turn_cancellation_append",
        .subagent_status => "atomic_pinned_subagent_status_append",
        .unknown_raw => "atomic_pinned_line_append",
    };
}

fn appendSemanticNoticeEntry(
    self: anytype,
    alloc: Allocator,
    notice: types.SemanticNotice,
    pending_replacement: bool,
) !u32 {
    std.debug.assert(notice.body.len > 0);

    const owned = try types.dupeSemanticNotice(alloc, notice);
    errdefer types.freeSemanticNotice(alloc, owned);
    try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    const entry_id = self.notebook.next_entry_id;
    derived.noteAppend(&self.notebook, null);
    self.notebook.entries.appendAssumeCapacity(.{ .semantic_notice = .{
        .id = entry_id,
        .created_at_ms = owned.at_ms orelse io_mod.milliTimestamp(),
        .topic = owned.topic,
        .tone = owned.tone,
        .body = owned.body,
        .visibility = owned.visibility,
        .detail = owned.detail,
        .detail_visibility = owned.detail_visibility,
        .pending_replacement = pending_replacement,
    } });
    replaceable_line.end(&self.notebook);
    self.notebook.next_entry_id +%= 1;
    return entry_id;
}

pub fn appendSemanticNoticeAtomic(
    self: anytype,
    alloc: Allocator,
    notice: types.SemanticNotice,
) !u32 {
    return appendSemanticNoticeAtomicPinned(self, alloc, notice, false);
}

/// Appends a notice that shows only in the full transcript, such as a model
/// call's line. fx writes a turn's cancellation line as the person presses
/// Esc, and a line of that turn can come after it, as the line of a call
/// that settled as the turn stopped does (`SemanticNotice.of_stopped_turn`).
/// Such a line goes just above the cancellation line, even when a command
/// wrote notices after it as the turn stopped: every line of a stopped turn
/// shows above its end, as a resume shows them. Any other notice, such as a
/// later command's, stays after it
/// (`tests/tla/full_detail/FullDetailOrder.tla` ReplayMatchesSaved,
/// NoticeAfterEnd). A notice shown only in the full transcript draws nothing
/// inline, so no row the terminal holds moves.
fn appendFullOnlyNoticeAtomic(
    self: anytype,
    alloc: Allocator,
    notice: types.SemanticNotice,
) !u32 {
    std.debug.assert(notice.body.len > 0 and notice.visibility == .full_only);
    try self.assertCanMutateTranscript();

    const entry_id = try appendSemanticNoticeEntry(self, alloc, notice, false);
    const entries = self.notebook.entries.items;
    var rotated = false;
    if (notice.of_stopped_turn) {
        if (stoppedTurnEnd(entries[0 .. entries.len - 1])) |end| {
            std.mem.rotate(TranscriptEntry, entries[end..], entries.len - 1 - end);
            derived.noteMoved(&self.notebook, end);
            rotated = true;
        }
    } else if (std.mem.eql(u8, notice.topic, full_transcript_metadata.model_call_topic)) {
        if (pendingLocalToolStart(self, entries[0 .. entries.len - 1])) |start| {
            std.mem.rotate(TranscriptEntry, entries[start..], entries.len - 1 - start);
            derived.noteMoved(&self.notebook, start);
            rotated = true;
        }
    }
    const Runtime = @TypeOf(self.*);
    if (rotated) {
        if (comptime @hasDecl(Runtime, "markTranscriptStructureDirty")) {
            self.markTranscriptStructureDirty();
        } else if (comptime @hasDecl(Runtime, "markTranscriptContentDirty")) {
            self.markTranscriptContentDirty();
        } else {
            requestTranscriptPaint(self);
        }
    } else {
        requestTranscriptPaint(self);
    }
    return entry_id;
}

/// The index of the stopped turn's cancellation line, which a line of that
/// turn goes above: the newest entry that is not a notice, when it is that
/// line. A notice after it came after the turn ended, as a command's does.
fn stoppedTurnEnd(entries: []const TranscriptEntry) ?usize {
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (isTurnCancellation(entries[index])) return index;
        if (entries[index] != .semantic_notice) return null;
    }
    return null;
}

fn isTurnCancellation(entry: TranscriptEntry) bool {
    return entry == .raw_bytes and entry.raw_bytes.class == .turn_cancellation;
}

/// The index of the first trailing unstarted local provisional `.tool_status`
/// entry. A step's model-call notice sits immediately after its prose and
/// before any pending tool headers that streamed during the same step.
fn pendingLocalToolStart(
    self: anytype,
    entries: []const TranscriptEntry,
) ?usize {
    var first_pending: ?usize = null;
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        const raw = switch (entries[index]) {
            .raw_bytes => |value| value,
            else => break,
        };
        if (raw.class != .tool_status) break;
        const detail = toolDetailForEntry(self, raw.id) orelse break;
        if (!detail.streaming or detail.outcome != null or detail.provider_executed) break;
        first_pending = index;
    }
    return first_pending;
}

fn toolDetailForEntry(self: anytype, entry_id: u32) ?*const ToolDetailRecord {
    if (comptime @hasDecl(@TypeOf(self.*), "toolDetailForEntry")) {
        return self.toolDetailForEntry(entry_id);
    }
    const details = self.notebook.tool_details.items;
    var index = details.len;
    while (index > 0) {
        index -= 1;
        if (details[index].entry_id == entry_id) return &details[index];
    }
    return null;
}

fn appendSemanticNoticeAtomicPinned(
    self: anytype,
    alloc: Allocator,
    notice: types.SemanticNotice,
    pending_replacement: bool,
) !u32 {
    std.debug.assert(notice.body.len > 0);
    try self.assertCanMutateTranscript();

    var shadow = try cloneMutationState(self, alloc);
    defer shadow.deinit(alloc);

    const entry_id = try appendSemanticNoticeEntry(
        &shadow,
        alloc,
        notice,
        pending_replacement,
    );
    try pruneOrphanedCommandState(&shadow, alloc);
    try rebuildTranscriptCacheFromEntries(
        &shadow,
        alloc,
        "semantic notice append",
    );
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);

    try commitAuthoritativeRecordedMutationState(
        self,
        &shadow,
        alloc,
        "atomic_semantic_notice_append",
        .preserve_same_epoch,
        .preserve,
    );
    return entry_id;
}

/// Test only: appends a notice that keeps its pending-replacement pin, so
/// its rows are never final, for tests of a rewrite of rows that are not
/// final. No producer pins a notice.
pub fn appendPinnedSemanticNoticeForTest(self: anytype, alloc: Allocator, notice: types.SemanticNotice) !u32 {
    if (!@import("builtin").is_test) @compileError("test only");
    return appendSemanticNoticeAtomicPinned(self, alloc, notice, true);
}

/// Test only: rewrites the pinned notice `entry_id` in place with `notice`,
/// clears its pin, and commits the rewrite as one mutation.
pub fn replacePinnedSemanticNoticeForTest(self: anytype, alloc: Allocator, entry_id: u32, notice: types.SemanticNotice) !void {
    if (!@import("builtin").is_test) @compileError("test only");
    try self.assertCanMutateTranscript();
    var shadow = try cloneMutationState(self, alloc);
    defer shadow.deinit(alloc);
    const index = for (shadow.notebook.entries.items, 0..) |entry, i| {
        if (entry == .semantic_notice and entry.semantic_notice.id == entry_id) break i;
    } else return error.MissingSemanticNotice;
    var replaced = shadow.notebook.entries.items[index];
    if (!replaced.semantic_notice.pending_replacement) return error.MissingNoticeReplacementPin;
    const owned = try types.dupeSemanticNotice(alloc, notice);
    derived.noteAt(&shadow.notebook, index);
    shadow.notebook.entries.items[index] = .{ .semantic_notice = .{
        .id = entry_id,
        .created_at_ms = replaced.semantic_notice.created_at_ms,
        .inline_hidden = replaced.semantic_notice.inline_hidden,
        .topic = owned.topic,
        .tone = owned.tone,
        .body = owned.body,
        .visibility = owned.visibility,
        .detail = owned.detail,
        .detail_visibility = owned.detail_visibility,
    } };
    replaced.deinit(alloc);
    try pruneOrphanedCommandState(&shadow, alloc);
    try rebuildTranscriptCacheFromEntries(&shadow, alloc, "test semantic notice replacement");
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);
    try commitAuthoritativeRecordedMutationState(self, &shadow, alloc, "test_semantic_notice_replacement", .preserve_same_epoch, .preserve);
}

/// Appends a recorded raw entry. A plain clean append whose source still
/// extends the committed flow does it in place, reserving every allocation
/// first and preparing through a read-only overlay so live memo and frozen
/// prefix stay unchanged until commit. Any tail-clearing, dirty-prune, or
/// rebasing write falls back to the shadow path.
pub fn writeRecordedTranscriptClassifiedAtomic(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    text: []const u8,
    class: RawEntryClass,
) !u32 {
    std.debug.assert(text.len > 0);
    try self.assertCanMutateTranscript();
    if (try writeRecordedTranscriptAppendInPlace(self, alloc, metrics, text, class)) |entry_id| {
        return entry_id;
    }
    return writeRecordedTranscriptClassifiedShadow(self, alloc, metrics, text, class);
}

/// Returns the new entry's id, or null when the write needs the shadow path.
fn writeRecordedTranscriptAppendInPlace(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    text: []const u8,
    class: RawEntryClass,
) !?u32 {
    const Runtime = @TypeOf(self.*);
    if (comptime !@hasDecl(Runtime, "committedTranscriptFlow")) return null;
    if (comptime !@hasField(Runtime, "preparation_read_only") or
        !@hasField(Runtime, "frozen_prefix") or
        !@hasField(Runtime, "derived_source"))
    {
        return null;
    }
    if (rawEntryClassClearsAssistantTail(class)) return null;
    // At zero columns source preparation reads the old transcript buffer,
    // which the overlay does not stage; use the shadow path there.
    if (self.layout.cols == 0) return null;
    if (comptime hasNotebookField(Runtime, "command_output_state_clean")) {
        if (!self.notebook.command_output_state_clean) return null;
    }

    const old_len = self.notebook.entries.items.len;
    const entry_id = self.notebook.next_entry_id;
    const owned = try alloc.dupe(u8, text);
    var in_entries = false;
    errdefer if (!in_entries) alloc.free(owned);
    try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    const cap = self.notebook.max_transcript_bytes;
    try self.notebook.transcript.ensureTotalCapacity(
        alloc,
        @min(cap, self.notebook.transcript.items.len +| text.len),
    );
    self.notebook.entries.appendAssumeCapacity(.{ .raw_bytes = .{
        .id = entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .bytes = owned,
        .class = class,
    } });
    in_entries = true;
    errdefer if (in_entries) {
        _ = self.notebook.entries.pop();
        alloc.free(owned);
    };

    const has_committed_flow = self.committedTranscriptFlow() != null;
    var overlay = readOnlyPreparationView(self, true);
    if (class == .command_output) {
        overlay.notebook.derived.floors.noteRows(old_len);
    } else {
        overlay.notebook.derived.floors.note(old_len);
    }
    overlay.notebook.replaceable_last_line = false;
    overlay.notebook.replaceable_start = 0;
    overlay.notebook.transcript_cache_origin_untrimmed = false;
    var source = try source_preparation.prepareTranscriptSource(&overlay, alloc, null);
    defer source.deinit(alloc);
    if (has_committed_flow and !committedFlowPrefix(self, source.bytes)) {
        // The source rewrote committed rows: use the shadow path for the
        // full rebase. Undo the staged entry first.
        _ = self.notebook.entries.pop();
        in_entries = false;
        alloc.free(owned);
        return null;
    }

    const saved_shimmer_active = if (comptime @hasField(Runtime, "shimmer_active")) self.shimmer_active else false;
    const saved_shimmer_is_overlay = if (comptime @hasField(Runtime, "shimmer_is_overlay")) self.shimmer_is_overlay else false;
    self.writeTranscriptBytes(alloc, metrics, text, true) catch |err| return err;
    if (comptime @hasField(Runtime, "shimmer_active") and @hasField(Runtime, "shimmer_is_overlay")) {
        // The shadow append never copied its own forgetShimmer back; keep
        // the live shimmer state as it was before the write.
        self.shimmer_active = saved_shimmer_active;
        self.shimmer_is_overlay = saved_shimmer_is_overlay;
    }
    self.notebook.next_entry_id +%= 1;
    if (class == .command_output) {
        derived.noteRowsAt(&self.notebook, old_len);
    } else {
        derived.noteAt(&self.notebook, old_len);
    }
    replaceable_line.end(&self.notebook);
    if (has_committed_flow) {
        reconcileTranscriptAnchorAfterSourceChangeUsingSource(
            self,
            source.bytes,
            false,
            "atomic_recorded_transcript_append",
            .preserve_same_epoch,
        );
    }
    in_entries = false;
    return entry_id;
}

fn writeRecordedTranscriptClassifiedShadow(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    text: []const u8,
    class: RawEntryClass,
) !u32 {
    std.debug.assert(text.len > 0);
    try self.assertCanMutateTranscript();

    var shadow = try cloneRecordedMutationState(self, alloc);
    defer shadow.deinit(alloc);
    try shadow.writeTranscriptBytes(alloc, metrics, text, true);

    const owned = try alloc.dupe(u8, text);
    var handed_off = false;
    errdefer if (!handed_off) alloc.free(owned);
    const entry_id = try appendRawBytesEntryClassified(
        &shadow,
        alloc,
        owned,
        class,
    );
    handed_off = true;
    try pruneOrphanedCommandState(&shadow, alloc);

    try commitAuthoritativeRecordedMutationState(
        self,
        &shadow,
        alloc,
        "atomic_recorded_transcript_append",
        .preserve_same_epoch,
        assistantTailPolicyForRawClass(class),
    );
    return entry_id;
}

pub fn writeRecordedCommandOutputChunkAtomic(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
) !?u32 {
    std.debug.assert(text.len > 0);
    try self.assertCanMutateTranscript();

    var mutation = try command_output_runtime.prepareCommandOutputMutation(
        self,
        alloc,
        lifecycle_id,
        stream,
        text,
        true,
    );
    defer mutation.deinit(alloc);
    if (!mutation.requiresRecordedShadow()) {
        return command_output_runtime.applyPreparedCommandOutputMutation(
            self,
            alloc,
            metrics,
            styles,
            lifecycle_id,
            stream,
            text,
            true,
            &mutation,
        );
    }
    return command_output_runtime.applyDecodedCommandOutputInPlace(
        self,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        null,
    );
}

// Once the stored replay owns a finished command's tail, its empty rows
// have no display or block identity. Compact only the mutation shadow so a
// failed publication leaves the live notebook and its anchors untouched.
// Each run keeps its first row, which carries the run's `trimmed_rows`, so a
// Ctrl+O page still weighs the run by the rows it stands for.
/// Whether `entry` is a row a trim emptied, which a run of such rows folds
/// into its first one (`compactTrimmedOutput`).
fn isCompactableTrimmedRow(entry: TranscriptEntry, anchor: ?u32) bool {
    return entry == .raw_bytes and entry.raw_bytes.class == .command_output and
        entry.raw_bytes.tail_trimmed and entry.raw_bytes.bytes.len == 0 and
        !entry.raw_bytes.lifecycle_pinned and entry.raw_bytes.id != anchor;
}

fn compactTrimmedOutput(shadow: anytype, alloc: Allocator, anchor: ?u32) bool {
    const entries = &shadow.notebook.entries;
    var run_head: ?usize = null;
    var kept: usize = 0;
    for (entries.items, 0..) |*entry, index| {
        if (isCompactableTrimmedRow(entry.*, anchor)) {
            if (run_head) |head| {
                const rows = @max(entry.raw_bytes.trimmed_rows, 1);
                const head_rows = &entries.items[head].raw_bytes.trimmed_rows;
                head_rows.* = @max(head_rows.*, 1) +| rows;
                if (kept == index) derived.noteMoved(&shadow.notebook, index);
                entry.deinit(alloc);
                continue;
            }
            run_head = kept;
        } else run_head = null;
        if (kept != index) entries.items[kept] = entry.*;
        kept += 1;
    }
    if (kept == entries.items.len) return false;
    entries.items.len = kept;
    return true;
}

const FlushEntrySnapshot = struct {
    index: usize,
    entry: TranscriptEntry,
    moved: bool = false,
};

/// Rollback state for a clean command output summary completion done in place.
/// Only the active block, its entries, the transcript buffer, and small
/// notebook/runtime fields can change on this path.
const FlushUndo = struct {
    entries_len: usize,
    next_entry_id: u32,
    entries: std.ArrayList(FlushEntrySnapshot) = .empty,
    saved_blocks: std.ArrayList(CommandOutputBlock) = .empty,
    block_index: usize,
    replaceable: replaceable_line.Saved,
    display: transcript_blocks.CommandOutputDisplayState,
    render: command_output_runtime.CommandOutputRenderPolicy,
    notes: derived.Notes,
    cursor_row: u16,
    cursor_col: u16,
    replaceable_row: u16,
    transcript_cache_origin_untrimmed: bool,
    last_rendered_cols: u16,
    band_dirty: bool,
    clean: bool,
    sync_key: ?u64,
    detail_index: ?usize = null,
    detail_command_output_entry_id: ?u32 = null,
    has_full_anchor: bool = false,
    full_anchor_entry_id: ?u32 = null,

    fn capture(self: anytype, alloc: Allocator, block_index: usize) !FlushUndo {
        const Runtime = @TypeOf(self.*);
        const notebook = &self.notebook;
        const block = notebook.command_output_blocks.items[block_index];
        var undo: FlushUndo = .{
            .entries_len = notebook.entries.items.len,
            .next_entry_id = notebook.next_entry_id,
            .block_index = block_index,
            .replaceable = replaceable_line.save(notebook),
            .display = notebook.command_output_display,
            .render = self.command_output_render,
            .notes = derived.savedNotes(notebook),
            .cursor_row = self.cursor_row,
            .cursor_col = self.cursor_col,
            .replaceable_row = self.replaceable_row,
            .transcript_cache_origin_untrimmed = notebook.transcript_cache_origin_untrimmed,
            .last_rendered_cols = notebook.last_rendered_cols,
            .band_dirty = self.transcript_band_dirty,
            .clean = notebook.command_output_state_clean,
            .sync_key = notebook.command_entries_sync_key,
        };
        if (comptime @hasField(Runtime, "full_transcript") and
            @hasField(@FieldType(Runtime, "full_transcript"), "anchor_entry_id"))
        {
            undo.has_full_anchor = true;
            undo.full_anchor_entry_id = self.full_transcript.anchor_entry_id;
        }
        errdefer undo.deinit(alloc);
        undo.saved_blocks = try cloneCommandOutputBlocks(alloc, notebook.command_output_blocks.items[block_index .. block_index + 1]);
        for (notebook.entries.items, 0..) |entry, index| {
            if (entry != .raw_bytes) continue;
            if (!command_output_runtime.commandBlockOwnsEntry(block, entry.raw_bytes.id)) continue;
            const saved_entry = try cloneEntryForSnapshot(alloc, entry);
            errdefer {
                var temp = saved_entry;
                temp.deinit(alloc);
            }
            try undo.entries.append(alloc, .{ .index = index, .entry = saved_entry });
        }
        if (block.lifecycle_id) |lifecycle| {
            for (notebook.tool_details.items, 0..) |detail, index| {
                if (!command_output_runtime.sameLifecycleId(detail.lifecycle_id, lifecycle)) continue;
                undo.detail_index = index;
                undo.detail_command_output_entry_id = detail.command_output_entry_id;
                break;
            }
        }
        return undo;
    }

    fn deinit(self: *FlushUndo, alloc: Allocator) void {
        for (self.entries.items) |*snapshot| {
            if (!snapshot.moved) snapshot.entry.deinit(alloc);
        }
        self.entries.deinit(alloc);
        for (self.saved_blocks.items) |*block| block.deinit(alloc);
        self.saved_blocks.deinit(alloc);
    }

    fn restore(self: *FlushUndo, self_runtime: anytype, alloc: Allocator) void {
        const Runtime = @TypeOf(self_runtime.*);
        const notebook = &self_runtime.notebook;
        for (self.entries.items) |*snapshot| {
            if (snapshot.moved or snapshot.index >= notebook.entries.items.len) continue;
            notebook.entries.items[snapshot.index].deinit(alloc);
            notebook.entries.items[snapshot.index] = snapshot.entry;
            snapshot.moved = true;
        }
        while (notebook.entries.items.len > self.entries_len) {
            var removed = notebook.entries.pop().?;
            removed.deinit(alloc);
        }
        notebook.next_entry_id = self.next_entry_id;
        replaceable_line.restore(notebook, self.replaceable);
        notebook.command_output_display = self.display;
        self_runtime.command_output_render = self.render;
        derived.restoreNotes(notebook, self.notes);
        self_runtime.cursor_row = self.cursor_row;
        self_runtime.cursor_col = self.cursor_col;
        self_runtime.replaceable_row = self.replaceable_row;
        notebook.transcript_cache_origin_untrimmed = self.transcript_cache_origin_untrimmed;
        notebook.last_rendered_cols = self.last_rendered_cols;
        self_runtime.transcript_band_dirty = self.band_dirty;
        notebook.command_output_state_clean = self.clean;
        notebook.command_entries_sync_key = self.sync_key;
        if (self.detail_index) |index| {
            if (index < notebook.tool_details.items.len) {
                notebook.tool_details.items[index].command_output_entry_id = self.detail_command_output_entry_id;
            }
        }
        if (self.has_full_anchor) {
            self_runtime.full_transcript.anchor_entry_id = self.full_anchor_entry_id;
        }
        if (self.saved_blocks.items.len > 0) {
            var current = notebook.command_output_blocks.items[self.block_index];
            notebook.command_output_blocks.items[self.block_index] = self.saved_blocks.items[0];
            self.saved_blocks.items.len = 0;
            current.deinit(alloc);
        }
        if (comptime hasNotebookField(Runtime, "command_output_index")) {
            self_runtime.notebook.command_output_index.deinit(alloc);
        }
    }
};

fn commandOutputBlockHasRetainedEntry(self: anytype, block: command_output_runtime.CommandOutputBlock) bool {
    if (block.entry_id) |id| if (rawEntryIndex(self, id) != null) return true;
    for (block.live_entry_ids.items) |id| if (rawEntryIndex(self, id) != null) return true;
    for (block.source_entry_ids.items) |id| if (rawEntryIndex(self, id) != null) return true;
    for (block.lines.items) |line| {
        if (line.entry_id) |id| if (rawEntryIndex(self, id) != null) return true;
    }
    for (block.pruned_ranges.items) |range| {
        if (rawEntryIndex(self, range.anchor_entry_id) != null) return true;
    }
    return false;
}

fn flushRecordedCommandOutputSummaryInPlace(
    self: anytype,
    alloc: Allocator,
    _: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
) !?bool {
    const Runtime = @TypeOf(self.*);
    if (comptime !(@hasField(Runtime, "transcript_commit_state") and
        @hasField(Runtime, "preparation_read_only") and
        @hasField(Runtime, "frozen_prefix") and
        @hasField(Runtime, "frozen_prefix_source") and
        @hasField(Runtime, "replaceable_row") and
        @hasDecl(Runtime, "borrowedDerived") and
        @hasDecl(Runtime, "recomputeCursorFromText") and
        @hasDecl(Runtime, "markTranscriptContentDirtyFrom") and
        hasNotebookField(Runtime, "command_output_state_clean") and
        hasNotebookField(Runtime, "command_entries_sync_key")))
    {
        return null;
    }
    if (self.layout.cols == 0) return null;
    if (!self.notebook.command_output_state_clean) return null;
    if (!command_output_runtime.commandOutputEntriesSynced(self)) return null;
    if (!std.meta.eql(styles, self.command_output_render.styles)) return null;

    const block_index = command_output_runtime.commandOutputBlockIndexForLifecycle(self, lifecycle_id) orelse return null;
    for (self.notebook.command_output_blocks.items, 0..) |other, index| {
        if (index != block_index and other.entries_stale) return null;
    }
    const anchor = if (comptime @hasDecl(Runtime, "fullTranscriptAnchorEntryId")) self.fullTranscriptAnchorEntryId() else null;
    for (self.notebook.entries.items) |entry| {
        if (isCompactableTrimmedRow(entry, anchor)) return null;
    }
    const block_before = self.notebook.command_output_blocks.items[block_index];
    if (!commandOutputBlockHasRetainedEntry(self, block_before)) return null;
    if (commandOutputBlockPrunedRangeOnlyWithoutDetail(self, block_before)) return null;
    if (block_before.lifecycle_id) |lifecycle| {
        var matching_details: usize = 0;
        for (self.notebook.tool_details.items) |detail| {
            if (command_output_runtime.sameLifecycleId(detail.lifecycle_id, lifecycle)) matching_details += 1;
        }
        if (matching_details > 1) return null;
    }
    if (anchor) |anchor_id| {
        if (rawEntryIndex(self, anchor_id) == null and
            command_output_runtime.commandBlockOwnsEntry(block_before, anchor_id)) return null;
    }
    for (0..2) |stream_index| {
        if (block_before.open_line_indices[stream_index]) |line_index| {
            if (line_index >= block_before.lines.items.len) return null;
            const line = block_before.lines.items[line_index];
            if (!line.visible and !line.terminated and line.text.len == 0) return null;
        }
    }
    const dirty_entry_id = command_output_runtime.commandOutputDirtyEntryIdForLifecycle(self, lifecycle_id);
    const was_displayed = self.notebook.command_output_display.open_command_block == block_index;

    var undo = try FlushUndo.capture(self, alloc, block_index);
    defer undo.deinit(alloc);
    var committed = false;
    defer if (!committed) undo.restore(self, alloc);

    command_output_runtime.setCommandOutputRenderPolicy(self, styles);
    try command_output_runtime.finishCommandOutputBlockForFlush(self, alloc, block_index);
    try command_output_runtime.sealCommandOutputBlockForFlush(self, alloc, block_index);
    if (self.notebook.command_output_blocks.items[block_index].entry_id == null) {
        // A line-only retained block needs pruneOrphanedCommandOutputBlocks on
        // the shadow path to restore its canonical entry_id.
        undo.restore(self, alloc);
        committed = true;
        return null;
    }
    _ = try command_output_runtime.syncCommandOutputBlockEntriesAt(self, alloc, block_index);
    if (was_displayed) self.notebook.command_output_display.open_command_block = null;

    const cols: u16 = wrapCols(self);
    const plain = blk: {
        var view = readOnlyPreparationView(self, false);
        break :blk try renderPlainEntries(&view, alloc, cols);
    };
    defer alloc.free(plain);
    const plain_start = cappedTailStart(plain, self.notebook.max_transcript_bytes);
    const plain_transcript_len = plain.len - plain_start;
    const rendered = blk: {
        var view = readOnlyPreparationView(self, false);
        break :blk if (try source_preparation.renderCompactTranscriptBytesFromResumedPrefix(&view, alloc)) |bytes|
            bytes
        else
            try source_preparation.renderCompactTranscriptBytes(&view, alloc);
    };
    defer alloc.free(rendered);

    var commit_source: ?source_preparation.TranscriptPreparationSource = null;
    defer if (commit_source) |*source| source.deinit(alloc);
    var reconciliation_bytes: ?[]const u8 = null;
    if (self.transcript_commit_state == .invalid) {
        // No committed anchor reads the source after an in-place commit.
    } else {
        const publication_free = if (comptime @hasDecl(Runtime, "committedRetentionIdentity"))
            if (self.committedRetentionIdentity()) |identity| identity.publication_entries.len == 0 else true
        else
            true;
        const tail_empty = if (comptime @hasField(Runtime, "assistant_tail"))
            self.assistant_tail.items.len == 0
        else
            true;
        const full_inactive = if (comptime @hasDecl(Runtime, "fullTranscriptActive"))
            !self.fullTranscriptActive()
        else
            true;
        if (publication_free and tail_empty and full_inactive) {
            reconciliation_bytes = transcript_blocks.trimTrailingBoundaryRows(rendered);
        } else {
            var view = readOnlyPreparationView(self, true);
            commit_source = try source_preparation.prepareTranscriptSource(&view, alloc, null);
            reconciliation_bytes = commit_source.?.bytes;
        }
        if (!committedFlowPrefix(self, reconciliation_bytes.?)) {
            if (commit_source) |*source| source.deinit(alloc);
            commit_source = null;
            undo.restore(self, alloc);
            committed = true;
            return null;
        }
    }

    const rendered_start = cappedTailStart(rendered, self.notebook.max_transcript_bytes);
    try self.notebook.transcript.ensureTotalCapacity(alloc, rendered.len - rendered_start);

    // Everything below is infallible, so the old transcript remains untouched
    // on every failure above and no rollback copy of its bytes is needed.
    refreshReplaceableStateAfterEntriesRebuildWithLength(self, plain_transcript_len);
    self.recomputeCursorFromText(plain[plain_start..]);
    self.notebook.transcript_cache_origin_untrimmed = rendered_start == 0;
    self.notebook.transcript.clearRetainingCapacity();
    self.notebook.transcript.appendSliceAssumeCapacity(rendered[rendered_start..]);
    self.notebook.last_rendered_cols = cols;
    if (was_displayed) self.notebook.command_output_display = .{};
    if (dirty_entry_id) |entry_id| {
        if (comptime @hasDecl(Runtime, "markTranscriptContentDirtyFrom")) {
            self.markTranscriptContentDirtyFrom(entry_id);
        } else {
            requestTranscriptPaint(self);
        }
    } else {
        requestTranscriptPaint(self);
    }
    if (reconciliation_bytes) |bytes| {
        reconcileTranscriptAnchorAfterSourceChangeUsingSource(
            self,
            bytes,
            false,
            "command output consolidation",
            .preserve_same_epoch,
        );
    }
    committed = true;
    return true;
}

pub fn flushRecordedCommandOutputSummaryAtomic(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
) !void {
    try self.assertCanMutateTranscript();
    if (try flushRecordedCommandOutputSummaryInPlace(self, alloc, metrics, styles, lifecycle_id)) |handled| {
        if (handled) return;
    }

    // The fold's compaction drops the rows the command tool's end trimmed,
    // so the shadow never copies them: it compacts them as it clones. The
    // fold touches no trimmed row, so that gives what compacting after it
    // gives, which test builds check.
    const anchor = if (comptime @hasDecl(@TypeOf(self.*), "fullTranscriptAnchorEntryId")) self.fullTranscriptAnchorEntryId() else null;
    var compaction: TrimmedCompaction = .{ .anchor = anchor };
    var shadow = try cloneRecordedMutationStateCompacting(self, alloc, &compaction);
    defer shadow.deinit(alloc);
    const fold = try foldCommandOutputInShadow(&shadow, alloc, metrics, styles, lifecycle_id, anchor, compaction.first_dropped);
    if (builtin.is_test) try expectFoldMatchesFullClone(self, alloc, metrics.*, styles, lifecycle_id, anchor, &shadow, fold);

    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "command output consolidation",
        .preserve_same_epoch,
        if (fold.retention_changed or fold.compacted) null else fold.dirty_entry_id,
        .preserve,
    );
}

/// The counters tests read, which a check that folds a second copy must
/// leave as the fold itself left them.
const TestCounters = struct {
    values: [11]usize,
    frozen: [3]u64,

    fn save(self: anytype) TestCounters {
        var result: TestCounters = .{ .values = .{
            command_output_runtime.entry_index_maps_for_test,
            command_output_runtime.id_list_steps_for_test,
            command_output_runtime.block_syncs_for_test,
            source_preparation.projection_builds_for_test,
            source_preparation.projection_entries_built_for_test,
            source_preparation.override_refreshes_for_test,
            source_preparation.override_blocks_rendered_for_test,
            command_output_runtime.shown_entry_ids_walked_for_test,
            entries_cloned_for_test,
            rebases_applied_for_test,
            rebases_kept_for_test,
        }, .frozen = @splat(0) };
        if (comptime @hasDecl(@TypeOf(self.*), "borrowedFrozenPrefix")) {
            const store = self.borrowedFrozenPrefix();
            result.frozen = .{ store.hits, store.misses, store.captures };
        }
        return result;
    }

    fn restore(counters: TestCounters, self: anytype) void {
        command_output_runtime.entry_index_maps_for_test = counters.values[0];
        command_output_runtime.id_list_steps_for_test = counters.values[1];
        command_output_runtime.block_syncs_for_test = counters.values[2];
        source_preparation.projection_builds_for_test = counters.values[3];
        source_preparation.projection_entries_built_for_test = counters.values[4];
        source_preparation.override_refreshes_for_test = counters.values[5];
        source_preparation.override_blocks_rendered_for_test = counters.values[6];
        command_output_runtime.shown_entry_ids_walked_for_test = counters.values[7];
        entries_cloned_for_test = counters.values[8];
        rebases_applied_for_test = counters.values[9];
        rebases_kept_for_test = counters.values[10];
        if (comptime @hasDecl(@TypeOf(self.*), "borrowedFrozenPrefix")) {
            const store = self.borrowedFrozenPrefix();
            store.hits = counters.frozen[0];
            store.misses = counters.frozen[1];
            store.captures = counters.frozen[2];
        }
    }
};

const ShadowFold = struct {
    dirty_entry_id: ?u32,
    retention_changed: bool,
    compacted: bool,
};

/// Folds the command output block on `shadow` and compacts its trimmed rows,
/// of which the clone already dropped every one from `first_dropped` on.
fn foldCommandOutputInShadow(
    shadow: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    anchor: ?u32,
    first_dropped: ?usize,
) !ShadowFold {
    if (first_dropped) |index| derived.noteMoved(&shadow.notebook, index);
    const dirty_entry_id = command_output_runtime.commandOutputDirtyEntryIdForLifecycle(
        shadow,
        lifecycle_id,
    );
    const retention_changed = try command_output_runtime.flushCommandOutputSummaryUncommitted(
        shadow,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        true,
    );
    const compacted = compactTrimmedOutput(shadow, alloc, anchor) or first_dropped != null;
    if (compacted) {
        if (comptime hasNotebookField(@TypeOf(shadow.*), "command_output_state_clean")) {
            shadow.notebook.command_output_state_clean = false;
        }
        try shadow.refreshFoldedCommandSummaryIndices(alloc);
    }
    try rebuildCommandOutputTranscriptCache(
        shadow,
        alloc,
        "command output consolidation",
    );
    return .{ .dirty_entry_id = dirty_entry_id, .retention_changed = retention_changed, .compacted = compacted };
}

/// Fails unless the fold from a full clone, compacted after it, leaves the
/// notebook the compacting clone's fold left in `shadow`.
fn expectFoldMatchesFullClone(
    self: anytype,
    alloc: Allocator,
    metrics: Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    anchor: ?u32,
    shadow: anytype,
    fold: ShadowFold,
) !void {
    const counters = TestCounters.save(self);
    defer counters.restore(self);
    var full = try cloneRecordedMutationState(self, alloc);
    defer full.deinit(alloc);
    var scratch_metrics = metrics;
    const full_fold = try foldCommandOutputInShadow(&full, alloc, &scratch_metrics, styles, lifecycle_id, anchor, null);
    if (full_fold.dirty_entry_id != fold.dirty_entry_id or full_fold.retention_changed != fold.retention_changed or
        full_fold.compacted != fold.compacted) return error.TestCompactingCloneFoldDiffers;
    const a = &full.notebook;
    const b = &shadow.notebook;
    if (!std.mem.eql(u8, a.transcript.items, b.transcript.items)) return error.TestCompactingCloneFoldDiffers;
    if (a.entries.items.len != b.entries.items.len) return error.TestCompactingCloneFoldDiffers;
    for (a.entries.items, b.entries.items) |x, y| {
        if (x.id() != y.id() or std.meta.activeTag(x) != std.meta.activeTag(y)) return error.TestCompactingCloneFoldDiffers;
        if (x != .raw_bytes) continue;
        const rx = x.raw_bytes;
        const ry = y.raw_bytes;
        if (!std.mem.eql(u8, rx.bytes, ry.bytes) or rx.class != ry.class or rx.tail_trimmed != ry.tail_trimmed or
            rx.trimmed_rows != ry.trimmed_rows or rx.lifecycle_pinned != ry.lifecycle_pinned) return error.TestCompactingCloneFoldDiffers;
    }
    if (a.command_output_blocks.items.len != b.command_output_blocks.items.len) return error.TestCompactingCloneFoldDiffers;
    for (a.command_output_blocks.items, b.command_output_blocks.items) |x, y| {
        if (x.entry_id != y.entry_id or x.total_lines != y.total_lines or x.lines.items.len != y.lines.items.len or
            !std.mem.eql(u32, x.live_entry_ids.items, y.live_entry_ids.items) or
            !std.mem.eql(u32, x.source_entry_ids.items, y.source_entry_ids.items)) return error.TestCompactingCloneFoldDiffers;
        for (x.lines.items, y.lines.items) |lx, ly| {
            if (!std.mem.eql(u8, lx.text, ly.text) or lx.entry_id != ly.entry_id) return error.TestCompactingCloneFoldDiffers;
        }
    }
    if (a.folded_command_blocks.items.len != b.folded_command_blocks.items.len) return error.TestCompactingCloneFoldDiffers;
    for (a.folded_command_blocks.items, b.folded_command_blocks.items) |x, y| {
        if (x.summary_entry_id != y.summary_entry_id) return error.TestCompactingCloneFoldDiffers;
    }
    if (a.tool_details.items.len != b.tool_details.items.len) return error.TestCompactingCloneFoldDiffers;
}

fn rebuildCommandOutputTranscriptCache(
    self: anytype,
    alloc: Allocator,
    label: []const u8,
) !void {
    const rendered = try source_preparation.renderCompactTranscriptBytes(self, alloc);
    defer alloc.free(rendered);
    try rebuildTranscriptFromRendered(self, alloc, rendered, label);
}

const StatusReposition = enum {
    none,
    end,
};

pub fn replacePinnedToolStatusAtomic(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    new_bytes: []const u8,
) !bool {
    return replacePinnedToolStatusAtomicInternal(
        self,
        alloc,
        entry_id,
        new_bytes,
        .none,
        .strict,
        .{},
    );
}

pub fn replacePinnedToolStatusAtEndAtomic(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    new_bytes: []const u8,
) !bool {
    return replacePinnedToolStatusAtomicInternal(
        self,
        alloc,
        entry_id,
        new_bytes,
        .end,
        .preserve_same_epoch,
        .{},
    );
}

pub fn replacePinnedToolStatusForTerminalAtomic(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    new_bytes: []const u8,
    additional_tool_detail_capacity: usize,
    additional_command_output_capacity: usize,
    turn_cancellation_line: ?[]const u8,
) !bool {
    return replacePinnedToolStatusAtomicInternal(
        self,
        alloc,
        entry_id,
        new_bytes,
        .none,
        .preserve_same_epoch,
        .{
            .tool_details = additional_tool_detail_capacity,
            .command_output_entries = additional_command_output_capacity,
            .turn_cancellation_line = turn_cancellation_line,
        },
    );
}

const LifecycleStatusReservations = struct {
    tool_details: usize = 0,
    command_output_entries: usize = 0,
    turn_cancellation_line: ?[]const u8 = null,

    fn empty(self: LifecycleStatusReservations) bool {
        return self.tool_details == 0 and
            self.command_output_entries == 0 and
            self.turn_cancellation_line == null;
    }
};

fn replacePinnedToolStatusAtomicInternal(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    new_bytes: []const u8,
    reposition_mode: StatusReposition,
    rewrite_mode: TranscriptSourceRewriteMode,
    reservations: LifecycleStatusReservations,
) !bool {
    try self.assertCanMutateTranscript();
    const entry_index = rawEntryIndex(self, entry_id) orelse return false;
    if (!self.notebook.entries.items[entry_index].raw_bytes.lifecycle_pinned) {
        return error.MissingLifecycleTranscriptPin;
    }
    const target_index: usize = switch (reposition_mode) {
        .none => entry_index,
        .end => self.notebook.entries.items.len - 1,
    };
    const reposition = target_index > entry_index;

    const published_identity = if (comptime @hasDecl(@TypeOf(self.*), "committedRetentionIdentity")) self.committedRetentionIdentity() else null;
    const published_rewrite = if (published_identity) |identity|
        identity.lines.len > 0 and !statusGeometryUnchanged(self.transcriptWrapCols(), self.notebook.entries.items[entry_index].raw_bytes.bytes, new_bytes)
    else
        false;
    if (reservations.empty() and
        !published_rewrite and
        !reposition)
    {
        return replacePinnedToolStatusFast(
            self,
            alloc,
            entry_index,
            new_bytes,
        );
    }

    var shadow = try cloneMutationState(self, alloc);
    defer shadow.deinit(alloc);
    try shadow.notebook.tool_details.ensureUnusedCapacity(alloc, reservations.tool_details);
    try shadow.notebook.entries.ensureUnusedCapacity(
        alloc,
        reservations.command_output_entries +
            @intFromBool(reservations.turn_cancellation_line != null),
    );
    try shadow.notebook.command_output_blocks.ensureUnusedCapacity(
        alloc,
        reservations.command_output_entries,
    );
    const shadow_index = rawEntryIndex(&shadow, entry_id) orelse
        return error.MissingLifecycleTranscriptEntry;
    if (reposition) {
        derived.noteMoved(&shadow.notebook, shadow_index);
    } else noteRawChange(&shadow.notebook, shadow_index, new_bytes, .tool_status);
    const replacement = try alloc.dupe(u8, new_bytes);
    alloc.free(shadow.notebook.entries.items[shadow_index].raw_bytes.bytes);
    const old_class = shadow.notebook.entries.items[shadow_index].raw_bytes.class;
    shadow.notebook.entries.items[shadow_index].raw_bytes.bytes = replacement;
    shadow.notebook.entries.items[shadow_index].raw_bytes.class = .tool_status;
    command_output_runtime.noteEntryClassChange(&shadow, entry_id, old_class, .tool_status);
    if (reposition) {
        const entry = shadow.notebook.entries.orderedRemove(shadow_index);
        const dest_index = @min(target_index, shadow.notebook.entries.items.len);
        shadow.notebook.entries.insertAssumeCapacity(dest_index, entry);
        replaceable_line.end(&shadow.notebook);
    }
    var retention_anchor = entry_id;
    if (reservations.turn_cancellation_line) |cancellation_line| {
        const owned = try alloc.dupe(u8, cancellation_line);
        var handed_off = false;
        errdefer if (!handed_off) alloc.free(owned);
        retention_anchor = try appendRawBytesEntryClassified(
            &shadow,
            alloc,
            owned,
            .turn_cancellation,
        );
        handed_off = true;
    }
    const retention_changed = try pruneOrphanedCommandStateAndReport(&shadow, alloc);
    try rebuildTranscriptCacheFromEntries(
        &shadow,
        alloc,
        "lifecycle entry update",
    );
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);

    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        if (reposition) "lifecycle_status_reposition" else "lifecycle_status_replacement",
        rewrite_mode,
        if (retention_changed or reposition) null else entry_id,
        if (reservations.turn_cancellation_line != null) .clear else .preserve,
    );
    return true;
}

pub fn replacePinnedToolStatusesAtomic(
    self: anytype,
    alloc: Allocator,
    updates: []const LifecycleEntryUpdate,
    additional_tool_detail_capacity: usize,
    turn_cancellation_line: ?[]const u8,
) !void {
    return replacePinnedToolStatusesAtomicWithRewriteMode(
        self,
        alloc,
        updates,
        .strict,
        additional_tool_detail_capacity,
        turn_cancellation_line,
    );
}

pub fn replacePinnedToolStatusesPreservingNormalBufferAnchorAtomic(
    self: anytype,
    alloc: Allocator,
    updates: []const LifecycleEntryUpdate,
    additional_tool_detail_capacity: usize,
    turn_cancellation_line: ?[]const u8,
) !void {
    return replacePinnedToolStatusesAtomicWithRewriteMode(
        self,
        alloc,
        updates,
        .preserve_same_epoch,
        additional_tool_detail_capacity,
        turn_cancellation_line,
    );
}

fn replacePinnedToolStatusesAtomicWithRewriteMode(
    self: anytype,
    alloc: Allocator,
    updates: []const LifecycleEntryUpdate,
    rewrite_mode: TranscriptSourceRewriteMode,
    additional_tool_detail_capacity: usize,
    turn_cancellation_line: ?[]const u8,
) !void {
    if (updates.len == 0 and turn_cancellation_line == null) return;
    try self.assertCanMutateTranscript();

    var shadow = try cloneMutationState(self, alloc);
    defer shadow.deinit(alloc);
    try shadow.notebook.tool_details.ensureUnusedCapacity(
        alloc,
        additional_tool_detail_capacity,
    );
    try shadow.notebook.entries.ensureUnusedCapacity(
        alloc,
        @intFromBool(turn_cancellation_line != null),
    );
    for (updates) |update| {
        const entry_index = rawEntryIndex(&shadow, update.entry_id) orelse
            return error.MissingLifecycleTranscriptEntry;
        if (!shadow.notebook.entries.items[entry_index].raw_bytes.lifecycle_pinned) {
            return error.MissingLifecycleTranscriptPin;
        }
        noteRawChange(&shadow.notebook, entry_index, update.bytes, .tool_status);
        const replacement = try alloc.dupe(u8, update.bytes);
        alloc.free(shadow.notebook.entries.items[entry_index].raw_bytes.bytes);
        const old_class = shadow.notebook.entries.items[entry_index].raw_bytes.class;
        shadow.notebook.entries.items[entry_index].raw_bytes.bytes = replacement;
        shadow.notebook.entries.items[entry_index].raw_bytes.class = .tool_status;
        command_output_runtime.noteEntryClassChange(&shadow, update.entry_id, old_class, .tool_status);
    }
    var turn_cancellation_entry_id: ?u32 = null;
    if (turn_cancellation_line) |line| {
        const owned = try alloc.dupe(u8, line);
        var handed_off = false;
        errdefer if (!handed_off) alloc.free(owned);
        turn_cancellation_entry_id = try appendRawBytesEntryClassified(
            &shadow,
            alloc,
            owned,
            .turn_cancellation,
        );
        handed_off = true;
    }
    const retention_changed = try pruneOrphanedCommandStateAndReport(&shadow, alloc);
    try rebuildTranscriptCacheFromEntries(
        &shadow,
        alloc,
        "lifecycle entries update",
    );
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);

    var dirty_entry_id: u32 = undefined;
    if (updates.len > 0) {
        var dirty_entry_index = rawEntryIndex(&shadow, updates[0].entry_id) orelse
            return error.MissingLifecycleTranscriptEntry;
        for (updates[1..]) |update| {
            dirty_entry_index = @min(
                dirty_entry_index,
                rawEntryIndex(&shadow, update.entry_id) orelse
                    return error.MissingLifecycleTranscriptEntry,
            );
        }
        dirty_entry_id = shadow.notebook.entries.items[dirty_entry_index].id();
    } else {
        dirty_entry_id = turn_cancellation_entry_id.?;
    }
    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "lifecycle_statuses_replacement",
        rewrite_mode,
        if (retention_changed) null else dirty_entry_id,
        if (turn_cancellation_line != null) .clear else .preserve,
    );
}

pub fn clearLifecyclePinsAtomic(
    self: anytype,
    alloc: Allocator,
    entry_ids: []const u32,
) !void {
    if (entry_ids.len == 0) return;
    try self.assertCanMutateTranscript();

    var shadow = try cloneMutationState(self, alloc);
    defer shadow.deinit(alloc);
    for (entry_ids) |entry_id| {
        const entry_index = rawEntryIndex(&shadow, entry_id) orelse
            return error.MissingLifecycleTranscriptEntry;
        if (!shadow.notebook.entries.items[entry_index].raw_bytes.lifecycle_pinned) {
            return error.MissingLifecycleTranscriptPin;
        }
        shadow.notebook.entries.items[entry_index].raw_bytes.lifecycle_pinned = false;
    }
    var dirty_entry_index = rawEntryIndex(&shadow, entry_ids[0]) orelse
        return error.MissingLifecycleTranscriptEntry;
    for (entry_ids[1..]) |entry_id| {
        dirty_entry_index = @min(
            dirty_entry_index,
            rawEntryIndex(&shadow, entry_id) orelse
                return error.MissingLifecycleTranscriptEntry,
        );
    }
    const dirty_entry_id = shadow.notebook.entries.items[dirty_entry_index].id();
    const retention_changed = try pruneOrphanedCommandStateAndReport(&shadow, alloc);
    try rebuildTranscriptCacheFromEntries(
        &shadow,
        alloc,
        "lifecycle cleanup",
    );
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);

    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "lifecycle_pin_cleanup",
        .preserve_same_epoch,
        if (retention_changed) null else dirty_entry_id,
        .preserve,
    );
}

/// Changes the pinned line `entry_id` to `text` in place, wherever it now
/// sits, keeps its class, and releases its pin, as one mutation. False, with
/// nothing changed, when the line is gone or no longer pinned.
pub fn settlePinnedLineAtomic(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    text: []const u8,
) !bool {
    std.debug.assert(text.len > 0);
    try self.assertCanMutateTranscript();
    const index = rawEntryIndex(self, entry_id) orelse return false;
    if (!self.notebook.entries.items[index].raw_bytes.lifecycle_pinned) return false;

    var shadow = try cloneMutationState(self, alloc);
    defer shadow.deinit(alloc);
    const shadow_index = rawEntryIndex(&shadow, entry_id) orelse
        return error.MissingLifecycleTranscriptEntry;
    const raw = &shadow.notebook.entries.items[shadow_index].raw_bytes;
    noteRawChange(&shadow.notebook, shadow_index, text, raw.class);
    const replacement = try alloc.dupe(u8, text);
    alloc.free(raw.bytes);
    raw.bytes = replacement;
    raw.lifecycle_pinned = false;
    const retention_changed = try pruneOrphanedCommandStateAndReport(&shadow, alloc);
    try rebuildTranscriptCacheFromEntries(&shadow, alloc, "pinned line settle");
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);
    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "pinned_line_settle",
        .preserve_same_epoch,
        if (retention_changed) null else entry_id,
        .preserve,
    );
    return true;
}

/// Inserts committed assistant text directly before the pinned line `before_entry_id`
/// (coalescing into an immediately preceding `.assistant_turn` if present), keeping
/// `before_entry_id` pinned. Returns false when `before_entry_id` is absent or no
/// longer pinned.
pub fn insertAssistantTextBeforePinnedLineAtomic(
    self: anytype,
    alloc: Allocator,
    before_entry_id: u32,
    text: []const u8,
) !bool {
    if (text.len == 0) return true;
    try self.assertCanMutateTranscript();
    const index = rawEntryIndex(self, before_entry_id) orelse return false;
    if (self.notebook.entries.items[index].raw_bytes.class != .turn_cancellation) return false;

    var shadow = try cloneMutationState(self, alloc);
    defer shadow.deinit(alloc);
    const shadow_index = rawEntryIndex(&shadow, before_entry_id) orelse
        return error.MissingLifecycleTranscriptEntry;
    const first_changed_id: u32 = blk: {
        if (shadow_index > 0 and shadow.notebook.entries.items[shadow_index - 1] == .assistant_turn) {
            const prev = &shadow.notebook.entries.items[shadow_index - 1].assistant_turn;
            try prev.segments.text.appendSlice(alloc, text);
            derived.noteMoved(&shadow.notebook, shadow_index - 1);
            break :blk prev.id;
        }
        var segments: AssistantTurnSegments = .{};
        errdefer segments.deinit(alloc);
        try segments.text.appendSlice(alloc, text);
        const new_id = shadow.notebook.next_entry_id;
        try shadow.notebook.entries.insert(alloc, shadow_index, .{ .assistant_turn = .{
            .id = new_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .segments = segments,
        } });
        shadow.notebook.next_entry_id +%= 1;
        derived.noteMoved(&shadow.notebook, shadow_index);
        break :blk new_id;
    };
    try rebuildTranscriptCacheFromEntries(&shadow, alloc, "cancelled held assistant text insert");
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);
    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "cancelled_held_assistant_insert",
        .preserve_same_epoch,
        first_changed_id,
        .preserve,
    );
    return true;
}

/// Inserts a committed assistant block (`assistant_table`, `assistant_code_block`,
/// or `assistant_thematic_rule`) directly before the pinned line `before_entry_id`.
/// Takes ownership of `entry` only when returning `true`.
pub fn insertAssistantBlockBeforePinnedLineAtomic(
    self: anytype,
    alloc: Allocator,
    before_entry_id: u32,
    entry: TranscriptEntry,
) !bool {
    try self.assertCanMutateTranscript();
    const index = rawEntryIndex(self, before_entry_id) orelse return false;
    if (self.notebook.entries.items[index].raw_bytes.class != .turn_cancellation) return false;

    var shadow = try cloneMutationState(self, alloc);
    defer shadow.deinit(alloc);
    const shadow_index = rawEntryIndex(&shadow, before_entry_id) orelse
        return error.MissingLifecycleTranscriptEntry;
    const new_id = shadow.notebook.next_entry_id;
    var inserted = entry;
    setEntryId(&inserted, new_id);
    try shadow.notebook.entries.insert(alloc, shadow_index, inserted);
    errdefer {
        // Caller retains ownership of `entry` on error.
        _ = shadow.notebook.entries.orderedRemove(shadow_index);
    }
    shadow.notebook.next_entry_id +%= 1;
    derived.noteMoved(&shadow.notebook, shadow_index);
    try rebuildTranscriptCacheFromEntries(&shadow, alloc, "cancelled held assistant block insert");
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);
    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "cancelled_held_assistant_block_insert",
        .preserve_same_epoch,
        new_id,
        .preserve,
    );
    return true;
}

/// Releases the pin of line `entry_id` and leaves its text as it is. False
/// when the line is gone or no longer pinned.
pub fn releasePinnedLineAtomic(self: anytype, alloc: Allocator, entry_id: u32) !bool {
    const index = rawEntryIndex(self, entry_id) orelse return false;
    if (!self.notebook.entries.items[index].raw_bytes.lifecycle_pinned) return false;
    try clearLifecyclePinsAtomic(self, alloc, &.{entry_id});
    return true;
}

noinline fn rawEntryIndex(self: anytype, entry_id: u32) ?usize {
    for (self.notebook.entries.items, 0..) |entry, index| {
        if (entry == .raw_bytes and entry.raw_bytes.id == entry_id) return index;
    }
    return null;
}

fn replacePinnedToolStatusFast(
    self: anytype,
    alloc: Allocator,
    entry_index: usize,
    new_bytes: []const u8,
) !bool {
    const cols: u16 = wrapCols(self);
    const previous_origin_untrimmed = self.notebook.transcript_cache_origin_untrimmed and
        self.notebook.last_rendered_cols == cols;

    const replacement = try alloc.dupe(u8, new_bytes);
    var replacement_owned = true;
    errdefer if (replacement_owned) alloc.free(replacement);

    const notes = derived.savedNotes(&self.notebook);
    noteRawChange(&self.notebook, entry_index, new_bytes, .tool_status);
    const old_bytes = self.notebook.entries.items[entry_index].raw_bytes.bytes;
    self.notebook.entries.items[entry_index].raw_bytes.bytes = replacement;
    defer if (replacement_owned) {
        self.notebook.entries.items[entry_index].raw_bytes.bytes = old_bytes;
        derived.restoreNotes(&self.notebook, notes);
    };

    const rendered = try renderPlainEntries(
        self,
        alloc,
        cols,
    );
    defer alloc.free(rendered);
    const start = cappedTailStart(rendered, self.notebook.max_transcript_bytes);
    try self.notebook.transcript.ensureTotalCapacity(alloc, rendered.len - start);

    const old_class = self.notebook.entries.items[entry_index].raw_bytes.class;
    const updated_entry_id = self.notebook.entries.items[entry_index].raw_bytes.id;
    self.notebook.entries.items[entry_index].raw_bytes.class = .tool_status;
    command_output_runtime.noteEntryClassChange(self, updated_entry_id, old_class, .tool_status);
    self.notebook.transcript.clearRetainingCapacity();
    self.notebook.transcript.appendSliceAssumeCapacity(rendered[start..]);
    self.notebook.transcript_cache_origin_untrimmed = start == 0;
    refreshReplaceableStateAfterEntriesRebuild(self);
    self.notebook.last_rendered_cols = cols;
    self.recomputeCursorFromTranscript();
    requestTranscriptPaintFrom(self, self.notebook.entries.items[entry_index].raw_bytes.id);
    replacement_owned = false;
    alloc.free(old_bytes);
    if (!previous_origin_untrimmed or start != 0) {
        // Recorded entries retain their authoritative source beyond the
        // capped cache, so a capped rewrite stays in the same visual epoch.
        reconcileTranscriptAnchorAfterSourceChangeUsingSource(
            self,
            rendered,
            false,
            "lifecycle_status_replacement",
            .preserve_same_epoch,
        );
    }
    return true;
}

fn cloneRecordedMutationState(self: anytype, alloc: Allocator) !@TypeOf(self.*) {
    var shadow = try cloneMutationState(self, alloc);
    errdefer shadow.deinit(alloc);
    const transcript_storage = try alloc.alloc(u8, self.notebook.transcript.capacity);
    @memcpy(transcript_storage[0..self.notebook.transcript.items.len], self.notebook.transcript.items);
    shadow.notebook.transcript = .fromOwnedSlice(transcript_storage);
    shadow.notebook.transcript.items.len = self.notebook.transcript.items.len;
    return shadow;
}

/// Clone the transcript-owned presentation state for a detached, fallible
/// build. The caller owns the returned runtime and must deinitialize it with
/// the same allocator unless its state is consumed by an owner-level install.
pub fn cloneDetachedPresentationState(self: anytype, alloc: Allocator) !@TypeOf(self.*) {
    var detached = try cloneRecordedMutationState(self, alloc);
    // A detached build can outlive this runtime or become a standalone one,
    // so it keeps its own frozen prefix.
    if (comptime @hasField(@TypeOf(self.*), "frozen_prefix_source")) detached.frozen_prefix_source = null;
    if (comptime @hasField(@TypeOf(self.*), "derived_source")) detached.derived_source = null;
    if (comptime @hasField(@TypeOf(self.*), "shadow_reply_follows")) detached.shadow_reply_follows = false;
    return detached;
}

/// What `cloneRecordedMutationStateCompacting` drops: in each run of rows a
/// trim emptied, every row but the first, whose trimmed row count takes
/// theirs, as `compactTrimmedOutput` does. `first_dropped` is the index of
/// the first row it dropped.
const TrimmedCompaction = struct {
    anchor: ?u32,
    first_dropped: ?usize = null,
};

fn cloneRecordedMutationStateCompacting(self: anytype, alloc: Allocator, compaction: *TrimmedCompaction) !@TypeOf(self.*) {
    var shadow = try cloneMutationStateCompacting(self, alloc, compaction);
    errdefer shadow.deinit(alloc);
    const transcript_storage = try alloc.alloc(u8, self.notebook.transcript.capacity);
    @memcpy(transcript_storage[0..self.notebook.transcript.items.len], self.notebook.transcript.items);
    shadow.notebook.transcript = .fromOwnedSlice(transcript_storage);
    shadow.notebook.transcript.items.len = self.notebook.transcript.items.len;
    return shadow;
}

fn cloneMutationState(self: anytype, alloc: Allocator) !@TypeOf(self.*) {
    return cloneMutationStateCompacting(self, alloc, null);
}

fn cloneMutationStateCompacting(self: anytype, alloc: Allocator, compaction: ?*TrimmedCompaction) !@TypeOf(self.*) {
    const Runtime = @TypeOf(self.*);
    var shadow: Runtime = .{ .notebook = .{
        .entries = .empty,
        .folded_command_blocks = .empty,
        .command_output_blocks = .empty,
        .tool_details = .empty,
        .transcript = .empty,
        .next_entry_id = self.notebook.next_entry_id,
        .last_rendered_cols = self.notebook.last_rendered_cols,
        .transcript_cache_origin_untrimmed = self.notebook.transcript_cache_origin_untrimmed,
        .max_transcript_bytes = self.notebook.max_transcript_bytes,
        .command_output_display = self.notebook.command_output_display,
        .replaceable_last_line = self.notebook.replaceable_last_line,
        .replaceable_start = self.notebook.replaceable_start,
    } };
    shadow.adoptTranscriptView(self);
    errdefer shadow.deinit(alloc);
    if (comptime hasNotebookField(Runtime, "command_output_block_cap")) {
        shadow.notebook.command_output_block_cap = self.notebook.command_output_block_cap;
    }
    if (comptime hasNotebookField(Runtime, "command_entries_sync_key")) {
        shadow.notebook.command_entries_sync_key = self.notebook.command_entries_sync_key;
    }
    if (comptime hasNotebookField(Runtime, "command_output_state_clean")) {
        shadow.notebook.command_output_state_clean = self.notebook.command_output_state_clean;
    }
    if (comptime @hasDecl(Runtime, "borrowedFrozenPrefix")) {
        shadow.frozen_prefix_source = self.borrowedFrozenPrefix();
    }
    if (comptime @hasDecl(Runtime, "borrowedDerived")) {
        shadow.derived_source = self.borrowedDerived();
    }
    if (comptime @hasField(Runtime, "shadow_reply_follows")) {
        shadow.shadow_reply_follows = replyFollows(self);
    }

    shadow.notebook.entries = try cloneEntriesCompacting(alloc, self.notebook.entries.items, compaction);
    shadow.notebook.tool_details = try cloneToolDetails(alloc, self.notebook.tool_details);
    shadow.notebook.folded_command_blocks = try cloneFoldedCommandBlocks(
        alloc,
        self.notebook.folded_command_blocks.items,
    );
    shadow.notebook.command_output_blocks = try cloneCommandOutputBlocks(
        alloc,
        self.notebook.command_output_blocks.items,
    );
    if (comptime hasNotebookField(Runtime, "command_output_index")) {
        try shadow.notebook.command_output_index.rebuild(alloc, shadow.notebook.command_output_blocks.items);
    }
    return shadow;
}

fn commitAuthoritativeRecordedMutationState(
    self: anytype,
    shadow: anytype,
    alloc: Allocator,
    reason: []const u8,
    rewrite_mode: TranscriptSourceRewriteMode,
    tail_policy: AssistantTailPolicy,
) !void {
    return commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        shadow,
        alloc,
        reason,
        rewrite_mode,
        null,
        tail_policy,
    );
}

fn commitAuthoritativeRecordedMutationStateFromEntry(
    self: anytype,
    shadow: anytype,
    alloc: Allocator,
    reason: []const u8,
    rewrite_mode: TranscriptSourceRewriteMode,
    dirty_entry_id: ?u32,
    tail_policy: AssistantTailPolicy,
) !void {
    return commitAuthoritativeRecordedMutationStateKeepingSource(
        self,
        shadow,
        alloc,
        reason,
        rewrite_mode,
        dirty_entry_id,
        null,
        tail_policy,
    );
}

/// Commits like `commitAuthoritativeRecordedMutationStateFromEntry`. When
/// `kept` is set and the commit neither trimmed nor rebased the published
/// prefix, the caller receives ownership of the source prepared for the
/// committed entries instead of it being discarded.
fn commitAuthoritativeRecordedMutationStateKeepingSource(
    self: anytype,
    shadow: anytype,
    alloc: Allocator,
    reason: []const u8,
    rewrite_mode: TranscriptSourceRewriteMode,
    dirty_entry_id: ?u32,
    kept: ?*?source_preparation.TranscriptPreparationSource,
    tail_policy: AssistantTailPolicy,
) !void {
    const Runtime = @TypeOf(shadow.*);
    if (comptime @hasField(Runtime, "shadow_reply_follows")) {
        shadow.shadow_reply_follows = tail_policy == .preserve and replyFollows(self);
    }
    if (tail_policy == .preserve and comptime @hasField(Runtime, "assistant_tail")) {
        shadow.assistant_tail = self.assistant_tail;
    }
    defer if (comptime @hasField(Runtime, "assistant_tail")) {
        shadow.assistant_tail = .empty;
    };
    var authoritative_source = try source_preparation.prepareTranscriptSource(
        shadow,
        alloc,
        null,
    );
    var source_kept = false;
    defer if (!source_kept) authoritative_source.deinit(alloc);
    const flow_prefix = committedFlowPrefix(self, authoritative_source.bytes);
    const unchanged_prefix = flow_prefix and entryIdsPreservePrefix(self.notebook.entries.items, shadow.notebook.entries.items);
    const rebased = if (unchanged_prefix)
        false
    else if (flow_prefix and try commitKeepsCommittedEntries(self, shadow, authoritative_source.line_provenance, alloc))
        try rebaseKeepingCommittedRows(self, shadow, alloc, tail_policy)
    else
        try rebaseTranscriptRewrite(self, shadow, alloc, null, tail_policy);
    if (rebased) debug_trace.logf("scroll", "transcript_source_publication_rebased reason={s}", .{reason});
    commitMutationStateWithReconciliationSource(
        self,
        alloc,
        shadow,
        reason,
        if (rebased) .preserve_same_epoch else rewrite_mode,
        authoritative_source.bytes,
        dirty_entry_id,
        tail_policy,
    );
    if (kept) |out| {
        if (!rebased) {
            out.* = authoritative_source;
            source_kept = true;
        }
    }
}

fn commitMutationStateWithReconciliationSource(
    self: anytype,
    alloc: Allocator,
    shadow: anytype,
    reason: []const u8,
    rewrite_mode: TranscriptSourceRewriteMode,
    reconciliation_source: []const u8,
    dirty_entry_id: ?u32,
    tail_policy: AssistantTailPolicy,
) void {
    const Runtime = @TypeOf(shadow.*);
    const previous_entries = self.notebook.entries.items;
    const next_entries = shadow.notebook.entries.items;
    const prefix_divergence = entryPrefixDivergence(previous_entries, next_entries);
    const preserves_entry_prefix = previous_entries.len <= next_entries.len and prefix_divergence == previous_entries.len;
    const requested = if (comptime @hasField(Runtime, "render_requests"))
        shadow.render_requests.hasReason(.transcript)
    else
        shadow.transcript_band_dirty;
    // A shadow commit swaps only the notebook, so the shown tail is dropped
    // only when the commit explicitly owns or closes the reply; unrelated
    // appends and status updates preserve it.
    if (tail_policy == .clear) clearAssistantTail(self, alloc);
    if (comptime hasNotebookField(Runtime, "derived")) {
        self.notebook.derived.takeNotes(&shadow.notebook.derived);
        if (!preserves_entry_prefix) {
            derived.noteAt(&self.notebook, derived.turnStart(next_entries, prefix_divergence -| 1));
        }
    }
    std.mem.swap(@TypeOf(self.notebook.entries), &self.notebook.entries, &shadow.notebook.entries);
    std.mem.swap(@TypeOf(self.notebook.tool_details), &self.notebook.tool_details, &shadow.notebook.tool_details);
    std.mem.swap(
        @TypeOf(self.notebook.folded_command_blocks),
        &self.notebook.folded_command_blocks,
        &shadow.notebook.folded_command_blocks,
    );
    std.mem.swap(
        @TypeOf(self.notebook.command_output_blocks),
        &self.notebook.command_output_blocks,
        &shadow.notebook.command_output_blocks,
    );
    if (comptime hasNotebookField(Runtime, "command_output_index")) {
        std.mem.swap(
            @TypeOf(self.notebook.command_output_index),
            &self.notebook.command_output_index,
            &shadow.notebook.command_output_index,
        );
    }
    if (comptime hasNotebookField(Runtime, "command_output_state_clean")) {
        self.notebook.command_output_state_clean = shadow.notebook.command_output_state_clean;
    }
    std.mem.swap(@TypeOf(self.notebook.transcript), &self.notebook.transcript, &shadow.notebook.transcript);
    self.notebook.next_entry_id = shadow.notebook.next_entry_id;
    self.notebook.last_rendered_cols = shadow.notebook.last_rendered_cols;
    self.notebook.transcript_cache_origin_untrimmed = shadow.notebook.transcript_cache_origin_untrimmed;
    self.notebook.command_output_display = shadow.notebook.command_output_display;
    self.notebook.replaceable_last_line = shadow.notebook.replaceable_last_line;
    self.notebook.replaceable_start = shadow.notebook.replaceable_start;
    if (comptime hasNotebookField(Runtime, "command_entries_sync_key")) {
        self.notebook.command_entries_sync_key = shadow.notebook.command_entries_sync_key;
    }
    self.adoptCommittedTranscriptView(shadow);
    if (requested) {
        if (!preserves_entry_prefix) {
            if (comptime @hasDecl(Runtime, "markTranscriptStructureDirty")) {
                self.markTranscriptStructureDirty();
            } else if (comptime @hasDecl(Runtime, "markTranscriptContentDirty")) {
                self.markTranscriptContentDirty();
            } else {
                requestTranscriptPaint(self);
            }
        } else if (dirty_entry_id) |entry_id| {
            if (comptime @hasDecl(Runtime, "markTranscriptContentDirtyFrom")) {
                self.markTranscriptContentDirtyFrom(entry_id);
            } else {
                requestTranscriptPaint(self);
            }
        } else if (std.mem.eql(u8, reason, "atomic_recorded_command_output_append") and
            comptime @hasDecl(Runtime, "markTranscriptCommandOutputDirty"))
        {
            self.markTranscriptCommandOutputDirty();
        } else {
            requestTranscriptPaint(self);
        }
    }
    reconcileTranscriptAnchorAfterSourceChangeUsingSource(
        self,
        reconciliation_source,
        false,
        reason,
        rewrite_mode,
    );
}

fn entryIdsPreservePrefix(
    previous: []const TranscriptEntry,
    next: []const TranscriptEntry,
) bool {
    return previous.len <= next.len and entryPrefixDivergence(previous, next) == previous.len;
}

fn entryPrefixDivergence(previous: []const TranscriptEntry, next: []const TranscriptEntry) usize {
    const count = @min(previous.len, next.len);
    for (0..count) |index| {
        if (previous[index].id() != next[index].id()) return index;
    }
    return count;
}

test "entry prefix identity rejects retention and lifecycle reposition" {
    const previous = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "one" } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "two" } },
    };
    const appended = previous ++ [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 3, .bytes = "three" } }};
    const retained = [_]TranscriptEntry{previous[1]};
    const repositioned = [_]TranscriptEntry{ previous[1], previous[0] };

    try std.testing.expect(entryIdsPreservePrefix(&previous, &appended));
    try std.testing.expect(!entryIdsPreservePrefix(&previous, &retained));
    try std.testing.expect(!entryIdsPreservePrefix(&previous, &repositioned));
}

/// Entries `cloneEntriesCompacting` copied, in tests.
pub threadlocal var entries_cloned_for_test: usize = 0;

fn cloneEntriesCompacting(
    alloc: Allocator,
    source: []const TranscriptEntry,
    compaction: ?*TrimmedCompaction,
) !std.ArrayList(TranscriptEntry) {
    var result: std.ArrayList(TranscriptEntry) = .empty;
    errdefer {
        for (result.items) |*entry| entry.deinit(alloc);
        result.deinit(alloc);
    }
    try result.ensureTotalCapacity(alloc, if (compaction) |value| keptAfterCompaction(source, value.anchor) else source.len);
    var run_head: ?usize = null;
    for (source) |entry| {
        if (compaction) |value| {
            if (isCompactableTrimmedRow(entry, value.anchor)) {
                if (run_head) |head| {
                    const head_rows = &result.items[head].raw_bytes.trimmed_rows;
                    head_rows.* = @max(head_rows.*, 1) +| @max(entry.raw_bytes.trimmed_rows, 1);
                    if (value.first_dropped == null) value.first_dropped = result.items.len;
                    continue;
                }
                run_head = result.items.len;
            } else run_head = null;
        }
        if (builtin.is_test) entries_cloned_for_test += 1;
        result.appendAssumeCapacity(try cloneEntryForSnapshot(alloc, entry));
    }
    return result;
}

/// The entries `cloneEntriesCompacting` keeps from `source`.
fn keptAfterCompaction(source: []const TranscriptEntry, anchor: ?u32) usize {
    var kept: usize = 0;
    var in_run = false;
    for (source) |entry| {
        const row = isCompactableTrimmedRow(entry, anchor);
        if (!row or !in_run) kept += 1;
        in_run = row;
    }
    return kept;
}

pub fn cloneEntryForSnapshot(alloc: Allocator, entry: TranscriptEntry) !TranscriptEntry {
    return switch (entry) {
        .raw_bytes => |raw| blk: {
            const bytes = try alloc.dupe(u8, raw.bytes);
            errdefer alloc.free(bytes);
            const turn_recap: transcript_blocks.TurnRecap = switch (raw.turn_recap) {
                .uncomputed => .uncomputed,
                .empty => .empty,
                .text => |recap| .{ .text = try alloc.dupe(u8, recap) },
            };
            break :blk .{ .raw_bytes = .{
                .id = raw.id,
                .created_at_ms = raw.created_at_ms,
                .inline_hidden = raw.inline_hidden,
                .bytes = bytes,
                .class = raw.class,
                .lifecycle_pinned = raw.lifecycle_pinned,
                .tail_trimmed = raw.tail_trimmed,
                .trimmed_rows = raw.trimmed_rows,
                .turn_recap = turn_recap,
            } };
        },
        .semantic_notice => |notice| blk: {
            const owned = try types.dupeSemanticNotice(alloc, .{
                .topic = notice.topic,
                .tone = notice.tone,
                .body = notice.body,
                .visibility = notice.visibility,
                .detail = notice.detail,
                .detail_visibility = notice.detail_visibility,
            });
            break :blk .{ .semantic_notice = .{
                .id = notice.id,
                .created_at_ms = notice.created_at_ms,
                .inline_hidden = notice.inline_hidden,
                .topic = owned.topic,
                .tone = owned.tone,
                .body = owned.body,
                .visibility = owned.visibility,
                .detail = owned.detail,
                .detail_visibility = owned.detail_visibility,
                .pending_replacement = notice.pending_replacement,
            } };
        },
        .user_turn => |user| blk: {
            const turn = try types.dupeUserTurn(alloc, user.turn);
            errdefer types.freeUserTurn(alloc, turn);
            const skill_tokens = try dupeSkillTokenSpans(alloc, user.skill_tokens);
            break :blk .{ .user_turn = .{
                .id = user.id,
                .created_at_ms = user.created_at_ms,
                .inline_hidden = user.inline_hidden,
                .turn = turn,
                .skill_tokens = skill_tokens,
            } };
        },
        .assistant_turn => |assistant| blk: {
            var segments: AssistantTurnSegments = .{};
            errdefer segments.deinit(alloc);
            try segments.text.appendSlice(alloc, assistant.segments.text.items);
            break :blk .{ .assistant_turn = .{
                .id = assistant.id,
                .created_at_ms = assistant.created_at_ms,
                .inline_hidden = assistant.inline_hidden,
                .operational = assistant.operational,
                .sealed = assistant.sealed,
                .segments = segments,
            } };
        },
        .assistant_table => |assistant| .{ .assistant_table = .{
            .id = assistant.id,
            .created_at_ms = assistant.created_at_ms,
            .inline_hidden = assistant.inline_hidden,
            .table = try assistant.table.clone(alloc),
        } },
        .assistant_code_block => |assistant| .{ .assistant_code_block = .{
            .id = assistant.id,
            .created_at_ms = assistant.created_at_ms,
            .inline_hidden = assistant.inline_hidden,
            .block = try assistant.block.clone(alloc),
        } },
        .assistant_thematic_rule => |assistant| .{ .assistant_thematic_rule = .{
            .id = assistant.id,
            .created_at_ms = assistant.created_at_ms,
            .inline_hidden = assistant.inline_hidden,
        } },
        .question_answers => |resolved| .{ .question_answers = .{
            .id = resolved.id,
            .created_at_ms = resolved.created_at_ms,
            .inline_hidden = resolved.inline_hidden,
            .answers = try question_resolution.dupeAnswers(alloc, resolved.answers),
        } },
    };
}

fn cloneToolDetails(
    alloc: Allocator,
    source: std.ArrayList(ToolDetailRecord),
) !std.ArrayList(ToolDetailRecord) {
    var result: std.ArrayList(ToolDetailRecord) = .empty;
    errdefer {
        for (result.items) |*detail| detail.deinit(alloc);
        result.deinit(alloc);
    }
    const reserved_slot: usize = @intFromBool(source.capacity > source.items.len);
    try result.ensureTotalCapacityPrecise(alloc, source.items.len + reserved_slot);
    for (source.items) |detail| {
        result.appendAssumeCapacity(try cloneToolDetailForSnapshot(alloc, detail));
    }
    return result;
}

pub fn cloneToolDetailForSnapshot(alloc: Allocator, source: ToolDetailRecord) !ToolDetailRecord {
    const tool_name = try alloc.dupe(u8, source.tool_name);
    errdefer alloc.free(tool_name);
    const arguments_json = if (source.arguments_json) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (arguments_json) |value| alloc.free(value);
    const command_display = if (source.command_display) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (command_display) |value| alloc.free(value);
    const command_action_label = if (source.command_action_label) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (command_action_label) |value| alloc.free(value);
    const result = if (source.result) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (result) |value| alloc.free(value);
    const notice = if (source.notice) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (notice) |value| alloc.free(value);
    const result_handle = if (source.result_handle) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (result_handle) |value| alloc.free(value);
    const command_artifact_handle = if (source.command_artifact_handle) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (command_artifact_handle) |value| alloc.free(value);
    const command_output_replay = if (source.command_output_replay) |replay|
        try types.dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (command_output_replay) |replay| {
        types.freeCommandOutputReplay(alloc, replay);
    };
    const lifecycle_id: ?types.ToolLifecycleId = if (source.lifecycle_id) |id| .{
        .turn_id = id.turn_id,
        .step_id = id.step_id,
        .call_id = try alloc.dupe(u8, id.call_id),
    } else null;
    errdefer if (lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    const resolved_path = if (source.resolved_path) |value| try alloc.dupe(u8, value) else null;
    errdefer if (resolved_path) |value| alloc.free(value);
    const mcp_server = if (source.mcp_server) |value| try alloc.dupe(u8, value) else null;
    errdefer if (mcp_server) |value| alloc.free(value);
    const mcp_tool = if (source.mcp_tool) |value| try alloc.dupe(u8, value) else null;
    errdefer if (mcp_tool) |value| alloc.free(value);
    const opened_record = try types.dupeOpenedRecord(alloc, source.opened_record);
    errdefer types.freeOpenedRecord(alloc, opened_record);
    const failure_reason = if (source.failure_reason) |value| try alloc.dupe(u8, value) else null;
    errdefer if (failure_reason) |value| alloc.free(value);
    const command_session_id = if (source.command_session_id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (command_session_id) |value| alloc.free(value);
    const cancelled_summary = if (source.cancelled_summary) |value| try alloc.dupe(u8, value) else null;
    errdefer if (cancelled_summary) |value| alloc.free(value);
    const live_target = if (source.live_target) |value| try alloc.dupe(u8, value) else null;
    errdefer if (live_target) |value| alloc.free(value);

    return .{
        .entry_id = source.entry_id,
        .created_at_ms = source.created_at_ms,
        .tool_name = tool_name,
        .captured_command = source.captured_command,
        .activity_kind = source.activity_kind,
        .arguments_json = arguments_json,
        .command_display = command_display,
        .command_action_label = command_action_label,
        .result = result,
        .notice = notice,
        .result_handle = result_handle,
        .command_artifact_handle = command_artifact_handle,
        .command_output_replay = command_output_replay,
        .command_process_presentation = source.command_process_presentation,
        .outcome = source.outcome,
        .streaming = source.streaming,
        .provider_executed = source.provider_executed,
        .step_order = source.step_order,
        .superseded_by_question_prompt = source.superseded_by_question_prompt,
        .compact_row_shown = source.compact_row_shown,
        .compact_sealed_group = source.compact_sealed_group,
        .fallback_disposition = source.fallback_disposition,
        .origin = source.origin,
        .lifecycle_id = lifecycle_id,
        .presentation_group_id = source.presentation_group_id,
        .command_output_entry_id = source.command_output_entry_id,
        .subagent_report = source.subagent_report,
        .update_source = source.update_source,
        .check_found_command_ended = source.check_found_command_ended,
        .resolved_path = resolved_path,
        .subagent_started = source.subagent_started,
        .opened_record = opened_record,
        .command_placement = source.command_placement,
        .mcp_server = mcp_server,
        .mcp_tool = mcp_tool,
        .failure_reason = failure_reason,
        .command_session_id = command_session_id,
        .cancelled_summary = cancelled_summary,
        .live_target = live_target,
        .stopped_question = source.stopped_question,
        .toolbox_entry = source.toolbox_entry,
        .invalid_field_count = source.invalid_field_count,
    };
}

test "a snapshot copy of a tool detail keeps its subagent report mark and update source" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |marked| {
        for (std.meta.tags(types.UpdateSource)) |update_source| {
            const expected: types.UpdateSource = if (marked) update_source else .subagent;
            var copy = try cloneToolDetailForSnapshot(alloc, .{
                .entry_id = 3,
                .tool_name = @constCast("subagent"),
                .activity_kind = .subagent,
                .arguments_json = @constCast("{}"),
                .subagent_report = marked,
                .update_source = expected,
            });
            defer copy.deinit(alloc);
            try std.testing.expectEqual(marked, copy.subagent_report);
            try std.testing.expectEqual(expected, copy.update_source);
        }
    }
}

test "a snapshot copy of a shell check keeps whether it found its command ended" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |ended| {
        var copy = try cloneToolDetailForSnapshot(alloc, .{
            .entry_id = 4,
            .tool_name = @constCast("shell"),
            .activity_kind = .command,
            .arguments_json = @constCast("{\"action\":\"interact\",\"session_id\":\"shell-1\"}"),
            .outcome = .completed,
            .check_found_command_ended = ended,
            .command_placement = if (ended) .remote else null,
        });
        defer copy.deinit(alloc);
        try std.testing.expectEqual(ended, copy.check_found_command_ended);
        try std.testing.expectEqual(if (ended) @as(?types.CommandPlacement, .remote) else null, copy.command_placement);
    }
}

test "a snapshot copy of an edit keeps the file core says it changed" {
    const alloc = std.testing.allocator;
    var changed = "tsec/selfhost/checker.tse".*;
    var copy = try cloneToolDetailForSnapshot(alloc, .{
        .entry_id = 5,
        .tool_name = @constCast("edit_file"),
        .activity_kind = .edit,
        .arguments_json = @constCast("{\"path\":\"./tsec/selfhost/checker.tse\"}"),
        .outcome = .completed,
        .resolved_path = &changed,
    });
    defer copy.deinit(alloc);
    try std.testing.expectEqualStrings("tsec/selfhost/checker.tse", copy.resolved_path.?);
    try std.testing.expect(copy.resolved_path.?.ptr != &changed);
}

test "a snapshot copy of an MCP call keeps the server and tool core named" {
    const alloc = std.testing.allocator;
    var copy = try cloneToolDetailForSnapshot(alloc, .{
        .entry_id = 5,
        .tool_name = @constCast("toolbox"),
        .activity_kind = .mcp,
        .arguments_json = @constCast("{\"run\":\"mcp_my_srv_echo\"}"),
        .mcp_server = @constCast("my_srv"),
        .mcp_tool = @constCast("echo"),
    });
    defer copy.deinit(alloc);
    try std.testing.expectEqualStrings("my_srv", copy.mcp_server.?);
    try std.testing.expectEqualStrings("echo", copy.mcp_tool.?);
    var unnamed = try cloneToolDetailForSnapshot(alloc, .{ .entry_id = 6, .tool_name = @constCast("read_file") });
    defer unnamed.deinit(alloc);
    try std.testing.expect(unnamed.mcp_server == null and unnamed.mcp_tool == null);
}

test "a snapshot copy of a tool detail keeps its subagent start mark" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |started| {
        var copy = try cloneToolDetailForSnapshot(alloc, .{
            .entry_id = 4,
            .tool_name = @constCast("subagent"),
            .activity_kind = .subagent,
            .arguments_json = @constCast("{\"action\":\"message\",\"agent\":\"scout\",\"message\":\"map it\"}"),
            .subagent_started = started,
        });
        defer copy.deinit(alloc);
        try std.testing.expectEqual(started, copy.subagent_started);
    }
}

test "a snapshot copy of a tool detail keeps what a reopened record's saved call did (D105)" {
    const alloc = std.testing.allocator;
    var copy = try cloneToolDetailForSnapshot(alloc, .{
        .entry_id = 4,
        .tool_name = @constCast("read_tool_result"),
        .activity_kind = .read,
        .arguments_json = @constCast("{\"handle\":\"T51\"}"),
        .opened_record = .{ .kind = .search, .target = "ws.ping" },
    });
    defer copy.deinit(alloc);
    try std.testing.expectEqual(types.OpenedRecord.Kind.search, copy.opened_record.?.kind);
    try std.testing.expectEqualStrings("ws.ping", copy.opened_record.?.target);
}

test "a snapshot copy of a reopened record's detail leaks nothing when a later copy fails (D105)" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, cloneReopenedDetailForSnapshot, .{});
}

/// Copies a reopened record's detail that also holds the names a trimmed
/// result keeps, so the copies after the saved call's name can each fail.
fn cloneReopenedDetailForSnapshot(alloc: Allocator) !void {
    var copy = try cloneToolDetailForSnapshot(alloc, .{
        .entry_id = 4,
        .tool_name = @constCast("read_tool_result"),
        .activity_kind = .read,
        .arguments_json = @constCast("{\"handle\":\"T51\"}"),
        .opened_record = .{ .kind = .read, .target = "src/client.rs" },
        .failure_reason = @constCast("record not found"),
        .command_session_id = @constCast("session-7"),
    });
    copy.deinit(alloc);
}

fn cloneCommandLines(
    alloc: Allocator,
    source: []const command_output_runtime.CommandOutputLine,
) !std.ArrayList(command_output_runtime.CommandOutputLine) {
    var result: std.ArrayList(command_output_runtime.CommandOutputLine) = .empty;
    errdefer {
        for (result.items) |line| alloc.free(line.text);
        result.deinit(alloc);
    }
    try result.ensureTotalCapacity(alloc, source.len);
    for (source) |line| {
        result.appendAssumeCapacity(.{
            .stream = line.stream,
            .text = try alloc.dupe(u8, line.text),
            .record_ordinal = line.record_ordinal,
            .entry_id = line.entry_id,
            .terminated = line.terminated,
            .visible = line.visible,
        });
    }
    return result;
}

fn cloneFoldedCommandBlocks(
    alloc: Allocator,
    source: []const command_output_runtime.FoldedCommandBlock,
) !std.ArrayList(command_output_runtime.FoldedCommandBlock) {
    var result: std.ArrayList(command_output_runtime.FoldedCommandBlock) = .empty;
    errdefer {
        for (result.items) |*block| block.deinit(alloc);
        result.deinit(alloc);
    }
    try result.ensureTotalCapacity(alloc, source.len);
    for (source) |block| {
        result.appendAssumeCapacity(.{
            .summary_transcript_index = block.summary_transcript_index,
            .summary_entry_id = block.summary_entry_id,
            .lines = try cloneCommandLines(alloc, block.lines.items),
        });
    }
    return result;
}

fn cloneCommandOutputBlocks(
    alloc: Allocator,
    source: []const command_output_runtime.CommandOutputBlock,
) !std.ArrayList(command_output_runtime.CommandOutputBlock) {
    var result: std.ArrayList(command_output_runtime.CommandOutputBlock) = .empty;
    errdefer {
        for (result.items) |*block| block.deinit(alloc);
        result.deinit(alloc);
    }
    try result.ensureTotalCapacity(alloc, source.len);
    for (source) |block| {
        const lifecycle_id: ?types.ToolLifecycleId = if (block.lifecycle_id) |id| .{
            .turn_id = id.turn_id,
            .step_id = id.step_id,
            .call_id = try alloc.dupe(u8, id.call_id),
        } else null;
        errdefer if (lifecycle_id) |id| alloc.free(@constCast(id.call_id));
        var live_entry_ids: std.ArrayList(u32) = .empty;
        errdefer live_entry_ids.deinit(alloc);
        try live_entry_ids.appendSlice(alloc, block.live_entry_ids.items);
        var source_entry_ids: std.ArrayList(u32) = .empty;
        errdefer source_entry_ids.deinit(alloc);
        try source_entry_ids.appendSlice(alloc, block.source_entry_ids.items);
        var pruned_ranges: std.ArrayList(command_output_runtime.CommandOutputPrunedRange) = .empty;
        errdefer pruned_ranges.deinit(alloc);
        try pruned_ranges.appendSlice(alloc, block.pruned_ranges.items);
        result.appendAssumeCapacity(.{
            .entry_id = block.entry_id,
            .lifecycle_id = lifecycle_id,
            .total_lines = block.total_lines,
            .retained_text_bytes = block.retained_text_bytes,
            .lines = try cloneCommandLines(alloc, block.lines.items),
            .decoders = block.decoders,
            .open_line_indices = block.open_line_indices,
            .overflow_open_records = block.overflow_open_records,
            .overflow_record_visible = block.overflow_record_visible,
            .retention_overflow = block.retention_overflow,
            .tail_trimmed = block.tail_trimmed,
            .overflow_line_index = block.overflow_line_index,
            .pruned_ranges = pruned_ranges,
            .live_entry_ids = live_entry_ids,
            .source_entry_ids = source_entry_ids,
            .entries_stale = block.entries_stale,
            .override_relevance = block.override_relevance,
            .entry_id_order = block.entry_id_order,
        });
    }
    return result;
}

fn traceUnknownRawEntry(entry_id: u32, bytes_len: usize, source: []const u8) void {
    debug_trace.logf(
        "transcript.raw_class",
        "unknown_raw entry_id={d} bytes={d} source={s}",
        .{ entry_id, bytes_len, source },
    );
}

pub fn appendRawBytesEntry(self: anytype, alloc: Allocator, bytes: []const u8) !u32 {
    const entry_id = try appendRawBytesEntryClassified(self, alloc, bytes, .unknown_raw);
    traceUnknownRawEntry(entry_id, bytes.len, "appendRawBytesEntry");
    return entry_id;
}

pub const OperationalMark = union(enum) {
    /// The trailing reply with this id is marked now.
    marked: u32,
    /// It was marked already.
    unchanged,
    /// The last entry is not a reply.
    no_trailing_text,
};

/// Marks the trailing reply as a line fx wrote between steps.
pub fn markTrailingTextOperational(self: anytype) OperationalMark {
    const count = self.notebook.entries.items.len;
    if (count == 0) return .no_trailing_text;
    const turn = switch (self.notebook.entries.items[count - 1]) {
        .assistant_turn => |*turn| turn,
        else => return .no_trailing_text,
    };
    if (turn.operational) return .unchanged;
    // An operational reply ends the tool group before it.
    derived.noteMoved(&self.notebook, count - 1);
    turn.operational = true;
    return .{ .marked = turn.id };
}

/// Hides the entry with `entry_id` from the inline transcript. Returns
/// whether the notebook holds it.
/// Drops the first `len` bytes of assistant entry `entry_id`'s text, which
/// rows the terminal already holds show. Returns false, changing nothing,
/// when no assistant entry has that id.
pub fn dropAssistantTextStart(self: anytype, entry_id: u32, len: usize) bool {
    var index = self.notebook.entries.items.len;
    while (index > 0) {
        index -= 1;
        if (self.notebook.entries.items[index].id() != entry_id) continue;
        switch (self.notebook.entries.items[index]) {
            .assistant_turn => |*turn| {
                const text = &turn.segments.text;
                text.replaceRangeAssumeCapacity(0, @min(len, text.items.len), &.{});
                derived.noteMoved(&self.notebook, index);
                return true;
            },
            else => return false,
        }
    }
    return false;
}

pub fn hideEntryInline(self: anytype, entry_id: u32) bool {
    var index = self.notebook.entries.items.len;
    while (index > 0) {
        index -= 1;
        if (self.notebook.entries.items[index].id() != entry_id) continue;
        // A hidden entry no longer ends the tool group before it.
        derived.noteMoved(&self.notebook, index);
        self.notebook.entries.items[index].hideInline();
        return true;
    }
    return false;
}

/// Notes a raw entry about to show `bytes` as `class`, unless it shows them
/// already (`derived/derived.zig`).
fn noteRawChange(notebook: anytype, index: usize, bytes: []const u8, class: RawEntryClass) void {
    const raw = notebook.entries.items[index].raw_bytes;
    if (raw.class != class) return derived.noteMoved(notebook, index);
    if (std.mem.eql(u8, raw.bytes, bytes)) return;
    // A command output entry's bytes change no action (`derived/floors.zig`).
    if (class == .command_output) return derived.noteRowsAt(notebook, index);
    derived.noteAt(notebook, index);
}

/// Notes a raw entry of `class` about to go in at `index`.
fn noteInsert(notebook: anytype, index: usize, class: RawEntryClass) void {
    if (index == notebook.entries.items.len) return derived.noteAppend(notebook, class);
    // A turn's end that goes in before the end can reach back over earlier
    // turns; such an insert is rare.
    const ends_turn = class == .turn_summary or class == .turn_cancellation;
    derived.noteMoved(notebook, if (ends_turn) 0 else index);
}

/// Appends `entry`, which its caller built and hands over, to the notebook a
/// resumed transcript builds before it installs it.
pub fn appendBuiltEntry(self: anytype, alloc: Allocator, entry: TranscriptEntry) !void {
    try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    derived.noteAppend(&self.notebook, derived.rawClass(entry));
    self.notebook.entries.appendAssumeCapacity(entry);
}

/// Gives `target` the entries, tool details, and command output blocks of
/// `built`, a resumed transcript's notebook, and `built` the target's, which
/// it frees with itself.
pub fn swapNotebookLists(target: anytype, built: anytype) void {
    derived.noteAt(&target.notebook, 0);
    std.mem.swap(@TypeOf(target.notebook.entries), &target.notebook.entries, &built.notebook.entries);
    std.mem.swap(@TypeOf(target.notebook.tool_details), &target.notebook.tool_details, &built.notebook.tool_details);
    std.mem.swap(@TypeOf(target.notebook.command_output_blocks), &target.notebook.command_output_blocks, &built.notebook.command_output_blocks);
    if (comptime hasNotebookField(@TypeOf(target.*), "command_output_index") and
        hasNotebookField(@TypeOf(built.*), "command_output_index"))
    {
        std.mem.swap(
            @TypeOf(target.notebook.command_output_index),
            &target.notebook.command_output_index,
            &built.notebook.command_output_index,
        );
    } else if (comptime hasNotebookField(@TypeOf(target.*), "command_output_index")) {
        target.notebook.command_output_index.valid = false;
    } else if (comptime hasNotebookField(@TypeOf(built.*), "command_output_index")) {
        built.notebook.command_output_index.valid = false;
    }
    if (comptime hasNotebookField(@TypeOf(target.*), "command_output_state_clean") and
        hasNotebookField(@TypeOf(built.*), "command_output_state_clean"))
    {
        std.mem.swap(
            bool,
            &target.notebook.command_output_state_clean,
            &built.notebook.command_output_state_clean,
        );
    } else if (comptime hasNotebookField(@TypeOf(target.*), "command_output_state_clean")) {
        target.notebook.command_output_state_clean = false;
    } else if (comptime hasNotebookField(@TypeOf(built.*), "command_output_state_clean")) {
        built.notebook.command_output_state_clean = false;
    }
    if (comptime hasNotebookField(@TypeOf(target.*), "command_entries_sync_key")) {
        target.notebook.command_entries_sync_key = built.notebook.command_entries_sync_key;
    }
}

pub fn appendRawBytesEntryClassified(
    self: anytype,
    alloc: Allocator,
    bytes: []const u8,
    class: RawEntryClass,
) !u32 {
    return appendRawBytesEntryClassifiedAt(
        self,
        alloc,
        bytes,
        class,
        io_mod.milliTimestamp(),
    );
}

pub fn appendRawBytesEntryClassifiedAt(
    self: anytype,
    alloc: Allocator,
    bytes: []const u8,
    class: RawEntryClass,
    created_at_ms: i64,
) !u32 {
    try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    const entry_id = self.notebook.next_entry_id;
    self.notebook.next_entry_id +%= 1;
    if (rawEntryClassClearsAssistantTail(class)) clearAssistantTail(self, alloc);
    derived.noteAppend(&self.notebook, class);
    self.notebook.entries.appendAssumeCapacity(.{ .raw_bytes = .{ .id = entry_id, .created_at_ms = created_at_ms, .bytes = bytes, .class = class } });
    replaceable_line.end(&self.notebook);
    return entry_id;
}

pub fn insertRawBytesEntryClassifiedAfter(
    self: anytype,
    alloc: Allocator,
    after_entry_id: u32,
    bytes: []const u8,
    class: RawEntryClass,
) !?u32 {
    const anchor_index = rawEntryIndex(self, after_entry_id) orelse return null;
    try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    const entry_id = self.notebook.next_entry_id;
    self.notebook.next_entry_id +%= 1;
    const entry: TranscriptEntry = .{
        .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .bytes = bytes,
            .class = class,
        },
    };
    if (rawEntryClassClearsAssistantTail(class)) clearAssistantTail(self, alloc);
    const at_tail = anchor_index + 1 == self.notebook.entries.items.len;
    noteInsert(&self.notebook, anchor_index + 1, class);
    self.notebook.entries.insertAssumeCapacity(anchor_index + 1, entry);
    if (at_tail) replaceable_line.end(&self.notebook);
    return entry_id;
}

pub fn insertRawBytesEntryClassifiedAt(
    self: anytype,
    alloc: Allocator,
    index: usize,
    bytes: []const u8,
    class: RawEntryClass,
) !u32 {
    try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    const entry_id = self.notebook.next_entry_id;
    const entry: TranscriptEntry = .{
        .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .bytes = bytes,
            .class = class,
        },
    };
    if (rawEntryClassClearsAssistantTail(class)) clearAssistantTail(self, alloc);
    const at_tail = index >= self.notebook.entries.items.len;
    noteInsert(&self.notebook, @min(index, self.notebook.entries.items.len), class);
    self.notebook.entries.insertAssumeCapacity(@min(index, self.notebook.entries.items.len), entry);
    if (at_tail) replaceable_line.end(&self.notebook);
    self.notebook.next_entry_id +%= 1;
    return entry_id;
}

pub fn trimTrailingBlankLines(self: anytype) void {
    while (self.notebook.transcript.items.len >= 2 and
        self.notebook.transcript.items[self.notebook.transcript.items.len - 1] == '\n' and
        self.notebook.transcript.items[self.notebook.transcript.items.len - 2] == '\n')
    {
        self.notebook.transcript.items.len -= 1;
        self.notebook.transcript_cache_origin_untrimmed = false;
    }
}

pub fn appendRawTranscriptEntry(self: anytype, alloc: Allocator, text: []const u8) !u32 {
    const entry_id = try appendRawTranscriptEntryClassified(self, alloc, text, .unknown_raw);
    traceUnknownRawEntry(entry_id, text.len, "appendRawTranscriptEntry");
    return entry_id;
}

pub fn appendRawTranscriptEntryClassified(
    self: anytype,
    alloc: Allocator,
    text: []const u8,
    class: RawEntryClass,
) !u32 {
    std.debug.assert(text.len > 0);
    const dup = try alloc.dupe(u8, text);
    var entry_owns_dup = false;
    errdefer if (!entry_owns_dup) alloc.free(dup);
    // The steps that can fail come first: the entry's room, then the
    // transcript's write, which reserves its own room before it changes.
    try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    _ = try appendCappedWithinCapacity(
        &self.notebook.transcript,
        alloc,
        text,
        self.notebook.max_transcript_bytes,
        &self.notebook.replaceable_last_line,
        &self.notebook.replaceable_start,
    );
    self.notebook.transcript_cache_origin_untrimmed = false;

    const entry_id = self.notebook.next_entry_id;
    self.notebook.next_entry_id +%= 1;
    if (rawEntryClassClearsAssistantTail(class)) clearAssistantTail(self, alloc);
    derived.noteAppend(&self.notebook, class);
    self.notebook.entries.appendAssumeCapacity(.{ .raw_bytes = .{ .id = entry_id, .created_at_ms = io_mod.milliTimestamp(), .bytes = dup, .class = class } });
    entry_owns_dup = true;
    replaceable_line.end(&self.notebook);
    _ = self.advanceCursor(text);
    requestTranscriptPaintFrom(self, entry_id);
    try pruneOrphanedCommandState(self, alloc);
    return entry_id;
}

pub fn updateRawBytesEntry(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    new_bytes: []const u8,
) !bool {
    var match_idx: ?usize = null;
    for (self.notebook.entries.items, 0..) |entry, i| {
        if (entry == .raw_bytes and entry.raw_bytes.id == entry_id) {
            match_idx = i;
            break;
        }
    }
    const idx = match_idx orelse return false;

    try self.assertCanMutateTranscript();
    // Only the replace's own line, the tail, stays replaceable.
    const keeps_replaceable_line = self.notebook.replaceable_last_line and idx == self.notebook.entries.items.len - 1;
    // The line starts its length before the transcript's end, and the cap
    // keeps no more than its own bytes, so a longer line has no start.
    if (keeps_replaceable_line and new_bytes.len > self.notebook.max_transcript_bytes) return error.ReplaceableLineTooLong;

    const new_dup = try alloc.dupe(u8, new_bytes);
    var committed = false;
    errdefer if (!committed) alloc.free(new_dup);

    // Swap the pointer so renderEntriesToBytes sees the new content.
    // The paired errdefer restores the pointer on any later failure so
    // the entry keeps owning `old_bytes` (still alive until commit).
    const notes = derived.savedNotes(&self.notebook);
    noteRawChange(&self.notebook, idx, new_bytes, self.notebook.entries.items[idx].raw_bytes.class);
    const old_bytes = self.notebook.entries.items[idx].raw_bytes.bytes;
    self.notebook.entries.items[idx].raw_bytes.bytes = new_dup;
    errdefer if (!committed) {
        self.notebook.entries.items[idx].raw_bytes.bytes = old_bytes;
        derived.restoreNotes(&self.notebook, notes);
    };

    const new_buffer = try renderPlainEntries(
        self,
        alloc,
        self.transcriptWrapCols(),
    );
    defer alloc.free(new_buffer);

    try ensurePaintReservation(self, alloc);
    try rebuildTranscriptFromRendered(self, alloc, new_buffer, "updateRawBytesEntry");

    // Commit: entry now owns new_dup; old_bytes is unreferenced.
    alloc.free(old_bytes);
    committed = true;

    if (keeps_replaceable_line and new_bytes.len <= self.notebook.transcript.items.len) {
        self.notebook.replaceable_start = self.notebook.transcript.items.len - new_bytes.len;
        self.notebook.replaceable_last_line = true;
    } else {
        replaceable_line.end(&self.notebook);
    }
    try pruneOrphanedCommandState(self, alloc);
    self.recomputeCursorFromTranscript();
    requestTranscriptPaint(self);
    reconcileTranscriptAnchorAfterSourceChange(
        self,
        true,
        "raw_entry_replacement",
        .strict,
    );
    return true;
}

pub fn setRawEntryClass(self: anytype, entry_id: u32, class: RawEntryClass) bool {
    for (self.notebook.entries.items, 0..) |*entry, index| {
        if (entry.* == .raw_bytes and entry.raw_bytes.id == entry_id) {
            const old_class = entry.raw_bytes.class;
            if (old_class != class) {
                derived.noteMoved(&self.notebook, index);
                entry.raw_bytes.class = class;
                command_output_runtime.noteEntryClassChange(self, entry_id, old_class, class);
            } else {
                entry.raw_bytes.class = class;
            }
            return true;
        }
    }
    return false;
}

pub fn rawEntryClass(self: anytype, entry_id: u32) ?RawEntryClass {
    for (self.notebook.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.id == entry_id) return entry.raw_bytes.class;
    }
    return null;
}

pub fn writeUserPromptCard(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    user: types.UserTurn,
    has_prior_turns: bool,
    skill_tokens: []const SkillTokenSpan,
) !u32 {
    try self.assertCanMutateTranscript();
    if (user.author == .peer) return error.InvalidPeerPromptCard;

    var shadow = try cloneRecordedMutationState(self, alloc);
    defer shadow.deinit(alloc);

    if (!has_prior_turns and shadow.cursor_col != 1) {
        _ = try appendRawTranscriptEntryClassified(
            &shadow,
            alloc,
            "\n",
            .unknown_raw,
        );
    }

    const card = try user_message_card.buildUserPromptCardWithSkillTokensForTerminalPresentation(
        alloc,
        user.text,
        user.images,
        shadow.layout.cols,
        skill_tokens,
    );
    defer alloc.free(card);
    try shadow.writeTranscriptBytes(alloc, metrics, card, true);

    const user_copy = try types.dupeUserTurn(alloc, user);
    const admission = try appendUserTurnOwnedWithSkillTokensAndRetention(
        &shadow,
        alloc,
        user_copy,
        skill_tokens,
    );

    const Runtime = @TypeOf(self.*);
    const reuses_source = comptime @hasDecl(Runtime, "adoptCommittedTranscriptSource");
    const revision_before: u64 = if (comptime reuses_source) self.notebook.full_transcript_content_revision else 0;
    var committed_source: ?source_preparation.TranscriptPreparationSource = null;
    try commitAuthoritativeRecordedMutationStateKeepingSource(
        self,
        &shadow,
        alloc,
        "atomic_user_prompt_append",
        .preserve_same_epoch,
        if (admission.retention_changed) null else admission.entry_id,
        if (comptime reuses_source) &committed_source else null,
        .clear,
    );
    if (committed_source) |source| {
        if (comptime reuses_source) {
            // The frame that shows the card can reuse this source instead of
            // rendering every entry again.
            self.adoptCommittedTranscriptSource(alloc, source, revision_before);
        } else {
            var unused = source;
            unused.deinit(alloc);
        }
    }
    self.forgetShimmer();
    return admission.entry_id;
}

pub fn appendUserTurnOwned(self: anytype, alloc: Allocator, turn: types.UserTurn) !u32 {
    return appendUserTurnOwnedWithSkillTokens(self, alloc, turn, &.{});
}

pub fn appendUserTurnOwnedWithSkillTokens(
    self: anytype,
    alloc: Allocator,
    turn: types.UserTurn,
    skill_tokens: []const SkillTokenSpan,
) !u32 {
    return (try appendUserTurnOwnedWithSkillTokensAndRetention(
        self,
        alloc,
        turn,
        skill_tokens,
    )).entry_id;
}

const UserTurnAdmission = struct {
    entry_id: u32,
    retention_changed: bool,
};

fn appendUserTurnOwnedWithSkillTokensAndRetention(
    self: anytype,
    alloc: Allocator,
    turn: types.UserTurn,
    skill_tokens: []const SkillTokenSpan,
) !UserTurnAdmission {
    var owned_skill_tokens: []SkillTokenSpan = &.{};
    var handed_off = false;
    errdefer if (!handed_off) {
        types.freeUserTurn(alloc, turn);
        freeSkillTokenSpans(alloc, owned_skill_tokens);
    };
    owned_skill_tokens = try dupeSkillTokenSpans(alloc, skill_tokens);
    try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    const entry_id = self.notebook.next_entry_id;
    self.notebook.next_entry_id +%= 1;
    clearAssistantTail(self, alloc);
    derived.noteAppend(&self.notebook, null);
    self.notebook.entries.appendAssumeCapacity(.{ .user_turn = .{
        .id = entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .turn = turn,
        .skill_tokens = owned_skill_tokens,
    } });
    handed_off = true;
    replaceable_line.end(&self.notebook);
    const retention_changed = try pruneOrphanedCommandStateAndReport(self, alloc);
    return .{
        .entry_id = entry_id,
        .retention_changed = retention_changed,
    };
}

pub fn appendAssistantTurnEntry(self: anytype, alloc: Allocator) !u32 {
    try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    const entry_id = self.notebook.next_entry_id;
    self.notebook.next_entry_id +%= 1;
    clearAssistantTail(self, alloc);
    derived.noteAppend(&self.notebook, null);
    self.notebook.entries.appendAssumeCapacity(.{ .assistant_turn = .{ .id = entry_id, .created_at_ms = io_mod.milliTimestamp(), .segments = .{} } });
    replaceable_line.end(&self.notebook);
    try pruneOrphanedCommandState(self, alloc);
    return entry_id;
}

/// Changes the runtime in place, so a failed allocation can leave the transcript
/// showing an entry the notebook no longer holds. Only `appendAssistantBlockAtomic` calls it.
fn appendAssistantBlockInPlace(
    self: anytype,
    alloc: Allocator,
    entry: TranscriptEntry,
    rebuild_reason: []const u8,
) !u32 {
    const entry_id = entry.id();
    try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    clearAssistantTail(self, alloc);
    const notes = derived.savedNotes(&self.notebook);
    derived.noteAppend(&self.notebook, derived.rawClass(entry));
    const replaceable = replaceable_line.save(&self.notebook);
    self.notebook.entries.appendAssumeCapacity(entry);
    replaceable_line.end(&self.notebook);
    errdefer {
        _ = self.notebook.entries.pop();
        replaceable_line.restore(&self.notebook, replaceable);
        derived.restoreNotes(&self.notebook, notes);
    }

    try rebuildTranscriptForEntries(self, alloc, rebuild_reason);
    requestTranscriptPaint(self);
    self.notebook.next_entry_id +%= 1;
    return entry_id;
}

/// With a `transcript_commit_state`, appends on a copy and commits only when every step succeeds,
/// so a failed allocation leaves the transcript and its entries as they were. The caller keeps the payload on error.
fn appendAssistantBlockAtomic(
    self: anytype,
    alloc: Allocator,
    entry: TranscriptEntry,
    commit_reason: []const u8,
    rebuild_reason: []const u8,
) !u32 {
    if (comptime @hasField(@TypeOf(self.*), "transcript_commit_state")) {
        var shadow = try cloneRecordedMutationState(self, alloc);
        defer shadow.deinit(alloc);
        const id = try appendAssistantBlockInPlace(&shadow, alloc, entry, rebuild_reason);
        errdefer {
            // The caller still owns the payload when the commit fails, so the copy must drop the entry before it is freed.
            _ = shadow.notebook.entries.pop();
        }
        try commitAuthoritativeRecordedMutationState(self, &shadow, alloc, commit_reason, .preserve_same_epoch, .clear);
        return id;
    }
    return appendAssistantBlockInPlace(self, alloc, entry, rebuild_reason);
}

/// Takes ownership of `table` only when it returns successfully.
pub fn appendAssistantTableOwned(
    self: anytype,
    alloc: Allocator,
    table: assistant_presentation.TablePayload,
) !u32 {
    const entry: TranscriptEntry = .{ .assistant_table = .{
        .id = self.notebook.next_entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .table = table,
    } };
    return appendAssistantBlockAtomic(self, alloc, entry, "assistant_table_append", "append_assistant_table");
}

/// Takes ownership of `block` only when it returns successfully.
pub fn appendAssistantCodeBlockOwned(
    self: anytype,
    alloc: Allocator,
    block: assistant_presentation.CodeBlockPayload,
) !u32 {
    const entry: TranscriptEntry = .{ .assistant_code_block = .{
        .id = self.notebook.next_entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .block = block,
    } };
    return appendAssistantBlockAtomic(self, alloc, entry, "assistant_code_append", "append_assistant_code_block");
}

pub fn appendAssistantThematicRule(self: anytype, alloc: Allocator) !u32 {
    const entry: TranscriptEntry = .{ .assistant_thematic_rule = .{
        .id = self.notebook.next_entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
    } };
    return appendAssistantBlockAtomic(self, alloc, entry, "assistant_rule_append", "append_assistant_thematic_rule");
}

/// Seals the trailing open `.assistant_turn` (if any) so subsequent streaming
/// appends open a fresh entry.
pub fn sealTrailingAssistantTurn(self: anytype) void {
    const index = shownTailReplyIndex(self) orelse return;
    self.notebook.entries.items[index].assistant_turn.sealed = true;
}

/// Appends a restarted-answer notice as its own sealed `.assistant_turn` block
/// so block-gap policy enforces exactly one blank row before and after it and
/// the next attempt starts in a fresh entry (`discardAssistantAttempt`).
pub fn appendAssistantRestartNotice(
    self: anytype,
    alloc: Allocator,
    text: []const u8,
) !u32 {
    const trimmed = std.mem.trim(u8, text, "\r\n");
    if (trimmed.len == 0) return 0;
    var segments: AssistantTurnSegments = .{};
    errdefer segments.deinit(alloc);
    try segments.text.appendSlice(alloc, trimmed);
    const entry: TranscriptEntry = .{ .assistant_turn = .{
        .id = self.notebook.next_entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .sealed = true,
        .segments = segments,
    } };
    const id = try appendAssistantBlockAtomic(self, alloc, entry, "assistant_restart_notice_append", "append_assistant_restart_notice");
    self.notebook.assistant_attempt_first_entry_id = self.notebook.next_entry_id;
    return id;
}

/// Copies `answers`; the caller keeps its own.
pub fn appendQuestionAnswers(self: anytype, alloc: Allocator, answers: []const types.QuestionAnswer) !u32 {
    const owned = try question_resolution.dupeAnswers(alloc, answers);
    errdefer question_resolution.freeAnswers(alloc, owned);
    const entry: TranscriptEntry = .{ .question_answers = .{
        .id = self.notebook.next_entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .answers = owned,
    } };
    return appendAssistantBlockAtomic(self, alloc, entry, "question_answers_append", "append_question_answers");
}

/// Marks open provisional `ask_user_question` rows as superseded once the
/// interactive question prompt opens on screen, so `● Pending question`
/// clears when the prompt takes over instead of displacing rows above it.
pub fn supersedePendingAskStatuses(self: anytype) void {
    for (self.notebook.tool_details.items) |*detail| {
        if (!detail.streaming or detail.outcome != null or detail.superseded_by_question_prompt) continue;
        if (detail.activity_kind != .ask and !std.mem.eql(u8, detail.tool_name, "ask_user_question")) continue;
        detail.superseded_by_question_prompt = true;
        derived.noteEntryId(&self.notebook, detail.entry_id);
        self.markTranscriptContentDirtyFrom(detail.entry_id);
    }
}

/// The text of the reply with `id`, for its caller to change: it notes the
/// reply as changed (`derived/derived.zig`).
pub fn lookupAssistantSegments(self: anytype, id: u32) ?*AssistantTurnSegments {
    for (self.notebook.entries.items, 0..) |*entry, index| {
        switch (entry.*) {
            .assistant_turn => |*e| if (e.id == id) {
                derived.noteAt(&self.notebook, index);
                return &e.segments;
            },
            else => {},
        }
    }
    return null;
}

/// Adds `text` to the last entry when it is a shown reply, and returns the
/// reply's id; null when the last entry is not one. It notes the reply as
/// changed only after the step that can fail (`derived/derived.zig`).
pub fn appendTailReplyText(self: anytype, alloc: Allocator, text: []const u8) !?u32 {
    const index = shownTailReplyIndex(self) orelse return null;
    const reply = &self.notebook.entries.items[index].assistant_turn;
    try reply.segments.text.ensureUnusedCapacity(alloc, text.len);
    if (text.len > 0) derived.noteAt(&self.notebook, index);
    reply.segments.text.appendSliceAssumeCapacity(text);
    return reply.id;
}

/// The index of the newest visible reply when nothing that renders inline
/// after it has closed the reply. It notes nothing.
fn shownTailReplyIndex(self: anytype) ?usize {
    return source_preparation.trailingAssistantTurnIndex(self.notebook.entries.items);
}

/// Entry id of every tail entry. A committed entry never has it, so a cache
/// keyed by entry id cannot hold a tail block as a committed one.
pub const tail_entry_id: u32 = std.math.maxInt(u32);

fn noteAssistantTailChanged(self: anytype) void {
    if (comptime @hasField(@TypeOf(self.*), "assistant_tail_revision")) {
        self.assistant_tail_revision +%= 1;
    }
}

noinline fn requestAssistantTailPaint(self: anytype) void {
    const Runtime = @TypeOf(self.*);
    if (comptime @hasDecl(Runtime, "markTranscriptTailDirty")) {
        self.markTranscriptTailDirty();
    } else {
        noteAssistantTailChanged(self);
        requestTranscriptPaint(self);
    }
}

/// Replaces the assistant tail with `entries`. Takes ownership of `entries`.
pub fn setAssistantTail(self: anytype, alloc: Allocator, entries: []TranscriptEntry) void {
    const was_shown = self.assistant_tail.items.len > 0;
    freeAssistantTailEntries(self, alloc);
    self.assistant_tail = .fromOwnedSlice(entries);
    if (comptime @hasField(@TypeOf(self.*), "tail_block_previews")) {
        self.tail_block_previews.syncWithTail(alloc, self.assistant_tail.items);
    }
    noteTailShownChange(self, was_shown);
    requestAssistantTailPaint(self);
}

/// Drops the assistant tail at a handoff or turn boundary.
pub fn clearAssistantTail(self: anytype, alloc: Allocator) void {
    if (comptime @hasField(@TypeOf(self.*), "shadow_reply_follows")) self.shadow_reply_follows = false;
    const had_tail = self.assistant_tail.items.len > 0;
    clearTailBlockPreviews(self, alloc);
    if (!had_tail) return;
    freeAssistantTailEntries(self, alloc);
    noteTailShownChange(self, true);
    requestAssistantTailPaint(self);
}

/// A shown tail closes the tool group the entries end with, which then reads
/// as ended (`tool_group_projection.zig` `groupStaysOpen`), so the tail's
/// coming or going notes the last entry, and that group projects again. With
/// no such group, a streamed word rebuilds nothing.
fn noteTailShownChange(self: anytype, was_shown: bool) void {
    if (comptime !@hasField(@TypeOf(self.*), "notebook")) return;
    if (was_shown == (self.assistant_tail.items.len > 0)) return;
    const entries = self.notebook.entries.items;
    if (!tool_group_projection.endsInGroupedCall(entries, self.notebook.tool_details.items)) return;
    derived.noteAt(&self.notebook, entries.len - 1);
}

/// Whether the screen shows the model's reply after the notebook's entries,
/// from the assistant tail, which closes the tool group they end with
/// (`tool_group_projection.zig` `groupStaysOpen`). A mutation shadow carries
/// no tail, so it answers for the tail its commit leaves on screen
/// (`shadow_reply_follows`), as every projection of it must
/// (`tests/tla/incremental_transcript/IncrementalTranscript.tla`
/// ShadowMatchesFull).
pub fn replyFollows(self: anytype) bool {
    const Runtime = @TypeOf(self.*);
    if (comptime @hasField(Runtime, "shadow_reply_follows")) {
        if (self.shadow_reply_follows) return true;
    }
    if (comptime !@hasField(Runtime, "assistant_tail")) return false;
    return self.assistant_tail.items.len > 0;
}

/// Frees the assistant tail and any paused block previews without a paint request.
pub fn freeAssistantTail(self: anytype, alloc: Allocator) void {
    clearTailBlockPreviews(self, alloc);
    freeAssistantTailEntries(self, alloc);
}

fn freeAssistantTailEntries(self: anytype, alloc: Allocator) void {
    if (self.assistant_tail.items.len > 0) noteAssistantTailChanged(self);
    for (self.assistant_tail.items) |*entry| entry.deinit(alloc);
    self.assistant_tail.deinit(alloc);
    self.assistant_tail = .empty;
    if (comptime @hasField(@TypeOf(self.*), "staged_tail_prefix")) {
        self.staged_tail_prefix.active = false;
        self.staged_tail_prefix.capped_traced = false;
    }
}

/// Applies only the staged prefix delta of a skipped incremental tail update,
/// without touching committed entries or requesting a paint yet.
pub fn applyStagedTailPrefixOnly(
    self: anytype,
    alloc: Allocator,
    mode: assistant_presentation.AssistantTailMode,
    prefix_delta: []const u8,
) !void {
    const was_shown = self.assistant_tail.items.len > 0;
    switch (mode) {
        .replace => {
            freeAssistantTail(self, alloc);
            noteTailShownChange(self, was_shown);
            return;
        },
        .staged_start => freeAssistantTail(self, alloc),
        .staged_extend => {},
    }
    if (prefix_delta.len > 0) {
        try appendStagedTailPrefix(self, alloc, prefix_delta);
    }
    noteTailShownChange(self, was_shown);
}

/// Applies an incremental staged-tail update: `.staged_start` clears any prior
/// tail, installs `prefix_delta` as entry 0 when non-empty, and places
/// `open_entries` after it; `.staged_extend` appends `prefix_delta` in-place
/// without copying earlier lines on open-line updates and replaces only the
/// open entries after entry 0. Staged entries stay in `assistant_tail` and
/// never enter `notebook.entries` or scrollback history before accept
/// (`tests/tla/assistant_stream/StagedPreview.tla` `StagedNeverInHistory`).
pub fn applyStagedTailUpdate(
    self: anytype,
    alloc: Allocator,
    mode: assistant_presentation.AssistantTailMode,
    prefix_delta: []const u8,
    open_entries: []TranscriptEntry,
) !void {
    var handed_off = false;
    errdefer if (!handed_off) {
        for (open_entries) |*entry| entry.deinit(alloc);
        alloc.free(open_entries);
    };
    const was_shown = self.assistant_tail.items.len > 0;
    if (mode == .staged_start) freeAssistantTail(self, alloc);
    if (prefix_delta.len > 0) {
        try appendStagedTailPrefix(self, alloc, prefix_delta);
    }
    handed_off = true;
    try replaceOpenAssistantTailEntriesWithPrev(self, alloc, open_entries, was_shown);
}

fn replaceOpenAssistantTailEntriesWithPrev(
    self: anytype,
    alloc: Allocator,
    open_entries: []TranscriptEntry,
    was_shown: bool,
) !void {
    errdefer {
        for (open_entries) |*entry| entry.deinit(alloc);
        alloc.free(open_entries);
    }
    const keep_prefix_count: usize = if (self.staged_tail_prefix.active) 1 else 0;
    try self.assistant_tail.ensureTotalCapacity(alloc, keep_prefix_count + open_entries.len);
    for (self.assistant_tail.items[keep_prefix_count..]) |*old_entry| old_entry.deinit(alloc);
    self.assistant_tail.items.len = keep_prefix_count;
    self.assistant_tail.appendSliceAssumeCapacity(open_entries);
    alloc.free(open_entries);
    self.tail_block_previews.syncWithTail(alloc, self.assistant_tail.items);
    noteTailShownChange(self, was_shown);
    requestAssistantTailPaint(self);
}

fn appendStagedTailPrefix(
    self: anytype,
    alloc: Allocator,
    prefix_delta: []const u8,
) !void {
    if (self.staged_tail_prefix.active) {
        std.debug.assert(self.assistant_tail.items.len > 0 and self.assistant_tail.items[0] == .assistant_turn);
        try self.assistant_tail.items[0].assistant_turn.segments.text.appendSlice(alloc, prefix_delta);
    } else {
        var segments: AssistantTurnSegments = .{};
        errdefer segments.deinit(alloc);
        try segments.text.appendSlice(alloc, prefix_delta);
        try self.assistant_tail.insert(alloc, 0, .{ .assistant_turn = .{
            .id = tail_entry_id,
            .segments = segments,
        } });
        self.staged_tail_prefix.active = true;
    }
    capStagedTailPrefix(self, alloc);
    noteAssistantTailChanged(self);
}

/// Bounds the retained staged prefix to `notebook.max_transcript_bytes`
/// (`RULES.md` A4, RULES D8), far past any terminal viewport so visible lines
/// stay intact while multi-megabyte staged replies stay bounded.
fn capStagedTailPrefix(self: anytype, alloc: Allocator) void {
    const cap = self.notebook.max_transcript_bytes;
    if (cap == 0 or !self.staged_tail_prefix.active) return;
    var text = &self.assistant_tail.items[0].assistant_turn.segments.text;
    if (text.items.len <= cap) return;
    const cut = safePrefixTrimStart(text.items, cap);
    if (cut == 0) return;
    if (!self.staged_tail_prefix.capped_traced) {
        self.staged_tail_prefix.capped_traced = true;
        debug_trace.logf(
            "transcript",
            "staged tail prefix trimmed kind=staged_tail_prefix size={d} cap_bytes={d} reason=max_transcript_bytes",
            .{ cut, cap },
        );
    }
    const kept = text.items.len - cut;
    if (kept > 0) @memmove(text.items[0..kept], text.items[cut..]);
    text.items.len = kept;
    if (text.capacity > cap *| 2) text.shrinkAndFree(alloc, kept);
}

pub fn safePrefixTrimStart(items: []const u8, cap: usize) usize {
    if (items.len <= cap) return 0;
    const excess = items.len - cap;
    if (std.mem.findScalarPos(u8, items, excess - 1, '\n')) |nl| {
        if (nl + 1 < items.len) return nl + 1;
    }
    const line_start = if (std.mem.findScalarLast(u8, items[0 .. excess - 1], '\n')) |prev_nl|
        prev_nl + 1
    else
        0;
    var pos = line_start;
    while (pos < excess) {
        if (items[pos] == 0x1b) {
            const seq_end = display_width.ansiSequenceEnd(items, pos);
            pos = if (seq_end > pos) seq_end else pos + 1;
        } else {
            const unit_len = display_width.displayUnitAt(items, pos).byte_len;
            pos += @max(@as(usize, 1), unit_len);
        }
    }
    return @min(pos, items.len);
}

fn clearTailBlockPreviews(self: anytype, alloc: Allocator) void {
    if (comptime @hasField(@TypeOf(self.*), "tail_block_previews")) {
        self.tail_block_previews.clear(alloc);
        noteAssistantTailChanged(self);
    }
}

/// Freezes the shown tail into committed entries, as it was drawn, when a turn
/// is cancelled. Text joins the trailing assistant turn; other tail entries
/// become entries of their own. The tail is empty afterwards.
pub fn freezeAssistantTail(self: anytype, alloc: Allocator, reason: []const u8) !void {
    if (self.assistant_tail.items.len == 0) return;
    const tail_count = self.assistant_tail.items.len;
    var shadow = try cloneRecordedMutationState(self, alloc);
    defer shadow.deinit(alloc);
    var text_bytes: usize = 0;
    var first_id: u32 = 0;
    for (self.assistant_tail.items, 0..) |tail_entry, index| {
        const id = try appendFrozenTailEntry(&shadow, alloc, tail_entry, &text_bytes);
        if (index == 0) first_id = id;
    }
    try rebuildTranscriptForEntries(&shadow, alloc, "assistant_tail_freeze");
    requestTranscriptPaint(&shadow);
    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "assistant_tail_freeze",
        .preserve_same_epoch,
        first_id,
        .clear,
    );
    std.debug.assert(self.assistant_tail.items.len == 0);
    debug_trace.logf(
        "transcript",
        "assistant tail frozen entries={d} text_bytes={d} reason={s}",
        .{ tail_count, text_bytes, reason },
    );
}

fn appendFrozenTailEntry(
    shadow: anytype,
    alloc: Allocator,
    tail_entry: TranscriptEntry,
    text_bytes: *usize,
) !u32 {
    const text: []const u8 = switch (tail_entry) {
        .assistant_turn => |turn| turn.segments.text.items,
        else => "",
    };
    if (tail_entry == .assistant_turn) {
        if (try appendTailReplyText(shadow, alloc, text)) |reply_id| {
            text_bytes.* += text.len;
            return reply_id;
        }
    }
    var copy = try cloneEntryForSnapshot(alloc, tail_entry);
    errdefer copy.deinit(alloc);
    const id = shadow.notebook.next_entry_id;
    setEntryId(&copy, id);
    try shadow.notebook.entries.ensureUnusedCapacity(alloc, 1);
    derived.noteAppend(&shadow.notebook, derived.rawClass(copy));
    shadow.notebook.entries.appendAssumeCapacity(copy);
    replaceable_line.end(&shadow.notebook);
    shadow.notebook.next_entry_id +%= 1;
    text_bytes.* += text.len;
    return id;
}

fn setEntryId(entry: *TranscriptEntry, id: u32) void {
    switch (entry.*) {
        .assistant_turn => |*turn| turn.id = id,
        .assistant_table => |*table| table.id = id,
        .assistant_code_block => |*block| block.id = id,
        .assistant_thematic_rule => |*rule| rule.id = id,
        else => unreachable,
    }
}

fn rebuildTranscriptForEntries(self: anytype, alloc: Allocator, rebuild_reason: []const u8) !void {
    const rendered = try renderPlainEntries(
        self,
        alloc,
        self.transcriptWrapCols(),
    );
    defer alloc.free(rendered);
    try ensurePaintReservation(self, alloc);
    try rebuildTranscriptFromRendered(self, alloc, rendered, rebuild_reason);
    try pruneOrphanedCommandState(self, alloc);
}

/// Copies `events` into tail entries. Text becomes the same entry kind as
/// committed text, so it continues the trailing assistant turn.
pub fn tailEntriesFromEvents(alloc: Allocator, events: []const assistant_presentation.Event) ![]TranscriptEntry {
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    errdefer {
        for (entries.items) |*entry| entry.deinit(alloc);
        entries.deinit(alloc);
    }
    for (events) |event| switch (event) {
        .text => |text| {
            var segments: AssistantTurnSegments = .{};
            errdefer segments.deinit(alloc);
            try segments.text.appendSlice(alloc, text);
            try entries.append(alloc, .{ .assistant_turn = .{ .id = tail_entry_id, .segments = segments } });
        },
        .table => |table| {
            var owned = try table.clone(alloc);
            errdefer owned.deinit(alloc);
            try entries.append(alloc, .{ .assistant_table = .{ .id = tail_entry_id, .table = owned } });
        },
        .code_block => |block| {
            var owned = try block.clone(alloc);
            errdefer owned.deinit(alloc);
            try entries.append(alloc, .{ .assistant_code_block = .{ .id = tail_entry_id, .block = owned } });
        },
        .thematic_rule => try entries.append(alloc, .{ .assistant_thematic_rule = .{ .id = tail_entry_id } }),
        .attempt_start, .operational_text_shown, .cancelled_held_begin, .cancelled_held_end, .attempt_restart, .assistant_tail, .staged_assistant_tail => {},
    };
    return entries.toOwnedSlice(alloc);
}

const FakeTailShell = struct {
    assistant_tail: std.ArrayList(TranscriptEntry) = .empty,
    transcript_band_dirty: bool = false,
};

test "assistant tail replaces the old entries, requests a paint, and clears" {
    const alloc = std.testing.allocator;
    var shell = FakeTailShell{};
    var events = [_]assistant_presentation.Event{ .{ .text = @constCast("one") }, .thematic_rule };

    setAssistantTail(&shell, alloc, try tailEntriesFromEvents(alloc, &events));
    try std.testing.expectEqual(@as(usize, 2), shell.assistant_tail.items.len);
    try std.testing.expectEqual(tail_entry_id, shell.assistant_tail.items[0].assistant_turn.id);
    try std.testing.expectEqualStrings("one", shell.assistant_tail.items[0].assistant_turn.segments.text.items);
    try std.testing.expect(shell.transcript_band_dirty);

    shell.transcript_band_dirty = false;
    setAssistantTail(&shell, alloc, try tailEntriesFromEvents(alloc, events[0..1]));
    try std.testing.expectEqual(@as(usize, 1), shell.assistant_tail.items.len);
    try std.testing.expect(shell.transcript_band_dirty);

    clearAssistantTail(&shell, alloc);
    try std.testing.expectEqual(@as(usize, 0), shell.assistant_tail.items.len);
    freeAssistantTail(&shell, alloc);
}

test "detached and mutation shadows preserve tail_last_line wrapping policy" {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    const layout: types.Layout = .{
        .cols = 48,
        .rows = 12,
        .content_bottom = 8,
        .divider_top_row = 9,
        .input_row = 10,
        .divider_bottom_row = 11,
        .hint_row = 12,
    };

    for ([_]transcript_blocks.LastLine{ .open, .live, .closed }) |policy| {
        var runtime = Runtime{ .layout = layout, .tail_last_line = policy };
        defer runtime.deinit(alloc);

        var shadow = try cloneRecordedMutationState(&runtime, alloc);
        defer shadow.deinit(alloc);
        try std.testing.expectEqual(policy, shadow.tail_last_line);

        var detached = try cloneDetachedPresentationState(&runtime, alloc);
        defer detached.deinit(alloc);
        try std.testing.expectEqual(policy, detached.tail_last_line);

        var events = [_]assistant_presentation.Event{.{ .text = @constCast("Streaming bold words here") }};
        setAssistantTail(&shadow, alloc, try tailEntriesFromEvents(alloc, &events));
        var prepared = try source_preparation.prepareTranscriptSource(&shadow, alloc, null);
        defer prepared.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, prepared.bytes, "Streaming bold") != null);
        if (policy == .open) {
            try std.testing.expect(std.mem.find(u8, prepared.bytes, "words") == null);
        } else {
            try std.testing.expect(std.mem.find(u8, prepared.bytes, "Streaming bold words here") != null);
        }
    }
}

const AssistantStreamAdmission = struct {
    entry_id: u32,
    opened_new_turn: bool,
};

fn commitAssistantStreamChunkFast(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    text: []const u8,
) !AssistantStreamAdmission {
    // The reply is noted as changed only after the steps that can fail.
    const tail_index = shownTailReplyIndex(self);
    const tail_segments: ?*AssistantTurnSegments = if (tail_index) |index|
        &self.notebook.entries.items[index].assistant_turn.segments
    else
        null;
    const entry_id = if (tail_index) |index|
        self.notebook.entries.items[index].id()
    else
        self.notebook.next_entry_id;

    var pending_segments: AssistantTurnSegments = .{};
    defer pending_segments.deinit(alloc);
    if (tail_segments) |segments| {
        try segments.text.ensureUnusedCapacity(alloc, text.len);
    } else {
        try pending_segments.text.appendSlice(alloc, text);
        try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    }

    const transcript_capacity = @min(
        self.notebook.max_transcript_bytes,
        self.notebook.transcript.items.len +| text.len,
    );
    try self.notebook.transcript.ensureTotalCapacity(alloc, transcript_capacity);
    try self.writeTranscriptBytesFrom(alloc, metrics, text, true, entry_id);

    if (tail_segments) |segments| {
        derived.noteAt(&self.notebook, tail_index.?);
        segments.text.appendSliceAssumeCapacity(text);
    } else {
        derived.noteAppend(&self.notebook, null);
        self.notebook.entries.appendAssumeCapacity(.{ .assistant_turn = .{
            .id = entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .segments = pending_segments,
        } });
        replaceable_line.end(&self.notebook);
        pending_segments = .{};
        self.notebook.next_entry_id +%= 1;
    }

    return .{
        .entry_id = entry_id,
        .opened_new_turn = tail_segments == null,
    };
}

test "a shadow keeps the source reply through late output but not a turn boundary" {
    const alloc = std.testing.allocator;
    var runtime = FloorTestRuntime{ .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
    defer runtime.deinit(alloc);
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("Live reply") }};
    setAssistantTail(&runtime, alloc, try tailEntriesFromEvents(alloc, &events));
    var shadow = try cloneRecordedMutationState(&runtime, alloc);
    defer shadow.deinit(alloc);
    try std.testing.expect(replyFollows(&shadow));
    _ = try appendRawTranscriptEntryClassified(&shadow, alloc, "late\n", .command_output);
    try std.testing.expect(replyFollows(&shadow));
    _ = try appendRawTranscriptEntryClassified(&shadow, alloc, "cancelled\n", .turn_cancellation);
    try std.testing.expect(!replyFollows(&shadow));
    try std.testing.expect(replyFollows(&runtime));
}

test "rewrite publication compatible append and same geometry status retain fast allocation cost" {
    const alloc = testing_allocator.no_resize;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    for ([_]bool{ false, true }) |status_update| {
        var runtime = Runtime{
            .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 },
            .detached_commit_alloc = alloc,
            .committed_frame_layout = .{ .terminal_cols = 80, .terminal_rows = 24 },
        };
        defer runtime.deinit(alloc);
        for (0..64) |_| _ = try runtime.appendRawTranscriptEntryClassified(alloc, "historical row\n", .unknown_raw);
        const status_id = try appendPinnedToolStatusAtomic(&runtime, alloc, "running one\n");
        var control = try cloneRecordedMutationState(&runtime, alloc);
        defer control.deinit(alloc);
        var source = try source_preparation.prepareRetentionSource(&runtime, alloc);
        defer source.deinit(alloc);
        runtime.transcript_commit_state = .{ .stable = .{
            .history_catchup_pending = false,
            .normal_buffer_recovery_pending = false,
            .flow = try alloc.dupe(u8, source.bytes),
            .retention_identity = try source_preparation.RetentionIdentity.capture(&runtime, alloc, &source),
            .visual_offset = 50,
            .history_visual_offset = 50,
            .total_visual_rows = source.transcript_visual_row_offsets[source.transcript_visual_row_offsets.len - 1],
            .selection = .{ .start_line = 50, .top_row = 1, .bottom_row = 20, .partial_skip_rows = 0, .line_count = 20 },
            .cursor_row = 20,
            .cursor_col = 1,
            .occupied_last_row = 20,
            .occupied_last_row_blank = false,
            .layout_id = 0,
        } };
        const flow = runtime.transcript_commit_state.stable.flow.ptr;
        var published_counter = std.testing.FailingAllocator.init(alloc, .{});
        var control_counter = std.testing.FailingAllocator.init(alloc, .{});
        var metrics: Metrics = .{};
        if (status_update) {
            try std.testing.expect(try replacePinnedToolStatusAtomic(&runtime, published_counter.allocator(), status_id, "running two\n"));
            try std.testing.expect(try replacePinnedToolStatusAtomic(&control, control_counter.allocator(), status_id, "running two\n"));
        } else {
            _ = try writeRecordedTranscriptClassifiedAtomic(&runtime, published_counter.allocator(), &metrics, "new row\n", .unknown_raw);
            _ = try writeRecordedTranscriptClassifiedAtomic(&control, control_counter.allocator(), &metrics, "new row\n", .unknown_raw);
        }
        try std.testing.expectEqual(control_counter.allocations, published_counter.allocations);
        try std.testing.expectEqual(control_counter.allocated_bytes, published_counter.allocated_bytes);
        try std.testing.expectEqual(flow, runtime.transcript_commit_state.stable.flow.ptr);
    }
}

test "rewrite publication excludes unpainted raw continuation from committed source" {
    try checkRewritePublicationContinuation(false, false);
}

test "rewrite publication keeps hidden command continuation out of committed source" {
    try checkRewritePublicationContinuation(true, false);
}

test "rewrite publication retirement allocation failures preserve the old receipt" {
    try checkRewritePublicationContinuation(false, true);
}

fn checkRewritePublicationContinuation(command: bool, retire: bool) !void {
    const alloc = testing_allocator.no_resize;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    var runtime = Runtime{
        .layout = .{ .cols = 40, .rows = 12, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 },
        .detached_commit_alloc = alloc,
        .committed_frame_layout = .{ .terminal_cols = 40, .terminal_rows = 12 },
    };
    defer runtime.deinit(alloc);
    var metrics: Metrics = .{};
    if (command) {
        const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "rewrite-command" };
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .reconciles_provisional_call_id = null,
            .tool_name = "run_command",
            .activity_kind = .command,
            .arguments_json = "{\"command\":\"printf committed\"}",
        } });
        // Core names the call right after it starts; until then it has no row.
        _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = "● Running printf committed" } });
        try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, id, .stdout, "COMMITTED_RAW\n", true);
    } else {
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "COMMITTED_RAW", .unknown_raw);
    }
    var before = try source_preparation.prepareRetentionSource(&runtime, alloc);
    defer before.deinit(alloc);
    runtime.transcript_commit_state = .{ .stable = .{
        .history_catchup_pending = false,
        .normal_buffer_recovery_pending = false,
        .flow = try alloc.dupe(u8, before.bytes),
        .retention_identity = try source_preparation.RetentionIdentity.capture(&runtime, alloc, &before),
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = 1,
        .selection = .{ .start_line = 0, .top_row = 1, .bottom_row = 8, .partial_skip_rows = 0, .line_count = 1 },
        .cursor_row = 1,
        .cursor_col = 14,
        .occupied_last_row = 1,
        .occupied_last_row_blank = false,
        .layout_id = 0,
    } };
    var next = try cloneRecordedMutationState(&runtime, alloc);
    defer next.deinit(alloc);
    try std.testing.expect(before.bytes.len > 0 and before.line_provenance.len > 0);
    if (retire) {
        var entry = next.notebook.entries.pop().?;
        entry.deinit(alloc);
        next.notebook.transcript.clearRetainingCapacity();
    } else if (command) {
        const line = &next.notebook.command_output_blocks.items[0].lines.items[0];
        const text = try std.mem.concat(alloc, u8, &.{ line.text, "_UNPAINTED_APPEND" });
        alloc.free(line.text);
        line.text = text;
        next.notebook.command_output_blocks.items[0].retained_text_bytes += "_UNPAINTED_APPEND".len;
        var appended = try source_preparation.prepareRetentionSource(&next, alloc);
        defer appended.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, line.text, "_UNPAINTED_APPEND") != null);
        try std.testing.expect(std.mem.find(u8, appended.bytes, "_UNPAINTED_APPEND") == null);
    } else {
        const replacement = try alloc.dupe(u8, "COMMITTED_RAW_UNPAINTED_APPEND");
        alloc.free(next.notebook.entries.items[0].raw_bytes.bytes);
        next.notebook.entries.items[0].raw_bytes.bytes = replacement;
    }
    const diagnostic = runtime.transcriptCommitDiagnostic();
    const flow_ptr = runtime.transcript_commit_state.stable.flow.ptr;
    const identity_ptr = runtime.transcript_commit_state.stable.retention_identity.lines.ptr;
    var failures: usize = 0;
    while (failures < 1024) : (failures += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = failures });
        _ = rebaseTranscriptRewrite(&runtime, &next, failing.allocator(), null, .preserve) catch |err| {
            if (err != error.OutOfMemory and err != error.WriteFailed) return err;
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqualDeep(diagnostic, runtime.transcriptCommitDiagnostic());
            try std.testing.expectEqual(flow_ptr, runtime.transcript_commit_state.stable.flow.ptr);
            try std.testing.expectEqual(identity_ptr, runtime.transcript_commit_state.stable.retention_identity.lines.ptr);
            try std.testing.expectEqualStrings(before.bytes, runtime.transcript_commit_state.stable.flow);
            continue;
        };
        break;
    }
    try std.testing.expect(failures > 0 and failures < 1024);
    try std.testing.expectEqualStrings(before.bytes, runtime.transcript_commit_state.stable.flow);
    if (retire) {
        try std.testing.expectEqualSlices(u32, &.{1}, runtime.transcript_commit_state.stable.retention_identity.publication_entries);
        var no_allocations = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        for (0..16) |_| try std.testing.expect(!try settleTranscriptPublication(&runtime, no_allocations.allocator(), null));
        try std.testing.expectEqual(@as(usize, 0), no_allocations.allocations);
        const Pending = struct {
            fn check(_: *anyopaque) bool {
                return true;
            }
        };
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&runtime, Pending.check);
        const before_interrupt = runtime.transcriptCommitDiagnostic();
        try std.testing.expectError(error.InputPending, runtime.cachedTranscriptSourceInterruptible(no_allocations.allocator(), &checkpoint));
        try std.testing.expectEqualDeep(before_interrupt, runtime.transcriptCommitDiagnostic());
        try std.testing.expectEqual(@as(usize, 0), no_allocations.allocations);
    }
}

test "a rebase leaves a live group open when the reply that closes it was never painted" {
    // The retained copy does not keep the source's shown-tail count, so it
    // never projects the reply it does not hold or closes the group.
    const alloc = std.testing.allocator;
    var runtime = try liveGroupRuntimeForRebase(alloc);
    defer runtime.deinit(alloc);
    var before = try paintRuntimeForRebase(&runtime, alloc);
    defer before.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, before.bytes, "Running ") != null);

    showRebaseReplyTail(&runtime, alloc);
    try std.testing.expect(try rebaseTranscriptRewrite(&runtime, &runtime, alloc, null, .preserve));
    const flow = runtime.transcript_commit_state.stable.flow;
    try std.testing.expect(std.mem.find(u8, flow, "Running ") != null);
    try std.testing.expect(std.mem.find(u8, flow, "✓") == null);
}

test "a rebase for cancellation drops the shown reply and leaves the retained group open" {
    const alloc = std.testing.allocator;
    var runtime = try liveGroupRuntimeForRebase(alloc);
    defer runtime.deinit(alloc);
    showRebaseReplyTail(&runtime, alloc);
    var before = try paintRuntimeForRebase(&runtime, alloc);
    defer before.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, before.bytes, "Ran ") != null and std.mem.find(u8, before.bytes, "✓") != null);

    var next = try cloneRecordedMutationState(&runtime, alloc);
    defer next.deinit(alloc);
    _ = try appendRawBytesEntryClassified(&next, alloc, try alloc.dupe(u8, "Cancelled"), .turn_cancellation);
    try std.testing.expect(!replyFollows(&next));
    try std.testing.expect(try rebaseTranscriptRewrite(&runtime, &next, alloc, null, .clear));
    const flow = runtime.transcript_commit_state.stable.flow;
    try std.testing.expect(std.mem.find(u8, flow, "Running ") != null);
    try std.testing.expect(std.mem.find(u8, flow, "✓") == null);
}

/// A runtime whose notebook ends with `printf one` as the only call of a
/// live group, with its output.
fn liveGroupRuntimeForRebase(alloc: Allocator) !@import("runtime.zig").TranscriptRuntime {
    var runtime: @import("runtime.zig").TranscriptRuntime = .{
        .layout = .{ .cols = 80, .rows = 12, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 },
        .detached_commit_alloc = alloc,
        .committed_frame_layout = .{ .terminal_cols = 80, .terminal_rows = 12 },
    };
    errdefer runtime.deinit(alloc);
    var metrics: Metrics = .{};
    const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "printf-1" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 1 },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf one\"}",
    } });
    try runtime.setToolCommandMetadata(alloc, id, "printf one", "Ran");
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, id, .stdout, "one\n", true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{ .id = id, .outcome = .{ .kind = .completed, .summary = "Ran printf one" } } });
    return runtime;
}

fn showRebaseReplyTail(runtime: anytype, alloc: Allocator) void {
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("The check passed.\n") }};
    const entries = tailEntriesFromEvents(alloc, &events) catch @panic("test tail");
    setAssistantTail(runtime, alloc, entries);
}

/// Commits what `runtime` shows now as its painted flow and returns that
/// source, which the caller owns.
fn paintRuntimeForRebase(runtime: anytype, alloc: Allocator) !source_preparation.TranscriptPreparationSource {
    var painted = try source_preparation.prepareRetentionSource(runtime, alloc);
    errdefer painted.deinit(alloc);
    const flow = try alloc.dupe(u8, painted.bytes);
    errdefer alloc.free(flow);
    runtime.transcript_commit_state = .{ .stable = .{
        .history_catchup_pending = false,
        .normal_buffer_recovery_pending = false,
        .flow = flow,
        .retention_identity = try source_preparation.RetentionIdentity.capture(runtime, alloc, &painted),
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = 1,
        .selection = .{ .start_line = 0, .top_row = 1, .bottom_row = 8, .partial_skip_rows = 0, .line_count = 1 },
        .cursor_row = 1,
        .cursor_col = 0,
        .occupied_last_row = 1,
        .occupied_last_row_blank = false,
        .layout_id = 0,
    } };
    return painted;
}

pub fn settleTranscriptPublication(self: anytype, alloc: Allocator, checkpoint: ?*build_checkpoint.BuildCheckpoint) !bool {
    try build_checkpoint.poll(checkpoint);
    const identity = self.committedRetentionIdentity() orelse return false;
    if (identity.publication_entries.len == 0 or self.fullTranscriptActive()) return false;
    if (self.transcriptCommitDiagnostic().history_visual_offset < identity.publication_release_floor) return false;
    var before = (try self.prepareCommittedRetentionSourceInterruptible(alloc, checkpoint)) orelse return false;
    defer before.deinit(alloc);
    var released: EntryIdSet = .empty;
    defer released.deinit(alloc);
    for (identity.publication_entries) |id| try released.put(alloc, id, {});
    var owner: ?u32 = null;
    const history = self.transcriptCommitDiagnostic().history_visual_offset;
    for (before.line_provenance, 0..) |line, index| {
        owner = source_preparation.publication_owner(owner, line);
        if (before.transcript_visual_row_offsets[index + 1] <= history) continue;
        if (owner) |id| _ = released.remove(id);
    }
    if (released.count() == 0) return false;
    _ = try rebaseTranscriptRewrite(self, self, alloc, checkpoint, .preserve);
    requestTranscriptPaint(self);
    return true;
}

test "a turn's summary after a question's resolution line is a finalized publication entry" {
    // The resolution line's replaceable state ends before the summary, so the
    // summary never counts as the replace's own line.
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 }, .owned_top_row = 1 };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    _ = try runtime.appendReplaceableTranscriptLineClassified(alloc, &metrics, "Answered: yes\n", .question_resolution);
    const summary_id = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 1200 });
    const summary = runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1];
    try std.testing.expectEqual(summary_id, summary.id());
    const trailing_assistant_id: ?u32 = if (shownTailReplyIndex(&runtime)) |index|
        runtime.notebook.entries.items[index].id()
    else
        null;
    try std.testing.expect(finalizedPublicationEntry(&runtime, summary, replaceableEntryId(&runtime), trailing_assistant_id));
}

fn finalizedPublicationEntry(
    self: anytype,
    entry: TranscriptEntry,
    replaceable_id: ?u32,
    trailing_assistant_id: ?u32,
) bool {
    if (replaceable_id == entry.id()) return false;
    return switch (entry) {
        .raw_bytes => |raw| !raw.inline_hidden and !raw.lifecycle_pinned and switch (raw.class) {
            .tool_status, .command_output, .diff_block, .subagent_status, .welcome => false,
            .turn_summary, .question_resolution, .turn_cancellation, .unknown_raw => true,
        },
        .semantic_notice => |notice| !notice.inline_hidden and !notice.pending_replacement,
        .assistant_turn => |assistant| !assistant.inline_hidden and
            (trailing_assistant_id != entry.id() or !self.notebook.transcript_release.assistant_tail_writable),
        .user_turn => |user| !user.inline_hidden,
        .assistant_table, .assistant_code_block, .assistant_thematic_rule => true,
        .question_answers => |resolved| !resolved.inline_hidden,
    };
}

/// Whether a commit from `self` to `next` only drops entries and appends new
/// ones, keeps the others in order, and keeps every entry that a committed row
/// or a publication entry names, each drawing the text of its committed rows.
/// `next_lines` is the line provenance of the commit's source. The committed
/// rows then show the same entries in the same order, as in a commit that
/// moves no entry (`tests/tla/incremental_transcript/CommitRebase.tla`
/// `AnchorEntriesExist`, `AnchorInOrder`, `KeptRowOwners`, and
/// `DropOnlySkips`).
fn commitKeepsCommittedEntries(
    self: anytype,
    next: anytype,
    next_lines: []const transcript_blocks.LineProvenance,
    alloc: Allocator,
) !bool {
    if (comptime !@hasDecl(@TypeOf(self.*), "committedRetentionIdentity")) return false;
    const identity = self.committedRetentionIdentity() orelse return false;
    const before = self.notebook.entries.items;
    const after = next.notebook.entries.items;
    var kept: usize = 0;
    for (before) |entry| {
        if (kept < after.len and after[kept].id() == entry.id()) kept += 1;
    }
    for (after[kept..]) |entry| {
        if (entry.id() < self.notebook.next_entry_id) return false;
    }
    var index = try command_output_runtime.EntryIndex.init(alloc, after, 0, null);
    defer index.deinit(alloc);
    var before_index = try command_output_runtime.EntryIndex.init(alloc, before, 0, null);
    defer before_index.deinit(alloc);
    // Committed lines less the commit's lines, for each entry that renders
    // whole (`rendersWhole`).
    var whole_lines: std.AutoHashMapUnmanaged(u32, isize) = .empty;
    defer whole_lines.deinit(alloc);
    var extent_cursor: usize = 0;
    var previous: ?u32 = null;
    for (identity.lines) |line| {
        if (line != .entry) continue;
        const id = line.entry.entry_id;
        if (whole_lines.getPtr(id)) |count| count.* += 1;
        if (previous == id) continue;
        previous = id;
        const after_entry = after[index.get(id) orelse return false];
        const before_entry = before[before_index.get(id) orelse return false];
        if (!keepsCommittedText(before_entry, after_entry, identity.text_extents, &extent_cursor)) return false;
        if (rendersWhole(after_entry) and !whole_lines.contains(id)) try whole_lines.put(alloc, id, 1);
    }
    if (whole_lines.count() > 0) {
        for (next_lines) |line| {
            if (line != .entry) continue;
            if (whole_lines.getPtr(line.entry.entry_id)) |count| count.* -= 1;
        }
        var counts = whole_lines.valueIterator();
        while (counts.next()) |count| {
            if (count.* != 0) return false;
        }
    }
    // A text extent of an entry that left names no committed row, since no
    // line does, and the rebase reads an extent only for an entry it finds.
    for (identity.publication_entries) |id| {
        if (index.get(id) == null) return false;
    }
    return true;
}

/// Whether the rebase renders `entry` whole from the commit's entries
/// (`rebaseTranscriptRewriteFor`): a tool status, which replaces its
/// presentation, and a notice. Its committed rows are then kept only while it
/// draws as many lines as they have.
fn rendersWhole(entry: TranscriptEntry) bool {
    return switch (entry) {
        .raw_bytes => |raw| raw.class == .tool_status,
        .semantic_notice => true,
        else => false,
    };
}

/// Whether a shown entry, `before` in the store and `after` in the commit,
/// still draws the text of its committed rows as the rebase reads it
/// (`rebaseTranscriptRewriteFor`). Raw text other than a tool status, and a
/// reply, renders `before` up to its committed extent, so it must still reach
/// it. A notice renders `after`, so it must be as it was. A tool status may
/// change its text in place as long as it draws as many lines, which the
/// caller checks.
fn keepsCommittedText(
    before: TranscriptEntry,
    after: TranscriptEntry,
    extents: []const source_preparation.RetentionIdentity.TextExtent,
    cursor: *usize,
) bool {
    return switch (after) {
        .raw_bytes => |raw| {
            if (raw.class == .tool_status) return true;
            const committed = committedExtent(extents, raw.id, cursor) orelse return false;
            return before == .raw_bytes and before.raw_bytes.bytes.len >= committed;
        },
        .assistant_turn => |reply| {
            const committed = committedExtent(extents, reply.id, cursor) orelse return false;
            return before == .assistant_turn and before.assistant_turn.segments.text.items.len >= committed;
        },
        .semantic_notice => |notice| before == .semantic_notice and sameNotice(before.semantic_notice, notice),
        else => true,
    };
}

/// The committed byte extent of entry `id`. The search starts at `cursor`,
/// where the last one ended, since rows name entries in the extents' order.
fn committedExtent(extents: []const source_preparation.RetentionIdentity.TextExtent, id: u32, cursor: *usize) ?usize {
    for (0..extents.len) |step| {
        const at = (cursor.* + step) % extents.len;
        if (extents[at].entry_id != id) continue;
        cursor.* = at + 1;
        return extents[at].bytes;
    }
    return null;
}

fn sameNotice(a: TranscriptEntry.SemanticNoticeEntry, b: TranscriptEntry.SemanticNoticeEntry) bool {
    return a.inline_hidden == b.inline_hidden and
        a.tone == b.tone and
        a.visibility == b.visibility and
        a.detail_visibility == b.detail_visibility and
        a.pending_replacement == b.pending_replacement and
        std.mem.eql(u8, a.topic, b.topic) and
        std.mem.eql(u8, a.body, b.body) and
        std.mem.eql(u8, a.detail, b.detail);
}

/// A store with a committed identity, for `commitKeepsCommittedEntries`.
const KeepCheckRuntime = struct {
    notebook: struct {
        entries: struct { items: []const TranscriptEntry },
        next_entry_id: u32,
    },
    identity: source_preparation.RetentionIdentity,

    // Public, since `commitKeepsCommittedEntries` looks for it with `@hasDecl`.
    pub fn committedRetentionIdentity(self: *const KeepCheckRuntime) ?source_preparation.RetentionIdentity {
        return self.identity;
    }
};

fn keepsCommittedEntriesForTest(
    identity: source_preparation.RetentionIdentity,
    before: []const TranscriptEntry,
    after: []const TranscriptEntry,
    after_lines: []const transcript_blocks.LineProvenance,
) !bool {
    var self: KeepCheckRuntime = .{ .notebook = .{ .entries = .{ .items = before }, .next_entry_id = 6 }, .identity = identity };
    const next: KeepCheckRuntime = .{ .notebook = .{ .entries = .{ .items = after }, .next_entry_id = 6 }, .identity = identity };
    return commitKeepsCommittedEntries(&self, &next, after_lines, std.testing.allocator);
}

test "a commit that drops a hidden entry keeps the committed rows only while each shown entry keeps its committed text" {
    const alloc = std.testing.allocator;
    var reply: AssistantTurnSegments = .{};
    defer reply.deinit(alloc);
    try reply.text.appendSlice(alloc, "REPLY_TEXT");
    var short_reply: AssistantTurnSegments = .{};
    defer short_reply.deinit(alloc);
    try short_reply.text.appendSlice(alloc, "REPLY");
    const notice: TranscriptEntry.SemanticNoticeEntry = .{ .id = 4, .topic = "Context", .tone = .information, .body = "NOTICE", .visibility = .compact_and_full };
    const status = "● Running make\n";
    const committed = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "EARLY\n" } },
        .{ .raw_bytes = .{ .id = 2, .bytes = status, .class = .tool_status } },
        .{ .assistant_turn = .{ .id = 3, .segments = reply } },
        .{ .semantic_notice = notice },
        .{ .raw_bytes = .{ .id = 5, .bytes = "hidden\n", .class = .command_output, .inline_hidden = true } },
    };
    const early: transcript_blocks.LineProvenance = .{ .entry = .{ .entry_id = 1, .entry_class = .unknown_raw } };
    const status_line: transcript_blocks.LineProvenance = .{ .entry = .{ .entry_id = 2, .entry_class = .tool_status } };
    const reply_line: transcript_blocks.LineProvenance = .{ .entry = .{ .entry_id = 3, .entry_class = .assistant_turn } };
    const notice_line: transcript_blocks.LineProvenance = .{ .entry = .{ .entry_id = 4, .entry_class = .context_notice } };
    const lines = [_]transcript_blocks.LineProvenance{ early, .block_separator, status_line, .block_separator, reply_line, .block_separator, notice_line };
    var extents = [_]source_preparation.RetentionIdentity.TextExtent{
        .{ .entry_id = 1, .bytes = "EARLY\n".len },
        .{ .entry_id = 2, .bytes = status.len },
        .{ .entry_id = 3, .bytes = "REPLY_TEXT".len },
        .{ .entry_id = 5, .bytes = "hidden\n".len },
    };
    const identity: source_preparation.RetentionIdentity = .{ .lines = &lines, .text_extents = &extents };
    try std.testing.expect(try keepsCommittedEntriesForTest(identity, &committed, committed[0..4], &lines));

    // A tool status renders whole: new text on as many lines keeps the
    // committed rows, as a command's end does when its row says it ran. One
    // more line draws a row the committed flow does not have.
    var ran = committed;
    ran[1].raw_bytes.bytes = "● Ran make\n";
    try std.testing.expect(try keepsCommittedEntriesForTest(identity, &ran, ran[0..4], &lines));
    const status_grew = [_]transcript_blocks.LineProvenance{ early, .block_separator, status_line, status_line, .block_separator, reply_line, .block_separator, notice_line };
    try std.testing.expect(!try keepsCommittedEntriesForTest(identity, &committed, committed[0..4], &status_grew));
    const status_gone = [_]transcript_blocks.LineProvenance{ early, .block_separator, reply_line, .block_separator, notice_line };
    try std.testing.expect(!try keepsCommittedEntriesForTest(identity, &committed, committed[0..4], &status_gone));

    // Other text renders up to its committed extent: more is fine, less
    // drops committed rows.
    var longer = committed;
    longer[0].raw_bytes.bytes = "EARLY\nMORE\n";
    try std.testing.expect(try keepsCommittedEntriesForTest(identity, &longer, longer[0..4], &lines));
    var shorter = committed;
    shorter[0].raw_bytes.bytes = "EAR";
    try std.testing.expect(!try keepsCommittedEntriesForTest(identity, &shorter, shorter[0..4], &lines));
    var shorter_reply = committed;
    shorter_reply[2].assistant_turn.segments = short_reply;
    try std.testing.expect(!try keepsCommittedEntriesForTest(identity, &shorter_reply, shorter_reply[0..4], &lines));

    // A notice renders whole from the new entries.
    var changed_notice = committed;
    changed_notice[3].semantic_notice.body = "NOTICE_CHANGED";
    try std.testing.expect(!try keepsCommittedEntriesForTest(identity, &committed, changed_notice[0..4], &lines));
    const notice_grew = lines ++ [_]transcript_blocks.LineProvenance{notice_line};
    try std.testing.expect(!try keepsCommittedEntriesForTest(identity, &committed, committed[0..4], &notice_grew));
}

/// What `rebaseTranscriptRewrite` returns for a commit that keeps the
/// committed flow as a prefix and every committed entry
/// (`commitKeepsCommittedEntries`), without its work: it would map every
/// committed row to itself. Test builds run the rebase and check that.
fn rebaseKeepingCommittedRows(self: anytype, next: anytype, alloc: Allocator, tail_policy: AssistantTailPolicy) !bool {
    if (comptime !@hasDecl(@TypeOf(self.*), "rebaseRetainedTranscript")) return false;
    if (builtin.is_test) {
        rebases_kept_for_test += 1;
        return rebaseTranscriptRewriteFor(self, next, alloc, null, .expect_same_rows, tail_policy);
    }
    if (self.retentionSourceCols() == null) return false;
    const identity = self.committedRetentionIdentity() orelse return false;
    if (identity.lines.len == 0) return false;
    const diagnostic = self.transcriptCommitDiagnostic();
    debug_trace.logf("scroll", "transcript_retention_rebase state={s} history={d}->{d} view={d}->{d} kept=all", .{
        @tagName(diagnostic.state), diagnostic.history_visual_offset, diagnostic.history_visual_offset,
        diagnostic.visual_offset,   diagnostic.visual_offset,
    });
    return true;
}

const RebaseMode = enum { apply, expect_same_rows };

/// Rebases that changed the committed state, and commits that kept every
/// committed row without one, in tests.
pub threadlocal var rebases_applied_for_test: usize = 0;
pub threadlocal var rebases_kept_for_test: usize = 0;

fn rebaseTranscriptRewrite(self: anytype, next: anytype, alloc: Allocator, checkpoint: ?*build_checkpoint.BuildCheckpoint, tail_policy: AssistantTailPolicy) !bool {
    return rebaseTranscriptRewriteFor(self, next, alloc, checkpoint, .apply, tail_policy);
}

fn rebaseTranscriptRewriteFor(
    self: anytype,
    next: anytype,
    alloc: Allocator,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    comptime mode: RebaseMode,
    tail_policy: AssistantTailPolicy,
) !bool {
    try build_checkpoint.poll(checkpoint);
    if (comptime !@hasDecl(@TypeOf(self.*), "rebaseRetainedTranscript")) return false;
    const cols = self.retentionSourceCols() orelse return false;
    const committed_identity = self.committedRetentionIdentity() orelse return false;
    if (committed_identity.lines.len == 0) return false;
    var before = (try self.prepareCommittedRetentionSourceInterruptible(alloc, checkpoint)) orelse return false;
    defer before.deinit(alloc);

    // Project only surviving committed entries. An empty intersection must not
    // fall back to the new mutation's cache and admit unpainted append bytes.
    try build_checkpoint.poll(checkpoint);
    var retained = try cloneMutationState(next, alloc);
    defer retained.deinit(alloc);
    defer if (comptime @hasField(@TypeOf(self.*), "assistant_tail")) {
        retained.assistant_tail = .empty;
    };
    // The retained copy projects the reply only from the tail it borrows
    // below, never from the reply state its clone took from `next`.
    if (comptime @hasField(@TypeOf(self.*), "shadow_reply_follows")) retained.shadow_reply_follows = false;
    retained.layout.cols = cols;
    retained.full_transcript.depth = .inline_mode;
    var previous_ids: EntryIdSet = .empty;
    defer previous_ids.deinit(alloc);
    for (committed_identity.lines) |identity| {
        if (identity == .entry) try previous_ids.put(alloc, identity.entry.entry_id, {});
    }
    if (comptime @hasField(@TypeOf(self.*), "assistant_tail")) {
        if (tail_policy == .preserve and previous_ids.contains(tail_entry_id)) {
            retained.assistant_tail = self.assistant_tail;
        }
    }
    const CommittedText = struct { bytes: usize, index: ?usize = null };
    var committed_texts: std.AutoHashMapUnmanaged(u32, CommittedText) = .empty;
    defer committed_texts.deinit(alloc);
    for (committed_identity.text_extents) |extent| {
        try previous_ids.put(alloc, extent.entry_id, {});
        try committed_texts.put(alloc, extent.entry_id, .{ .bytes = extent.bytes });
    }
    for (self.notebook.entries.items, 0..) |entry, index| {
        if (committed_texts.getPtr(entry.id())) |text| text.index = index;
    }
    // A notice the inline transcript never draws, such as a model call's
    // full-detail line, has no committed lines but is kept anyway. It adds no
    // bytes, and without it this copy's finished turns differ from the live
    // transcript's, so preparing the copy would evict the live frozen prefix
    // and the next frame would render every entry again.
    for (next.notebook.entries.items) |entry| {
        if (entry == .semantic_notice and !transcript_blocks.isEntryVisibleInCompactPresentation(entry)) {
            try previous_ids.put(alloc, entry.id(), {});
        }
    }
    compactEntriesToRetainedSet(&retained, alloc, &previous_ids);
    derived.noteAt(&retained.notebook, 0);
    for (retained.notebook.entries.items) |*entry| {
        try build_checkpoint.consume(checkpoint, entryRetainedBytes(entry.*));
        // Lifecycle status replaces an existing presentation. Other raw entries
        // may have grown since the last frame and must retain its byte extent.
        if (entry.* == .raw_bytes and entry.raw_bytes.class != .tool_status) {
            const committed = committed_texts.get(entry.id()) orelse continue;
            const old_index = committed.index orelse continue;
            const old_bytes = self.notebook.entries.items[old_index].raw_bytes.bytes;
            const bytes = try alloc.dupe(u8, old_bytes[0..@min(committed.bytes, old_bytes.len)]);
            alloc.free(entry.raw_bytes.bytes);
            entry.raw_bytes.bytes = bytes;
        }
        if (entry.* != .assistant_turn) continue;
        const committed = committed_texts.get(entry.id()) orelse continue;
        const old_index = committed.index orelse continue;
        const old = &self.notebook.entries.items[old_index].assistant_turn.segments;
        const bytes = old.text.items[0..@min(committed.bytes, old.text.items.len)];
        try entry.assistant_turn.segments.text.resize(alloc, bytes.len);
        @memcpy(entry.assistant_turn.segments.text.items, bytes);
    }
    var after = try source_preparation.prepareTranscriptSourceInterruptible(&retained, alloc, null, null, null, checkpoint);
    defer after.deinit(alloc);
    try after.ensureLineIndexInterruptible(alloc, checkpoint);
    var next_ids: EntryIdSet = .empty;
    defer next_ids.deinit(alloc);
    try rebuildEntryIdSet(next, alloc, &next_ids);
    var retiring: EntryIdSet = .empty;
    defer retiring.deinit(alloc);
    for (committed_identity.publication_entries) |id| try retiring.put(alloc, id, {});
    const history = self.transcriptCommitDiagnostic().history_visual_offset;
    const publication_limit: ?usize = self.committedPublicationLimit();
    const replaceable_id = replaceableEntryId(next);
    const trailing_assistant_id: ?u32 = if (try source_preparation.trailingAssistantTurnIndexInterruptible(next.notebook.entries.items, checkpoint)) |index|
        next.notebook.entries.items[index].id()
    else
        null;
    for (self.notebook.entries.items) |entry| {
        try build_checkpoint.tick(checkpoint);
        if (!finalizedPublicationEntry(self, entry, replaceable_id, trailing_assistant_id)) continue;
        if (publication_limit) |limit| {
            const start = for (before.line_provenance, 0..) |line, index| {
                if (line == .entry and line.entry.entry_id == entry.id()) break before.hard_line_starts[index];
            } else continue;
            if (start >= limit) continue;
        }
        if (!next_ids.contains(entry.id())) try retiring.put(alloc, entry.id(), {});
    }
    var publication_entries: std.ArrayList(u32) = .empty;
    defer publication_entries.deinit(alloc);
    var publication_owner: ?u32 = null;
    for (before.line_provenance, 0..) |line, index| {
        publication_owner = source_preparation.publication_owner(publication_owner, line);
        if (before.transcript_visual_row_offsets[index + 1] <= history) continue;
        if (publication_owner) |id| {
            if (retiring.remove(id)) try publication_entries.append(alloc, id);
        }
    }
    try source_preparation.preservePublicationEntries(alloc, &before, &after, publication_entries.items, publication_limit, checkpoint);
    var mapping = try source_preparation.RetentionRebase.init(alloc, &before, &after);
    defer mapping.deinit(alloc);
    var retained_identity = try source_preparation.RetentionIdentity.capture(&retained, alloc, &after);
    defer retained_identity.deinit(alloc);
    try build_checkpoint.poll(checkpoint);
    switch (mode) {
        .apply => {
            if (builtin.is_test) rebases_applied_for_test += 1;
            try self.rebaseRetainedTranscript(alloc, mapping, retained_identity);
        },
        .expect_same_rows => try expectRebaseKeepsRows(committed_identity, next.notebook.entries.items, mapping, retained_identity),
    }
    return true;
}

/// Fails unless a rebase by `mapping` leaves the committed flow, every
/// committed row and offset, and the committed identity as they are, for the
/// notebook's `entries`.
fn expectRebaseKeepsRows(
    committed: source_preparation.RetentionIdentity,
    entries: []const TranscriptEntry,
    mapping: source_preparation.RetentionRebase,
    retained: source_preparation.RetentionIdentity,
) !void {
    const before = mapping.before;
    const after = mapping.retained;
    if (!std.mem.eql(u8, before.bytes, after.bytes)) return error.TestRebaseMovesCommittedRows;
    if (!std.mem.eql(u32, before.transcript_visual_row_offsets, after.transcript_visual_row_offsets)) return error.TestRebaseMovesCommittedRows;
    for (0..before.line_provenance.len) |line| {
        if (mapping.line(line) != line) return error.TestRebaseMovesCommittedRows;
    }
    if (committed.lines.len != retained.lines.len) return error.TestRebaseMovesCommittedRows;
    for (committed.lines, retained.lines) |a, b| {
        if (!std.meta.eql(a, b)) return error.TestRebaseMovesCommittedRows;
    }
    // An extent counts only for an entry that a committed row shows: a
    // commit that moves no entry also keeps the extent of a row that
    // shows nothing, and the rebase reads none for an entry it cannot find
    // or for a tool status, which it renders whole.
    for (committed.text_extents) |extent| {
        const shown = for (committed.lines) |line| {
            if (line == .entry and line.entry.entry_id == extent.entry_id) break true;
        } else false;
        if (!shown) continue;
        const entry = for (entries) |entry| {
            if (entry.id() == extent.entry_id) break entry;
        } else return error.TestRebaseMovesCommittedRows;
        if (entry == .raw_bytes and entry.raw_bytes.class == .tool_status) continue;
        const kept = for (retained.text_extents) |other| {
            if (other.entry_id == extent.entry_id) break other.bytes;
        } else return error.TestRebaseMovesCommittedRows;
        if (kept != extent.bytes) return error.TestRebaseMovesCommittedRows;
    }
    if (!std.mem.eql(u32, committed.publication_entries, retained.publication_entries)) return error.TestRebaseMovesCommittedRows;
    if (committed.publication_release_floor != retained.publication_release_floor) return error.TestRebaseMovesCommittedRows;
}

pub fn streamAssistantChunk(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    text: []const u8,
) !u32 {
    if (text.len > 0) try self.assertCanMutateTranscript();

    const prior_entry_count = self.notebook.entries.items.len;
    const prior_tail_kind: []const u8 = if (prior_entry_count == 0)
        "empty"
    else switch (self.notebook.entries.items[prior_entry_count - 1]) {
        .raw_bytes => "raw_bytes",
        .semantic_notice => "semantic_notice",
        .user_turn => "user_turn",
        .assistant_turn => "assistant_turn",
        .assistant_table => "assistant_table",
        .assistant_code_block => "assistant_code_block",
        .assistant_thematic_rule => "assistant_thematic_rule",
        .question_answers => "question_answers",
    };
    const admission = try commitAssistantStreamChunkFast(self, alloc, metrics, text);
    if (text.len > 0) clearAssistantTail(self, alloc);

    if (admission.opened_new_turn) {
        debug_trace.logf(
            "transcript.stream_new_turn",
            "tail={s} text_bytes={d} entries={d}",
            .{ prior_tail_kind, text.len, prior_entry_count },
        );
    }
    return admission.entry_id;
}

pub fn retintEntriesForTheme(
    self: anytype,
    alloc: Allocator,
    from: shared_theme.Theme,
    to: shared_theme.Theme,
) !void {
    var token_buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
    const tokens = theme_retint.tokens(from, to, &token_buf);
    if (tokens.len == 0) return;
    try self.assertCanMutateTranscript();

    var shadow = try cloneMutationState(self, alloc);
    defer shadow.deinit(alloc);

    derived.noteAt(&shadow.notebook, 0);
    for (shadow.notebook.entries.items) |*entry| {
        switch (entry.*) {
            .raw_bytes => |*raw| {
                if (!themeOwnsRawEntry(raw.class)) continue;
                if (try theme_retint.rewrite(alloc, raw.bytes, tokens)) |replacement| {
                    alloc.free(raw.bytes);
                    raw.bytes = replacement;
                }
            },
            .assistant_turn => |*assistant| {
                if (try theme_retint.rewrite(alloc, assistant.segments.text.items, tokens)) |replacement| {
                    assistant.segments.text.deinit(alloc);
                    assistant.segments.text = .fromOwnedSlice(replacement);
                }
            },
            // Cells hold inline code and links drawn in the theme of the
            // moment the table finished.
            .assistant_table => |*assistant| for (assistant.table.rows) |row| {
                for (row.cells) |*cell| {
                    if (try theme_retint.rewrite(alloc, cell.*, tokens)) |replacement| {
                        alloc.free(cell.*);
                        cell.* = replacement;
                    }
                }
            },
            // Drawn from their source when painted, in the active theme.
            .semantic_notice, .user_turn, .assistant_code_block, .assistant_thematic_rule, .question_answers => {},
        }
    }

    try pruneOrphanedCommandState(&shadow, alloc);
    try rebuildTranscriptCacheFromEntries(&shadow, alloc, "theme retint");
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);
    try commitAuthoritativeRecordedMutationState(
        self,
        &shadow,
        alloc,
        "theme retint",
        .preserve_same_epoch,
        .preserve,
    );
}

/// Draws the transcript again from its entries in the active styles, after a
/// change that keeps every entry but changes how entries draw, such as a new
/// terminal background or the `message_background` setting. Committed rows
/// are kept as drawn bytes, so they change only through this rebuild.
pub fn redrawEntriesInActiveStyles(self: anytype, alloc: Allocator) !void {
    try self.assertCanMutateTranscript();
    var shadow = try cloneMutationState(self, alloc);
    defer shadow.deinit(alloc);
    try rebuildTranscriptCacheFromEntries(&shadow, alloc, "styles redraw");
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);
    try commitAuthoritativeRecordedMutationState(
        self,
        &shadow,
        alloc,
        "styles redraw",
        .preserve_same_epoch,
        .preserve,
    );
}

fn themeOwnsRawEntry(class: RawEntryClass) bool {
    return switch (class) {
        .welcome,
        .turn_summary,
        .tool_status,
        .diff_block,
        .question_resolution,
        .turn_cancellation,
        .subagent_status,
        => true,
        .command_output, .unknown_raw => false,
    };
}

pub fn appendReplaceableTranscriptLine(self: anytype, alloc: Allocator, metrics: *Metrics, text: []const u8) !u32 {
    _ = metrics;
    if (text.len == 0) return 0;

    const start_row = self.transcriptCursorRow();
    debug_trace.logf("replace", "append start_row={d} text_bytes={d} transcript_len_before={d} cols={d}", .{ start_row, text.len, self.notebook.transcript.items.len, self.transcriptWrapCols() });

    const entry_id = try appendReplaceableTranscriptLineSilent(self, alloc, text);
    // Buffer-only — no terminal emit here, so no natural scroll
    // to track. `advanceCursor` still updates the host's cursor
    // (row capped, and column) for between-tick heuristics
    // in `main.zig`; the paint pass owns the authoritative cursor
    // state after the next render.
    _ = self.advanceCursor(text);
    self.setReplaceableRow(start_row);
    requestTranscriptPaint(self);
    return entry_id;
}

pub fn appendReplaceableTranscriptLineClassified(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    text: []const u8,
    class: RawEntryClass,
) !u32 {
    const entry_id = try appendReplaceableTranscriptLine(self, alloc, metrics, text);
    _ = setRawEntryClass(self, entry_id, class);
    return entry_id;
}

pub fn replaceTrailingTranscriptLine(self: anytype, alloc: Allocator, metrics: *Metrics, text: []const u8) !bool {
    _ = metrics;
    if (!self.notebook.replaceable_last_line or text.len == 0) return false;
    if (self.notebook.replaceable_start > self.notebook.transcript.items.len) return false;

    debug_trace.logf("replace", "enter replaceable_row={d} replaceable_start={d} old_bytes={d} new_bytes={d} cols={d}", .{ self.replaceableRow(), self.notebook.replaceable_start, self.notebook.transcript.items.len - self.notebook.replaceable_start, text.len, self.transcriptWrapCols() });

    if (!try replaceTrailingTranscriptLineSilent(self, alloc, text)) return false;
    self.recomputeCursorFromTranscript();
    requestTranscriptPaint(self);

    debug_trace.logf("replace", "exit new_cursor={d},{d}", .{ self.transcriptCursorRow(), self.transcriptCursorCol() });
    return true;
}

pub fn appendReplaceableTranscriptLineSilent(self: anytype, alloc: Allocator, text: []const u8) !u32 {
    if (text.len == 0) return 0;
    try self.assertCanMutateTranscript();
    // The steps that can fail come first: the entry's copy and room, then
    // the transcript's write, which reserves its own room before it changes.
    const dup = try alloc.dupe(u8, text);
    var handed_off = false;
    errdefer if (!handed_off) alloc.free(dup);
    try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
    const appended = try appendCappedWithinCapacity(
        &self.notebook.transcript,
        alloc,
        text,
        self.notebook.max_transcript_bytes,
        &self.notebook.replaceable_last_line,
        &self.notebook.replaceable_start,
    );
    self.notebook.transcript_cache_origin_untrimmed = false;
    const start = self.notebook.transcript.items.len - appended;

    // Mirror the replaceable line into the entries list as its own
    // raw_bytes entry. Subsequent replaces target this trailing
    // entry via `replaceTrailingTranscriptLineSilent` so spinners
    // stay a single entry rather than accumulating historical
    // ticks in the entries list. The append ends any earlier line, so
    // this line is set after it.
    const entry_id = try appendRawBytesEntry(self, alloc, dup);
    handed_off = true;
    self.notebook.replaceable_start = start;
    self.notebook.replaceable_last_line = true;
    try pruneOrphanedCommandState(self, alloc);
    return entry_id;
}

pub fn appendReplaceableTranscriptLineSilentClassified(self: anytype, alloc: Allocator, text: []const u8, class: RawEntryClass) !u32 {
    const entry_id = try appendReplaceableTranscriptLineSilent(self, alloc, text);
    _ = setRawEntryClass(self, entry_id, class);
    return entry_id;
}

pub fn replaceTrailingTranscriptLineSilent(self: anytype, alloc: Allocator, text: []const u8) !bool {
    if (!self.notebook.replaceable_last_line or text.len == 0) return false;

    if (self.notebook.replaceable_start > self.notebook.transcript.items.len) return false;
    try self.assertCanMutateTranscript();
    // The steps that can fail come first: the tail entry's new bytes, and
    // the transcript's room for the line, so the cut and the write after
    // them cannot fail.
    const tail: ?*TranscriptEntry = if (self.notebook.entries.items.len > 0 and
        self.notebook.entries.items[self.notebook.entries.items.len - 1] == .raw_bytes)
        &self.notebook.entries.items[self.notebook.entries.items.len - 1]
    else
        null;
    const new_bytes: ?[]u8 = if (tail != null) try alloc.dupe(u8, text) else null;
    var entry_owns_bytes = false;
    errdefer if (!entry_owns_bytes) if (new_bytes) |bytes| alloc.free(bytes);
    // The capped write keeps no more than the cap, so the room it needs
    // stops there too.
    const transcript_capacity = @min(
        self.notebook.max_transcript_bytes,
        self.notebook.replaceable_start +| text.len,
    );
    try self.notebook.transcript.ensureTotalCapacity(alloc, transcript_capacity);
    self.notebook.transcript_cache_origin_untrimmed = false;
    self.notebook.transcript.items.len = self.notebook.replaceable_start;
    _ = try appendCappedWithinCapacity(
        &self.notebook.transcript,
        alloc,
        text,
        self.notebook.max_transcript_bytes,
        &self.notebook.replaceable_last_line,
        &self.notebook.replaceable_start,
    );

    // Mirror: while replaceable is active, the trailing raw_bytes
    // entry represents the replaceable content. Swap its bytes in
    // place so the entry count stays stable across ticks and the
    // spinner remains a single logical entry.
    if (tail) |entry| {
        noteRawChange(&self.notebook, self.notebook.entries.items.len - 1, text, entry.raw_bytes.class);
        alloc.free(entry.raw_bytes.bytes);
        entry.raw_bytes.bytes = new_bytes.?;
        entry_owns_bytes = true;
        try pruneOrphanedCommandState(self, alloc);
    }
    reconcileTranscriptAnchorAfterSourceChange(
        self,
        true,
        "replaceable_tail_replacement",
        .strict,
    );
    return true;
}

pub fn writeNotice(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    notice: types.SemanticNotice,
    record: bool,
) !void {
    if (notice.body.len == 0) return;
    if (record) {
        _ = if (notice.visibility == .full_only)
            try appendFullOnlyNoticeAtomic(self, alloc, notice)
        else
            try appendSemanticNoticeAtomic(self, alloc, notice);
        return;
    }

    const cols: u16 = wrapCols(self);
    const rendered = try transcript_blocks.renderSemanticNotice(
        alloc,
        notice,
        self.commandOutputRender().styles,
        cols,
    );
    defer alloc.free(rendered);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    try line.appendSlice(alloc, rendered);
    try line.append(alloc, '\n');
    try self.writeTranscriptBytes(alloc, metrics, line.items, false);
}

pub noinline fn cappedTailStart(bytes: []const u8, limit: usize) usize {
    if (limit == 0) return bytes.len;
    if (bytes.len <= limit) return 0;

    const raw_cut = bytes.len - limit;
    var probe = raw_cut;
    while (probe < bytes.len) : (probe += 1) {
        if (bytes[probe] == '\n') return probe + 1;
    }
    return raw_cut;
}

/// Appends `text` to `list`, cutting whole lines from the front so the list
/// stays within `cap`, and moves or ends the replaceable line with the cut.
/// It reserves the room first, the one step that can fail, so a failed
/// allocation leaves the list and the replaceable line as they were.
pub fn appendCappedWithinCapacity(
    list: *std.ArrayList(u8),
    alloc: Allocator,
    text: []const u8,
    cap: usize,
    replaceable_last_line: *bool,
    replaceable_start: *usize,
) !usize {
    if (text.len > cap) {
        const start = cappedTailStart(text, cap);
        try list.ensureTotalCapacity(alloc, text.len - start);
        debug_trace.logf("transcript_cap", "oversized write dropped {d} leading bytes (text.len={d} cap={d})", .{ start, text.len, cap });
        list.clearRetainingCapacity();
        replaceable_last_line.* = false;
        replaceable_start.* = 0;
        list.appendSliceAssumeCapacity(text[start..]);
        return text.len - start;
    }

    if (list.items.len > cap - text.len) {
        const target_len = cap - text.len;
        const bytes_to_cut = list.items.len - target_len;
        var cut = bytes_to_cut;
        var probe = cut;
        while (probe < list.items.len) : (probe += 1) {
            if (list.items[probe] == '\n') {
                cut = probe + 1;
                break;
            }
        }
        const remaining = list.items.len - cut;
        try list.ensureTotalCapacity(alloc, remaining + text.len);

        debug_trace.logf("transcript_cap", "trimmed {d} leading bytes before append (prior_len={d} text.len={d} cap={d})", .{ cut, list.items.len, text.len, cap });

        @memmove(list.items[0..remaining], list.items[cut..]);
        list.items.len = remaining;

        if (replaceable_last_line.*) {
            if (replaceable_start.* >= cut) {
                replaceable_start.* -= cut;
            } else {
                debug_trace.logf("transcript.replaceable_flip", "trim: replaceable span straddled cut, start={d} cut={d}", .{ replaceable_start.*, cut });
                replaceable_last_line.* = false;
                replaceable_start.* = 0;
            }
        }
    }

    try list.appendSlice(alloc, text);
    return text.len;
}

test "appendCappedWithinCapacity keeps latest complete line" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    var replaceable = false;
    var replaceable_start: usize = 0;

    try list.appendSlice(std.testing.allocator, "a\nb\nc\n");
    _ = try appendCappedWithinCapacity(&list, std.testing.allocator, "", 4, &replaceable, &replaceable_start);
    try std.testing.expectEqualStrings("c\n", list.items);
}

test "appendCappedWithinCapacity keeps suffix when no newline" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    var replaceable = false;
    var replaceable_start: usize = 0;

    try list.appendSlice(std.testing.allocator, "abcdefghij");
    _ = try appendCappedWithinCapacity(&list, std.testing.allocator, "", 5, &replaceable, &replaceable_start);
    try std.testing.expectEqualStrings("fghij", list.items);
}

test "cappedTailStart returns bytes.len when limit is zero" {
    try std.testing.expectEqual(@as(usize, 3), cappedTailStart("abc", 0));
    try std.testing.expectEqual(@as(usize, 0), cappedTailStart("", 0));
    try std.testing.expectEqual(@as(usize, 10), cappedTailStart("0123456789", 0));
}

test "cappedTailStart drops trailing newline-only tail" {
    try std.testing.expectEqual(@as(usize, 4), cappedTailStart("abc\n", 2));
    try std.testing.expectEqual(@as(usize, 1), cappedTailStart("\n", 0));
}

test "appendCappedWithinCapacity oversized newline tail can retain less than cap" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    var replaceable = false;
    var replaceable_start: usize = 0;

    const cap: usize = 64;
    const oversized = try std.testing.allocator.alloc(u8, cap + 16);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'z');
    const raw_cut = oversized.len - cap;
    oversized[raw_cut + 7] = '\n';
    const expected_retained_len = oversized.len - (raw_cut + 8);

    const appended = try appendCappedWithinCapacity(&list, std.testing.allocator, oversized, cap, &replaceable, &replaceable_start);

    try std.testing.expectEqual(expected_retained_len, appended);
    try std.testing.expectEqual(expected_retained_len, list.items.len);
    try std.testing.expect(list.items.len < cap);
}

/// Appends `text` to a list that holds `before` and no spare room, with its
/// first allocation refused, and expects the list and the replaceable line
/// as they were.
fn expectFailedCappedAppendKeepsState(before: []const u8, text: []const u8, cap: usize, start: usize) !void {
    const alloc = testing_allocator.no_resize;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);
    try list.appendSlice(alloc, before);
    list.shrinkAndFree(alloc, list.items.len);
    var replaceable = true;
    var replaceable_start = start;
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, appendCappedWithinCapacity(&list, failing.allocator(), text, cap, &replaceable, &replaceable_start));
    try std.testing.expectEqualStrings(before, list.items);
    try std.testing.expect(replaceable);
    try std.testing.expectEqual(start, replaceable_start);
}

test "appendCappedWithinCapacity that fails an allocation leaves the list and the replaceable line as they were" {
    // Both of its trimming branches change the list and the replaceable line
    // only after the append that can fail.
    // The trim branch: the cut would take the first line, before the line's start.
    try expectFailedCappedAppendKeepsState("one\ntwo\n", "three\n", 12, 4);
    // The oversized branch: the text alone is over the cap, and its kept
    // tail needs more room than the list has.
    try expectFailedCappedAppendKeepsState("one\ntwo\n", "abcdefghijklmnopqrst", 10, 4);
    // No trim at all.
    try expectFailedCappedAppendKeepsState("one\n", "two\n", 64, 0);
}

const FloorTestRuntime = @import("runtime.zig").TranscriptRuntime;

/// Runs `write` on a runtime with two settled rows, with each of its
/// allocations failing in turn: a failed write that left the rows as they
/// were leaves the dirty floor as it was
/// (`tests/tla/incremental_transcript/IncrementalTranscript.tla` `Fail`),
/// and a write that changed them, even one that failed after, lowers it.
fn expectFailedWriteKeepsFloor(comptime write: fn (*FloorTestRuntime, Allocator, Allocator) anyerror!void) !void {
    const alloc = testing_allocator.no_resize;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var runtime = FloorTestRuntime{ .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
        defer runtime.deinit(alloc);
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "one\n", .tool_status);
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "two\n", .tool_status);
        runtime.notebook.derived.settle();
        const before = try testRowsText(&runtime, std.testing.allocator);
        defer std.testing.allocator.free(before);

        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const result = write(&runtime, alloc, failing.allocator());
        const after = try testRowsText(&runtime, std.testing.allocator);
        defer std.testing.allocator.free(after);
        const changed = !std.mem.eql(u8, before, after);
        try std.testing.expectEqual(changed, runtime.notebook.derived.floor() != derived.clean);
        result catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try std.testing.expect(changed);
        try std.testing.expect(!failing.has_induced_failure);
        return;
    }
}

/// Each row's id, class, and bytes, so two states compare as text. The
/// caller owns the result.
fn testRowsText(runtime: *const FloorTestRuntime, alloc: Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (runtime.notebook.entries.items) |entry| try out.writer.print("{d} {t} {s}\n", .{ entry.id(), entry.raw_bytes.class, entry.raw_bytes.bytes });
    return out.toOwnedSlice();
}

fn updateFirstRow(runtime: *FloorTestRuntime, _: Allocator, alloc: Allocator) !void {
    try std.testing.expect(try updateRawBytesEntry(runtime, alloc, runtime.notebook.entries.items[0].id(), "ONE\n"));
}

fn replaceFirstStatus(runtime: *FloorTestRuntime, _: Allocator, alloc: Allocator) !void {
    try std.testing.expect(try replacePinnedToolStatusFast(runtime, alloc, 0, "ONE\n"));
}

fn appendRowInPlace(runtime: *FloorTestRuntime, owner: Allocator, alloc: Allocator) !void {
    const bytes = try owner.dupe(u8, "three\n");
    const entry: TranscriptEntry = .{ .raw_bytes = .{ .id = runtime.notebook.next_entry_id, .bytes = bytes, .class = .tool_status } };
    _ = appendAssistantBlockInPlace(runtime, alloc, entry, "test_append") catch |err| {
        owner.free(bytes);
        return err;
    };
}

test "an in-place write that fails an allocation leaves the dirty floor as it was" {
    // These writes note their change only after the steps that can fail.
    try expectFailedWriteKeepsFloor(updateFirstRow);
    try expectFailedWriteKeepsFloor(replaceFirstStatus);
    try expectFailedWriteKeepsFloor(appendRowInPlace);
}

/// A runtime whose only entry is a reply that holds "one", with no spare
/// room in its text or its transcript, and a settled dirty floor.
fn initReplyWithNoSpareRoom(runtime: *FloorTestRuntime, alloc: Allocator) !*AssistantTurnSegments {
    var metrics = Metrics{};
    _ = try streamAssistantChunk(runtime, alloc, &metrics, "one");
    const segments = &runtime.notebook.entries.items[0].assistant_turn.segments;
    segments.text.shrinkAndFree(alloc, segments.text.items.len);
    runtime.notebook.transcript.shrinkAndFree(alloc, runtime.notebook.transcript.items.len);
    runtime.notebook.derived.settle();
    return segments;
}

test "a streamed chunk that fails an allocation leaves the reply and the dirty floor as they were" {
    // The chunk notes its reply as changed only after the reservations that
    // can fail.
    const alloc = testing_allocator.no_resize;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var runtime = FloorTestRuntime{ .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
        defer runtime.deinit(alloc);
        const segments = try initReplyWithNoSpareRoom(&runtime, alloc);

        var metrics = Metrics{};
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        _ = streamAssistantChunk(&runtime, failing.allocator(), &metrics, " two") catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqualStrings("one", segments.text.items);
            try std.testing.expectEqual(derived.clean, runtime.notebook.derived.floor());
            continue;
        };
        try std.testing.expectEqualStrings("one two", segments.text.items);
        if (!failing.has_induced_failure) return;
    }
}

test "a frozen tail's text that fails an allocation leaves the reply, the dirty floor, and the byte count as they were" {
    // The freeze counts the text and notes the reply as changed only after
    // the append that can fail.
    const alloc = testing_allocator.no_resize;
    var runtime = FloorTestRuntime{ .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
    defer runtime.deinit(alloc);
    const segments = try initReplyWithNoSpareRoom(&runtime, alloc);
    var tail_segments: AssistantTurnSegments = .{};
    defer tail_segments.deinit(alloc);
    try tail_segments.text.appendSlice(alloc, " two");
    const tail_entry: TranscriptEntry = .{ .assistant_turn = .{ .id = tail_entry_id, .segments = tail_segments } };

    var text_bytes: usize = 0;
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, appendFrozenTailEntry(&runtime, failing.allocator(), tail_entry, &text_bytes));
    try std.testing.expectEqualStrings("one", segments.text.items);
    try std.testing.expectEqual(@as(usize, 0), text_bytes);
    try std.testing.expectEqual(derived.clean, runtime.notebook.derived.floor());
}

test "a frozen tail's text never joins a reply hidden from the inline transcript" {
    // The freeze never adds the text to a trailing reply that a display clear
    // hid, where the text would never show.
    const alloc = std.testing.allocator;
    var runtime = FloorTestRuntime{ .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    const hidden_id = try streamAssistantChunk(&runtime, alloc, &metrics, "before_clear");
    try std.testing.expect(hideEntryInline(&runtime, hidden_id));
    var tail_segments: AssistantTurnSegments = .{};
    defer tail_segments.deinit(alloc);
    try tail_segments.text.appendSlice(alloc, "after_clear");
    const tail_entry: TranscriptEntry = .{ .assistant_turn = .{ .id = tail_entry_id, .segments = tail_segments } };

    var text_bytes: usize = 0;
    const frozen_id = try appendFrozenTailEntry(&runtime, alloc, tail_entry, &text_bytes);
    const entries = runtime.notebook.entries.items;
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expect(frozen_id != hidden_id);
    try std.testing.expectEqualStrings("before_clear", entries[0].assistant_turn.segments.text.items);
    try std.testing.expectEqualStrings("after_clear", entries[1].assistant_turn.segments.text.items);
    try std.testing.expect(!entries[1].assistant_turn.inline_hidden);
    try std.testing.expectEqual("after_clear".len, text_bytes);
}

test "refreshFoldedCommandSummaryIndices uses final preparation indices" {
    const alloc = std.testing.allocator;
    const FoldedBlock = struct {
        summary_entry_id: ?u32,
        summary_transcript_index: usize = 0,
    };
    const Runtime = struct {
        layout: struct { cols: u16 },
        notebook: struct {
            entries: std.ArrayList(TranscriptEntry),
            folded_command_blocks: std.ArrayList(FoldedBlock),
        },
        command_output_render: command_output_runtime.CommandOutputRenderPolicy = .{},

        fn commandOutputRender(self: *const @This()) command_output_runtime.CommandOutputRenderPolicy {
            return self.command_output_render;
        }

        fn transcriptWrapCols(self: *const @This()) u16 {
            return self.layout.cols;
        }
    };

    var runtime = Runtime{
        .layout = .{ .cols = 20 },
        .notebook = .{ .entries = .empty, .folded_command_blocks = .empty },
    };
    defer {
        for (runtime.notebook.entries.items) |*entry| entry.deinit(alloc);
        runtime.notebook.entries.deinit(alloc);
        runtime.notebook.folded_command_blocks.deinit(alloc);
    }

    var segments: AssistantTurnSegments = .{};
    try segments.text.appendSlice(alloc, "assistant prose");
    try runtime.notebook.entries.append(alloc, .{ .assistant_turn = .{ .id = 1, .segments = segments } });
    try runtime.notebook.entries.append(alloc, .{ .raw_bytes = .{
        .id = 2,
        .bytes = try alloc.dupe(u8, "first summary\n"),
        .class = .tool_status,
    } });

    const table = try assistant_presentation.parseTablePayload(
        alloc,
        "| Name | Status |\n" ++
            "|------|--------|\n" ++
            "| api | Complete |\n",
    );
    try runtime.notebook.entries.append(alloc, .{ .assistant_table = .{ .id = 3, .table = table } });
    try runtime.notebook.entries.append(alloc, .{ .raw_bytes = .{
        .id = 4,
        .bytes = try alloc.dupe(u8, "second summary\n"),
        .class = .tool_status,
    } });

    try runtime.notebook.entries.append(alloc, .{ .assistant_code_block = .{
        .id = 5,
        .block = .{
            .language = try alloc.dupe(u8, "zig"),
            .code = try alloc.dupe(u8, "const value = 1;"),
        },
    } });
    try runtime.notebook.entries.append(alloc, .{ .raw_bytes = .{
        .id = 6,
        .bytes = try alloc.dupe(u8, "third summary\n"),
        .class = .tool_status,
    } });

    const summary_ids = [_]?u32{ 2, 4, 6 };
    var expected = try transcript_blocks.renderEntriesForPreparation(
        alloc,
        runtime.notebook.entries.items,
        runtime.layout.cols,
        .{},
        .{ .folded_summary_entry_ids = &summary_ids },
    );
    defer expected.deinit(alloc);

    try runtime.notebook.folded_command_blocks.appendSlice(alloc, &.{
        .{ .summary_entry_id = 2 },
        .{ .summary_entry_id = 4 },
        .{ .summary_entry_id = 6 },
    });
    try refreshFoldedCommandSummaryIndices(&runtime, alloc);

    for (runtime.notebook.folded_command_blocks.items, expected.folded_summary_indices) |block, index| {
        try std.testing.expectEqual(index, block.summary_transcript_index);
    }
}

test "reply finish: full-only notice append stays O(1) in transcript size" {
    const alloc = testing_allocator.no_resize;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    var runtime = Runtime{
        .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 },
        .detached_commit_alloc = alloc,
        .committed_frame_layout = .{ .terminal_cols = 80, .terminal_rows = 24 },
    };
    defer runtime.deinit(alloc);
    var metrics: Metrics = .{};

    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    for (0..500) |i| {
        try reply.print(alloc, "Line {d}: the quick brown fox jumps over the lazy dog for padding.\n", .{i});
    }
    _ = try runtime.streamAssistantChunk(alloc, &metrics, reply.items);

    var source = try source_preparation.prepareRetentionSource(&runtime, alloc);
    defer source.deinit(alloc);
    runtime.transcript_commit_state = .{ .stable = .{
        .history_catchup_pending = false,
        .normal_buffer_recovery_pending = false,
        .flow = try alloc.dupe(u8, source.bytes),
        .retention_identity = try source_preparation.RetentionIdentity.capture(&runtime, alloc, &source),
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = source.transcript_visual_row_offsets[source.transcript_visual_row_offsets.len - 1],
        .selection = .{ .start_line = 0, .top_row = 1, .bottom_row = 20, .partial_skip_rows = 0, .line_count = 20 },
        .cursor_row = 20,
        .cursor_col = 1,
        .occupied_last_row = 20,
        .occupied_last_row_blank = false,
        .layout_id = 0,
    } };
    const flow_ptr = runtime.transcript_commit_state.stable.flow.ptr;

    var counter = std.testing.FailingAllocator.init(alloc, .{});
    try writeNotice(&runtime, counter.allocator(), &metrics, .{
        .topic = "model call",
        .tone = .neutral,
        .body = "12:00:00 · test-model · 0.1 s",
        .visibility = .full_only,
    }, true);

    try std.testing.expectEqual(flow_ptr, runtime.transcript_commit_state.stable.flow.ptr);
    try std.testing.expect(counter.allocated_bytes < 4096);
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, runtime.notebook.entries.items[1].semantic_notice.visibility);
}

test "pruning tool details leaves command_output_state_clean false when a pruned-range-only block becomes orphaned" {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    var runtime = Runtime{
        .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 },
    };
    defer runtime.deinit(alloc);

    const status_id = try runtime.appendRawTranscriptEntryClassified(alloc, "● Ran cmd\n", .tool_status);
    const anchor_id = try runtime.appendRawTranscriptEntryClassified(alloc, "x\n", .command_output);
    {
        const tool_name = try alloc.dupe(u8, "run_command");
        errdefer alloc.free(tool_name);
        try runtime.notebook.tool_details.append(alloc, .{
            .entry_id = status_id,
            .tool_name = tool_name,
            .captured_command = true,
            .command_output_entry_id = anchor_id,
        });
    }
    {
        var block: CommandOutputBlock = .{ .entry_id = anchor_id, .total_lines = 1 };
        errdefer block.deinit(alloc);
        try block.pruned_ranges.append(alloc, .{ .anchor_entry_id = anchor_id, .start_record = 0, .end_record = 1 });
        try runtime.notebook.command_output_blocks.append(alloc, block);
    }

    // dropEntries prunes blocks before pruning tool details; removing status_id
    // drops the detail that kept the pruned-range-only block alive.
    try std.testing.expect(try dropEntries(&runtime, alloc, &.{status_id}));
    try std.testing.expect(!runtime.notebook.command_output_state_clean);
    var metrics: Metrics = .{};
    _ = try writeRecordedTranscriptClassifiedAtomic(&runtime, alloc, &metrics, "after\n", .unknown_raw);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.command_output_blocks.items.len);
}

test "in-place command flush falls back to shadow for a line-only retained block" {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    var runtime = Runtime{
        .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 },
    };
    defer runtime.deinit(alloc);

    const line_entry_id = try runtime.appendRawTranscriptEntryClassified(alloc, "x\n", .command_output);
    const id = types.ToolLifecycleId{ .turn_id = 5, .call_id = "line-only" };
    {
        const call_id = try alloc.dupe(u8, id.call_id);
        errdefer alloc.free(call_id);
        var block: CommandOutputBlock = .{ .lifecycle_id = .{ .turn_id = id.turn_id, .call_id = call_id }, .total_lines = 1 };
        errdefer block.deinit(alloc);
        {
            const text = try alloc.dupe(u8, "x\n");
            errdefer alloc.free(text);
            try block.lines.append(alloc, .{ .stream = .stdout, .text = text, .entry_id = line_entry_id, .terminated = true });
        }
        try runtime.notebook.command_output_blocks.append(alloc, block);
    }
    _ = try command_output_runtime.syncCommandOutputBlockEntries(&runtime, alloc);
    runtime.notebook.command_output_state_clean = true;

    var metrics: Metrics = .{};
    try flushRecordedCommandOutputSummaryAtomic(&runtime, alloc, &metrics, runtime.command_output_render.styles, id);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqual(@as(?u32, line_entry_id), runtime.notebook.command_output_blocks.items[0].entry_id);
}

test "in-place command flush trims trailing boundary rows before reconciliation" {
    try std.testing.expectEqualStrings("hello", transcript_blocks.trimTrailingBoundaryRows("hello\n\n"));
    try std.testing.expectEqualStrings("", transcript_blocks.trimTrailingBoundaryRows("\n\n"));
    try std.testing.expectEqualStrings("a\nb", transcript_blocks.trimTrailingBoundaryRows("a\nb\n"));
}
