//! What a transcript notebook's preparations derive from its content and keep
//! for the next one: the tool-group projection with the command output
//! overrides (`memo.zig`), and the floor below which no write changed the
//! content since (`floors.zig`).
//!
//! Every write to a notebook's entries, tool details, or command output
//! blocks goes through the store, the command output runtime, or a detail
//! setter (`scripts/check-transcript-write-boundary.sh`), and each notes the
//! first entry it changed here, unless it changed nothing. A preparation
//! then projects again only from the start of that entry's tool group, or
//! from the running step when that comes first, and reuses the rest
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
pub const rebuildFrom = floors.rebuildFrom;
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

    pub fn floor(self: *const Derived) usize {
        return self.floors.projection;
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

/// Notes the entry with `entry_id`, when `notebook` holds it.
pub fn noteEntryId(notebook: anytype, entry_id: u32) void {
    if (comptime !@hasField(@TypeOf(notebook.*), "derived")) return;
    // Nothing lies below 0, and a resumed notebook's appends reach it first.
    if (notebook.derived.floor() == 0) return;
    const entries = notebook.entries.items;
    // Output chunks repeatedly dirty the same command until the next
    // preparation. Its first entry can be thousands of rows behind the tail.
    const floor = notebook.derived.floor();
    if (floor < entries.len and entries[floor].id() == entry_id) return;
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (entries[index].id() == entry_id) return noteAt(notebook, index);
    }
}

/// Notes an entry inserted at `index` or removed from it, and a class that
/// changed there: either can join or split the tool group before it.
pub fn noteMoved(notebook: anytype, index: usize) void {
    noteAt(notebook, index -| 1);
}

/// Notes the entry about to go in at the end of `notebook`, with `class`
/// when it is a raw entry. A turn's summary or cancellation notice can change
/// every row of its turn, which then reads as ended, so it notes the turn's
/// first entry.
pub fn noteAppend(notebook: anytype, class: ?transcript_blocks.RawEntryClass) void {
    if (comptime !@hasField(@TypeOf(notebook.*), "derived")) return;
    const entries = notebook.entries.items;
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
