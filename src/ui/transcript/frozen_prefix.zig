//! The frozen prefix: the renderer's state after the entries that belong to
//! finished turns and to the running turn's finished steps, kept so the next
//! preparation renders only the entries after them.
//!
//! Every reuse is checked by content. A slot holds the key its entries had
//! when it was captured: a hash of those entries, the render action each one
//! got, the width, and the styles. A preparation resumes from the slot only
//! when the same entries hash to the same key now, so an entry changed in
//! place, a removed entry, a new width, or a different tool grouping makes it
//! render everything again rather than show stale rows.
//!
//! The slots live in the transcript runtime. The mutation shadows cloned from
//! it borrow its store, so a commit's preparation reuses the prefix too.
//! In test builds, the oracle in `source_preparation.zig` checks every resumed
//! render against a full one.

const std = @import("std");
const builtin = @import("builtin");
const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
const transcript_blocks = @import("../render_engine/transcript_blocks.zig");
const user_message_card = @import("../assistant/user_message_card.zig");

const Allocator = std.mem.Allocator;
const TranscriptEntry = transcript_blocks.TranscriptEntry;
const EntryRenderAction = transcript_blocks.EntryRenderAction;
const PreparationResume = transcript_blocks.PreparationResume;

/// The renders that walk every entry: the prepared flow the painter uses,
/// the plain transcript bytes the store keeps, and the compact bytes, with
/// tool groups, the store keeps when a command's output changes.
pub const Mode = enum { prepared, plain, compact };

/// Process-wide monotonic slot identity so flows from different `FrozenPrefix`
/// instances never collide (RULES A4). Single-threaded targets (including
/// `wasm32-wasi`, which lacks 64-bit atomics) use a plain `u64`.
var next_slot_id: if (builtin.single_threaded) u64 else std.atomic.Value(u64) =
    if (builtin.single_threaded) 1 else .init(1);

fn takeSlotId() u64 {
    if (comptime builtin.single_threaded) {
        const id = next_slot_id;
        next_slot_id +%= 1;
        if (next_slot_id == 0) next_slot_id = 1;
        return id;
    }
    while (true) {
        const id = next_slot_id.fetchAdd(1, .monotonic);
        if (id != 0) return id;
    }
}

const Slot = struct {
    id: u64 = 0,
    key: u64,
    state: PreparationResume,
    /// The allocator `state` and `lines` use.
    alloc: Allocator,
    lines: ?Lines = null,
};

/// The hard lines of a prepared prefix that end at or before its last newline,
/// with their visual rows, so a preparation measures only the lines after
/// them. `starts` holds every line start below `complete_end`.
pub const Lines = struct {
    complete_end: usize,
    starts: []usize,
    visual_rows: []u16,
};

const RecentLines = struct {
    cols: u16,
    prefix_hash: u64,
    alloc: Allocator,
    lines: Lines,
};

pub const FrozenPrefix = struct {
    /// A preparation overlay borrows the live store through a shallow copy
    /// with this set: it may resume from a valid slot but never capture,
    /// attach, or change counters or streaming caches.
    read_only: bool = false,
    slots: [@typeInfo(Mode).@"enum".field_names.len]?Slot = @splat(null),
    /// Preparations that resumed, that found no valid slot, and captures,
    /// for tests.
    hits: if (builtin.is_test) u64 else void = if (builtin.is_test) 0 else {},
    misses: if (builtin.is_test) u64 else void = if (builtin.is_test) 0 else {},
    captures: if (builtin.is_test) u64 else void = if (builtin.is_test) 0 else {},
    /// Incremental wrap cache for a growing committed `.assistant_turn` entry,
    /// cleared once the finished turn is captured into the frozen prefix.
    assistant_wrap_cache: assistant_wrap.AssistantWrapCache = .{},
    /// Complete-line index of the previous prepared source while a reply is
    /// still growing past `slots[.prepared]`, so streaming and turn-end
    /// preparations measure only newly appended lines.
    recent_lines: ?RecentLines = null,

    pub fn deinit(self: *FrozenPrefix) void {
        if (self.read_only) return;
        for (&self.slots) |*slot| clear(slot);
        self.clearStreamingCaches();
    }

    /// The slot for `mode` when it covers at most `limit` entries and they
    /// still hash to its key.
    pub fn valid(
        self: *FrozenPrefix,
        mode: Mode,
        entries: []const TranscriptEntry,
        actions: []const EntryRenderAction,
        cols: u16,
        styles: transcript_blocks.Styles,
        limit: usize,
    ) ?*const PreparationResume {
        const slot = &(self.slots[@backingInt(mode)] orelse return null);
        const count = slot.state.entry_count;
        if (count > limit or count > entries.len) return null;
        if (mode != .plain and count > 0 and
            (count == entries.len or transcript_blocks.skipsSummaryFloat(entries[count])) and
            openSummaryStart(entries, count) != null) return null;
        const prefix_actions = if (actions.len == 0)
            &.{}
        else if (actions.len < count)
            return null
        else
            actions[0..count];
        if (slot.key != key(mode, entries[0..count], prefix_actions, cols, styles)) return null;
        return &slot.state;
    }

    /// Takes ownership of `state`, captured with `alloc`, replacing the slot.
    pub fn store(self: *FrozenPrefix, mode: Mode, slot_key: u64, state: PreparationResume, alloc: Allocator) void {
        if (self.read_only) {
            var discarded = state;
            discarded.deinit(alloc);
            return;
        }
        const slot = &self.slots[@backingInt(mode)];
        clear(slot);
        slot.* = .{
            .id = takeSlotId(),
            .key = slot_key,
            .state = state,
            .alloc = alloc,
        };
        if (comptime builtin.is_test) self.captures += 1;
    }

    /// Monotonic identity of the immutable bytes held in the slot for `mode`,
    /// or 0 when the slot is empty.
    pub fn slotId(self: *const FrozenPrefix, mode: Mode) u64 {
        const slot = &(self.slots[@backingInt(mode)] orelse return 0);
        return slot.id;
    }

    /// The cached lines of the slot for `mode`, when they have been attached.
    pub fn lines(self: *const FrozenPrefix, mode: Mode) ?*const Lines {
        const slot = &(self.slots[@backingInt(mode)] orelse return null);
        return if (slot.lines) |*value| value else null;
    }

    /// Attaches the lines of the slot's prefix, taken from the line index of a
    /// render that starts with the prefix bytes. Does nothing when the slot
    /// has lines, has no complete line, or `bytes` does not start with its
    /// prefix.
    pub fn attachLines(
        self: *FrozenPrefix,
        mode: Mode,
        bytes: []const u8,
        starts: []const usize,
        visual_rows: []const u16,
    ) !void {
        if (self.read_only) return;
        const slot = &(self.slots[@backingInt(mode)] orelse return);
        if (slot.lines != null) return;
        const prefix = slot.state.bytes;
        const last_newline = std.mem.findScalarLast(u8, prefix, '\n') orelse return;
        const complete_end = last_newline + 1;
        if (complete_end > bytes.len or !std.mem.eql(u8, bytes[0..complete_end], prefix[0..complete_end])) return;
        var count: usize = 0;
        while (count < starts.len and starts[count] < complete_end) count += 1;
        // Both copies exist before `slot.lines` is written: a literal with a
        // `try` inside writes its earlier fields into the slot first, and the
        // errdefer would leave the slot holding freed starts.
        const owned_starts = try slot.alloc.dupe(usize, starts[0..count]);
        errdefer slot.alloc.free(owned_starts);
        const owned_rows = try slot.alloc.dupe(u16, visual_rows[0..count]);
        slot.lines = .{
            .complete_end = complete_end,
            .starts = owned_starts,
            .visual_rows = owned_rows,
        };
    }

    pub fn clearStreamingCaches(self: *FrozenPrefix) void {
        if (self.read_only) return;
        self.assistant_wrap_cache.clear();
        if (self.recent_lines) |recent| {
            recent.alloc.free(recent.lines.starts);
            recent.alloc.free(recent.lines.visual_rows);
            self.recent_lines = null;
        }
    }

    /// Returns the longest cached line index valid for `bytes` at `cols`,
    /// preferring `recent_lines` when it extends past `slot_lines` and matches
    /// the leading bytes by content hash.
    pub fn linesForBytes(
        self: *const FrozenPrefix,
        bytes: []const u8,
        cols: u16,
        slot_lines: ?*const Lines,
    ) ?*const Lines {
        if (self.recent_lines) |*recent| {
            const min_end = if (slot_lines) |lines_ptr| lines_ptr.complete_end else 0;
            if (recent.cols == cols and
                recent.lines.complete_end > min_end and
                recent.lines.complete_end <= bytes.len and
                bytesHash(bytes[0..recent.lines.complete_end]) == recent.prefix_hash)
            {
                return &recent.lines;
            }
        }
        return slot_lines;
    }

    /// Minimum complete-line bytes past the frozen prefix slot before caching
    /// `recent_lines`, avoiding cache allocations for tiny incremental tails.
    const recent_lines_min_suffix_bytes: usize = 4096;

    /// Caches the complete lines of `bytes` (up to its last newline) so the
    /// next streaming or turn-end preparation measures only lines appended
    /// after them. Does nothing when the frozen prefix slot already covers them
    /// or the suffix past the slot is small.
    pub fn attachRecentLines(
        self: *FrozenPrefix,
        bytes: []const u8,
        cols: u16,
        starts: []const usize,
        visual_rows: []const u16,
        alloc: Allocator,
    ) !void {
        if (self.read_only) return;
        const last_newline = std.mem.findScalarLast(u8, bytes, '\n') orelse return;
        const complete_end = last_newline + 1;
        const slot_end = if (self.lines(.prepared)) |slot_lines| slot_lines.complete_end else 0;
        if (complete_end <= slot_end or complete_end - slot_end < recent_lines_min_suffix_bytes) return;
        const hash = bytesHash(bytes[0..complete_end]);
        if (self.recent_lines) |recent| {
            if (recent.cols == cols and
                recent.lines.complete_end == complete_end and
                hash == recent.prefix_hash)
            {
                return;
            }
        }
        var count: usize = 0;
        while (count < starts.len and starts[count] < complete_end) count += 1;
        const owned_starts = try alloc.dupe(usize, starts[0..count]);
        errdefer alloc.free(owned_starts);
        const owned_rows = try alloc.dupe(u16, visual_rows[0..count]);
        if (self.recent_lines) |old| {
            old.alloc.free(old.lines.starts);
            old.alloc.free(old.lines.visual_rows);
        }
        self.recent_lines = .{
            .cols = cols,
            .prefix_hash = hash,
            .alloc = alloc,
            .lines = .{
                .complete_end = complete_end,
                .starts = owned_starts,
                .visual_rows = owned_rows,
            },
        };
    }

    fn clear(slot: *?Slot) void {
        if (slot.*) |*value| {
            value.state.deinit(value.alloc);
            if (value.lines) |held| {
                value.alloc.free(held.starts);
                value.alloc.free(held.visual_rows);
            }
        }
        slot.* = null;
    }
};

fn openSummaryStart(entries: []const TranscriptEntry, limit: usize) ?usize {
    var i = limit;
    while (i > 0 and transcript_blocks.skipsSummaryFloat(entries[i - 1])) i -= 1;
    if (i > 0 and entries[i - 1] == .raw_bytes and entries[i - 1].raw_bytes.class == .turn_summary) return i - 1;
    return null;
}

/// Prefix boundary for rendered entry slots. Keeps an open run of a visible
/// turn summary and trailing entries it floats past unfrozen, and freezes the
/// run once a non-floating entry closes it.
pub fn boundary(entries: []const TranscriptEntry) usize {
    const raw = projectionBoundary(entries);
    if (openSummaryStart(entries, raw)) |start| {
        var end = raw;
        while (end < entries.len and transcript_blocks.skipsSummaryFloat(entries[end])) end += 1;
        return if (end == entries.len) start else end;
    }
    return raw;
}

/// The entries before this index belong to finished turns or to finished
/// steps of the running turn: it is the start of the running turn's newest
/// reply, or just after the last turn summary when the turn has none yet. A
/// tool group can span the reply. Its projection then starts earlier, and
/// a changed group header invalidates the prefix key.
pub fn projectionBoundary(entries: []const TranscriptEntry) usize {
    const turn_start = lastTurnEnd(entries);
    var index = entries.len;
    while (index > turn_start) {
        index -= 1;
        if (entries[index] == .assistant_turn) return index;
    }
    return turn_start;
}

/// Just after the last turn summary, which closes a turn; 0 when none has come.
fn lastTurnEnd(entries: []const TranscriptEntry) usize {
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        switch (entries[index]) {
            .raw_bytes => |raw| if (raw.class == .turn_summary) return index + 1,
            else => {},
        }
    }
    return 0;
}

/// The content key of a prefix: its entries, their render actions, the width,
/// and the styles, the sent-message card's own styles too. A key covers every entry of the finished turns and is
/// checked on every preparation, so it folds small fields with an integer mix
/// and hashes each byte payload once, instead of streaming every field.
pub fn key(
    mode: Mode,
    entries: []const TranscriptEntry,
    actions: []const EntryRenderAction,
    cols: u16,
    styles: transcript_blocks.Styles,
) u64 {
    var h: u64 = 0x7472616e73637269;
    h = mix(h, @backingInt(mode));
    h = mix(h, cols);
    h = mix(h, deepHash(styles));
    h = mix(h, user_message_card.stylesGeneration());
    h = mix(h, entries.len);
    for (entries) |entry| h = hashEntry(h, entry);
    h = mix(h, actions.len);
    for (actions) |action| h = hashAction(h, action);
    return h;
}

fn mix(h: u64, value: u64) u64 {
    return std.hash.int(h ^ value);
}

fn bytesHash(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

fn deepHash(value: anytype) u64 {
    var hasher = std.hash.Wyhash.init(0);
    std.hash.autoHashStrat(&hasher, value, .Deep);
    return hasher.final();
}

fn flags(a: bool, b: bool) u64 {
    return @as(u64, @intFromBool(a)) | @as(u64, @intFromBool(b)) << 1;
}

fn hashEntry(start: u64, entry: TranscriptEntry) u64 {
    var h = mix(start, @backingInt(std.meta.activeTag(entry)));
    switch (entry) {
        // Most entries are tool and status lines, so these are keyed field by
        // field. A new field must be keyed here too.
        .raw_bytes => |value| {
            comptime std.debug.assert(@typeInfo(@TypeOf(value)).@"struct".field_names.len == 9);
            // `tail_trimmed` and `trimmed_rows` only mark freed tail entries for Ctrl+O pages, not inline paint.
            _ = value.tail_trimmed;
            _ = value.trimmed_rows;
            h = mix(h, value.id);
            h = mix(h, @bitCast(value.created_at_ms));
            h = mix(h, flags(value.inline_hidden, value.lifecycle_pinned));
            h = mix(h, @backingInt(value.class));
            h = mix(h, bytesHash(value.bytes));
            h = mix(h, @backingInt(std.meta.activeTag(value.turn_recap)));
            switch (value.turn_recap) {
                .text => |text| h = mix(h, bytesHash(text)),
                .uncomputed, .empty => {},
            }
        },
        // The text buffer's capacity differs between clones; only its bytes count.
        .assistant_turn => |value| {
            h = mix(h, value.id);
            h = mix(h, @bitCast(value.created_at_ms));
            h = mix(h, flags(value.inline_hidden, value.sealed));
            h = mix(h, bytesHash(value.segments.text.items));
        },
        // An image's decoded bytes can be large and do not change how the
        // prompt renders; its identity and size do.
        .user_turn => |value| {
            var hasher = std.hash.Wyhash.init(0);
            std.hash.autoHash(&hasher, value.id);
            std.hash.autoHash(&hasher, value.created_at_ms);
            std.hash.autoHash(&hasher, value.inline_hidden);
            std.hash.autoHashStrat(&hasher, value.turn.text, .Deep);
            std.hash.autoHashStrat(&hasher, value.turn.work_id, .Deep);
            std.hash.autoHashStrat(&hasher, value.skill_tokens, .Deep);
            std.hash.autoHash(&hasher, value.turn.images.len);
            for (value.turn.images) |image| {
                std.hash.autoHash(&hasher, image.id);
                std.hash.autoHashStrat(&hasher, image.path, .Deep);
                std.hash.autoHashStrat(&hasher, image.media_type, .Deep);
                std.hash.autoHashStrat(&hasher, image.snapshot_path, .Deep);
                std.hash.autoHashStrat(&hasher, image.snapshot_sha256, .Deep);
                std.hash.autoHashStrat(&hasher, image.source_ref, .Deep);
                std.hash.autoHashStrat(&hasher, image.blob_path, .Deep);
                std.hash.autoHash(&hasher, if (image.inline_data) |data| data.len else 0);
            }
            h = mix(h, hasher.final());
        },
        inline else => |value| h = mix(h, deepHash(value)),
    }
    return h;
}

fn hashAction(start: u64, action: EntryRenderAction) u64 {
    return switch (action) {
        .keep => mix(start, 1),
        .hide => mix(start, 2),
        .override => |value| blk: {
            comptime std.debug.assert(@typeInfo(@TypeOf(value)).@"struct".field_names.len == 3);
            var h = mix(start, 3);
            h = mix(h, @backingInt(value.kind));
            h = mix(h, bytesHash(value.bytes));
            h = mix(h, value.line_provenance.len);
            for (value.line_provenance) |line| h = mix(h, provenanceWord(line));
            break :blk h;
        },
    };
}

/// One line's provenance as a word: its tag in the low byte, then its fields.
fn provenanceWord(line: transcript_blocks.LineProvenance) u64 {
    const tag: u64 = @backingInt(std.meta.activeTag(line));
    return switch (line) {
        .entry => |value| tag | @as(u64, value.entry_id) << 8 |
            @as(u64, @backingInt(value.entry_class)) << 40 |
            @as(u64, @backingInt(value.projection_part)) << 52,
        .folded_command_output => |value| tag |
            (if (value.entry_id) |id| @as(u64, id) << 8 | 1 << 40 else 0) |
            @as(u64, @backingInt(value.stream)) << 41,
        .block_separator, .capped_continuation, .unattributed, .empty_transcript => tag,
    };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn rawEntry(id: u32, bytes: []const u8, class: transcript_blocks.RawEntryClass) TranscriptEntry {
    return .{ .raw_bytes = .{ .id = id, .bytes = bytes, .class = class } };
}

test "the boundary is just after the last turn summary" {
    try testing.expectEqual(@as(usize, 0), boundary(&.{}));
    try testing.expectEqual(@as(usize, 0), boundary(&.{rawEntry(1, "welcome\n", .welcome)}));
    const entries = [_]TranscriptEntry{
        rawEntry(1, "welcome\n", .welcome),
        rawEntry(2, "● Read\n", .tool_status),
        rawEntry(3, "0s\n", .turn_summary),
        rawEntry(4, "● Ran\n", .tool_status),
        rawEntry(5, "1s\n", .turn_summary),
        rawEntry(6, "● Running\n", .tool_status),
    };
    try testing.expectEqual(@as(usize, 5), boundary(&entries));
    try testing.expectEqual(@as(usize, 3), boundary(entries[0..4]));
}

test "the key changes with an entry, an action, the width, and the styles" {
    const entries = [_]TranscriptEntry{ rawEntry(1, "one\n", .unknown_raw), rawEntry(2, "two\n", .tool_status) };
    const changed = [_]TranscriptEntry{ rawEntry(1, "one\n", .unknown_raw), rawEntry(2, "two!\n", .tool_status) };
    const actions = [_]EntryRenderAction{ .keep, .keep };
    const hidden = [_]EntryRenderAction{ .keep, .hide };
    const base = key(.prepared, &entries, &actions, 80, .{});
    try testing.expectEqual(base, key(.prepared, &entries, &actions, 80, .{}));
    try testing.expect(base != key(.prepared, &changed, &actions, 80, .{}));
    try testing.expect(base != key(.prepared, &entries, &hidden, 80, .{}));
    try testing.expect(base != key(.prepared, &entries, &actions, 81, .{}));
    try testing.expect(base != key(.prepared, &entries, &actions, 80, .{ .dim_style = "\x1b[2m" }));
    try testing.expect(base != key(.plain, &entries, &.{}, 80, .{}));
    // A sent message draws in the card's styles, so a theme or setting
    // change to them changes the key too.
    defer user_message_card.setFillEnabled(false);
    user_message_card.setFillEnabled(!user_message_card.fillEnabled());
    try testing.expect(base != key(.prepared, &entries, &actions, 80, .{}));
    const pinned = [_]TranscriptEntry{ rawEntry(1, "one\n", .unknown_raw), .{ .raw_bytes = .{ .id = 2, .bytes = "two\n", .class = .tool_status, .lifecycle_pinned = true } } };
    try testing.expect(base != key(.prepared, &pinned, &actions, 80, .{}));
    const header = [_]transcript_blocks.LineProvenance{.{ .entry = .{ .entry_id = 2, .entry_class = .tool_status, .projection_part = .group_header } }};
    const child = [_]transcript_blocks.LineProvenance{.{ .entry = .{ .entry_id = 2, .entry_class = .tool_status, .projection_part = .group_child } }};
    const as_header = [_]EntryRenderAction{ .keep, .{ .override = .{ .kind = .tool_status, .bytes = "x\n", .line_provenance = &header } } };
    const as_child = [_]EntryRenderAction{ .keep, .{ .override = .{ .kind = .tool_status, .bytes = "x\n", .line_provenance = &child } } };
    try testing.expect(key(.prepared, &entries, &as_header, 80, .{}) != key(.prepared, &entries, &as_child, 80, .{}));
}

test "an assistant entry keys by its text, not its buffer capacity" {
    const alloc = testing.allocator;
    var small: std.ArrayList(u8) = .empty;
    defer small.deinit(alloc);
    try small.appendSlice(alloc, "same text");
    var large: std.ArrayList(u8) = .empty;
    defer large.deinit(alloc);
    try large.ensureTotalCapacity(alloc, 4096);
    try large.appendSlice(alloc, "same text");
    const a = [_]TranscriptEntry{.{ .assistant_turn = .{ .id = 1, .segments = .{ .text = small } } }};
    const b = [_]TranscriptEntry{.{ .assistant_turn = .{ .id = 1, .segments = .{ .text = large } } }};
    try testing.expectEqual(key(.plain, &a, &.{}, 80, .{}), key(.plain, &b, &.{}, 80, .{}));
}

test "a slot is valid only while its entries hash the same" {
    const alloc = testing.allocator;
    var store: FrozenPrefix = .{};
    defer store.deinit();
    const entries = [_]TranscriptEntry{ rawEntry(1, "one\n", .unknown_raw), rawEntry(2, "0s\n", .turn_summary), rawEntry(3, "live\n", .tool_status) };
    var captured: ?PreparationResume = null;
    var rendered = try transcript_blocks.renderEntriesForPreparation(alloc, &entries, 80, .{}, .{
        .capture_at = 2,
        .captured = &captured,
    });
    rendered.deinit(alloc);
    store.store(.plain, key(.plain, entries[0..2], &.{}, 80, .{}), captured.?, alloc);
    try testing.expect(store.valid(.plain, &entries, &.{}, 80, .{}, 3) != null);
    // The boundary moved before the slot, or the width changed.
    try testing.expect(store.valid(.plain, &entries, &.{}, 80, .{}, 1) == null);
    try testing.expect(store.valid(.plain, &entries, &.{}, 70, .{}, 3) == null);
    // An entry inside the prefix changed in place.
    const changed = [_]TranscriptEntry{ rawEntry(1, "uno\n", .unknown_raw), rawEntry(2, "0s\n", .turn_summary), rawEntry(3, "live\n", .tool_status) };
    try testing.expect(store.valid(.plain, &changed, &.{}, 80, .{}, 3) == null);
    // An entry after it did not matter.
    const later = [_]TranscriptEntry{ rawEntry(1, "one\n", .unknown_raw), rawEntry(2, "0s\n", .turn_summary), rawEntry(3, "done\n", .tool_status) };
    try testing.expect(store.valid(.plain, &later, &.{}, 80, .{}, 3) != null);
}
