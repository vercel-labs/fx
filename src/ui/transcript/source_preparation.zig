const std = @import("std");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const command_output_runtime = @import("command_output_runtime.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const sort_utils = @import("../../core/shared/sort_utils.zig");
const transcript_release = @import("../../core/output/transcript_release.zig");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
const tool_group_projection = @import("tool_group_projection.zig");
const render_engine = @import("../render_engine.zig");
const user_message_card = @import("../assistant/user_message_card.zig");
const ui_render = @import("../render.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const types = @import("../../core/shared/types.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const builtin = @import("builtin");
const frozen_prefix = @import("frozen_prefix.zig");
const derived = @import("derived/derived.zig");
const transcript_store = @import("store.zig");

const Allocator = std.mem.Allocator;
const transcript_blocks = render_engine.transcript_blocks;
const viewport_selection = render_engine.viewport_selection;

const FoldedCommandBlock = command_output_runtime.FoldedCommandBlock;
const TranscriptBuffer = viewport_selection.TranscriptBuffer;
const TranscriptRef = viewport_selection.TranscriptRef;
const buildHardLineStarts = viewport_selection.buildHardLineStarts;
const buildHardLineStartsInterruptible = viewport_selection.buildHardLineStartsInterruptible;
const hardLineRefAt = viewport_selection.hardLineRefAt;
const leadingWelcomeBoundary = transcript_blocks.leadingWelcomeBoundary;
const leadingWelcomeCutLine = transcript_blocks.leadingWelcomeCutLine;
const stripTrailingNewline = transcript_blocks.stripTrailingNewline;
const tailVisibleBlockKind = transcript_blocks.tailVisibleBlockKind;
const visualRowsForLine = transcript_blocks.visualRowsForLine;

test {
    _ = tool_group_projection;
}

const FinalityNominationKind = enum { mutation_pin, tool_turn, assistant_tail };

const FinalityNomination = struct {
    entry_id: u32,
    kind: FinalityNominationKind,
    turn_id: u64 = 0,
};

const ToolFinalityIdentity = struct {
    turn_id: u64,
    presentation_group_id: ?types.ToolPresentationGroupId,
    terminal: bool,
    sealed: bool = false,
};

const ToolTurnNomination = struct {
    earliest_entry_id: u32,
    selected_entry_id: u32,
    selected_group_id: ?types.ToolPresentationGroupId,
    selected_group_terminal: bool,
};

fn entryHiddenByActions(
    entry_actions: []const transcript_blocks.EntryRenderAction,
    index: usize,
) bool {
    if (entry_actions.len == 0) return false;
    return entry_actions[index] == .hide;
}

/// The index of the newest visible `.assistant_turn` when nothing that renders
/// inline after it has closed the reply. Trailing `.command_output` entries
/// (hidden in compact view and owned by their command) and `.full_only` notices
/// do not break an active reply.
pub fn trailingAssistantTurnIndex(entries: []const transcript_blocks.TranscriptEntry) ?usize {
    return trailingAssistantTurnIndexInterruptible(entries, null) catch |err| switch (err) {
        error.InputPending => unreachable,
    };
}

pub fn trailingAssistantTurnIndexInterruptible(
    entries: []const transcript_blocks.TranscriptEntry,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) error{InputPending}!?usize {
    var index = entries.len;
    while (index > 0) {
        try build_checkpoint.tick(checkpoint);
        index -= 1;
        switch (entries[index]) {
            .assistant_turn => |turn| return if (turn.inline_hidden or turn.sealed) null else index,
            .raw_bytes => |raw| if (raw.class == .command_output) continue else return null,
            .semantic_notice => |notice| if (notice.visibility == .full_only) continue else return null,
            else => return null,
        }
    }
    return null;
}

/// Nominate the entries whose rendered start bytes bound the final flow
/// prefix: the first entry carrying a live mutation pin, the first rendered
/// entry of each live tool turn, and a trailing assistant entry. Omitted and
/// hidden entries contribute no flow bytes and are skipped.
fn collectFinalityNominations(
    self: anytype,
    alloc: Allocator,
    omitted_entry_id: ?u32,
    entry_actions: []const transcript_blocks.EntryRenderAction,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !std.ArrayList(FinalityNomination) {
    var nominations: std.ArrayList(FinalityNomination) = .empty;
    errdefer nominations.deinit(alloc);

    const assistant_tail_entry_id: ?u32 = if (try trailingAssistantTurnIndexInterruptible(self.notebook.entries.items, checkpoint)) |tail_index| tail: {
        const tail_entry = self.notebook.entries.items[tail_index];
        if (omitted_entry_id == tail_entry.id() or
            entryHiddenByActions(entry_actions, tail_index))
        {
            break :tail null;
        }
        break :tail tail_entry.id();
    } else null;

    var group_terminality: std.AutoHashMapUnmanaged(types.ToolPresentationGroupId, bool) = .empty;
    defer group_terminality.deinit(alloc);
    for (self.notebook.tool_details.items) |detail| {
        if (detail.origin == .recorded) continue;
        const group = detail.presentation_group_id orelse continue;
        const result = try group_terminality.getOrPut(alloc, group);
        if (!result.found_existing) result.value_ptr.* = true;
        result.value_ptr.* = result.value_ptr.* and detail.outcome != null;
    }

    var entry_tool_identities: std.AutoHashMapUnmanaged(u32, ToolFinalityIdentity) = .empty;
    defer entry_tool_identities.deinit(alloc);
    for (self.notebook.tool_details.items) |detail| {
        if (detail.origin == .recorded) continue;
        const identity: ToolFinalityIdentity = if (detail.presentation_group_id) |group|
            .{
                .turn_id = group.turn_id,
                .presentation_group_id = group,
                .terminal = group_terminality.get(group).?,
                .sealed = detail.compact_sealed_group != null,
            }
        else if (detail.lifecycle_id) |lifecycle|
            .{
                .turn_id = lifecycle.turn_id,
                .presentation_group_id = null,
                .terminal = detail.outcome != null,
            }
        else
            continue;
        try entry_tool_identities.put(alloc, detail.entry_id, identity);
    }

    var mutation_pin_entry_id: ?u32 = null;
    var turn_nominations: std.AutoHashMapUnmanaged(u64, ToolTurnNomination) = .empty;
    defer turn_nominations.deinit(alloc);
    for (self.notebook.entries.items, 0..) |entry, index| {
        const entry_id = entry.id();
        if (omitted_entry_id == entry_id) continue;
        if (entryHiddenByActions(entry_actions, index)) continue;
        const tool_identity = if (entry == .raw_bytes and entry.raw_bytes.class == .tool_status)
            entry_tool_identities.get(entry_id)
        else
            null;
        if (mutation_pin_entry_id == null) {
            const pinned = switch (entry) {
                .raw_bytes => |raw| raw.lifecycle_pinned and tool_identity == null,
                .semantic_notice => |notice| notice.pending_replacement,
                else => false,
            };
            if (pinned) mutation_pin_entry_id = entry_id;
        }

        if (tool_identity) |identity| {
            // The lifecycle pin stays until turn cleanup. A sealed group still
            // owns its pin, but no longer holds the live turn's first row.
            if (identity.sealed) continue;
            const result = try turn_nominations.getOrPut(alloc, identity.turn_id);
            if (!result.found_existing) {
                result.value_ptr.* = .{
                    .earliest_entry_id = entry_id,
                    .selected_entry_id = entry_id,
                    .selected_group_id = identity.presentation_group_id,
                    .selected_group_terminal = identity.presentation_group_id != null and
                        identity.terminal,
                };
                continue;
            }
            const turn = result.value_ptr;
            if (turn.selected_group_id == null) continue;
            const group_id = identity.presentation_group_id orelse {
                turn.selected_entry_id = turn.earliest_entry_id;
                turn.selected_group_id = null;
                turn.selected_group_terminal = false;
                continue;
            };
            const selected_group = turn.selected_group_id.?;
            if (group_id.anchor_step_id == selected_group.anchor_step_id) {
                continue;
            }
            if (group_id.anchor_step_id > selected_group.anchor_step_id) {
                turn.selected_entry_id = entry_id;
                turn.selected_group_id = group_id;
                turn.selected_group_terminal = identity.terminal;
            }
        }
    }

    for (self.notebook.entries.items, 0..) |entry, index| {
        const entry_id = entry.id();
        if (omitted_entry_id == entry_id) continue;
        if (entryHiddenByActions(entry_actions, index)) continue;
        if (mutation_pin_entry_id == entry_id) {
            try nominations.append(alloc, .{
                .entry_id = entry_id,
                .kind = .mutation_pin,
            });
        }
        if (entry != .raw_bytes or entry.raw_bytes.class != .tool_status) continue;
        const identity = entry_tool_identities.get(entry_id) orelse continue;
        if (identity.sealed) continue;
        const turn = turn_nominations.get(identity.turn_id).?;
        if (turn.selected_entry_id != entry_id) continue;
        // A later assistant entry closes a concrete group once all of its
        // tools are terminal. Any subsequent tool start after visible text
        // receives a new presentation-group identity.
        if (assistant_tail_entry_id != null and
            turn.selected_group_id != null and
            turn.selected_group_terminal)
        {
            continue;
        }
        try nominations.append(alloc, .{
            .entry_id = entry_id,
            .kind = .tool_turn,
            .turn_id = identity.turn_id,
        });
    }
    if (assistant_tail_entry_id) |entry_id| {
        try nominations.append(alloc, .{
            .entry_id = entry_id,
            .kind = .assistant_tail,
        });
    }
    return nominations;
}

/// Coordinates for the one committed/attempted source, not another text history.
/// Text remains owned by the recorded entries and the existing committed flow.
pub const RetentionIdentity = struct {
    pub const TextExtent = struct { entry_id: u32, bytes: usize };
    lines: []const transcript_blocks.LineProvenance = &.{},
    /// When set, `lines` are this shared source's line provenance, which the
    /// identity releases instead of freeing.
    lines_shared: ?*SharedSource = null,
    text_extents: []TextExtent = &.{},
    publication_entries: []u32 = &.{},
    publication_release_floor: u32 = 0,

    pub fn deinit(self: *RetentionIdentity, alloc: Allocator) void {
        self.freeLines(alloc);
        alloc.free(self.text_extents);
        alloc.free(self.publication_entries);
        self.* = .{};
    }

    fn freeLines(self: *RetentionIdentity, alloc: Allocator) void {
        if (self.lines_shared) |shared| shared.release() else alloc.free(self.lines);
        self.lines = &.{};
        self.lines_shared = null;
    }

    pub fn clone(self: RetentionIdentity, alloc: Allocator) !RetentionIdentity {
        const lines = if (self.lines_shared == null) try alloc.dupe(transcript_blocks.LineProvenance, self.lines) else self.lines;
        errdefer if (self.lines_shared == null) alloc.free(lines);
        const text_extents = try alloc.dupe(TextExtent, self.text_extents);
        errdefer alloc.free(text_extents);
        const publication_entries = try alloc.dupe(u32, self.publication_entries);
        return .{
            .lines = lines,
            .lines_shared = if (self.lines_shared) |shared| shared.retain() else null,
            .text_extents = text_extents,
            .publication_entries = publication_entries,
            .publication_release_floor = self.publication_release_floor,
        };
    }

    /// Restricts the receipt to the source prefix materialized by a held frame.
    /// Unpainted entries, including later bytes in the last entry, stay producer-owned.
    pub fn retainPrefix(identity: *RetentionIdentity, alloc: Allocator, entries: []const transcript_blocks.TranscriptEntry, prefix: []const u8, cols: u16) !u32 {
        const hard_lines = try buildHardLineStarts(alloc, prefix);
        defer hard_lines.deinit(alloc);
        const line_count = @min(identity.lines.len, hard_lines.len());
        const Span = struct { start: usize, end: usize, publication_end: u32 };
        var spans: std.AutoHashMapUnmanaged(u32, Span) = .empty;
        defer spans.deinit(alloc);
        var visual_rows: u32 = 0;
        var owner: ?u32 = null;
        for (0..hard_lines.len()) |index| {
            const ref = hardLineRefAt(hard_lines, prefix.len, index);
            visual_rows += visualRowsForLine((TranscriptRef{ .ref = ref }).resolve(.{ .bytes = prefix }), cols);
            if (index >= line_count) continue;
            owner = publication_owner(owner, identity.lines[index]);
            if (identity.lines[index] == .entry) {
                const span = try spans.getOrPut(alloc, identity.lines[index].entry.entry_id);
                const end = if (index + 1 < hard_lines.starts.len) hard_lines.starts[index + 1] else prefix.len;
                if (!span.found_existing) span.value_ptr.* = .{ .start = hard_lines.starts[index], .end = end, .publication_end = visual_rows } else span.value_ptr.end = end;
            }
            if (owner) |id| if (spans.getPtr(id)) |span| {
                span.publication_end = visual_rows;
            };
        }
        var extents: std.ArrayList(TextExtent) = .empty;
        defer extents.deinit(alloc);
        for (entries) |entry| {
            const span = spans.get(entry.id()) orelse continue;
            var bytes = switch (entry) {
                .assistant_turn => |value| value.segments.text.items.len,
                .raw_bytes => |value| value.bytes.len,
                else => continue,
            };
            if (span.end == prefix.len) {
                if (entry == .assistant_turn) {
                    var map = try assistant_wrap.retentionSourceMap(alloc, entry.assistant_turn.segments.text.items, cols);
                    defer map.deinit(alloc);
                    bytes = @min(bytes, map.sourceAt(span.end - span.start));
                } else if (entry.raw_bytes.class != .tool_status) {
                    bytes = @min(bytes, span.end - span.start);
                }
            }
            try extents.append(alloc, .{ .entry_id = entry.id(), .bytes = bytes });
        }
        const lines = try alloc.dupe(transcript_blocks.LineProvenance, identity.lines[0..line_count]);
        errdefer alloc.free(lines);
        const text_extents = try extents.toOwnedSlice(alloc);
        identity.freeLines(alloc);
        alloc.free(identity.text_extents);
        identity.lines = lines;
        identity.text_extents = text_extents;
        var release_floor: u32 = if (identity.publication_entries.len > 0) std.math.maxInt(u32) else 0;
        for (identity.publication_entries) |id| {
            release_floor = @min(release_floor, if (spans.get(id)) |span| span.publication_end else 0);
        }
        identity.publication_release_floor = release_floor;
        return visual_rows;
    }

    pub fn capture(self: anytype, alloc: Allocator, source: *const TranscriptPreparationSource) !RetentionIdentity {
        var extents: std.ArrayList(TextExtent) = .empty;
        errdefer extents.deinit(alloc);
        for (self.notebook.entries.items) |entry| {
            const bytes = switch (entry) {
                .assistant_turn => |value| value.segments.text.items.len,
                .raw_bytes => |value| value.bytes.len,
                else => continue,
            };
            try extents.append(alloc, .{ .entry_id = entry.id(), .bytes = bytes });
        }
        const publication_entries = try alloc.dupe(u32, source.publication_entries);
        errdefer alloc.free(publication_entries);
        const release_floor = try publicationReleaseFloor(alloc, source);
        // A shared source lends its line provenance, so a frame copies no
        // array as long as the transcript.
        const lines = if (source.shared == null) try alloc.dupe(transcript_blocks.LineProvenance, source.line_provenance) else source.line_provenance;
        errdefer if (source.shared == null) alloc.free(lines);
        const text_extents = try extents.toOwnedSlice(alloc);
        return .{
            .lines = lines,
            .lines_shared = if (source.shared) |shared| shared.retain() else null,
            .text_extents = text_extents,
            .publication_entries = publication_entries,
            .publication_release_floor = release_floor,
        };
    }
};

/// The text and line arrays of one prepared source, read at once by the
/// frame cache, each frame's copy of the source, and the committed flow made
/// from it. The last holder's `release` frees them, so a frame copies none of
/// the transcript and its prefix checks against the committed flow compare
/// the same memory (`src/ui/resize_tests.zig` "a frame that changes only the
/// composer keeps the committed flow without copying it").
pub const SharedSource = struct {
    /// The allocator the arrays came from, which frees them.
    alloc: Allocator,
    /// Only the UI thread that owns the transcript holds one.
    holders: usize,
    bytes: []u8,
    folded_summary_indices: []usize,
    line_provenance: []const transcript_blocks.LineProvenance,
    publication_entries: []u32,
    hard_line_starts: []usize,
    transcript_visible_lines: []viewport_selection.VisibleTranscriptLine,
    transcript_line_visual_rows: []u16,
    transcript_visual_row_offsets: []u32,

    pub fn retain(self: *SharedSource) *SharedSource {
        self.holders += 1;
        return self;
    }

    pub fn release(self: *SharedSource) void {
        self.holders -= 1;
        if (self.holders > 0) return;
        const alloc = self.alloc;
        freeSourceArrays(alloc, self);
        alloc.destroy(self);
    }
};

/// The arrays a prepared source owns: every slice field of `SharedSource`.
const source_array_names = blk: {
    const info = @typeInfo(SharedSource).@"struct";
    var names: []const []const u8 = &.{};
    for (info.field_names, info.field_types) |name, Field| {
        if (@typeInfo(Field) == .pointer) names = names ++ .{name};
    }
    break :blk names;
};

/// Frees each array that `SharedSource` names, from a shared source or an
/// unshared `TranscriptPreparationSource`, so both free the same list
/// (`a prepared source frees each array it owns, shared or not`).
fn freeSourceArrays(alloc: Allocator, arrays: anytype) void {
    inline for (source_array_names) |array_name| alloc.free(@field(arrays, array_name));
}

/// Immutable prefix identity of a prepared transcript flow. Two flows whose
/// `id` is non-zero and equal were both copied from the same immutable
/// `FrozenPrefix` slot, so their first `@min(a.len, b.len)` bytes are identical.
pub const FlowPrefixIdentity = struct {
    id: u64 = 0,
    len: usize = 0,
};

pub const TranscriptPreparationSource = struct {
    bytes: []u8,
    folded_summary_indices: []usize,
    line_provenance: []const transcript_blocks.LineProvenance = &.{},
    publication_entries: []u32 = &.{},
    publication_owned_end: usize = 0,
    preview: render_engine.frame_layout.TranscriptFlowPreview,
    tail_kind: ?transcript_blocks.TranscriptBlockKind,
    tracked_entry_id: ?u32,
    tracked_entry_start_line: ?usize,
    replaceable_last_line: bool,
    replaceable_start: usize,
    replaceable_row: u16,
    welcome_cut_line: ?usize,
    welcome_boundary: ?transcript_blocks.LeadingWelcomeBoundary,
    cols: u16,
    collapse_tool_calls: bool = false,
    recorded_entries_authoritative: bool = false,
    cache_origin_untrimmed: bool = false,
    hard_line_starts: []usize = &.{},
    hard_lines_end_with_newline: bool = false,
    transcript_visible_lines: []viewport_selection.VisibleTranscriptLine = &.{},
    transcript_line_visual_rows: []u16 = &.{},
    transcript_visual_row_offsets: []u32 = &.{},
    finality: transcript_release.Candidates = .{},
    flow_prefix: FlowPrefixIdentity = .{},
    /// When set, the text and line arrays above are this storage's: the
    /// source releases it instead of freeing them, and no holder may take
    /// them out of the source.
    shared: ?*SharedSource = null,

    pub fn deinit(self: *TranscriptPreparationSource, alloc: Allocator) void {
        if (self.shared) |shared| shared.release() else freeSourceArrays(alloc, self);
        self.finality.deinit(alloc);
        self.* = undefined;
    }

    /// Moves the text and line arrays into a `SharedSource`, so every later
    /// `clone` lends them instead of copying them.
    pub fn share(self: *TranscriptPreparationSource, alloc: Allocator) !void {
        if (self.shared != null) return;
        // The arrays never change once shared, so the line index is built now.
        try self.ensureLineIndex(alloc);
        const shared = try alloc.create(SharedSource);
        shared.* = .{
            .alloc = alloc,
            .holders = 1,
            .bytes = self.bytes,
            .folded_summary_indices = self.folded_summary_indices,
            .line_provenance = self.line_provenance,
            .publication_entries = self.publication_entries,
            .hard_line_starts = self.hard_line_starts,
            .transcript_visible_lines = self.transcript_visible_lines,
            .transcript_line_visual_rows = self.transcript_line_visual_rows,
            .transcript_visual_row_offsets = self.transcript_visual_row_offsets,
        };
        self.shared = shared;
    }

    pub fn ensureLineIndex(self: *TranscriptPreparationSource, alloc: Allocator) !void {
        return self.ensureLineIndexInterruptible(alloc, null) catch |err| switch (err) {
            error.InputPending => unreachable,
            else => |other| return other,
        };
    }

    pub fn ensureLineIndexInterruptible(
        self: *TranscriptPreparationSource,
        alloc: Allocator,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !void {
        if (self.bytes.len == 0) return build_checkpoint.poll(checkpoint);
        if (self.hard_line_starts.len > 0) return;
        const hard_lines = try buildHardLineStartsInterruptible(alloc, self.bytes, checkpoint);
        errdefer hard_lines.deinit(alloc);
        const line_visual_rows = try alloc.alloc(u16, hard_lines.len());
        errdefer alloc.free(line_visual_rows);
        const visible_lines = try alloc.alloc(viewport_selection.VisibleTranscriptLine, hard_lines.len());
        errdefer alloc.free(visible_lines);
        const visual_row_offsets = try alloc.alloc(u32, hard_lines.len() + 1);
        errdefer alloc.free(visual_row_offsets);
        visual_row_offsets[0] = 0;
        const transcript = TranscriptBuffer{ .bytes = self.bytes };
        for (line_visual_rows, visible_lines, 0..) |*rows, *line, index| {
            const ref = hardLineRefAt(hard_lines, self.bytes.len, index);
            const bytes = (TranscriptRef{ .ref = ref }).resolve(transcript);
            try build_checkpoint.consume(checkpoint, bytes.len);
            rows.* = visualRowsForLine(bytes, self.cols);
            line.* = viewport_selection.visibleFromTranscript(ref);
            visual_row_offsets[index + 1] = visual_row_offsets[index] + rows.*;
        }
        self.hard_line_starts = hard_lines.starts;
        self.hard_lines_end_with_newline = hard_lines.ends_with_newline;
        self.transcript_visible_lines = visible_lines;
        self.transcript_line_visual_rows = line_visual_rows;
        self.transcript_visual_row_offsets = visual_row_offsets;
    }

    pub fn byteAtVisualOffset(self: *const TranscriptPreparationSource, offset: u32) usize {
        var line: usize = 0;
        while (line < self.hard_line_starts.len) : (line += 1) {
            if (self.transcript_visual_row_offsets[line + 1] <= offset) continue;
            const start = self.hard_line_starts[line];
            const end = if (line + 1 < self.hard_line_starts.len) self.hard_line_starts[line + 1] else self.bytes.len;
            return start + transcript_blocks.skipVisualRowsInLine(self.bytes[start..end], self.cols, @intCast(offset - self.transcript_visual_row_offsets[line]));
        }
        return self.bytes.len;
    }

    pub fn clone(self: *const TranscriptPreparationSource, alloc: Allocator) !TranscriptPreparationSource {
        if (self.shared) |shared| {
            var lent = self.*;
            lent.finality = try self.finality.clone(alloc);
            lent.shared = shared.retain();
            return lent;
        }
        const bytes = try alloc.dupe(u8, self.bytes);
        errdefer alloc.free(bytes);
        const folded_summary_indices = try alloc.dupe(usize, self.folded_summary_indices);
        errdefer alloc.free(folded_summary_indices);
        const line_provenance = try alloc.dupe(
            transcript_blocks.LineProvenance,
            self.line_provenance,
        );
        errdefer alloc.free(line_provenance);
        const publication_entries = try alloc.dupe(u32, self.publication_entries);
        errdefer alloc.free(publication_entries);
        const hard_line_starts = try alloc.dupe(usize, self.hard_line_starts);
        errdefer alloc.free(hard_line_starts);
        const transcript_visible_lines = try alloc.dupe(
            viewport_selection.VisibleTranscriptLine,
            self.transcript_visible_lines,
        );
        errdefer alloc.free(transcript_visible_lines);
        const transcript_line_visual_rows = try alloc.dupe(u16, self.transcript_line_visual_rows);
        errdefer alloc.free(transcript_line_visual_rows);
        const transcript_visual_row_offsets = try alloc.dupe(u32, self.transcript_visual_row_offsets);
        errdefer alloc.free(transcript_visual_row_offsets);
        var finality = try self.finality.clone(alloc);
        errdefer finality.deinit(alloc);
        return .{
            .bytes = bytes,
            .folded_summary_indices = folded_summary_indices,
            .line_provenance = line_provenance,
            .publication_entries = publication_entries,
            .publication_owned_end = self.publication_owned_end,
            .preview = self.preview,
            .tail_kind = self.tail_kind,
            .tracked_entry_id = self.tracked_entry_id,
            .tracked_entry_start_line = self.tracked_entry_start_line,
            .replaceable_last_line = self.replaceable_last_line,
            .replaceable_start = self.replaceable_start,
            .replaceable_row = self.replaceable_row,
            .welcome_cut_line = self.welcome_cut_line,
            .welcome_boundary = self.welcome_boundary,
            .cols = self.cols,
            .collapse_tool_calls = self.collapse_tool_calls,
            .recorded_entries_authoritative = self.recorded_entries_authoritative,
            .cache_origin_untrimmed = self.cache_origin_untrimmed,
            .hard_line_starts = hard_line_starts,
            .hard_lines_end_with_newline = self.hard_lines_end_with_newline,
            .transcript_visible_lines = transcript_visible_lines,
            .transcript_line_visual_rows = transcript_line_visual_rows,
            .transcript_visual_row_offsets = transcript_visual_row_offsets,
            .finality = finality,
            .flow_prefix = self.flow_prefix,
        };
    }
};

pub fn prepareTranscriptSource(
    self: anytype,
    alloc: Allocator,
    tracked_entry_id: ?u32,
) !TranscriptPreparationSource {
    return prepareTranscriptSourceInternal(self, alloc, tracked_entry_id, null, null, false, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

/// Retention needs entry identity even when diagnostic observation is disabled.
pub fn prepareRetentionSource(self: anytype, alloc: Allocator) !TranscriptPreparationSource {
    var source = try prepareTranscriptSourceInternal(self, alloc, null, null, null, false, null);
    errdefer source.deinit(alloc);
    try source.ensureLineIndex(alloc);
    return source;
}

/// Entry projections own their following separators and boundary blanks;
/// other provenance ends publication ownership. Folded command output's optional
/// entry ID identifies its summary, not a retained conversation projection.
pub fn publication_owner(previous: ?u32, line: transcript_blocks.LineProvenance) ?u32 {
    return switch (line) {
        .entry => |entry| entry.entry_id,
        .block_separator, .boundary_blank => previous,
        .unattributed, .capped_continuation, .folded_command_output, .empty_transcript => null,
    };
}

fn publicationReleaseFloor(alloc: Allocator, source: *const TranscriptPreparationSource) !u32 {
    if (source.publication_entries.len == 0 or source.transcript_visual_row_offsets.len == 0) return 0;
    var ends: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer ends.deinit(alloc);
    for (source.publication_entries) |id| try ends.put(alloc, id, 0);
    var owner: ?u32 = null;
    for (source.line_provenance, 0..) |line, index| {
        owner = publication_owner(owner, line);
        if (owner) |id| {
            if (ends.getPtr(id)) |end| end.* = source.transcript_visual_row_offsets[index + 1];
        }
    }
    var floor: u32 = std.math.maxInt(u32);
    var values = ends.valueIterator();
    while (values.next()) |value| floor = @min(floor, value.*);
    return floor;
}

const PublicationRange = struct { start: usize, end: usize };

fn publicationGapStart(source: *const TranscriptPreparationSource, at: usize) usize {
    var start = at;
    while (start > 0 and (source.line_provenance[start - 1] == .block_separator or source.line_provenance[start - 1] == .boundary_blank)) start -= 1;
    return start;
}

fn publicationRanges(alloc: Allocator, source: *const TranscriptPreparationSource) !std.AutoHashMapUnmanaged(u32, PublicationRange) {
    var ranges: std.AutoHashMapUnmanaged(u32, PublicationRange) = .empty;
    errdefer ranges.deinit(alloc);
    for (source.line_provenance, 0..) |line, index| {
        if (line != .entry) continue;
        const item = try ranges.getOrPut(alloc, line.entry.entry_id);
        if (!item.found_existing) item.value_ptr.* = .{ .start = index, .end = index + 1 } else item.value_ptr.end = index + 1;
    }
    var values = ranges.valueIterator();
    while (values.next()) |range| {
        while (range.end < source.line_provenance.len and (source.line_provenance[range.end] == .block_separator or source.line_provenance[range.end] == .boundary_blank)) range.end += 1;
    }
    return ranges;
}

fn sourceLineByte(source: *const TranscriptPreparationSource, line: usize) usize {
    return if (line < source.hard_line_starts.len) source.hard_line_starts[line] else source.bytes.len;
}

fn remapPublicationByte(source: *const TranscriptPreparationSource, positions: []const usize, byte: usize) usize {
    if (byte >= source.bytes.len) return positions[positions.len - 1];
    var line: usize = 0;
    for (source.hard_line_starts, 0..) |start, index| {
        if (start > byte) break;
        line = index;
    }
    return positions[line] + byte - source.hard_line_starts[line];
}

fn publicationLineAt(source: *const TranscriptPreparationSource, byte: usize) usize {
    if (byte >= source.bytes.len) return source.hard_line_starts.len;
    var line: usize = 0;
    for (source.hard_line_starts, 0..) |start, index| {
        if (start > byte) break;
        line = index;
    }
    return line;
}

/// Keeps only projections already owned by the committed flow. The recorded
/// store remains capped; successful frame receipts own their eventual release.
pub fn preservePublicationEntries(
    alloc: Allocator,
    before: *const TranscriptPreparationSource,
    next: *TranscriptPreparationSource,
    entry_ids: []const u32,
    publication_limit: ?usize,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    try build_checkpoint.poll(checkpoint);
    if (entry_ids.len == 0) return;
    try next.ensureLineIndexInterruptible(alloc, checkpoint);
    var old_ranges = try publicationRanges(alloc, before);
    defer old_ranges.deinit(alloc);
    var next_ranges = try publicationRanges(alloc, next);
    defer next_ranges.deinit(alloc);
    const Edit = struct {
        at: usize,
        end: usize,
        old: PublicationRange,
        old_end_byte: usize,
        following_new_entry: bool = false,
        fn less(_: void, a: @This(), b: @This()) bool {
            return a.at < b.at or (a.at == b.at and a.old.start < b.old.start);
        }
    };
    var edits: std.ArrayList(Edit) = .empty;
    defer edits.deinit(alloc);
    const following_positions = try alloc.alloc(usize, before.line_provenance.len + 1);
    defer alloc.free(following_positions);
    var first_new = next.hard_line_starts.len;
    for (next.line_provenance, 0..) |line, index| {
        if (line == .entry and !old_ranges.contains(line.entry.entry_id)) {
            first_new = index;
            break;
        }
    }
    following_positions[before.line_provenance.len] = first_new;
    var reverse = before.line_provenance.len;
    while (reverse > 0) {
        reverse -= 1;
        try build_checkpoint.tick(checkpoint);
        var at = following_positions[reverse + 1];
        if (before.line_provenance[reverse] == .entry) {
            if (next_ranges.get(before.line_provenance[reverse].entry.entry_id)) |range| at = @min(at, range.start);
        }
        following_positions[reverse] = at;
    }
    for (entry_ids) |id| {
        try build_checkpoint.tick(checkpoint);
        var old = old_ranges.get(id) orelse continue;
        var old_end_byte = sourceLineByte(before, old.end);
        if (publication_limit) |limit| {
            if (std.mem.findScalar(u32, before.publication_entries, id) == null and old_end_byte > limit) {
                if (sourceLineByte(before, old.start) >= limit) continue;
                old_end_byte = limit;
                const end_line = publicationLineAt(before, limit);
                old.end = end_line + @intFromBool(sourceLineByte(before, end_line) < limit);
            }
        }
        old.start = publicationGapStart(before, old.start);
        if (next_ranges.get(id)) |range| {
            try edits.append(alloc, .{ .at = publicationGapStart(next, range.start), .end = range.end, .old = old, .old_end_byte = old_end_byte });
            continue;
        }
        const at = following_positions[old.end];
        try edits.append(alloc, .{ .at = publicationGapStart(next, at), .end = at, .old = old, .old_end_byte = old_end_byte, .following_new_entry = at == first_new and at < next.hard_line_starts.len });
    }
    if (edits.items.len == 0) return;
    sort_utils.sort(Edit, edits.items, {}, Edit.less);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    var provenance: std.ArrayList(transcript_blocks.LineProvenance) = .empty;
    defer provenance.deinit(alloc);
    const positions = try alloc.alloc(usize, next.hard_line_starts.len + 1);
    defer alloc.free(positions);
    var cursor: usize = 0;
    var old_through: usize = 0;
    var publication_owned_end: usize = 0;
    for (edits.items) |edit| {
        while (cursor < edit.at) : (cursor += 1) {
            positions[cursor] = bytes.items.len;
            try bytes.appendSlice(alloc, next.bytes[sourceLineByte(next, cursor)..sourceLineByte(next, cursor + 1)]);
            try provenance.append(alloc, next.line_provenance[cursor]);
        }
        const start = bytes.items.len;
        const old_start = @max(old_through, edit.old.start);
        if (start > 0 and bytes.items[start - 1] != '\n') try bytes.append(alloc, '\n');
        try build_checkpoint.consume(checkpoint, edit.old_end_byte - sourceLineByte(before, old_start));
        try bytes.appendSlice(alloc, before.bytes[sourceLineByte(before, old_start)..edit.old_end_byte]);
        try provenance.appendSlice(alloc, before.line_provenance[old_start..edit.old.end]);
        old_through = edit.old.end;
        publication_owned_end = bytes.items.len;
        if (edit.end < next.hard_line_starts.len and bytes.items.len > 0 and bytes.items[bytes.items.len - 1] != '\n') try bytes.append(alloc, '\n');
        const last_old = before.line_provenance[edit.old.end - 1];
        if (edit.following_new_entry and last_old != .block_separator and last_old != .boundary_blank) {
            try bytes.appendSlice(alloc, next.bytes[sourceLineByte(next, edit.at)..sourceLineByte(next, edit.end)]);
            try provenance.appendSlice(alloc, next.line_provenance[edit.at..edit.end]);
        }
        while (cursor < edit.end) : (cursor += 1) positions[cursor] = start;
    }
    while (cursor < next.hard_line_starts.len) : (cursor += 1) {
        positions[cursor] = bytes.items.len;
        try bytes.appendSlice(alloc, next.bytes[sourceLineByte(next, cursor)..sourceLineByte(next, cursor + 1)]);
        try provenance.append(alloc, next.line_provenance[cursor]);
    }
    positions[cursor] = bytes.items.len;
    var replacement = try prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try bytes.toOwnedSlice(alloc), next.cols, checkpoint);
    errdefer replacement.deinit(alloc);
    const natural_rows = replacement.preview.natural_visual_rows;
    replacement.preview = if (next.bytes.len == 0) before.preview else next.preview;
    replacement.preview.natural_visual_rows = natural_rows;
    replacement.line_provenance = try provenance.toOwnedSlice(alloc);
    replacement.publication_entries = try alloc.dupe(u32, entry_ids);
    replacement.publication_owned_end = publication_owned_end;
    replacement.folded_summary_indices = try alloc.dupe(usize, next.folded_summary_indices);
    for (replacement.folded_summary_indices) |*line| line.* = publicationLineAt(&replacement, remapPublicationByte(next, positions, sourceLineByte(next, line.*)));
    replacement.tail_kind = if (next.bytes.len == 0) before.tail_kind else next.tail_kind;
    replacement.tracked_entry_id = next.tracked_entry_id;
    replacement.tracked_entry_start_line = if (next.tracked_entry_start_line) |line| publicationLineAt(&replacement, remapPublicationByte(next, positions, sourceLineByte(next, line))) else null;
    replacement.replaceable_last_line = next.replaceable_last_line;
    replacement.replaceable_start = remapPublicationByte(next, positions, next.replaceable_start);
    replacement.replaceable_row = next.replaceable_row;
    replacement.welcome_cut_line = if (next.welcome_cut_line) |line| publicationLineAt(&replacement, remapPublicationByte(next, positions, sourceLineByte(next, line))) else null;
    replacement.welcome_boundary = next.welcome_boundary;
    replacement.recorded_entries_authoritative = true;
    replacement.cache_origin_untrimmed = false;
    replacement.finality = try next.finality.clone(alloc);
    if (replacement.finality.mutation_pin_start) |byte| replacement.finality.mutation_pin_start = remapPublicationByte(next, positions, byte);
    if (replacement.finality.assistant_tail_start) |byte| replacement.finality.assistant_tail_start = remapPublicationByte(next, positions, byte);
    if (replacement.finality.tail_start) |byte| replacement.finality.tail_start = remapPublicationByte(next, positions, byte);
    for (@constCast(replacement.finality.tool_turn_floors)) |*floor| floor.start_byte = remapPublicationByte(next, positions, floor.start_byte);
    next.deinit(alloc);
    next.* = replacement;
}

fn checkPublicationProjectionAllocation(alloc: Allocator) !void {
    var before = try prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "old\n\nnew"), 80, null);
    defer before.deinit(alloc);
    const old_lines = [_]transcript_blocks.LineProvenance{
        .{ .entry = .{ .entry_id = 1, .entry_class = .unknown_raw } },
        .block_separator,
        .{ .entry = .{ .entry_id = 2, .entry_class = .unknown_raw } },
    };
    before.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, &old_lines);
    var next = try prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "new"), 80, null);
    defer next.deinit(alloc);
    next.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, old_lines[2..]);
    next.preview.footer_boundary_gap_rows = 1;
    next.preview.cursor_row = 7;
    next.preview.cursor_col = 4;
    next.finality.assistant_tail_start = 0;
    next.tracked_entry_id = 2;
    next.tracked_entry_start_line = 0;
    preservePublicationEntries(alloc, &before, &next, &.{1}, null, null) catch |err| {
        try std.testing.expectEqualStrings("new", next.bytes);
        try std.testing.expectEqual(@as(?usize, 0), next.finality.assistant_tail_start);
        return err;
    };
    try std.testing.expectEqualStrings("old\n\nnew", next.bytes);
    try std.testing.expectEqual(@as(u16, 1), next.preview.footer_boundary_gap_rows);
    try std.testing.expectEqual(@as(u16, 7), next.preview.cursor_row);
    try std.testing.expectEqual(@as(u16, 4), next.preview.cursor_col);
    try std.testing.expectEqual(@as(?usize, 5), next.finality.assistant_tail_start);
    try std.testing.expectEqual(@as(?usize, 2), next.tracked_entry_start_line);
}

fn testSourceHoldingOnly(alloc: Allocator, comptime array_name: []const u8) !TranscriptPreparationSource {
    var source = TranscriptPreparationSource{
        .bytes = &.{},
        .folded_summary_indices = &.{},
        .preview = .{ .natural_visual_rows = 0 },
        .tail_kind = null,
        .tracked_entry_id = null,
        .tracked_entry_start_line = null,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = 1,
        .welcome_cut_line = null,
        .welcome_boundary = null,
        .cols = 80,
    };
    const Element = @typeInfo(@TypeOf(@field(source, array_name))).pointer.child;
    const array = try alloc.alloc(Element, 1);
    if (Element == u8) array[0] = 'x';
    @field(source, array_name) = array;
    return source;
}

test "a prepared source frees each array it owns, shared or not" {
    const alloc = std.testing.allocator;
    inline for (source_array_names) |array_name| {
        var unshared = try testSourceHoldingOnly(alloc, array_name);
        unshared.deinit(alloc);

        var shared = try testSourceHoldingOnly(alloc, array_name);
        try shared.share(alloc);
        var lent = try shared.clone(alloc);
        shared.deinit(alloc);
        lent.deinit(alloc);
    }
}

test "rewrite publication preserves preceding gaps without committing a new separator" {
    const alloc = std.testing.allocator;
    var before = try prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "live\n\nold"), 80, null);
    defer before.deinit(alloc);
    const old_lines = [_]transcript_blocks.LineProvenance{
        .{ .entry = .{ .entry_id = 1, .entry_class = .tool_status } }, .block_separator,
        .{ .entry = .{ .entry_id = 2, .entry_class = .unknown_raw } },
    };
    before.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, &old_lines);
    var next = try prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "live\n\nnew"), 80, null);
    defer next.deinit(alloc);
    var next_lines = old_lines;
    next_lines[2].entry.entry_id = 3;
    next.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, &next_lines);
    try preservePublicationEntries(alloc, &before, &next, &.{2}, null, null);
    try std.testing.expectEqualStrings("live\n\nold\n\nnew", next.bytes);
    try std.testing.expectEqual(@as(usize, "live\n\nold".len), next.publication_owned_end);
    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "live", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "new", .class = .unknown_raw } },
    };
    const host = .{ .notebook = .{ .entries = .{ .items = &entries } } };
    var identity = try RetentionIdentity.capture(&host, alloc, &next);
    defer identity.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 4), identity.publication_release_floor);
    _ = try identity.retainPrefix(alloc, &entries, "live\n\nold\n", 80);
    try std.testing.expectEqual(@as(u32, 3), identity.publication_release_floor);
    try std.testing.expectEqual(@as(usize, 1), identity.text_extents.len);
}

test "rewrite publication prefix receipts exclude unpainted raw and assistant text" {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    for ([_]bool{ false, true }) |assistant| {
        var runtime = Runtime{ .layout = .{ .cols = 80, .rows = 12, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 } };
        defer runtime.deinit(alloc);
        var metrics: types.Metrics = .{};
        const text = "1. FIRST\n2. UNPAINTED\n";
        const id = if (assistant) try runtime.streamAssistantChunk(alloc, &metrics, text) else try runtime.appendRawTranscriptEntryClassified(alloc, text, .unknown_raw);
        var source = try prepareRetentionSource(&runtime, alloc);
        defer source.deinit(alloc);
        try std.testing.expect(source.hard_line_starts.len > 1);
        const prefix = source.bytes[0..source.hard_line_starts[1]];
        var identity = try RetentionIdentity.capture(&runtime, alloc, &source);
        defer identity.deinit(alloc);
        _ = try identity.retainPrefix(alloc, runtime.notebook.entries.items, prefix, 80);
        const extent = for (identity.text_extents) |extent| {
            if (extent.entry_id == id) break extent;
        } else return error.MissingPublishedExtent;
        try std.testing.expect(extent.bytes <= std.mem.find(u8, text, "2. UNPAINTED").?);
        try std.testing.expectEqual(@as(usize, 1), identity.lines.len);
    }
}

test "rewrite publication projection preserves preview and finality across allocation failure" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkPublicationProjectionAllocation, .{});
}

/// Maps boundaries through the producer's retained version of the same source:
/// the entries that survive, whole. Entry identity, not rendered text
/// equality, determines which rows survive.
pub const RetentionRebase = struct {
    before: *const TranscriptPreparationSource,
    retained: *const TranscriptPreparationSource,
    retained_ranges: std.AutoHashMapUnmanaged(EntryIdentity, Range) = .empty,

    const EntryIdentity = @FieldType(transcript_blocks.LineProvenance, "entry");
    const Range = struct { start: usize, end: usize };

    pub fn init(alloc: Allocator, before: *const TranscriptPreparationSource, retained: *const TranscriptPreparationSource) !RetentionRebase {
        var result = RetentionRebase{ .before = before, .retained = retained };
        errdefer result.deinit(alloc);
        for (retained.line_provenance, 0..) |identity, index| {
            if (identity != .entry) continue;
            const range = try result.retained_ranges.getOrPut(alloc, identity.entry);
            if (!range.found_existing) range.value_ptr.* = .{ .start = index, .end = index + 1 } else range.value_ptr.end = index + 1;
        }
        return result;
    }

    pub fn deinit(self: *RetentionRebase, alloc: Allocator) void {
        self.retained_ranges.deinit(alloc);
    }

    pub fn line(self: RetentionRebase, old_line: usize) usize {
        if (old_line >= self.before.line_provenance.len) return self.retained.hard_line_starts.len;
        var probe = old_line;
        while (probe < self.before.line_provenance.len) : (probe += 1) {
            const identity = self.before.line_provenance[probe];
            if (identity != .entry) continue;
            const range = self.retained_ranges.get(identity.entry) orelse {
                // Skip the entire absent entry, not a retained-document scan for
                // each of its old rendered rows.
                while (probe + 1 < self.before.line_provenance.len and
                    std.meta.eql(self.before.line_provenance[probe + 1], identity)) : (probe += 1)
                {}
                continue;
            };
            const start = range.start;
            const new_end = range.end;
            if (probe != old_line) {
                const previous = self.before.line_provenance[old_line];
                if (previous == .entry and previous.entry.projection_part == .group_header and identity.entry.projection_part == .group_child) return start -| 1;
                return if (self.before.line_provenance[old_line] == .block_separator)
                    start -| @min(probe - old_line, start)
                else
                    start;
            }
            var old_start = probe;
            while (old_start > 0 and std.meta.eql(self.before.line_provenance[old_start - 1], identity)) : (old_start -= 1) {}
            const ordinal = old_line - old_start;
            return @min(new_end, start + ordinal);
        }
        return self.retained.hard_line_starts.len;
    }

    pub fn visual(self: RetentionRebase, old_offset: u32) u32 {
        const offsets = self.before.transcript_visual_row_offsets;
        if (offsets.len == 0) return 0;
        var old_line: usize = 0;
        while (old_line + 1 < offsets.len and offsets[old_line + 1] <= old_offset) : (old_line += 1) {}
        const new_line = self.line(old_line);
        const new_offsets = self.retained.transcript_visual_row_offsets;
        if (new_offsets.len == 0) return 0;
        const base = new_offsets[@min(new_line, new_offsets.len - 1)];
        if (old_line < self.before.line_provenance.len and new_line < self.retained.line_provenance.len and
            !std.meta.eql(self.before.line_provenance[old_line], self.retained.line_provenance[new_line])) return base;
        const partial = old_offset -| offsets[old_line];
        return base + if (new_line < self.retained.transcript_line_visual_rows.len)
            @min(partial, self.retained.transcript_line_visual_rows[new_line] -| 1)
        else
            @as(u32, 0);
    }

    pub fn byte(self: RetentionRebase, old_offset: usize) usize {
        if (old_offset >= self.before.bytes.len) return self.retained.bytes.len;
        var old_line: usize = 0;
        for (self.before.hard_line_starts, 0..) |start, index| {
            if (start > old_offset) break;
            old_line = index;
        }
        const new_line = self.line(old_line);
        if (new_line >= self.retained.hard_line_starts.len) return self.retained.bytes.len;
        const start = self.retained.hard_line_starts[new_line];
        const end = if (new_line + 1 < self.retained.hard_line_starts.len) self.retained.hard_line_starts[new_line + 1] else self.retained.bytes.len;
        if (old_line < self.before.line_provenance.len and new_line < self.retained.line_provenance.len and
            !std.meta.eql(self.before.line_provenance[old_line], self.retained.line_provenance[new_line])) return start;
        return start + @min(old_offset - self.before.hard_line_starts[old_line], end - start);
    }
};

test "retention rebase uses entry identity for duplicate content" {
    const alloc = std.testing.allocator;
    var before = try prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "same\nsame\nsame\nsame"), 80, null);
    defer before.deinit(alloc);
    var retained = try prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "same\nsame"), 80, null);
    defer retained.deinit(alloc);
    const provenance = [_]transcript_blocks.LineProvenance{
        .{ .entry = .{ .entry_id = 1, .entry_class = .unknown_raw } },
        .{ .entry = .{ .entry_id = 2, .entry_class = .unknown_raw } },
        .{ .entry = .{ .entry_id = 3, .entry_class = .unknown_raw } },
        .{ .entry = .{ .entry_id = 4, .entry_class = .unknown_raw } },
    };
    before.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, &provenance);
    retained.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, provenance[2..]);
    var mapping = try RetentionRebase.init(alloc, &before, &retained);
    defer mapping.deinit(alloc);
    for ([_]u32{ 0, 0, 0, 1, 2 }, 0..) |expected, offset| {
        try std.testing.expectEqual(expected, mapping.visual(@intCast(offset)));
        try std.testing.expectEqual(@as(usize, expected), mapping.line(offset));
    }
    try std.testing.expectEqual(@as(usize, 0), mapping.byte(2));
    try std.testing.expectEqual(@as(usize, 2), mapping.byte(12));
    try std.testing.expectEqual(retained.bytes.len, mapping.byte(before.bytes.len));
}

test "retention rebase deleted soft wrapped entry does not transfer partial rows" {
    const alloc = std.testing.allocator;
    var before = try prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "abcdefghi\njklmnopqr"), 3, null);
    defer before.deinit(alloc);
    var after = try prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "jklmnopqr"), 3, null);
    defer after.deinit(alloc);
    const provenance = [_]transcript_blocks.LineProvenance{
        .{ .entry = .{ .entry_id = 1, .entry_class = .unknown_raw } },
        .{ .entry = .{ .entry_id = 2, .entry_class = .unknown_raw } },
    };
    before.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, &provenance);
    after.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, provenance[1..]);
    var mapping = try RetentionRebase.init(alloc, &before, &after);
    defer mapping.deinit(alloc);
    for (0..4) |offset| try std.testing.expectEqual(@as(u32, 0), mapping.visual(@intCast(offset)));
    try std.testing.expectEqual(@as(usize, 0), mapping.byte(6));
}

test "retention rebase indexes a large removed entry run once" {
    const alloc = std.testing.allocator;
    var before = try prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, text_utils.repeat("x\n", 20_000)), 80, null);
    defer before.deinit(alloc);
    var after = try prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, text_utils.repeat("x\n", 10_000)), 80, null);
    defer after.deinit(alloc);
    const old_lines = try alloc.alloc(transcript_blocks.LineProvenance, 20_000);
    before.line_provenance = old_lines;
    for (old_lines, 0..) |*identity, index| identity.* = .{ .entry = .{ .entry_id = if (index < 10_000) 1 else 2, .entry_class = .unknown_raw } };
    after.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, old_lines[10_000..]);
    var mapping = try RetentionRebase.init(alloc, &before, &after);
    defer mapping.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 1), mapping.retained_ranges.count());
    for ([_]usize{ 0, 9_999, 10_000, 19_999, 20_000 }) |line_index| {
        try std.testing.expectEqual(line_index -| 10_000, mapping.line(line_index));
    }
}

pub fn prepareTranscriptSourceWithFocusedEntry(
    self: anytype,
    alloc: Allocator,
    focused_entry_id: u32,
) !TranscriptPreparationSource {
    return prepareTranscriptSourceInternal(self, alloc, focused_entry_id, focused_entry_id, null, false, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn prepareTranscriptSourceOmittingEntry(
    self: anytype,
    alloc: Allocator,
    omitted_entry_id: u32,
) !TranscriptPreparationSource {
    return prepareTranscriptSourceInternal(self, alloc, null, null, omitted_entry_id, false, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

/// Prepares the compact transcript while omitting `omitted_entry_id` from its
/// tool group projection too (reusing the memo prefix before that group
/// without mutating the normal screen's memo).
pub fn prepareTranscriptSourceOmittingToolGroupEntry(
    self: anytype,
    alloc: Allocator,
    omitted_entry_id: u32,
) !TranscriptPreparationSource {
    return prepareTranscriptSourceInternal(self, alloc, null, null, omitted_entry_id, true, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn prepareTranscriptSourceInterruptible(
    self: anytype,
    alloc: Allocator,
    tracked_entry_id: ?u32,
    focused_entry_id: ?u32,
    omitted_entry_id: ?u32,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !TranscriptPreparationSource {
    return prepareTranscriptSourceInternal(
        self,
        alloc,
        tracked_entry_id,
        focused_entry_id,
        omitted_entry_id,
        false,
        checkpoint,
    );
}

/// A read-only compact render that resumes from a kept frozen prefix and
/// supplies actions only for the entries after it. Returns null when the
/// prefix cannot be reused, so the caller falls back to a full projection.
pub fn renderCompactTranscriptBytesFromResumedPrefix(
    self: anytype,
    alloc: Allocator,
) !?[]u8 {
    const Shell = @TypeOf(self.*);
    if (comptime !(@hasField(Shell, "preparation_read_only") and
        @hasDecl(Shell, "borrowedDerived") and
        @hasDecl(Shell, "borrowedFrozenPrefix")))
    {
        return null;
    }
    if (!self.preparation_read_only or self.layout.cols == 0) return null;
    const entries = self.notebook.entries.items;
    if (entries.len == 0) return null;
    const styles = self.command_output_render.styles;
    const boundary = frozen_prefix.boundary(entries);
    if (boundary == 0) return null;
    const source = self.borrowedDerived();
    const memo = &source.memo;
    const covered = memo.covered(alloc, projectionKey(self), entries);
    if (covered == 0 or covered > memo.actions().len or memo.actions().len < boundary) return null;
    var floors = source.currentFloors();
    floors.merge(self.notebook.derived.currentFloors());
    const plan = derived.plan(.{
        .floors = floors,
        .covered = covered,
        .count = entries.len,
        .kept = memo.ids.items.len,
        .boundary = boundary,
        .focus = null,
        .kept_focus = if (covered > 0) memo.focus else null,
        .queued = queuedCalls(self),
        .kept_queued = if (covered > 0) memo.queued else null,
        .appended_output_only = false,
    });
    const from = switch (plan) {
        .reuse => return null,
        .overrides_from => |index| index,
        .rebuild_from => |index| index,
    };
    const start = try tool_group_projection.incrementalRebuildStart(
        alloc,
        entries,
        self.notebook.tool_details.items,
        from,
        null,
    ) orelse from;
    if (start > covered or start > memo.actions().len) return null;

    const store = self.borrowedFrozenPrefix();
    var prefix: ?*const transcript_blocks.PreparationResume = null;
    for ([_]frozen_prefix.Mode{ .compact, .prepared }) |mode| {
        const candidate = store.valid(mode, entries, memo.actions(), self.layout.cols, styles, boundary) orelse continue;
        if (candidate.entry_count > start) continue;
        prefix = candidate;
        break;
    }
    const prefix_state = prefix orelse return null;
    const resume_start = prefix_state.entry_count;
    if (blockCrossesPrefixBoundary(entries, self.notebook.command_output_blocks.items, resume_start)) return null;

    var suffix = try tool_group_projection.buildStyledFocusedInterruptible(
        alloc,
        entries[start..],
        self.notebook.tool_details.items,
        self.layout.cols,
        null,
        collapseToolCalls(self),
        transcript_store.replyFollows(self),
        projectionStyle(self),
        styles,
        null,
    );
    defer suffix.deinit(alloc);
    const overrides_start = reusableOverridesEnd(memo, entries, start, @min(floors.lowest(), covered));
    var overrides = try commandOutputOverridesFrom(self, alloc, overrides_start, .render, null);
    defer derived.freeOverrides(alloc, &overrides);
    applyOverrides(&suffix, start, memo.overrides.items, overrides_start);
    applyOverrides(&suffix, start, overrides.items, entries.len);

    const prefix_actions = memo.actions()[resume_start..start];
    var actions: std.ArrayList(transcript_blocks.EntryRenderAction) = .empty;
    defer actions.deinit(alloc);
    try actions.ensureTotalCapacity(alloc, prefix_actions.len + suffix.entry_actions.items.len);
    actions.appendSliceAssumeCapacity(prefix_actions);
    actions.appendSliceAssumeCapacity(suffix.entry_actions.items);
    return try transcript_blocks.renderEntriesWithProjectionSuffixToBytesResumable(
        alloc,
        entries,
        self.layout.cols,
        styles,
        actions.items,
        resume_start,
        prefix_state,
    );
}

fn blockCrossesPrefixBoundary(
    entries: []const transcript_blocks.TranscriptEntry,
    blocks: []const command_output_runtime.CommandOutputBlock,
    prefix_count: usize,
) bool {
    if (prefix_count == 0 or blocks.len == 0) return false;
    var ascending = true;
    for (entries[1..], 1..) |entry, index| {
        if (entry.id() <= entries[index - 1].id()) {
            ascending = false;
            break;
        }
    }
    const Shown = struct {
        fn record(
            all: []const transcript_blocks.TranscriptEntry,
            index: usize,
            count: usize,
            before: *bool,
            after: *bool,
        ) void {
            if (index < count) {
                if (derived.rawClass(all[index]) != .command_output) before.* = true;
            } else {
                after.* = true;
            }
        }

        fn note(
            all: []const transcript_blocks.TranscriptEntry,
            ordered: bool,
            id: u32,
            count: usize,
            before: *bool,
            after: *bool,
        ) void {
            if (ordered) {
                var low: usize = 0;
                var high = all.len;
                while (low < high) {
                    const middle = low + (high - low) / 2;
                    const current = all[middle].id();
                    if (current == id) {
                        record(all, middle, count, before, after);
                        return;
                    }
                    if (current < id) low = middle + 1 else high = middle;
                }
                return;
            }
            // When entries are not strictly ascending, duplicate IDs can exist
            // on both sides of `count`; inspect every matching index.
            for (all, 0..) |entry, index| {
                if (entry.id() == id) record(all, index, count, before, after);
            }
        }
    };
    for (blocks) |block| {
        var non_output_before = false;
        var shown_after = false;
        if (block.entry_id) |id| Shown.note(entries, ascending, id, prefix_count, &non_output_before, &shown_after);
        for (block.live_entry_ids.items) |id| Shown.note(entries, ascending, id, prefix_count, &non_output_before, &shown_after);
        for (block.source_entry_ids.items) |id| Shown.note(entries, ascending, id, prefix_count, &non_output_before, &shown_after);
        for (block.lines.items) |line| {
            if (line.entry_id) |id| Shown.note(entries, ascending, id, prefix_count, &non_output_before, &shown_after);
        }
        for (block.pruned_ranges.items) |range| {
            Shown.note(entries, ascending, range.anchor_entry_id, prefix_count, &non_output_before, &shown_after);
        }
        if (non_output_before and shown_after) return true;
    }
    return false;
}

pub fn renderCompactTranscriptBytes(
    self: anytype,
    alloc: Allocator,
) ![]u8 {
    const styles = self.command_output_render.styles;
    var projection = takeProjection(self, alloc, null, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
    defer projection.deinit(alloc);
    const actions = projection.actions();
    const plan = planFrozenPrefix(self, .compact, actions, self.layout.cols);
    var captured: ?transcript_blocks.PreparationResume = null;
    defer if (captured) |*value| value.deinit(alloc);
    const bytes = try transcript_blocks.renderEntriesWithProjectionToBytesResumable(
        alloc,
        self.notebook.entries.items,
        self.layout.cols,
        styles,
        actions,
        plan.resume_from,
        plan.capture_at,
        if (plan.capture_at != null) &captured else null,
    );
    errdefer alloc.free(bytes);
    if (prefix_oracle and plan.resume_from != null) {
        const oracle_alloc = oracleAllocator(alloc);
        const full = try transcript_blocks.renderEntriesWithProjectionToBytes(oracle_alloc, self.notebook.entries.items, self.layout.cols, styles, actions);
        defer oracle_alloc.free(full);
        if (!std.mem.eql(u8, full, bytes)) {
            debug_trace.logf(
                "frozen_prefix",
                "oracle mismatch compact entries={d} full_bytes={d} resumed_bytes={d}",
                .{ self.notebook.entries.items.len, full.len, bytes.len },
            );
            return error.TranscriptOracleMismatch;
        }
    }
    if (plan.store) |store| {
        if (!store.read_only) {
            if (captured) |value| {
                store.store(.compact, plan.capture_key, value, alloc);
                captured = null;
            }
        }
    }
    return bytes;
}

/// Takes ownership of a bounded full-transcript visual window and prepares it
/// for the ordinary transcript surface painter. Ctrl-O uses this only after
/// the full document source has selected its current visual window.
pub fn prepareFullTranscriptViewportSource(
    self: anytype,
    alloc: Allocator,
    bytes: []u8,
) !TranscriptPreparationSource {
    return prepareFullTranscriptViewportSourceInterruptible(self, alloc, bytes, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn prepareFullTranscriptViewportSourceInterruptible(
    self: anytype,
    alloc: Allocator,
    bytes: []u8,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !TranscriptPreparationSource {
    errdefer alloc.free(bytes);
    const line_provenance = if (observationEnabled(self, alloc))
        try unattributedLineProvenance(alloc, bytes)
    else
        &.{};
    errdefer if (line_provenance.len > 0) alloc.free(line_provenance);
    const tail_kind = tailVisibleBlockKind(self.notebook.entries.items);
    const preview = try transcriptFlowPreviewFromSourceInterruptible(
        self,
        alloc,
        bytes,
        &.{},
        0,
        false,
        tail_kind,
        null,
        null,
        checkpoint,
    );
    return .{
        .bytes = bytes,
        .folded_summary_indices = try alloc.alloc(usize, 0),
        .line_provenance = line_provenance,
        .preview = preview,
        .tail_kind = tail_kind,
        .tracked_entry_id = null,
        .tracked_entry_start_line = null,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = self.replaceable_row,
        .welcome_cut_line = null,
        .welcome_boundary = null,
        .cols = self.layout.cols,
        .collapse_tool_calls = collapseToolCalls(self),
    };
}

/// Takes ownership of one bounded width-rendered full-transcript window and
/// builds its reusable line index once on the page worker.
pub fn prepareIndexedFullTranscriptWindowSourceInterruptible(
    alloc: Allocator,
    bytes: []u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !TranscriptPreparationSource {
    var source = TranscriptPreparationSource{
        .bytes = bytes,
        .folded_summary_indices = &.{},
        .preview = .{ .natural_visual_rows = 0 },
        .tail_kind = null,
        .tracked_entry_id = null,
        .tracked_entry_start_line = null,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = 1,
        .welcome_cut_line = null,
        .welcome_boundary = null,
        .cols = cols,
    };
    errdefer source.deinit(alloc);
    try source.ensureLineIndexInterruptible(alloc, checkpoint);
    const total_rows = if (source.transcript_visual_row_offsets.len > 0)
        source.transcript_visual_row_offsets[source.transcript_visual_row_offsets.len - 1]
    else
        0;
    source.preview.natural_visual_rows = @intCast(@min(
        total_rows,
        std.math.maxInt(u16),
    ));
    return source;
}

fn prepareTranscriptSourceInternal(
    self: anytype,
    alloc: Allocator,
    tracked_entry_id: ?u32,
    focused_entry_id: ?u32,
    omitted_entry_id: ?u32,
    omit_from_tool_groups: bool,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !TranscriptPreparationSource {
    var bytes: []u8 = &.{};
    errdefer if (bytes.len > 0) alloc.free(bytes);
    var folded_summary_indices: []usize = &.{};
    errdefer if (folded_summary_indices.len > 0) alloc.free(folded_summary_indices);
    var line_provenance: []const transcript_blocks.LineProvenance = &.{};
    errdefer if (line_provenance.len > 0) alloc.free(line_provenance);
    var trailing_boundary_blank_rows: u16 = 0;
    var tracked_entry_start_line: ?usize = null;
    var replaceable_entry_start_byte: ?usize = null;
    var rendered_from_entries = false;
    var rendered_tail_kind: ?transcript_blocks.TranscriptBlockKind = null;
    // The frozen prefix this preparation resumed from, and the one it
    // captured. The capture replaces the slot only after the line index is
    // built from the old slot's lines.
    var prefix_store: ?*frozen_prefix.FrozenPrefix = null;
    var prefix_lines: ?*const frozen_prefix.Lines = null;
    var flow_prefix: FlowPrefixIdentity = .{};
    var captured: ?transcript_blocks.PreparationResume = null;
    defer if (captured) |*value| value.deinit(alloc);
    var captured_key: u64 = 0;

    // With no entry or no width there is nothing to project, and no command
    // output override either.
    var projection: ?TakenProjection = null;
    defer if (projection) |*value| value.deinit(alloc);
    if (self.notebook.entries.items.len > 0 and self.layout.cols > 0) {
        projection = if (omit_from_tool_groups and omitted_entry_id != null)
            try takeProjectionOmittingEntryFromMemo(self, alloc, focused_entry_id, omitted_entry_id.?, checkpoint)
        else
            try takeProjection(self, alloc, focused_entry_id, checkpoint);
    }
    const entry_actions: []const transcript_blocks.EntryRenderAction = if (projection) |*value| value.actions() else &.{};

    var finality: transcript_release.Candidates = .{};
    errdefer finality.deinit(alloc);
    if ((self.notebook.entries.items.len > 0 or self.assistant_tail.items.len > 0) and self.layout.cols > 0) {
        rendered_from_entries = true;
        const capture_provenance = true;
        const replaceable_entry_id: ?u32 = if (self.notebook.replaceable_last_line and
            self.notebook.entries.items.len > 0 and
            self.notebook.entries.items[self.notebook.entries.items.len - 1] == .raw_bytes)
            self.notebook.entries.items[self.notebook.entries.items.len - 1].raw_bytes.id
        else
            null;
        var finality_nominations = try collectFinalityNominations(
            self,
            alloc,
            omitted_entry_id,
            entry_actions,
            checkpoint,
        );
        defer finality_nominations.deinit(alloc);
        const finality_entry_ids = try alloc.alloc(u32, finality_nominations.items.len);
        defer alloc.free(finality_entry_ids);
        const finality_entry_floor_bytes = try alloc.alloc(?usize, finality_nominations.items.len);
        defer alloc.free(finality_entry_floor_bytes);
        for (finality_nominations.items, 0..) |nomination, index| {
            finality_entry_ids[index] = nomination.entry_id;
            finality_entry_floor_bytes[index] = null;
        }
        const summary_entry_ids = try alloc.alloc(?u32, self.notebook.folded_command_blocks.items.len);
        defer alloc.free(summary_entry_ids);
        for (self.notebook.folded_command_blocks.items, 0..) |block, index| {
            summary_entry_ids[index] = block.summary_entry_id;
        }

        // A focused or omitted entry changes how this one preparation shows
        // that entry. One inside the prefix would change the prefix, so the
        // preparation then neither uses nor replaces it. One after it, such
        // as the running tool's row, leaves the prefix as it is, and the
        // key's actions catch a projection that differs before it.
        const limit = frozen_prefix.boundary(self.notebook.entries.items);
        const plan: PrefixPlan = if (entryBefore(self.notebook.entries.items, focused_entry_id, limit) or
            entryBefore(self.notebook.entries.items, omitted_entry_id, limit))
            .{}
        else
            planFrozenPrefix(self, .prepared, entry_actions, self.layout.cols);
        prefix_store = plan.store;
        if (plan.resume_from) |resume_from| {
            prefix_lines = plan.store.?.lines(.prepared);
            flow_prefix = .{
                .id = plan.store.?.slotId(.prepared),
                .len = resume_from.bytes.len,
            };
        }
        captured_key = plan.capture_key;
        // Preview pausing is active only when the interactive TUI frame sets
        // `tail_preview_max_rows`, so `fx ask` and temporary/retention source
        // preparations never pause blocks or mutate live pause state.
        const tail_preview_max_rows: ?u16 = if (comptime @hasField(@TypeOf(self.*), "tail_preview_max_rows"))
            self.tail_preview_max_rows
        else
            null;
        const tail_block_previews: ?*transcript_blocks.TailBlockPreviewState = if (comptime @hasField(@TypeOf(self.*), "tail_block_previews"))
            if (tail_preview_max_rows != null) &self.tail_block_previews else null
        else
            null;
        const self_read_only = if (comptime @hasField(@TypeOf(self.*), "preparation_read_only")) self.preparation_read_only else false;
        const render_options: transcript_blocks.TranscriptPreparationOptions = .{
            .target_entry_id = tracked_entry_id,
            .target_byte_entry_id = replaceable_entry_id,
            .finality_entry_ids = finality_entry_ids,
            .finality_entry_floor_bytes = finality_entry_floor_bytes,
            .omitted_entry_id = omitted_entry_id,
            .folded_summary_entry_ids = summary_entry_ids,
            .capture_provenance = capture_provenance,
            .entry_actions = entry_actions,
            .tail = self.assistant_tail.items,
            .tail_last_line = self.tail_last_line,
            .tail_preview_max_rows = tail_preview_max_rows,
            .tail_block_previews = tail_block_previews,
            .read_only_tail_previews = self_read_only or (prefix_store != null and prefix_store.?.read_only),
        };
        var resumable_options = render_options;
        if (prefix_store) |store| {
            if (!store.read_only) store.assistant_wrap_cache.last_wrap_reused = false;
        }
        resumable_options.assistant_wrap_cache = if (prefix_store) |store|
            if (store.read_only) null else &store.assistant_wrap_cache
        else
            null;
        resumable_options.resume_from = plan.resume_from;
        resumable_options.capture_at = plan.capture_at;
        resumable_options.captured = if (plan.capture_at != null) &captured else null;
        var rendered = try transcript_blocks.renderEntriesForPreparationInterruptible(
            alloc,
            self.notebook.entries.items,
            self.layout.cols,
            self.command_output_render.styles,
            resumable_options,
            checkpoint,
        );
        const used_wrap_cache = if (resumable_options.assistant_wrap_cache) |cache| cache.last_wrap_reused else false;
        if (prefix_oracle and (plan.resume_from != null or used_wrap_cache)) {
            errdefer rendered.deinit(alloc);
            try checkPreparedAgainstFull(self, alloc, &rendered, render_options, checkpoint);
        }
        bytes = rendered.bytes;
        folded_summary_indices = rendered.folded_summary_indices;
        line_provenance = rendered.line_provenance;
        trailing_boundary_blank_rows = rendered.trailing_boundary_blank_rows;
        tracked_entry_start_line = rendered.target_entry_start_line;
        replaceable_entry_start_byte = rendered.target_entry_start_byte;
        rendered_tail_kind = rendered.tail_emitted_kind;
        var tool_turn_floors: std.ArrayList(transcript_release.ToolTurnFloor) = .empty;
        errdefer tool_turn_floors.deinit(alloc);
        for (finality_nominations.items, 0..) |nomination, index| {
            const floor_byte = finality_entry_floor_bytes[index] orelse blk: {
                // An empty assistant tail contributes no mutable rendered
                // bytes, so the complete prepared flow is final. Other empty
                // nominations remain conservative because their state may
                // still mutate an earlier rendered entry.
                const fallback = switch (nomination.kind) {
                    .assistant_tail => bytes.len,
                    .mutation_pin, .tool_turn => 0,
                };
                debug_trace.logf(
                    "scroll",
                    "finality_nomination_empty entry_id={d} kind={s} fallback={d}",
                    .{ nomination.entry_id, @tagName(nomination.kind), fallback },
                );
                break :blk fallback;
            };
            switch (nomination.kind) {
                .mutation_pin => finality.mutation_pin_start = floor_byte,
                .assistant_tail => finality.assistant_tail_start = @min(bytes.len, floor_byte),
                .tool_turn => try tool_turn_floors.append(alloc, .{
                    .turn_id = nomination.turn_id,
                    .start_byte = floor_byte,
                }),
            }
        }
        finality.tail_start = rendered.tail_start_byte;
        finality.tool_turn_floors = try tool_turn_floors.toOwnedSlice(alloc);
    } else {
        bytes = try alloc.dupe(u8, self.notebook.transcript.items);
        folded_summary_indices = try alloc.alloc(usize, self.notebook.folded_command_blocks.items.len);
        for (self.notebook.folded_command_blocks.items, 0..) |block, index| {
            folded_summary_indices[index] = block.summary_transcript_index;
        }
        if (observationEnabled(self, alloc)) {
            line_provenance = try unattributedLineProvenance(alloc, bytes);
        }
    }

    var replaceable_last_line = self.notebook.replaceable_last_line;
    var replaceable_start = self.notebook.replaceable_start;
    if (replaceable_last_line and self.notebook.entries.items.len > 0) {
        const tail = self.notebook.entries.items[self.notebook.entries.items.len - 1];
        switch (tail) {
            .raw_bytes => {
                if (replaceable_entry_start_byte) |start| {
                    replaceable_start = start;
                } else {
                    replaceable_last_line = false;
                    replaceable_start = 0;
                }
            },
            else => {
                replaceable_last_line = false;
                replaceable_start = 0;
            },
        }
    }

    const tail_start = if (rendered_from_entries)
        0
    else
        cappedTailStart(bytes, self.notebook.max_transcript_bytes);
    const cache_origin_untrimmed = tail_start == 0 and omitted_entry_id == null and
        (rendered_from_entries or self.notebook.transcript_cache_origin_untrimmed);
    const retained_len = bytes.len - tail_start;
    const removed_line_count = std.mem.count(u8, bytes[0..tail_start], "\n");
    const retained_origin_is_line_start =
        tail_start == 0 or bytes[tail_start - 1] == '\n';
    for (folded_summary_indices) |*summary_index| {
        if (summary_index.* == 0) continue;
        summary_index.* = if (rebaseLineIndexForCappedTail(
            summary_index.* - 1,
            retained_len,
            removed_line_count,
            retained_origin_is_line_start,
        )) |line_index|
            line_index + 1
        else
            0;
    }
    if (tracked_entry_start_line) |line_index| {
        tracked_entry_start_line = rebaseLineIndexForCappedTail(
            line_index,
            retained_len,
            removed_line_count,
            retained_origin_is_line_start,
        );
    }
    if (replaceable_last_line) {
        if (retained_len == 0 or replaceable_start >= bytes.len) {
            replaceable_last_line = false;
            replaceable_start = 0;
        } else if (replaceable_start > tail_start) {
            replaceable_start -= tail_start;
        } else {
            replaceable_start = 0;
        }
    }
    if (tail_start > 0) {
        const capped = try alloc.dupe(u8, bytes[tail_start..]);
        if (line_provenance.len > 0) {
            const rebased = try rebaseLineProvenanceForCappedTail(
                alloc,
                line_provenance,
                capped,
                removed_line_count,
                retained_origin_is_line_start,
            );
            alloc.free(line_provenance);
            line_provenance = rebased;
        }
        alloc.free(bytes);
        bytes = capped;
    }

    const tail_kind = if (rendered_from_entries)
        rendered_tail_kind orelse transcript_blocks.compactTailVisibleBlockKindForProjection(
            self.notebook.entries.items,
            omitted_entry_id,
            entry_actions,
        )
    else
        transcript_blocks.compactTailVisibleBlockKindWithTail(
            self.notebook.entries.items,
            self.assistant_tail.items,
            omitted_entry_id,
            entry_actions,
        );
    // A render from entries builds its line index here, extending the frozen
    // prefix's lines (or the previous streaming render's complete lines), and
    // the preview sums the same rows.
    const reusable_lines = if (prefix_store) |store|
        store.linesForBytes(bytes, self.layout.cols, prefix_lines)
    else
        prefix_lines;
    var line_index: ?LineIndex = if (rendered_from_entries and bytes.len > 0)
        try buildLineIndex(alloc, bytes, self.layout.cols, reusable_lines, checkpoint)
    else
        null;
    errdefer if (line_index) |*index| index.deinit(alloc);
    if (prefix_oracle and reusable_lines != null) {
        if (line_index) |*index| try checkLineIndexAgainstFull(alloc, bytes, self.layout.cols, index);
    }
    const captured_all = if (captured) |value| value.entry_count == self.notebook.entries.items.len else false;
    if (prefix_store) |store| {
        if (!store.read_only) {
            if (captured) |value| {
                const captured_len = value.bytes.len;
                store.store(.prepared, captured_key, value, alloc);
                captured = null;
                flow_prefix = .{
                    .id = store.slotId(.prepared),
                    .len = captured_len,
                };
            }
            if (line_index) |*index| try store.attachLines(.prepared, bytes, index.starts, index.visual_rows);
            if (captured_all) {
                store.clearStreamingCaches();
            } else if (line_index) |*index| {
                try store.attachRecentLines(bytes, self.layout.cols, index.starts, index.visual_rows, alloc);
            }
        }
    }
    const preview = try transcriptFlowPreviewFromSourceInterruptible(
        self,
        alloc,
        bytes,
        folded_summary_indices,
        trailing_boundary_blank_rows,
        replaceable_last_line,
        tail_kind,
        if (line_index) |*index| index.visual_rows else null,
        if (line_index) |*index| index.offsets[index.offsets.len - 1] else null,
        checkpoint,
    );
    const welcome_boundary = if (tail_start == 0)
        try leadingWelcomeBoundary(
            alloc,
            self.notebook.entries.items,
            self.layout.cols,
            self.command_output_render.styles,
        )
    else
        null;
    const welcome_cut_line = if (tail_start > 0 or frameCommitted(self))
        null
    else
        try leadingWelcomeCutLine(
            alloc,
            self.notebook.entries.items,
            self.layout.cols,
            self.command_output_render.styles,
        );

    var source: TranscriptPreparationSource = .{
        .bytes = bytes,
        .folded_summary_indices = folded_summary_indices,
        .line_provenance = line_provenance,
        .preview = preview,
        .tail_kind = tail_kind,
        .tracked_entry_id = tracked_entry_id,
        .tracked_entry_start_line = tracked_entry_start_line,
        .replaceable_last_line = replaceable_last_line,
        .replaceable_start = replaceable_start,
        .replaceable_row = self.replaceable_row,
        .welcome_cut_line = welcome_cut_line,
        .welcome_boundary = welcome_boundary,
        .cols = self.layout.cols,
        .collapse_tool_calls = collapseToolCalls(self),
        .recorded_entries_authoritative = rendered_from_entries,
        .cache_origin_untrimmed = cache_origin_untrimmed,
        .finality = finality,
        .flow_prefix = if (tail_start == 0 and flow_prefix.id != 0)
            .{ .id = flow_prefix.id, .len = @min(flow_prefix.len, bytes.len) }
        else
            .{},
    };
    bytes = &.{};
    folded_summary_indices = &.{};
    line_provenance = &.{};
    finality = .{};
    errdefer source.deinit(alloc);
    if (line_index) |index| {
        source.hard_line_starts = index.starts;
        source.hard_lines_end_with_newline = index.ends_with_newline;
        source.transcript_line_visual_rows = index.visual_rows;
        source.transcript_visible_lines = index.visible;
        source.transcript_visual_row_offsets = index.offsets;
        line_index = null;
    }
    if (comptime @hasDecl(@TypeOf(self.*), "committedRetentionIdentity")) {
        if (!self.fullTranscriptActive()) {
            if (self.committedRetentionIdentity()) |identity| {
                if (identity.publication_entries.len > 0) {
                    if (try self.prepareCommittedRetentionSourceInterruptible(alloc, checkpoint)) |value| {
                        var before = value;
                        defer before.deinit(alloc);
                        try preservePublicationEntries(alloc, &before, &source, identity.publication_entries, null, checkpoint);
                        source.flow_prefix = .{};
                    }
                }
            }
        }
    }
    return source;
}

/// How one preparation uses the frozen prefix: the state to resume from, if
/// it is still valid, and where to capture a new one.
const PrefixPlan = struct {
    store: ?*frozen_prefix.FrozenPrefix = null,
    resume_from: ?*const transcript_blocks.PreparationResume = null,
    capture_at: ?usize = null,
    capture_key: u64 = 0,
};

/// Whether the entry `id` names is one of `entries[0..limit]`.
fn entryBefore(entries: []const transcript_blocks.TranscriptEntry, id: ?u32, limit: usize) bool {
    const wanted = id orelse return false;
    for (entries[0..@min(limit, entries.len)]) |entry| {
        if (entry.id() == wanted) return true;
    }
    return false;
}

pub fn planFrozenPrefix(
    self: anytype,
    mode: frozen_prefix.Mode,
    actions: []const transcript_blocks.EntryRenderAction,
    cols: u16,
) PrefixPlan {
    if (comptime !@hasDecl(@TypeOf(self.*), "borrowedFrozenPrefix")) return .{};
    const store = self.borrowedFrozenPrefix();
    const entries = self.notebook.entries.items;
    const styles = self.command_output_render.styles;
    const limit = frozen_prefix.boundary(entries);
    const resume_from = store.valid(mode, entries, actions, cols, styles, limit);
    if (!store.read_only) {
        if (resume_from != null) store.hits += 1 else if (limit > 0) store.misses += 1;
    }
    const covered = if (resume_from) |state| state.entry_count else 0;
    if (limit <= covered) return .{ .store = store, .resume_from = resume_from };
    if (store.read_only) return .{ .store = store, .resume_from = resume_from };
    return .{
        .store = store,
        .resume_from = resume_from,
        .capture_at = limit,
        .capture_key = frozen_prefix.key(
            mode,
            entries[0..limit],
            if (actions.len == 0) &.{} else actions[0..limit],
            cols,
            styles,
        ),
    };
}

/// Whether every render that resumed from the frozen prefix is also rendered
/// in full and compared: in every test build, where a mismatch fails the test,
/// and never in a release.
pub const prefix_oracle = builtin.is_test;

/// In test builds, the tool-group projection builds a preparation ran and the
/// entries they read, so a test can bound what a write makes it rebuild.
pub var projection_builds_for_test: usize = 0;
pub var projection_entries_built_for_test: usize = 0;
/// Preparations that kept every action and refreshed only the overrides.
pub var override_refreshes_for_test: usize = 0;
/// In test builds, the command blocks the memo's preparations rendered for
/// their overrides.
pub var override_blocks_rendered_for_test: usize = 0;

/// Whether every projection a preparation takes from the notebook's memo is
/// also built in full and compared: in every test build, where a mismatch
/// fails the test, and never in a release.
const projection_oracle = builtin.is_test;

/// Test-only oracles verify the production work without charging their own
/// allocations to the test's counting or failing allocator.
pub fn oracleAllocator(fallback: Allocator) Allocator {
    if (builtin.is_test) return std.testing.allocator;
    return fallback;
}

fn checkPreparedAgainstFull(
    self: anytype,
    alloc: Allocator,
    rendered: *const transcript_blocks.TranscriptPreparationBytes,
    options: transcript_blocks.TranscriptPreparationOptions,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    const saved_wrap_steps = if (builtin.is_test) assistant_wrap.test_wrap_steps else {};
    const saved_blocks_rendered = if (builtin.is_test) override_blocks_rendered_for_test else 0;
    const saved_shown_walked = if (builtin.is_test) command_output_runtime.shown_entry_ids_walked_for_test else 0;
    defer if (builtin.is_test) {
        assistant_wrap.test_wrap_steps = saved_wrap_steps;
        override_blocks_rendered_for_test = saved_blocks_rendered;
        command_output_runtime.shown_entry_ids_walked_for_test = saved_shown_walked;
    };
    const oracle_alloc = oracleAllocator(alloc);
    const floors = try oracle_alloc.dupe(?usize, options.finality_entry_floor_bytes);
    defer oracle_alloc.free(floors);
    var full_options = options;
    full_options.finality_entry_floor_bytes = floors;
    full_options.read_only_tail_previews = true;
    var full = try transcript_blocks.renderEntriesForPreparationInterruptible(
        oracle_alloc,
        self.notebook.entries.items,
        self.layout.cols,
        self.command_output_render.styles,
        full_options,
        checkpoint,
    );
    defer full.deinit(oracle_alloc);
    const same = std.mem.eql(u8, full.bytes, rendered.bytes) and
        std.mem.eql(usize, full.folded_summary_indices, rendered.folded_summary_indices) and
        full.line_provenance.len == rendered.line_provenance.len and
        full.target_entry_start_line == rendered.target_entry_start_line and
        full.target_entry_start_byte == rendered.target_entry_start_byte and
        full.tail_start_byte == rendered.tail_start_byte and
        full.tail_emitted_kind == rendered.tail_emitted_kind and
        full.trailing_boundary_blank_rows == rendered.trailing_boundary_blank_rows and
        std.mem.eql(?usize, floors, options.finality_entry_floor_bytes) and
        for (full.line_provenance, rendered.line_provenance) |a, b| {
            if (!std.meta.eql(a, b)) break false;
        } else true;
    if (same) return;
    debug_trace.logf(
        "frozen_prefix",
        "oracle mismatch prepared entries={d} full_bytes={d} resumed_bytes={d}",
        .{ self.notebook.entries.items.len, full.bytes.len, rendered.bytes.len },
    );
    return error.TranscriptOracleMismatch;
}

/// The oracle for a line index extended from a frozen prefix's lines: builds
/// it from scratch and compares.
fn checkLineIndexAgainstFull(alloc: Allocator, bytes: []const u8, cols: u16, index: *const LineIndex) !void {
    const oracle_alloc = oracleAllocator(alloc);
    var full = try buildLineIndex(oracle_alloc, bytes, cols, null, null);
    defer full.deinit(oracle_alloc);
    const same = std.mem.eql(usize, full.starts, index.starts) and
        full.ends_with_newline == index.ends_with_newline and
        std.mem.eql(u16, full.visual_rows, index.visual_rows) and
        std.mem.eql(u32, full.offsets, index.offsets) and
        for (full.visible, index.visible) |a, b| {
            if (!std.meta.eql(a, b)) break false;
        } else true;
    if (same) return;
    debug_trace.logf(
        "frozen_prefix",
        "oracle mismatch line index bytes={d} full_lines={d} cached_lines={d}",
        .{ bytes.len, full.starts.len, index.starts.len },
    );
    return error.TranscriptOracleMismatch;
}

const CommandOutputOverrides = struct {
    items: std.ArrayList(CommandOutputOverride) = .empty,
    owned_bytes: std.ArrayList([]u8) = .empty,
    entry_indices: std.AutoHashMapUnmanaged(u32, usize) = .empty,

    fn deinit(self: *CommandOutputOverrides, alloc: Allocator) void {
        for (self.owned_bytes.items) |bytes| alloc.free(bytes);
        self.owned_bytes.deinit(alloc);
        self.items.deinit(alloc);
        self.entry_indices.deinit(alloc);
        self.* = undefined;
    }
};

const CommandOutputOverride = struct {
    entry_id: u32,
    kind: transcript_blocks.TranscriptBlockKind,
    bytes: []const u8,
};

fn buildCompactTranscriptProjection(
    self: anytype,
    alloc: Allocator,
    command_overrides: *const CommandOutputOverrides,
    focused_entry_id: ?u32,
) !tool_group_projection.Projection {
    return buildCompactTranscriptProjectionInterruptible(
        self,
        alloc,
        command_overrides,
        focused_entry_id,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn buildCompactTranscriptProjectionInterruptible(
    self: anytype,
    alloc: Allocator,
    command_overrides: *const CommandOutputOverrides,
    focused_entry_id: ?u32,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !tool_group_projection.Projection {
    if (builtin.is_test) {
        projection_builds_for_test += 1;
        projection_entries_built_for_test += self.notebook.entries.items.len;
    }
    var projection = try tool_group_projection.buildStyledFocusedInterruptible(
        alloc,
        self.notebook.entries.items,
        self.notebook.tool_details.items,
        self.layout.cols,
        focused_entry_id,
        collapseToolCalls(self),
        transcript_store.replyFollows(self),
        projectionStyle(self),
        self.command_output_render.styles,
        checkpoint,
    );
    errdefer projection.deinit(alloc);

    applyCommandOutputOverrides(
        projection.entry_actions.items,
        command_overrides,
    );
    return projection;
}

fn applyCommandOutputOverrides(
    entry_actions: []transcript_blocks.EntryRenderAction,
    command_overrides: *const CommandOutputOverrides,
) void {
    for (command_overrides.items.items) |override| {
        const index = command_overrides.entry_indices.get(override.entry_id) orelse continue;
        if (entry_actions[index] != .keep) continue;
        entry_actions[index] = .{ .override = .{
            .kind = override.kind,
            .bytes = override.bytes,
        } };
    }
}

fn buildCommandOutputOverrides(
    self: anytype,
    alloc: Allocator,
) !CommandOutputOverrides {
    return buildCommandOutputOverridesInterruptible(self, alloc, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn buildCommandOutputOverridesInterruptible(
    self: anytype,
    alloc: Allocator,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !CommandOutputOverrides {
    var overrides: CommandOutputOverrides = .{};
    errdefer overrides.deinit(alloc);
    if (self.layout.cols == 0) return overrides;
    for (self.notebook.entries.items) |entry| {
        if (derived.rawClass(entry) != .command_output) break;
    } else return overrides;

    var index_of = try command_output_runtime.EntryIndex.initForOverrides(
        alloc,
        self.notebook.entries.items,
        0,
        checkpoint,
    );
    defer index_of.deinit(alloc);

    for (self.notebook.tool_details.items) |detail| {
        try build_checkpoint.tick(checkpoint);
        if (!detail.isCapturedCommand()) continue;
        const entry_index = index_of.get(detail.entry_id) orelse continue;
        const entry = self.notebook.entries.items[entry_index];
        const raw = switch (entry) {
            .raw_bytes => |raw| raw,
            else => continue,
        };
        if (raw.class != .tool_status) continue;
        const bytes = try transcript_blocks.formatCompactCommandStatus(
            alloc,
            raw.bytes,
            self.layout.cols,
        );
        var bytes_owned = true;
        errdefer if (bytes_owned) alloc.free(bytes);
        try overrides.owned_bytes.append(alloc, bytes);
        bytes_owned = false;
        try overrides.items.append(alloc, .{
            .entry_id = detail.entry_id,
            .kind = .tool_status,
            .bytes = bytes,
        });
        const mapped = try overrides.entry_indices.getOrPut(alloc, detail.entry_id);
        if (!mapped.found_existing) mapped.value_ptr.* = entry_index;
    }

    for (self.notebook.command_output_blocks.items) |block| {
        try build_checkpoint.poll(checkpoint);
        if (!index_of.blockShowsNonOutput(block)) continue;
        var projection = try command_output_runtime.renderCompactCommandOutputWithProcessPresentation(
            alloc,
            block,
            self.command_output_render,
            self.layout.cols,
            command_output_runtime.processPresentationForBlock(self, block),
        );
        defer projection.deinit(alloc);
        for (projection.entries.items) |entry| {
            const entry_index = index_of.get(entry.entry_id) orelse continue;
            const bytes = try alloc.dupe(
                u8,
                projection.bytes.items[entry.byte_start..entry.byte_end],
            );
            var bytes_owned = true;
            errdefer if (bytes_owned) alloc.free(bytes);
            try overrides.owned_bytes.append(alloc, bytes);
            bytes_owned = false;
            try overrides.items.append(alloc, .{
                .entry_id = entry.entry_id,
                .kind = .command_output,
                .bytes = bytes,
            });
            const mapped = try overrides.entry_indices.getOrPut(alloc, entry.entry_id);
            if (!mapped.found_existing) mapped.value_ptr.* = entry_index;
        }
    }
    return overrides;
}

/// The tool-group projection, with the command output overrides applied, that
/// a preparation reads: the notebook's memo (`derived/derived.zig`), or one
/// of its own.
const TakenProjection = struct {
    kept: ?*const derived.Memo = null,
    own: ?tool_group_projection.Projection = null,
    own_overrides: std.ArrayList(derived.Override) = .empty,
    full_overrides: ?CommandOutputOverrides = null,

    fn actions(self: *const TakenProjection) []const transcript_blocks.EntryRenderAction {
        if (self.kept) |memo| return memo.actions();
        return self.own.?.entry_actions.items;
    }

    fn deinit(self: *TakenProjection, alloc: Allocator) void {
        if (self.own) |*projection| projection.deinit(alloc);
        derived.freeOverrides(alloc, &self.own_overrides);
        if (self.full_overrides) |*overrides| overrides.deinit(alloc);
    }
};

/// Projects the entries from the start of the tool group a write reached,
/// or from the running step, and reuses the memo's actions before it. After
/// writes that changed only command output, it keeps every action and
/// refreshes the overrides from the first row a write changed
/// (`derived/floors.zig`). The runtime keeps what it projected as its memo; a
/// mutation shadow keeps its own copy and leaves its source's memo as it
/// was. A shell with no memo, such as a test's fake, projects every entry.
fn buildCompactTranscriptProjectionOmittingInterruptible(
    self: anytype,
    alloc: Allocator,
    command_overrides: *const CommandOutputOverrides,
    focused_entry_id: ?u32,
    omitted_entry_id: ?u32,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !tool_group_projection.Projection {
    if (builtin.is_test) {
        projection_builds_for_test += 1;
        projection_entries_built_for_test += self.notebook.entries.items.len;
    }
    var projection = try tool_group_projection.buildStyledFocusedOmittingInterruptible(
        alloc,
        self.notebook.entries.items,
        self.notebook.tool_details.items,
        self.layout.cols,
        focused_entry_id,
        omitted_entry_id,
        collapseToolCalls(self),
        transcript_store.replyFollows(self),
        projectionStyle(self),
        self.command_output_render.styles,
        checkpoint,
    );
    errdefer projection.deinit(alloc);

    applyCommandOutputOverrides(
        projection.entry_actions.items,
        command_overrides,
    );
    return projection;
}

fn takeProjectionOmittingEntryFromMemo(
    self: anytype,
    alloc: Allocator,
    focused_entry_id: ?u32,
    omitted_entry_id: u32,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !TakenProjection {
    const entries = self.notebook.entries.items;
    if (comptime !@hasDecl(@TypeOf(self.*), "borrowedDerived")) {
        var overrides = try buildCommandOutputOverridesInterruptible(self, alloc, checkpoint);
        errdefer overrides.deinit(alloc);
        const projection = try buildCompactTranscriptProjectionOmittingInterruptible(
            self,
            alloc,
            &overrides,
            focused_entry_id,
            omitted_entry_id,
            checkpoint,
        );
        return .{ .own = projection, .full_overrides = overrides };
    }
    const omitted_idx = entryIndex(entries, omitted_entry_id) orelse {
        return takeProjection(self, alloc, focused_entry_id, checkpoint);
    };
    const source = self.borrowedDerived();
    const memo = &source.memo;
    const key = projectionKey(self);
    const covered = memo.covered(alloc, key, entries);
    const focus = entryIndex(entries, focused_entry_id);
    const queued = queuedCalls(self);
    var floors = source.currentFloors();
    floors.merge(self.notebook.derived.currentFloors());
    floors.note(omitted_idx);
    const plan = derived.plan(.{
        .floors = floors,
        .covered = covered,
        .count = entries.len,
        .kept = memo.ids.items.len,
        .boundary = frozen_prefix.boundary(entries),
        .focus = focus,
        .kept_focus = if (covered > 0) memo.focus else null,
        .queued = queued,
        .kept_queued = if (covered > 0) memo.queued else null,
        .appended_output_only = false,
    });
    const from = switch (plan) {
        .reuse, .overrides_from => omitted_idx,
        .rebuild_from => |index| index,
    };
    const start = try tool_group_projection.incrementalRebuildStart(
        alloc,
        entries,
        self.notebook.tool_details.items,
        from,
        checkpoint,
    ) orelse from;

    if (builtin.is_test) {
        projection_builds_for_test += 1;
        projection_entries_built_for_test += entries.len - start;
    }
    var suffix = try tool_group_projection.buildStyledFocusedOmittingInterruptible(
        alloc,
        entries[start..],
        self.notebook.tool_details.items,
        self.layout.cols,
        focused_entry_id,
        omitted_entry_id,
        collapseToolCalls(self),
        transcript_store.replyFollows(self),
        projectionStyle(self),
        self.command_output_render.styles,
        checkpoint,
    );
    defer suffix.deinit(alloc);

    const overrides_start = reusableOverridesEnd(memo, entries, start, @min(floors.lowest(), covered));
    var overrides = try commandOutputOverridesFrom(self, alloc, overrides_start, .render, checkpoint);
    defer derived.freeOverrides(alloc, &overrides);

    applyOverrides(&suffix, start, memo.overrides.items, overrides_start);
    applyOverrides(&suffix, start, overrides.items, entries.len);
    var taken: TakenProjection = .{ .own = try memo.borrowBefore(alloc, start, &suffix) };
    errdefer taken.deinit(alloc);
    std.mem.swap(std.ArrayList(derived.Override), &taken.own_overrides, &overrides);
    if (projection_oracle) try checkProjectionAgainstFull(self, alloc, focused_entry_id, omitted_entry_id, taken.actions());
    return taken;
}

fn takeProjection(
    self: anytype,
    alloc: Allocator,
    focused_entry_id: ?u32,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !TakenProjection {
    var taken = try takeProjectionFromMemo(self, alloc, focused_entry_id, checkpoint);
    errdefer taken.deinit(alloc);
    if (projection_oracle and taken.full_overrides == null) try checkProjectionAgainstFull(self, alloc, focused_entry_id, null, taken.actions());
    return taken;
}

fn takeProjectionFromMemo(
    self: anytype,
    alloc: Allocator,
    focused_entry_id: ?u32,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !TakenProjection {
    const entries = self.notebook.entries.items;
    if (comptime !@hasDecl(@TypeOf(self.*), "borrowedDerived")) {
        var overrides = try buildCommandOutputOverridesInterruptible(self, alloc, checkpoint);
        errdefer overrides.deinit(alloc);
        const projection = try buildCompactTranscriptProjectionInterruptible(self, alloc, &overrides, focused_entry_id, checkpoint);
        return .{ .own = projection, .full_overrides = overrides };
    }
    const source = self.borrowedDerived();
    const shadow = source != &self.notebook.derived;
    const memo = &source.memo;
    const key = projectionKey(self);
    const covered = memo.covered(alloc, key, entries);
    const focus = entryIndex(entries, focused_entry_id);
    const queued = queuedCalls(self);
    var floors = source.currentFloors();
    floors.merge(self.notebook.derived.currentFloors());
    const plan = derived.plan(.{
        .floors = floors,
        .covered = covered,
        .count = entries.len,
        .kept = memo.ids.items.len,
        .boundary = frozen_prefix.boundary(entries),
        .focus = focus,
        .kept_focus = if (covered > 0) memo.focus else null,
        .queued = queued,
        .kept_queued = if (covered > 0) memo.queued else null,
        // A shadow never writes its source's memo, so it projects instead.
        .appended_output_only = !shadow and memo.ids.items.len <= entries.len and covered <= entries.len and onlyCommandOutput(entries[covered..]),
    });
    const from = switch (plan) {
        .reuse => return .{ .kept = memo },
        .overrides_from => |start| {
            if (builtin.is_test) override_refreshes_for_test += 1;
            var overrides = try commandOutputOverridesFrom(self, alloc, start, keptBlockRows(memo, start), checkpoint);
            defer derived.freeOverrides(alloc, &overrides);
            try self.notebook.derived.memo.refreshOverridesFrom(alloc, start, entries, &overrides);
            self.notebook.derived.settle();
            return .{ .kept = &self.notebook.derived.memo };
        },
        .rebuild_from => |index| index,
    };
    // A tool group projects as one, so the build starts at the group's first row.
    const start = try tool_group_projection.incrementalRebuildStart(alloc, entries, self.notebook.tool_details.items, from, checkpoint) orelse from;

    if (builtin.is_test) {
        projection_builds_for_test += 1;
        projection_entries_built_for_test += entries.len - start;
    }
    var suffix = try tool_group_projection.buildStyledFocusedInterruptible(
        alloc,
        entries[start..],
        self.notebook.tool_details.items,
        self.layout.cols,
        focused_entry_id,
        collapseToolCalls(self),
        transcript_store.replyFollows(self),
        projectionStyle(self),
        self.command_output_render.styles,
        checkpoint,
    );
    defer suffix.deinit(alloc);
    // A command block's override reads only its own block and detail, so the
    // memo's overrides before the first entry a write changed still hold.
    const overrides_start = reusableOverridesEnd(memo, entries, start, @min(floors.lowest(), covered));
    var overrides = try commandOutputOverridesFrom(self, alloc, overrides_start, .render, checkpoint);
    defer derived.freeOverrides(alloc, &overrides);

    if (shadow) {
        applyOverrides(&suffix, start, memo.overrides.items, overrides_start);
        applyOverrides(&suffix, start, overrides.items, entries.len);
        var taken: TakenProjection = .{ .own = try memo.borrowBefore(alloc, start, &suffix) };
        std.mem.swap(std.ArrayList(derived.Override), &taken.own_overrides, &overrides);
        return taken;
    }
    // The memo's own overrides note which actions show them, for a later
    // refresh (`derived.Memo.refreshOverridesFrom`).
    noteAppliedOverrides(&suffix, start, self.notebook.derived.memo.overrides.items, overrides_start);
    noteAppliedOverrides(&suffix, start, overrides.items, entries.len);
    try self.notebook.derived.memo.replaceFrom(alloc, key, start, overrides_start, entries, &suffix, &overrides, focus, queued);
    self.notebook.derived.settle();
    return .{ .kept = &self.notebook.derived.memo };
}

/// Where the memo's overrides stop holding for this build from `start`: at
/// `unchanged_end`, the first entry a write may have changed, or earlier at
/// an override whose entry is no longer the one it was built for.
fn reusableOverridesEnd(memo: *const derived.Memo, entries: []const transcript_blocks.TranscriptEntry, start: usize, unchanged_end: usize) usize {
    var end = @max(start, @min(unchanged_end, entries.len));
    for (memo.overrides.items) |override| {
        if (override.index < start or override.index >= end) continue;
        if (override.index >= memo.ids.items.len or memo.ids.items[override.index] != entries[override.index].id()) end = override.index;
    }
    return end;
}

/// Points the suffix's kept actions at the overrides from its first entry,
/// `start`, up to `end`, in their order: the first override of an entry wins.
fn applyOverrides(suffix: *tool_group_projection.Projection, start: usize, overrides: []const derived.Override, end: usize) void {
    for (overrides) |override| {
        if (override.index < start or override.index >= end) continue;
        _ = applyOverride(suffix, start, override);
    }
}

/// `applyOverrides`, and notes on each override whether it went on.
fn noteAppliedOverrides(suffix: *tool_group_projection.Projection, start: usize, overrides: []derived.Override, end: usize) void {
    for (overrides) |*override| {
        if (override.index < start or override.index >= end) continue;
        override.applied = applyOverride(suffix, start, override.*);
    }
}

fn applyOverride(suffix: *tool_group_projection.Projection, start: usize, override: derived.Override) bool {
    const action = &suffix.entry_actions.items[override.index - start];
    if (action.* != .keep) return false;
    action.* = .{ .override = .{ .kind = override.kind, .bytes = override.bytes } };
    return true;
}

/// Whether every entry is a command output entry, which changes no action.
fn onlyCommandOutput(entries: []const transcript_blocks.TranscriptEntry) bool {
    for (entries) |entry| {
        if (derived.rawClass(entry) != .command_output) return false;
    }
    return true;
}

fn entryIndex(entries: []const transcript_blocks.TranscriptEntry, entry_id: ?u32) ?usize {
    const wanted = entry_id orelse return null;
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (entries[index].id() == wanted) return index;
    }
    return null;
}

pub fn liveToolRows(self: anytype) ?u16 {
    if (comptime !@hasField(@TypeOf(self.*), "tail_preview_max_rows")) return null;
    const last = self.notebook.tool_details.last() orelse return null;
    const group = last.presentation_group_id orelse return null;
    if (last.origin != .live or group.turn_id <= self.finalizedToolTurnWatermark()) return null;
    const capacity = self.tail_preview_max_rows orelse return null;
    // The quiet footer also leaves a blank line after a tool block.
    return @min(capacity, self.layout.content_bottom);
}

fn queuedCalls(self: anytype) ?derived.Queued {
    const rows = liveToolRows(self) orelse return null;
    const entries = self.notebook.entries.items;
    var first: ?usize = null;
    for (self.notebook.tool_details.items) |detail| {
        if (!tool_group_projection.isPendingRequest(&detail)) continue;
        const index = entryIndex(entries, detail.entry_id) orelse continue;
        if (first == null or index < first.?) first = index;
    }
    return .{ .first = first orelse return null, .rows = rows };
}

fn projectionStyle(self: anytype) tool_group_projection.SummaryStyle {
    const Shell = @TypeOf(self.*);
    return .{
        .live_rows = liveToolRows(self),
        .running_stage = if (comptime @hasField(Shell, "collapsed_running_stage"))
            if (collapseToolCalls(self)) self.collapsed_running_stage else .none
        else
            .none,
        .marker_style = user_message_card.promptMarkerStyle(),
        .text_style = ui_render.statusline_style,
        .reset_style = "\x1b[0m",
        .failure_style = ui_render.failure_style,
    };
}

/// What a kept projection was built for: the width, the collapse setting,
/// and a hash of every style the projection and the overrides write.
fn projectionKey(self: anytype) derived.Key {
    var hasher = std.hash.Wyhash.init(0);
    std.hash.autoHashStrat(&hasher, self.command_output_render.styles, .Deep);
    std.hash.autoHashStrat(&hasher, shared_theme.current(), .Deep);
    var key_style = projectionStyle(self);
    key_style.live_rows = null;
    std.hash.autoHashStrat(&hasher, key_style, .Deep);
    std.hash.autoHash(&hasher, user_message_card.stylesGeneration());
    for ([_][]const u8{ ui_render.reset_style, ui_render.diff_added_marker_style, ui_render.diff_removed_marker_style }) |style| {
        hasher.update(style);
        hasher.update(&.{0});
    }
    return .{ .cols = self.layout.cols, .collapse = collapseToolCalls(self), .styles = hasher.final() };
}

/// The command output overrides of the entries from `start` on, in the order
/// the full build applies them: the captured commands' rows, then the
/// blocks' lines. Each override's index counts from the first entry.
fn commandOutputOverridesFrom(
    self: anytype,
    alloc: Allocator,
    start: usize,
    blocks_shown: BlockRows,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !std.ArrayList(derived.Override) {
    var overrides: std.ArrayList(derived.Override) = .empty;
    errdefer derived.freeOverrides(alloc, &overrides);
    const entries = self.notebook.entries.items;
    const details = self.notebook.tool_details.items;
    const blocks = self.notebook.command_output_blocks.items;
    if (self.layout.cols == 0 or (details.len == 0 and blocks.len == 0)) return overrides;
    for (entries[start..]) |entry| {
        if (derived.rawClass(entry) != .command_output) break;
    } else return overrides;

    var index_of = try command_output_runtime.EntryIndex.initForOverrides(alloc, entries, start, checkpoint);
    defer index_of.deinit(alloc);
    const lowest_id = index_of.lowest_id;

    // The details are sorted by entry id, so the ones before the lowest id
    // belong to no entry from `start` on.
    var first_detail: usize = 0;
    var high = details.len;
    while (first_detail < high) {
        const middle = first_detail + (high - first_detail) / 2;
        if (details[middle].entry_id < lowest_id) first_detail = middle + 1 else high = middle;
    }
    for (details[first_detail..]) |detail| {
        try build_checkpoint.tick(checkpoint);
        if (!detail.isCapturedCommand()) continue;
        const index = index_of.get(detail.entry_id) orelse continue;
        const raw = switch (entries[index]) {
            .raw_bytes => |raw| raw,
            else => continue,
        };
        if (raw.class != .tool_status) continue;
        const bytes = try transcript_blocks.formatCompactCommandStatus(alloc, raw.bytes, self.layout.cols);
        overrides.append(alloc, .{ .index = index, .kind = .tool_status, .bytes = bytes }) catch |err| {
            alloc.free(bytes);
            return err;
        };
    }

    if (blocks_shown == .all_hidden) {
        // Test builds check the caller's claim (`BlockRows`).
        if (builtin.is_test) try expectBlockRowsHidden(self, alloc, &index_of, lowest_id);
        return overrides;
    }
    if (comptime command_output_runtime.hasBlockIndex(@TypeOf(self.*))) {
        _ = try command_output_runtime.ensureBlockIndex(self, alloc);
    }
    if (command_output_runtime.blockIndexCandidateCount(self)) |_| {
        const block_overrides_start = overrides.items.len;
        var completed_candidates = true;
        var position: usize = 0;
        while (true) {
            const candidate_count = command_output_runtime.blockIndexCandidateCount(self) orelse {
                completed_candidates = false;
                break;
            };
            if (position >= candidate_count) break;
            const block_index = command_output_runtime.blockIndexCandidateAt(self, position) orelse {
                completed_candidates = false;
                break;
            };
            const block = self.notebook.command_output_blocks.items[block_index];
            try build_checkpoint.tick(checkpoint);
            if (block.override_relevance == .none) {
                position += 1;
                continue;
            }
            if (!index_of.blockShowsNonOutput(block)) {
                if (start == 0 and block.override_relevance == .unknown) {
                    command_output_runtime.setBlockRelevance(self, block_index, .none);
                    const now = command_output_runtime.blockIndexCandidateAt(self, position);
                    if (now != null and now.? == block_index) position += 1;
                    continue;
                }
                position += 1;
                continue;
            }
            _ = blockHighestEntryId(block);
            try build_checkpoint.poll(checkpoint);
            if (builtin.is_test) override_blocks_rendered_for_test += 1;
            const override_count_before = overrides.items.len;
            var projection = try command_output_runtime.renderCompactCommandOutputWithProcessPresentation(
                alloc,
                block,
                self.command_output_render,
                self.layout.cols,
                command_output_runtime.processPresentationForBlock(self, block),
            );
            defer projection.deinit(alloc);
            for (projection.entries.items) |entry| {
                const index = index_of.get(entry.entry_id) orelse continue;
                // The compact projection hides every command output entry, and
                // an override goes only on a kept action, so such a row needs
                // none (`tool_group_projection.zig` `fillProjection`).
                if (derived.rawClass(entries[index]) == .command_output) continue;
                const bytes = try alloc.dupe(u8, projection.bytes.items[entry.byte_start..entry.byte_end]);
                overrides.append(alloc, .{ .index = index, .kind = .command_output, .bytes = bytes }) catch |err| {
                    alloc.free(bytes);
                    return err;
                };
            }
            const produced = overrides.items.len > override_count_before;
            // The block still references a non-command-output entry, so keep it
            // as `.unknown` rather than pinning `.none` when nothing was emitted yet.
            const relevance: command_output_runtime.OverrideRelevance = if (produced) .some else .unknown;
            command_output_runtime.setBlockRelevance(self, block_index, relevance);
            const now = command_output_runtime.blockIndexCandidateAt(self, position);
            if (now != null and now.? == block_index) position += 1;
        }
        if (completed_candidates) return overrides;
        for (overrides.items[block_overrides_start..]) |item| alloc.free(item.bytes);
        overrides.items.len = block_overrides_start;
    }
    for (blocks) |block| {
        try build_checkpoint.tick(checkpoint);
        if (!index_of.blockShowsNonOutput(block)) continue;
        // Every entry from `start` on has an id at least `lowest_id`.
        if (blockHighestEntryId(block) < lowest_id) continue;
        if (!index_of.blockShowsAny(&block)) continue;
        try build_checkpoint.poll(checkpoint);
        if (builtin.is_test) override_blocks_rendered_for_test += 1;
        var projection = try command_output_runtime.renderCompactCommandOutputWithProcessPresentation(
            alloc,
            block,
            self.command_output_render,
            self.layout.cols,
            command_output_runtime.processPresentationForBlock(self, block),
        );
        defer projection.deinit(alloc);
        for (projection.entries.items) |entry| {
            const index = index_of.get(entry.entry_id) orelse continue;
            // The compact projection hides every command output entry, and
            // an override goes only on a kept action, so such a row needs
            // none (`tool_group_projection.zig` `fillProjection`).
            if (derived.rawClass(entries[index]) == .command_output) continue;
            const bytes = try alloc.dupe(u8, projection.bytes.items[entry.byte_start..entry.byte_end]);
            overrides.append(alloc, .{ .index = index, .kind = .command_output, .bytes = bytes }) catch |err| {
                alloc.free(bytes);
                return err;
            };
        }
    }
    return overrides;
}

/// `BlockRows.all_hidden` when the memo keeps no block override from `start`.
fn keptBlockRows(memo: *const derived.Memo, start: usize) BlockRows {
    for (memo.overrides.items) |override| {
        if (override.kind == .command_output and override.index >= start) return .render;
    }
    return .all_hidden;
}

/// What the caller of `commandOutputOverridesFrom` knows of the blocks' rows
/// from its start. `all_hidden`: the memo kept no block override from there,
/// so at the blocks' last render every row they named from there was a
/// command output entry, which the compact projection hides, and no write
/// since changed an action, as a class change would (`derived/floors.zig`).
/// The blocks then need no render.
const BlockRows = enum { render, all_hidden };

/// The test-build check of `BlockRows.all_hidden`: every row a block's
/// compact render names from the start is a command output entry.
fn expectBlockRowsHidden(self: anytype, alloc: Allocator, index_of: *const command_output_runtime.EntryIndex, lowest_id: u32) !void {
    const entries = self.notebook.entries.items;
    for (self.notebook.command_output_blocks.items) |block| {
        if (!index_of.blockShowsNonOutput(block)) continue;
        if (blockHighestEntryId(block) < lowest_id) continue;
        if (!index_of.blockShowsAny(&block)) continue;
        var projection = try command_output_runtime.renderCompactCommandOutputWithProcessPresentation(
            alloc,
            block,
            self.command_output_render,
            self.layout.cols,
            command_output_runtime.processPresentationForBlock(self, block),
        );
        defer projection.deinit(alloc);
        for (projection.entries.items) |entry| {
            const index = index_of.get(entry.entry_id) orelse continue;
            if (derived.rawClass(entries[index]) != .command_output) return error.TestBlockRowShown;
        }
    }
}

fn blockHighestEntryId(block: command_output_runtime.CommandOutputBlock) u32 {
    const highest = command_output_runtime.ShownEntryIds.highest(&block) orelse 0;
    if (builtin.is_test) {
        // Every test build checks the shortcut against the whole walk.
        var ids: command_output_runtime.ShownEntryIds = .{ .block = &block };
        var walked: u32 = 0;
        while (ids.next()) |id| walked = @max(walked, id);
        std.debug.assert(walked == highest);
    }
    return highest;
}

/// The oracle for a projection taken from the memo: builds it in full and
/// compares. It leaves the test build counters as they were.
fn checkProjectionAgainstFull(
    self: anytype,
    alloc: Allocator,
    focused_entry_id: ?u32,
    omitted_entry_id: ?u32,
    actions: []const transcript_blocks.EntryRenderAction,
) !void {
    const builds = projection_builds_for_test;
    const entries_built = projection_entries_built_for_test;
    const blocks_rendered = override_blocks_rendered_for_test;
    const shown_walked = command_output_runtime.shown_entry_ids_walked_for_test;
    defer {
        projection_builds_for_test = builds;
        projection_entries_built_for_test = entries_built;
        override_blocks_rendered_for_test = blocks_rendered;
        command_output_runtime.shown_entry_ids_walked_for_test = shown_walked;
    }
    const oracle_alloc = oracleAllocator(alloc);
    var overrides = try buildCommandOutputOverrides(self, oracle_alloc);
    defer overrides.deinit(oracle_alloc);
    var full = if (omitted_entry_id) |id|
        try buildCompactTranscriptProjectionOmittingInterruptible(self, oracle_alloc, &overrides, focused_entry_id, id, null)
    else
        try buildCompactTranscriptProjection(self, oracle_alloc, &overrides, focused_entry_id);
    defer full.deinit(oracle_alloc);
    const expected = full.entry_actions.items;
    const first_difference = for (expected, 0..) |action, index| {
        if (index >= actions.len or !sameAction(action, actions[index])) break index;
    } else if (expected.len == actions.len) return else expected.len;
    debug_trace.logf(
        "derived",
        "oracle mismatch projection entries={d} actions={d} first_difference={d}",
        .{ expected.len, actions.len, first_difference },
    );
    return error.TranscriptOracleMismatch;
}

fn sameAction(a: transcript_blocks.EntryRenderAction, b: transcript_blocks.EntryRenderAction) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    const x = switch (a) {
        .keep, .hide => return true,
        .override => |value| value,
    };
    const y = b.override;
    if (x.kind != y.kind or !std.mem.eql(u8, x.bytes, y.bytes) or x.line_provenance.len != y.line_provenance.len) return false;
    for (x.line_provenance, y.line_provenance) |p, q| {
        if (!std.meta.eql(p, q)) return false;
    }
    return true;
}

fn collapseToolCalls(self: anytype) bool {
    const Shell = @TypeOf(self.*);
    return if (comptime @hasField(Shell, "collapse_tool_calls"))
        self.collapse_tool_calls
    else
        false;
}

fn observationEnabled(self: anytype, alloc: Allocator) bool {
    const Shell = @TypeOf(self.*);
    if (comptime @hasField(Shell, "ui_observer")) {
        return self.ui_observer.enabled(alloc);
    }
    return false;
}

fn unattributedLineProvenance(
    alloc: Allocator,
    bytes: []const u8,
) ![]transcript_blocks.LineProvenance {
    const line_count = try sourceLineCount(alloc, bytes);
    if (line_count == 0) return &.{};
    const provenance = try alloc.alloc(transcript_blocks.LineProvenance, line_count);
    @memset(provenance, .unattributed);
    return provenance;
}

fn rebaseLineProvenanceForCappedTail(
    alloc: Allocator,
    source: []const transcript_blocks.LineProvenance,
    retained_bytes: []const u8,
    removed_line_count: usize,
    retained_origin_is_line_start: bool,
) ![]transcript_blocks.LineProvenance {
    const retained_line_count = try sourceLineCount(alloc, retained_bytes);
    if (retained_line_count == 0) return &.{};

    const rebased = try alloc.alloc(transcript_blocks.LineProvenance, retained_line_count);
    var source_index = removed_line_count;
    var target_index: usize = 0;
    if (!retained_origin_is_line_start) {
        rebased[0] = .capped_continuation;
        target_index = 1;
        source_index += 1;
    }
    while (target_index < rebased.len) : (target_index += 1) {
        rebased[target_index] = if (source_index < source.len)
            source[source_index]
        else
            .unattributed;
        source_index += 1;
    }
    return rebased;
}

fn sourceLineCount(alloc: Allocator, bytes: []const u8) !usize {
    if (bytes.len == 0) return 0;
    const hard_lines = try buildHardLineStarts(alloc, bytes);
    defer hard_lines.deinit(alloc);
    return hard_lines.len();
}

/// A source's line index (`TranscriptPreparationSource.ensureLineIndex`),
/// built during preparation.
const LineIndex = struct {
    starts: []usize,
    ends_with_newline: bool,
    visual_rows: []u16,
    visible: []viewport_selection.VisibleTranscriptLine,
    offsets: []u32,

    fn deinit(self: *LineIndex, alloc: Allocator) void {
        alloc.free(self.starts);
        alloc.free(self.visual_rows);
        alloc.free(self.visible);
        alloc.free(self.offsets);
    }
};

/// Builds the line index of non-empty `bytes`, the same one
/// `ensureLineIndexInterruptible` builds. When `cached` holds the lines of a
/// frozen prefix that `bytes` starts with, only the lines after it are
/// scanned and measured.
fn buildLineIndex(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
    cached: ?*const frozen_prefix.Lines,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !LineIndex {
    std.debug.assert(bytes.len > 0);
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(alloc);
    var visual_rows: std.ArrayList(u16) = .empty;
    defer visual_rows.deinit(alloc);
    var scan_from: usize = 0;
    if (cached) |lines| {
        if (lines.starts.len > 0 and lines.complete_end <= bytes.len) {
            const extra_lines_hint: usize = if (lines.complete_end < bytes.len) 16 else 0;
            try starts.ensureTotalCapacity(alloc, lines.starts.len + extra_lines_hint);
            starts.appendSliceAssumeCapacity(lines.starts);
            scan_from = lines.complete_end;
            if (scan_from < bytes.len) try starts.append(alloc, scan_from);
        }
    }
    if (starts.items.len == 0) {
        if (bytes.len >= 512) {
            try starts.ensureTotalCapacity(alloc, bytes.len / 48 + 16);
        }
        try starts.append(alloc, 0);
    }
    var index = scan_from;
    while (index < bytes.len) {
        if (std.mem.findScalarPos(u8, bytes, index, '\n')) |nl| {
            try build_checkpoint.consume(checkpoint, nl - index + 1);
            if (nl + 1 < bytes.len) try starts.append(alloc, nl + 1);
            index = nl + 1;
        } else {
            try build_checkpoint.consume(checkpoint, bytes.len - index);
            break;
        }
    }
    try visual_rows.ensureTotalCapacity(alloc, starts.items.len);
    if (cached) |lines| {
        if (lines.starts.len > 0 and lines.complete_end <= bytes.len) {
            visual_rows.appendSliceAssumeCapacity(lines.visual_rows);
        }
    }
    const hard_lines: viewport_selection.HardLineStarts = .{
        .starts = starts.items,
        .ends_with_newline = bytes[bytes.len - 1] == '\n',
    };
    const transcript = TranscriptBuffer{ .bytes = bytes };
    var line = visual_rows.items.len;
    while (line < starts.items.len) : (line += 1) {
        const text = (TranscriptRef{ .ref = hardLineRefAt(hard_lines, bytes.len, line) }).resolve(transcript);
        try build_checkpoint.consume(checkpoint, text.len);
        visual_rows.appendAssumeCapacity(visualRowsForLine(text, cols));
    }
    const visible = try alloc.alloc(viewport_selection.VisibleTranscriptLine, starts.items.len);
    errdefer alloc.free(visible);
    const offsets = try alloc.alloc(u32, starts.items.len + 1);
    errdefer alloc.free(offsets);
    offsets[0] = 0;
    for (visible, visual_rows.items, 0..) |*visible_line, rows, at| {
        visible_line.* = viewport_selection.visibleFromTranscript(hardLineRefAt(hard_lines, bytes.len, at));
        offsets[at + 1] = offsets[at] + rows;
    }
    const owned_rows = try visual_rows.toOwnedSlice(alloc);
    errdefer alloc.free(owned_rows);
    return .{
        .starts = try starts.toOwnedSlice(alloc),
        .ends_with_newline = hard_lines.ends_with_newline,
        .visual_rows = owned_rows,
        .visible = visible,
        .offsets = offsets,
    };
}

/// `line_rows`, when given, holds the visual rows of every hard line of
/// `bytes` at the layout width, from the line index.
fn transcriptFlowPreviewFromSourceInterruptible(
    self: anytype,
    alloc: Allocator,
    bytes: []const u8,
    folded_summary_indices: []const usize,
    trailing_boundary_blank_rows: u16,
    replaceable_last_line: bool,
    tail_kind: ?transcript_blocks.TranscriptBlockKind,
    line_rows: ?[]const u16,
    line_total_rows: ?u32,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !render_engine.frame_layout.TranscriptFlowPreview {
    var natural_rows: u32 = 0;
    if (bytes.len > 0 and folded_summary_indices.len == 0 and line_total_rows != null) {
        natural_rows = line_total_rows.?;
    } else if (bytes.len > 0 and line_rows != null) {
        for (line_rows.?, 0..) |rows, transcript_index| {
            if (foldedBlockAtTranscriptLine(self, folded_summary_indices, transcript_index)) |block| {
                const effective_cols: u16 = if (self.layout.cols > 2) self.layout.cols - 2 else self.layout.cols;
                for (block.lines.items) |line| {
                    try build_checkpoint.consume(checkpoint, line.text.len);
                    natural_rows += visualRowsForLine(stripTrailingNewline(line.text), effective_cols);
                }
                continue;
            }
            natural_rows += rows;
        }
    } else if (bytes.len > 0) {
        const transcript_buf = TranscriptBuffer{ .bytes = bytes };
        const hard_lines = try buildHardLineStartsInterruptible(alloc, transcript_buf.bytes, checkpoint);
        defer hard_lines.deinit(alloc);

        var transcript_index: usize = 0;
        while (transcript_index < hard_lines.len()) : (transcript_index += 1) {
            if (foldedBlockAtTranscriptLine(self, folded_summary_indices, transcript_index)) |block| {
                const effective_cols: u16 = if (self.layout.cols > 2) self.layout.cols - 2 else self.layout.cols;
                for (block.lines.items) |line| {
                    try build_checkpoint.consume(checkpoint, line.text.len);
                    natural_rows += visualRowsForLine(stripTrailingNewline(line.text), effective_cols);
                }
                continue;
            }

            const ref = hardLineRefAt(hard_lines, transcript_buf.bytes.len, transcript_index);
            const transcript_ref = TranscriptRef{ .ref = ref };
            const line = transcript_ref.resolve(transcript_buf);
            try build_checkpoint.consume(checkpoint, line.len);
            natural_rows += visualRowsForLine(line, self.layout.cols);
        }
    }

    return .{
        .natural_visual_rows = @intCast(@min(natural_rows, std.math.maxInt(u16))),
        .trailing_boundary_blank_rows = if (bytes.len > 0)
            trailing_boundary_blank_rows
        else
            0,
        .footer_boundary_gap_rows = transcript_blocks.footerBoundaryGapRowsForTail(if (bytes.len > 0) tail_kind else null),
        .cursor_row = self.cursor_row,
        .cursor_col = self.cursor_col,
        .replaceable_row = self.replaceable_row,
        .tail_kind = if (bytes.len > 0) tail_kind else null,
        .replaceable_active = replaceable_last_line,
    };
}

fn rebaseLineIndexForCappedTail(
    line_index: usize,
    retained_len: usize,
    removed_line_count: usize,
    retained_origin_is_line_start: bool,
) ?usize {
    if (retained_len == 0 or line_index < removed_line_count) return null;
    if (line_index == removed_line_count and !retained_origin_is_line_start) {
        return null;
    }
    return line_index - removed_line_count;
}

pub fn foldedBlockAtTranscriptLine(
    self: anytype,
    folded_summary_indices: []const usize,
    transcript_index: usize,
) ?*const FoldedCommandBlock {
    if (!self.fullTranscriptActive()) return null;
    for (self.notebook.folded_command_blocks.items, 0..) |*block, index| {
        if (index < folded_summary_indices.len and
            folded_summary_indices[index] == transcript_index + 1)
        {
            return block;
        }
    }
    return null;
}

pub fn visibleTranscriptLineCountFromSource(
    self: anytype,
    transcript_total: usize,
    folded_summary_indices: []const usize,
) usize {
    var total = transcript_total;
    if (!self.fullTranscriptActive()) return total;
    for (self.notebook.folded_command_blocks.items, 0..) |block, index| {
        if (index >= folded_summary_indices.len) continue;
        const summary_index = folded_summary_indices[index];
        if (summary_index == 0 or summary_index > transcript_total) continue;
        total -= 1;
        total += block.lines.items.len;
    }
    return total;
}

fn cappedTailStart(bytes: []const u8, limit: usize) usize {
    if (limit == 0) return bytes.len;
    if (bytes.len <= limit) return 0;

    const raw_cut = bytes.len - limit;
    var probe = raw_cut;
    while (probe < bytes.len) : (probe += 1) {
        if (bytes[probe] == '\n') return probe + 1;
    }
    return raw_cut;
}

fn frameCommitted(self: anytype) bool {
    const Shell = @TypeOf(self.*);
    if (comptime @hasField(Shell, "has_committed_frame")) {
        return self.has_committed_frame;
    }
    return false;
}

test "command output override preserves a hidden projection entry" {
    const alloc = std.testing.allocator;
    var overrides: CommandOutputOverrides = .{};
    defer overrides.deinit(alloc);
    try overrides.items.append(alloc, .{
        .entry_id = 7,
        .kind = .command_output,
        .bytes = "replacement\n",
    });
    try overrides.entry_indices.put(alloc, 7, 0);

    var actions = [_]transcript_blocks.EntryRenderAction{.hide};
    applyCommandOutputOverrides(&actions, &overrides);
    try std.testing.expect(actions[0] == .hide);
}

test "command output overrides from an entry leave out what the compact projection hides, at any width" {
    const alloc = std.testing.allocator;
    const TestSource = struct {
        notebook: struct {
            entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
            tool_details: std.ArrayList(transcript_blocks.ToolDetailRecord) = .empty,
            command_output_blocks: std.ArrayList(command_output_runtime.CommandOutputBlock) = .empty,
            command_output_display: transcript_blocks.CommandOutputDisplayState = .{},
        } = .{},
        layout: struct { cols: u16 = 80 } = .{},
        command_output_render: command_output_runtime.CommandOutputRenderPolicy = .{},

        fn deinit(self: *@This(), allocator: Allocator) void {
            for (self.notebook.command_output_blocks.items) |*block| block.deinit(allocator);
            self.notebook.command_output_blocks.deinit(allocator);
            self.notebook.tool_details.deinit(allocator);
            self.notebook.entries.deinit(allocator);
        }
    };

    // Entries in the order of their ids, as appends leave them; out of it, as
    // an insert can; and with an id twice.
    const orders = [_][3]u32{ .{ 1, 2, 3 }, .{ 1, 3, 2 }, .{ 1, 2, 2 } };
    for (orders) |order| for ([_]u16{ 80, 0 }) |cols| {
        var source: TestSource = .{ .layout = .{ .cols = cols } };
        defer source.deinit(alloc);
        for (order) |id| {
            try source.notebook.entries.append(alloc, .{ .raw_bytes = .{ .id = id, .bytes = @constCast(""), .class = .command_output } });
        }
        const maps = command_output_runtime.entry_index_maps_for_test;
        // The block shows entry 2 only on its line, and entry 3 only on a
        // range of pruned lines.
        try source.notebook.command_output_blocks.append(alloc, .{ .total_lines = 2 });
        const block = &source.notebook.command_output_blocks.items[0];
        try block.lines.append(alloc, .{ .stream = .stdout, .text = &.{}, .entry_id = 2, .terminated = true });
        try block.pruned_ranges.append(alloc, .{ .anchor_entry_id = 3, .start_record = 1, .end_record = 2 });

        var full = try buildCommandOutputOverrides(&source, alloc);
        defer full.deinit(alloc);
        var from = try commandOutputOverridesFrom(&source, alloc, 1, .render, null);
        defer derived.freeOverrides(alloc, &from);
        // Every entry is command output, so neither build needs an index map.
        try std.testing.expectEqual(@as(usize, 0), command_output_runtime.entry_index_maps_for_test - maps);

        // Every row the block shows is command output, which the compact
        // projection hides, so neither the full build nor the memo's
        // overrides from an entry render the block.
        try std.testing.expectEqual(@as(usize, 0), full.items.items.len);
        try std.testing.expectEqual(@as(usize, 0), from.items.len);
    };
}

test "command output overrides keep a reclassified row the block shows" {
    const alloc = std.testing.allocator;
    const TestSource = struct {
        notebook: struct {
            entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
            tool_details: std.ArrayList(transcript_blocks.ToolDetailRecord) = .empty,
            command_output_blocks: std.ArrayList(command_output_runtime.CommandOutputBlock) = .empty,
            command_output_display: transcript_blocks.CommandOutputDisplayState = .{},
        } = .{},
        layout: struct { cols: u16 = 80 } = .{},
        command_output_render: command_output_runtime.CommandOutputRenderPolicy = .{},

        fn deinit(self: *@This(), allocator: Allocator) void {
            for (self.notebook.command_output_blocks.items) |*block| block.deinit(allocator);
            self.notebook.command_output_blocks.deinit(allocator);
            self.notebook.tool_details.deinit(allocator);
            self.notebook.entries.deinit(allocator);
        }
    };

    var source: TestSource = .{};
    defer source.deinit(alloc);
    try source.notebook.entries.append(alloc, .{ .raw_bytes = .{ .id = 1, .bytes = @constCast(""), .class = .command_output } });
    try source.notebook.entries.append(alloc, .{ .raw_bytes = .{ .id = 2, .bytes = @constCast(""), .class = .tool_status } });
    try source.notebook.entries.append(alloc, .{ .raw_bytes = .{ .id = 3, .bytes = @constCast(""), .class = .command_output } });
    try source.notebook.command_output_blocks.append(alloc, .{ .total_lines = 2 });
    const block = &source.notebook.command_output_blocks.items[0];
    try block.lines.append(alloc, .{ .stream = .stdout, .text = &.{}, .entry_id = 2, .terminated = true });
    try block.pruned_ranges.append(alloc, .{ .anchor_entry_id = 3, .start_record = 1, .end_record = 2 });

    var full = try buildCommandOutputOverrides(&source, alloc);
    defer full.deinit(alloc);
    var from = try commandOutputOverridesFrom(&source, alloc, 1, .render, null);
    defer derived.freeOverrides(alloc, &from);
    // The block draws an override for each row it shows. The memo from entry
    // 1 keeps the reclassified status row and skips the command output row.
    try std.testing.expectEqual(@as(usize, 2), full.items.items.len);
    try std.testing.expectEqual(@as(usize, 1), from.items.len);
    try std.testing.expectEqual(@as(usize, 1), from.items[0].index);
    try std.testing.expectEqual(transcript_blocks.TranscriptBlockKind.command_output, from.items[0].kind);
    try std.testing.expectEqual(@as(?transcript_blocks.RawEntryClass, .tool_status), derived.rawClass(source.notebook.entries.items[1]));
    var none = try commandOutputOverridesFrom(&source, alloc, 2, .render, null);
    defer derived.freeOverrides(alloc, &none);
    try std.testing.expectEqual(@as(usize, 0), none.items.len);
}

test "minimal projection does not take ownership of command output overrides" {
    const alloc = std.testing.allocator;
    const TestSource = struct {
        notebook: struct {
            entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
            tool_details: std.ArrayList(transcript_blocks.ToolDetailRecord) = .empty,
            command_output_blocks: std.ArrayList(command_output_runtime.CommandOutputBlock) = .empty,
            command_output_display: transcript_blocks.CommandOutputDisplayState = .{},
        } = .{},
        layout: struct { cols: u16 = 80 } = .{},
        command_output_render: command_output_runtime.CommandOutputRenderPolicy = .{},

        fn deinit(self: *@This(), allocator: Allocator) void {
            for (self.notebook.command_output_blocks.items) |*block| block.deinit(allocator);
            self.notebook.command_output_blocks.deinit(allocator);
            self.notebook.tool_details.deinit(allocator);
            self.notebook.entries.deinit(allocator);
        }

        fn fullTranscriptActive(_: *const @This()) bool {
            return false;
        }
    };

    var source: TestSource = .{};
    defer source.deinit(alloc);
    try source.notebook.entries.append(alloc, .{ .raw_bytes = .{
        .id = 1,
        .bytes = @constCast("original\n"),
    } });
    var block = command_output_runtime.CommandOutputBlock{ .entry_id = 1 };
    errdefer block.deinit(alloc);
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "replacement\n"),
        .entry_id = 1,
        .terminated = true,
    });
    block.total_lines = 1;
    block.retained_text_bytes = "replacement\n".len;
    try source.notebook.command_output_blocks.append(alloc, block);

    const bytes = try renderCompactTranscriptBytes(&source, alloc);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "replacement") != null);
}

test "command output overrides fall back to full scan when block index invalidates mid-loop" {
    const alloc = std.testing.allocator;
    const TestSource = struct {
        notebook: struct {
            entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
            tool_details: std.ArrayList(transcript_blocks.ToolDetailRecord) = .empty,
            command_output_blocks: std.ArrayList(command_output_runtime.CommandOutputBlock) = .empty,
            command_output_index: command_output_runtime.BlockIndex = .{},
            command_output_display: transcript_blocks.CommandOutputDisplayState = .{},
        } = .{},
        layout: struct { cols: u16 = 80 } = .{},
        command_output_render: command_output_runtime.CommandOutputRenderPolicy = .{},

        fn deinit(self: *@This(), allocator: Allocator) void {
            self.notebook.command_output_index.deinit(allocator);
            for (self.notebook.command_output_blocks.items) |*block| block.deinit(allocator);
            self.notebook.command_output_blocks.deinit(allocator);
            self.notebook.tool_details.deinit(allocator);
            self.notebook.entries.deinit(allocator);
        }
    };

    var source: TestSource = .{};
    defer source.deinit(alloc);
    for ([_]u32{ 1, 2, 3 }) |id| {
        try source.notebook.entries.append(alloc, .{ .raw_bytes = .{
            .id = id,
            .bytes = @constCast("status\n"),
            .class = .tool_status,
        } });
        var block: command_output_runtime.CommandOutputBlock = .{ .entry_id = id, .total_lines = 1 };
        errdefer block.deinit(alloc);
        {
            const text = try alloc.dupe(u8, "out\n");
            errdefer alloc.free(text);
            try block.lines.append(alloc, .{ .stream = .stdout, .text = text, .entry_id = id, .terminated = true });
        }
        try source.notebook.command_output_blocks.append(alloc, block);
    }
    _ = try command_output_runtime.ensureBlockIndex(&source, alloc);
    // Simulate a corrupted/unsorted full candidate list so setCandidateAssumeCapacity
    // invalidates the index on the first candidate instead of finding it in place.
    source.notebook.command_output_index.candidates.shrinkAndFree(alloc, 3);
    source.notebook.command_output_index.candidates.items[0] = 2;
    source.notebook.command_output_index.candidates.items[1] = 0;
    source.notebook.command_output_index.candidates.items[2] = 1;

    var overrides = try commandOutputOverridesFrom(&source, alloc, 0, .render, null);
    defer derived.freeOverrides(alloc, &overrides);
    try std.testing.expectEqual(@as(usize, 3), overrides.items.len);
}

test "blockCrossesPrefixBoundary detects duplicate entry ids spanning the prefix" {
    const alloc = std.testing.allocator;
    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = @constCast("status\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 1, .bytes = @constCast("out\n"), .class = .command_output } },
    };
    var block: command_output_runtime.CommandOutputBlock = .{ .entry_id = 1 };
    defer block.deinit(alloc);
    try block.source_entry_ids.append(alloc, 1);
    const blocks = [_]command_output_runtime.CommandOutputBlock{block};
    try std.testing.expect(blockCrossesPrefixBoundary(&entries, &blocks, 1));
}

test "commandOutputOverridesFrom keeps override_relevance unknown when a non-output entry emits no override" {
    const alloc = std.testing.allocator;
    var source: struct {
        notebook: struct {
            entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
            tool_details: std.ArrayList(transcript_blocks.ToolDetailRecord) = .empty,
            command_output_blocks: std.ArrayList(command_output_runtime.CommandOutputBlock) = .empty,
            command_output_index: command_output_runtime.BlockIndex = .{},
            command_output_display: transcript_blocks.CommandOutputDisplayState = .{},
        } = .{},
        layout: struct { cols: u16 = 80 } = .{},
        command_output_render: command_output_runtime.CommandOutputRenderPolicy = .{},
    } = .{};
    defer {
        source.notebook.command_output_index.deinit(alloc);
        for (source.notebook.command_output_blocks.items) |*block| block.deinit(alloc);
        source.notebook.command_output_blocks.deinit(alloc);
        source.notebook.tool_details.deinit(alloc);
        source.notebook.entries.deinit(alloc);
    }

    try source.notebook.entries.append(alloc, .{ .raw_bytes = .{
        .id = 1,
        .bytes = @constCast("status\n"),
        .class = .tool_status,
    } });
    // Block references entry 1 (non-output) via entry_id, with no lines yet so
    // renderCompactCommandOutputWithProcessPresentation emits 0 overrides.
    try source.notebook.command_output_blocks.append(alloc, .{ .entry_id = 1, .override_relevance = .unknown });
    _ = try command_output_runtime.ensureBlockIndex(&source, alloc);

    var overrides = try commandOutputOverridesFrom(&source, alloc, 0, .render, null);
    defer derived.freeOverrides(alloc, &overrides);
    try std.testing.expectEqual(@as(usize, 0), overrides.items.len);
    try std.testing.expectEqual(
        command_output_runtime.OverrideRelevance.unknown,
        source.notebook.command_output_blocks.items[0].override_relevance,
    );
}
