//! What a transcript notebook's preparations derive from its content and keep
//! for the next one: the tool-group projection with the command output
//! overrides (`memo.zig`), and the floors below which no write changed the
//! content since (`floors.zig`).
//!
//! Every write to a notebook's entries, tool details, or command output
//! blocks goes through the store, the command output runtime, or a detail
//! setter (`scripts/check-transcript-write-boundary.sh`), and each notes the
//! first entry it changed here, unless it changed nothing. A write that
//! changes only command output notes the row floor alone (`noteRowsAt`),
//! and a preparation then keeps every action and refreshes the overrides
//! from that entry. After any other write it projects again only from the
//! start of that entry's tool group, or from the running step when that
//! comes first, and reuses the rest
//! (`tests/tla/incremental_transcript/IncrementalTranscript.tla` `ShownMatchesFull`,
//! `BoundedRebuild`). In test builds, `source_preparation.zig` compares every
//! projection it takes this way with a full one.
//!
//! Each notebook keeps its own, so it moves with the notebook when the screen
//! shows another agent (`MemoSlot`). A mutation shadow notes into its own
//! notebook's floor and reads its source's memo without changing it; its
//! commit hands the source its notes.

const std = @import("std");
const transcript_blocks = @import("../../render_engine/transcript_blocks.zig");
const floors = @import("floors.zig");
const memo = @import("memo.zig");

pub const clean = floors.clean;
pub const Reuse = floors.Reuse;
pub const Queued = floors.Queued;
pub const Plan = floors.Plan;
pub const plan = floors.plan;
pub const Memo = memo.Memo;
pub const Key = memo.Key;
pub const Override = memo.Override;
pub const freeOverrides = memo.freeOverrides;

pub const Derived = struct {
    floors: floors.Floors = .{},
    memo: Memo = .{},

    pub fn deinit(self: *Derived) void {
        self.memo.deinit();
    }

    /// Takes a committed mutation shadow's notes as this notebook's own.
    pub fn takeNotes(self: *Derived, shadow: *const Derived) void {
        self.floors.merge(shadow.floors);
    }

    /// The preparation that read the memo kept a new one.
    pub fn settle(self: *Derived) void {
        self.floors = .{};
    }

    /// The first entry any write changed since the last kept projection.
    pub fn floor(self: *const Derived) usize {
        return self.floors.lowest();
    }

    pub fn currentFloors(self: *const Derived) floors.Floors {
        return self.floors;
    }
};

pub const Notes = floors.Floors;

/// The notes on `notebook` so far, for a write that may have to take back
/// its own (`tests/tla/incremental_transcript/IncrementalTranscript.tla`
/// `Fail`). A notebook without derived state keeps none.
pub fn savedNotes(notebook: anytype) Notes {
    if (comptime !@hasField(@TypeOf(notebook.*), "derived")) return .{};
    return notebook.derived.floors;
}

/// Puts back the notes from before a write that changed nothing in the end.
pub fn restoreNotes(notebook: anytype, saved: Notes) void {
    if (comptime !@hasField(@TypeOf(notebook.*), "derived")) return;
    notebook.derived.floors = saved;
}

/// Notes on `notebook` that a write changed its entry at `index`, or the
/// entries from it on. A notebook without derived state, such as a test's
/// fake, keeps none.
pub fn noteAt(notebook: anytype, index: usize) void {
    if (comptime !@hasField(@TypeOf(notebook.*), "derived")) return;
    notebook.derived.floors.note(index);
}

/// Notes on `notebook` that a write changed only what the overrides show from
/// its entry at `index` on: a command output block, a command output entry's
/// bytes, or a command output entry appended at the end (`floors.zig`).
pub fn noteRowsAt(notebook: anytype, index: usize) void {
    if (comptime !@hasField(@TypeOf(notebook.*), "derived")) return;
    notebook.derived.floors.noteRows(index);
}

/// Notes the entry with `entry_id`, when `notebook` holds it.
pub fn noteEntryId(notebook: anytype, entry_id: u32) void {
    _ = noteEntryIdAs(notebook, entry_id, .actions);
}

/// Notes the entry with `entry_id` as `noteRowsAt` does, when `notebook`
/// holds it.
fn noteRowsEntryId(notebook: anytype, entry_id: u32) void {
    _ = noteEntryIdAs(notebook, entry_id, .rows);
}

/// Notes as `noteRowsAt` does a group of entries whose ids are all at least
/// `lowest_id`, such as a command output block's: from the entry with
/// `lowest_id`, or, when `notebook` no longer holds it, from the first entry
/// whose id is above it. No kept entry of the group lies before that one,
/// whatever the order of the entries.
pub fn noteRowsFromLowestEntryId(notebook: anytype, lowest_id: u32) void {
    if (comptime !@hasField(@TypeOf(notebook.*), "derived")) return;
    if (noteEntryIdAs(notebook, lowest_id, .rows)) return;
    const entries = notebook.entries.items;
    const below_floor = @min(notebook.derived.floors.rows, entries.len);
    for (entries[0..below_floor], 0..) |entry, index| {
        if (entry.id() < lowest_id) continue;
        noteRowsAt(notebook, index);
        return;
    }
}

const NoteKind = enum { rows, actions };

/// Whether the floor now covers the entry with `entry_id`: false only when
/// `notebook` does not hold it.
fn noteEntryIdAs(notebook: anytype, entry_id: u32, kind: NoteKind) bool {
    if (comptime !@hasField(@TypeOf(notebook.*), "derived")) return true;
    const notes_now = notebook.derived.floors;
    const floor = switch (kind) {
        .rows => notes_now.rows,
        .actions => notes_now.actions,
    };
    // Nothing lies below 0, and a resumed notebook's appends reach it first.
    if (floor == 0) return true;
    const entries = notebook.entries.items;
    // Output chunks repeatedly dirty the same command until the next
    // preparation. Its first entry can be thousands of rows behind the tail.
    if (floor < entries.len and entries[floor].id() == entry_id) return true;
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (entries[index].id() != entry_id) continue;
        switch (kind) {
            .rows => noteRowsAt(notebook, index),
            .actions => noteAt(notebook, index),
        }
        return true;
    }
    return false;
}

/// Notes an entry inserted at `index` or removed from it, and a class that
/// changed there: either can join or split the tool group before it.
pub fn noteMoved(notebook: anytype, index: usize) void {
    noteAt(notebook, index -| 1);
}

/// The visible turn start holding `index` after an id prefix change. A visible
/// turn end or user message bounds it; a visible turn summary in the suffix
/// moves it after the last visible turn end, since its recap counts the turn.
/// Hidden marks do not count: compact grouping skips hidden entries.
pub fn turnStart(entries: []const transcript_blocks.TranscriptEntry, index: usize) usize {
    if (entries.len == 0) return 0;
    const x = @min(index, entries.len - 1);
    const starts_user = entries[x] == .user_turn and visibleEntry(entries[x]);
    var base: usize = if (starts_user) x else 0;
    if (!starts_user) {
        var i = x;
        while (i > 0) {
            i -= 1;
            const entry = entries[i];
            if (!visibleEntry(entry)) continue;
            if (entry == .user_turn) {
                base = i;
                break;
            }
            if (endsTurn(rawClass(entry))) {
                base = i + 1;
                break;
            }
        }
    }
    for (entries[@min(base, entries.len)..]) |entry| {
        if (rawClass(entry) != .turn_summary or !visibleEntry(entry)) continue;
        var i = x;
        while (i > 0) {
            i -= 1;
            if (visibleEntry(entries[i]) and endsTurn(rawClass(entries[i]))) return i + 1;
        }
        return 0;
    }
    return base;
}

fn visibleEntry(entry: transcript_blocks.TranscriptEntry) bool {
    return transcript_blocks.isEntryVisibleInCompactPresentation(entry);
}

/// Notes the entry about to go in at the end of `notebook`, with `class`
/// when it is a raw entry. A command output entry changes no action, so it
/// notes only the row floor. A turn's summary or cancellation notice can
/// change every row of its turn, which then reads as ended, so it notes the
/// turn's first entry.
pub fn noteAppend(notebook: anytype, class: ?transcript_blocks.RawEntryClass) void {
    if (comptime !@hasField(@TypeOf(notebook.*), "derived")) return;
    const entries = notebook.entries.items;
    if (class == .command_output) return noteRowsAt(notebook, entries.len);
    noteAt(notebook, entries.len);
    if (!endsTurn(class)) return;
    var index = entries.len;
    while (index > 0 and !endsTurn(rawClass(entries[index - 1]))) index -= 1;
    noteAt(notebook, index);
}

/// The class of a raw entry; null for any other entry.
pub fn rawClass(entry: transcript_blocks.TranscriptEntry) ?transcript_blocks.RawEntryClass {
    return switch (entry) {
        .raw_bytes => |raw| raw.class,
        else => null,
    };
}

fn endsTurn(class: ?transcript_blocks.RawEntryClass) bool {
    const value = class orelse return false;
    return value == .turn_summary or value == .turn_cancellation;
}

test "an appended turn end notes its turn's first entry" {
    const Notebook = struct {
        entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
        derived: Derived = .{},
    };
    const alloc = std.testing.allocator;
    var notebook: Notebook = .{};
    defer notebook.entries.deinit(alloc);
    for ([_]transcript_blocks.RawEntryClass{ .tool_status, .turn_summary, .tool_status, .tool_status }, 1..) |class, id| {
        try notebook.entries.append(alloc, .{ .raw_bytes = .{ .id = @intCast(id), .bytes = "", .class = class } });
    }
    noteAppend(&notebook, .tool_status);
    try std.testing.expectEqual(@as(usize, 4), notebook.derived.floor());
    noteAppend(&notebook, .turn_cancellation);
    try std.testing.expectEqual(@as(usize, 2), notebook.derived.floor());
    noteEntryId(&notebook, 1);
    try std.testing.expectEqual(@as(usize, 0), notebook.derived.floor());
}

test "an appended command output entry notes only the row floor" {
    const Notebook = struct {
        entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty,
        derived: Derived = .{},
    };
    const alloc = std.testing.allocator;
    var notebook: Notebook = .{};
    defer notebook.entries.deinit(alloc);
    for ([_]transcript_blocks.RawEntryClass{ .tool_status, .command_output, .command_output }, 1..) |class, id| {
        try notebook.entries.append(alloc, .{ .raw_bytes = .{ .id = @intCast(id), .bytes = "", .class = class } });
    }
    noteAppend(&notebook, .command_output);
    try std.testing.expectEqual(@as(usize, 3), notebook.derived.floors.rows);
    try std.testing.expectEqual(clean, notebook.derived.floors.actions);
    noteRowsEntryId(&notebook, 2);
    try std.testing.expectEqual(@as(usize, 1), notebook.derived.floors.rows);
    try std.testing.expectEqual(clean, notebook.derived.floors.actions);
    noteEntryId(&notebook, 3);
    try std.testing.expectEqual(@as(usize, 2), notebook.derived.floors.actions);
}
