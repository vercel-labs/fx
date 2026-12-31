//! The libfx journal: one session as the ordered events a host stores.
//!
//! A host passes a `persistence` store to `createFxEngine`; fx appends an
//! event for each state change and rebuilds the session from the stored
//! events. This file
//! only encodes and folds events. Sending them is the ACP layer's job.
//!
//! Each event is one JSON object:
//!
//!   {"v":1,"seq":N,"turn":T,"type":"...","data":...}
//!
//! `seq` counts from 1 with no gaps. `turn` is the turn the event belongs to:
//! one more than the number of turns committed before it. `data` uses the
//! session codecs fx already persists, so its shape is fx's to change.
//!
//! - `turn_committed`: a finished turn, as one history entry
//! - `turn_progress`: the open turn so far, before each model request
//! - `tool_intent`: the tool calls about to run, before any of them starts
//! - `turn_progress_cleared`: the open turn ended without a history entry
//! - `history_replaced`: the whole history, after compaction
//! - `input_accepted`: a steer or follow-up the host handed in, before the
//!   model sees it
//! - `input_withdrawn`: a steer the host took back before it was placed, or
//!   a follow-up whose turn ended before its first progress
//! - `turn_yielded`: the open turn stopped before its next model request at
//!   the time the host gave it, to continue later without being told it was
//!   interrupted
//! - `tool_result`: one call of the running batch finished, with what the
//!   model sees, so a crash before the next progress leaves it answered
//! - `turn_resumed`: a crashed turn resumed, with the abrupt deaths libfx
//!   counted for it, stored before the resume reruns or sends anything
//! - `turn_cancelling`: the host cancelled the open turn. It comes before the
//!   turn's end, so a load that finds the turn still open ends it as
//!   cancelled and never continues it (D108)
//!
//! A `turn_progress` after the turn's first may carry only what is new since
//! the one before it, named by its `seq` in `base`: `data` then leaves out
//! the user's turn, and its execution lists only the items after the base's,
//! while `steps` counts all of the turn's tool steps. The first progress of a
//! turn carries everything, and so does one after anything earlier changed,
//! such as a compaction during the turn. Events that use `base` or are a
//! `tool_result` are version 2; every other event stays version 1, so an fx
//! that reads only version 1 still loads a journal without them.
//! An event that names an image instead of holding its bytes, one the host
//! stored or one the session dropped, is version 3, so an fx that reads only
//! up to version 2 refuses it as newer. A `turn_resumed` is version 5, so an
//! fx that reads only up to version 4 reports it as newer too, and a
//! `turn_cancelling` is version 6, so an fx that reads only up to version 5
//! reports it as newer instead of skipping it and continuing the turn.
//!
//! A `turn_progress` event lists the inputs its model request carries for
//! the first time in `inputs`, so placement is stored with the text it
//! places, and names the model the request goes to in `model`. A turn's
//! first progress carries the host's id for the turn in `turnId`. A steer
//! belongs to the turn it arrives in; a follow-up waits for the turn that
//! runs it.
const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const text_utils = @import("../../shared/text_utils.zig");
const types = @import("../../shared/types.zig");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const session_codec = @import("../../session/session_codec.zig");
const image_data = @import("../../images/image_data.zig");
const checkpoint_codec = @import("checkpoint.zig");
const compactor = @import("../../compactor/compactor.zig");

const Allocator = std.mem.Allocator;

/// The newest event version this fx reads and writes.
const version: u8 = provenance_version;
/// The version of an event that needs none of the later additions.
const plain_version: u8 = 1;
/// The version of a `tool_result` and of a progress that extends another.
const delta_version: u8 = 2;
/// The version of an event that names an image instead of holding its
/// bytes, one the host stored (`inline_ref`) or one the session dropped, so an
/// fx that reads only up to version 2 reports a newer journal instead of an
/// invalid one.
const naming_version: u8 = 3;
/// The version of an event that holds a turn `session_codec` writes at
/// execution schema 11 or later (`executionUsesNotesSchema`: D93, D94, D103,
/// D106), whatever else it holds, so an fx that reads only up to version 3
/// reports a newer journal instead of an invalid one.
const notes_version: u8 = 4;
/// The version of a `turn_resumed` event, so an fx that reads only up to
/// version 4 reports a newer journal instead of an invalid one.
const resumed_version: u8 = 5;
/// The version of a `turn_cancelling` event, so an fx that reads only up to
/// version 5 reports a newer journal instead of continuing a cancelled turn.
const cancelling_version: u8 = 6;
/// The version of an event that holds a steering handoff
/// (`session_codec.turnHasSteeringHandoff`), whatever else it holds, so an fx
/// that reads only up to version 6 reports a newer journal instead of an
/// invalid one.
const handoff_version: u8 = 7;
/// The version of an event that carries durable tool-call `provenance`, so an
/// older fx reports a newer journal instead of an invalid one.
const provenance_version: u8 = 8;
/// The most event bytes one load accepts, and the most bytes one snapshot
/// holds: each travels as one host attachment, and an attachment holds at
/// most one kernel checkpoint. Longer sessions need snapshots.
pub const max_load_bytes: usize = checkpoint_codec.max_checkpoint_bytes;
pub const max_snapshot_bytes: usize = checkpoint_codec.max_checkpoint_bytes;
/// The largest `seq` or turn a host can carry: hosts in JavaScript hold them
/// as numbers.
const max_safe_position: u64 = (1 << 53) - 1;
pub const max_history_turns = checkpoint_codec.max_history_turns;

const EventType = enum {
    turn_committed,
    turn_progress,
    tool_intent,
    turn_progress_cleared,
    history_replaced,
    input_accepted,
    input_withdrawn,
    turn_yielded,
    tool_result,
    turn_resumed,
    turn_cancelling,
};

pub const InputKind = enum { steer, follow_up };

/// A steer or follow-up the host handed in.
const Input = struct {
    id: []const u8,
    text: []const u8,
    kind: InputKind = .steer,
};

/// The open turn so far, before a model request, the inputs that request
/// carries for the first time, and the model it goes to.
const Progress = struct {
    checkpoint: session_codec.RecoveryCheckpoint,
    placed: []const []const u8 = &.{},
    model: ?[]const u8 = null,
    /// The host's id for the turn, on the turn's first progress only.
    turn_id: ?[]const u8 = null,
    /// Set to write only what is new since an earlier progress of the turn.
    delta: ?Delta = null,
};

/// What a progress that carries only what is new extends: the earlier
/// progress, by `seq`, and how many execution items it holds.
pub const Delta = struct {
    base_seq: u64,
    from: session_codec.ExecutionCounts,
};

/// One call of the running batch, finished: what the model sees of it.
pub const ToolResult = struct {
    id: []const u8,
    name: []const u8,
    failed: bool,
    output: []const u8,
    /// The images the result returned, which a reopened turn gives back to
    /// the call with its output.
    images: []const types.ToolImage = &.{},
};

/// The longest turn id a host may give.
pub const max_turn_id_bytes = 128;

/// Borrows its payload only for `Cursor.write`.
pub const Event = union(EventType) {
    turn_committed: types.HistoryTurn,
    turn_progress: Progress,
    tool_intent: []const types.ToolCall,
    turn_progress_cleared,
    history_replaced: []const types.HistoryTurn,
    input_accepted: Input,
    /// The withdrawn input's id.
    input_withdrawn: []const u8,
    turn_yielded,
    tool_result: ToolResult,
    /// The abrupt deaths counted for the open turn when libfx resumed it.
    turn_resumed: u8,
    /// The host cancelled the open turn.
    turn_cancelling,

    /// The version `Cursor.write` gives the event: `handoff_version` when it
    /// holds a steering handoff, `notes_version` when it holds a turn at
    /// execution schema 11 or later, and `naming_version` when it names an
    /// image, one `stored` holds or one the session dropped.
    fn eventVersion(self: Event, stored: ?*const session_codec.StoredImages) u8 {
        if (eventHasPersistedProvenance(self)) return provenance_version;
        if (eventHasSteeringHandoff(self)) return handoff_version;
        if (eventUsesNotesSchema(self)) return notes_version;
        if (eventNamesImages(self, stored)) return naming_version;
        return switch (self) {
            .tool_result => delta_version,
            .turn_resumed => resumed_version,
            .turn_cancelling => cancelling_version,
            .turn_progress => |progress| if (progress.delta != null) delta_version else plain_version,
            else => plain_version,
        };
    }
};

/// An input the open turn accepted and has not placed or withdrawn.
pub const PendingInput = struct {
    id: []u8,
    text: []u8,
};

/// Where the next event goes. A copy advances only when its caller stores
/// the cursor `write` returns, so an event that fails to send leaves no gap.
pub const Cursor = struct {
    next_seq: u64 = 1,
    turn: u64 = 1,

    /// Writes `event` as one JSON object and returns the cursor after it.
    pub fn write(self: Cursor, writer: *std.Io.Writer, event: Event) !Cursor {
        return self.writeWith(writer, event, null);
    }

    /// Like `write`, but names the images `stored` holds instead of writing
    /// their bytes.
    pub fn writeNamingImages(self: Cursor, writer: *std.Io.Writer, event: Event, stored: *const session_codec.StoredImages) !Cursor {
        return self.writeWith(writer, event, stored);
    }

    fn writeWith(self: Cursor, writer: *std.Io.Writer, event: Event, stored: ?*const session_codec.StoredImages) !Cursor {
        try fmt_rt.print(writer, "{{\"v\":{d},\"seq\":{d},\"turn\":{d},\"type\":\"{s}\"", .{
            event.eventVersion(stored),
            self.next_seq,
            self.turn,
            @tagName(event),
        });
        switch (event) {
            .turn_committed => |turn| {
                try writer.writeAll(",\"data\":");
                if (stored) |names|
                    try session_codec.writeHistoryTurnNamingImages(writer, turn, .{ .stored = names })
                else
                    try session_codec.writeHistoryTurn(writer, turn);
            },
            .turn_progress => |progress| {
                try writer.writeAll(",\"data\":");
                if (progress.delta) |delta| {
                    if (delta.base_seq >= self.next_seq) return error.InvalidDurableField;
                    if (stored) |names|
                        try session_codec.writeRecoveryCheckpointDeltaNamingImages(writer, progress.checkpoint, delta.from, .{ .stored = names })
                    else
                        try session_codec.writeRecoveryCheckpointDelta(writer, progress.checkpoint, delta.from);
                    try fmt_rt.print(writer, ",\"base\":{d},\"steps\":{d}", .{ delta.base_seq, progress.checkpoint.execution.tool_steps.len });
                } else if (stored) |names| {
                    try session_codec.writeRecoveryCheckpointNamingImages(writer, progress.checkpoint, .{ .stored = names });
                } else {
                    try session_codec.writeRecoveryCheckpoint(writer, progress.checkpoint);
                }
                if (progress.placed.len > 0) {
                    try writer.writeAll(",\"inputs\":");
                    try text_utils.writeJsonCompact(progress.placed, writer);
                }
                if (progress.model) |model| {
                    try writer.writeAll(",\"model\":");
                    try text_utils.writeJsonCompact(model, writer);
                }
                if (progress.turn_id) |id| {
                    try writer.writeAll(",\"turnId\":");
                    try text_utils.writeJsonCompact(id, writer);
                }
            },
            .tool_intent => |calls| {
                try writer.writeAll(",\"data\":");
                try session_codec.writeToolCalls(writer, calls);
            },
            .turn_progress_cleared => {},
            .history_replaced => |history| {
                if (history.len > max_history_turns) return error.JournalTooLarge;
                try writer.writeAll(",\"data\":[");
                for (history, 0..) |turn, index| {
                    if (index > 0) try writer.writeByte(',');
                    if (stored) |names|
                        try session_codec.writeHistoryTurnNamingImages(writer, turn, .{ .stored = names })
                    else
                        try session_codec.writeHistoryTurn(writer, turn);
                }
                try writer.writeByte(']');
            },
            .input_accepted => |input| {
                try writer.writeAll(",\"data\":");
                try std.json.Stringify.value(.{ .id = input.id, .kind = @tagName(input.kind), .text = input.text }, .{}, writer);
            },
            .input_withdrawn => |id| {
                try writer.writeAll(",\"data\":");
                try text_utils.writeJsonCompact(.{ .id = id }, writer);
            },
            .turn_yielded => {},
            .tool_result => |result| {
                try writer.writeAll(",\"data\":{\"id\":");
                try text_utils.writeJsonCompact(result.id, writer);
                try writer.writeAll(",\"name\":");
                try text_utils.writeJsonCompact(result.name, writer);
                try fmt_rt.print(writer, ",\"status\":\"{s}\",\"output\":", .{if (result.failed) "failure" else "success"});
                try text_utils.writeJsonCompact(result.output, writer);
                if (result.images.len > 0) {
                    try writer.writeAll(",\"images\":");
                    try session_codec.writeToolImages(writer, result.images, stored != null);
                }
                try writer.writeByte('}');
            },
            .turn_resumed => |crashes| try fmt_rt.print(writer, ",\"data\":{{\"crashes\":{d}}}", .{crashes}),
            .turn_cancelling => {},
        }
        try writer.writeByte('}');
        return .{
            .next_seq = self.next_seq + 1,
            .turn = if (event == .turn_committed) self.turn + 1 else self.turn,
        };
    }
};

/// Whether `event` holds a turn that `session_codec` writes at execution
/// schema 11 or later.
fn eventUsesNotesSchema(event: Event) bool {
    return switch (event) {
        .turn_committed => |turn| session_codec.turnUsesNotesSchema(turn),
        .turn_progress => |progress| session_codec.executionUsesNotesSchema(progress.checkpoint.execution),
        .history_replaced => |history| for (history) |turn| {
            if (session_codec.turnUsesNotesSchema(turn)) break true;
        } else false,
        .tool_result, .tool_intent, .turn_progress_cleared, .input_accepted, .input_withdrawn, .turn_yielded, .turn_resumed, .turn_cancelling => false,
    };
}

fn eventHasPersistedProvenance(event: Event) bool {
    return switch (event) {
        .turn_committed => |turn| session_codec.turnHasPersistedProvenance(turn),
        .history_replaced => |history| for (history) |turn| {
            if (session_codec.turnHasPersistedProvenance(turn)) break true;
        } else false,
        .turn_progress => |progress| session_codec.executionHasPersistedProvenance(progress.checkpoint.execution, if (progress.delta) |delta| delta.from.tool_steps else 0),
        .tool_intent => |calls| session_codec.callsHavePersistedProvenance(calls),
        else => false,
    };
}

fn eventHasSteeringHandoff(event: Event) bool {
    return switch (event) {
        .turn_committed => |turn| session_codec.turnHasSteeringHandoff(turn),
        .history_replaced => |history| for (history) |turn| {
            if (session_codec.turnHasSteeringHandoff(turn)) break true;
        } else false,
        .turn_progress, .tool_result, .tool_intent, .turn_progress_cleared, .input_accepted, .input_withdrawn, .turn_yielded, .turn_resumed, .turn_cancelling => false,
    };
}

/// Whether writing `event` names an image: one `stored` holds, or one the
/// session dropped.
fn eventNamesImages(event: Event, stored: ?*const session_codec.StoredImages) bool {
    return switch (event) {
        .turn_committed => |turn| session_codec.turnNamesImages(turn, stored),
        // A delta leaves out the user's turn: it names only what its new
        // tool results do.
        .turn_progress => |progress| session_codec.checkpointNamesImages(progress.checkpoint, if (progress.delta) |delta| delta.from else null, stored),
        .history_replaced => |history| for (history) |turn| {
            if (session_codec.turnNamesImages(turn, stored)) break true;
        } else false,
        .tool_result => |result| session_codec.toolImagesNameImages(result.images, stored),
        .tool_intent, .turn_progress_cleared, .input_accepted, .input_withdrawn, .turn_yielded, .turn_resumed, .turn_cancelling => false,
    };
}

/// A snapshot of a quiet prefix: `FXSN`, a version byte, the last `seq` it
/// covers and the turn after it (each a little-endian u64), the id of the
/// last turn (a length byte, zero for none, then its bytes), then a
/// checkpoint of the history. Version 2, a snapshot taken where a turn
/// yielded, adds the open turn before the checkpoint: a little-endian u32
/// length, then the JSON `writeOpenTurn` writes. A quiet snapshot stays
/// version 1, so an fx that reads only version 1 still loads it. Hosts store
/// it as opaque bytes.
const snapshot_magic = "FXSN";
const snapshot_version_quiet: u8 = 1;
const snapshot_version: u8 = 2;
/// Version 2's layout, with an open turn that names images: ones the host
/// stored, or ones the session dropped.
const snapshot_naming_version: u8 = 3;
/// Version 2's layout, with an open turn at execution schema 11 or later
/// (`session_codec.executionUsesNotesSchema`), whether or not it names images.
const snapshot_notes_version: u8 = 4;
/// Version 2's layout, with an open turn carrying durable tool-call `provenance`.
const snapshot_provenance_version: u8 = 5;
const snapshot_header_bytes = snapshot_magic.len + 1 + 8 + 8 + 1;

const Snapshot = struct {
    /// The last event the snapshot covers; the tail starts after it.
    seq: u64,
    turn: u64,
    /// The last turn's id. Borrowed from the snapshot bytes.
    last_turn_id: ?[]const u8,
    /// The turn that yielded, as `writeOpenTurn` wrote it, or null for a
    /// quiet prefix. Borrowed from the snapshot bytes.
    open_turn: ?[]const u8 = null,
    /// Borrowed from the snapshot bytes.
    checkpoint: []const u8,
};

/// Returns caller-owned snapshot bytes for a checkpoint taken after `seq`,
/// with `open_turn` from `writeOpenTurn` when a turn yielded there.
/// `last_turn_id` is at most `max_turn_id_bytes` long.
pub fn encodeSnapshot(
    alloc: Allocator,
    seq: u64,
    turn: u64,
    last_turn_id: ?[]const u8,
    open_turn: ?[]const u8,
    checkpoint: []const u8,
) error{ OutOfMemory, SnapshotTooLarge }![]u8 {
    return encodeSnapshotWith(alloc, seq, turn, last_turn_id, open_turn, checkpoint, snapshot_version);
}

/// Like `encodeSnapshot`, for an `open_turn` that names at least one image
/// (`session_codec.namesImages`).
pub fn encodeSnapshotNamingImages(
    alloc: Allocator,
    seq: u64,
    turn: u64,
    last_turn_id: ?[]const u8,
    open_turn: []const u8,
    checkpoint: []const u8,
) error{ OutOfMemory, SnapshotTooLarge }![]u8 {
    return encodeSnapshotWith(alloc, seq, turn, last_turn_id, open_turn, checkpoint, snapshot_naming_version);
}

/// Like `encodeSnapshot`, for an `open_turn` whose progress is at execution
/// schema 11 or later (`session_codec.executionUsesNotesSchema`),
/// whether or not it names images.
pub fn encodeSnapshotWithNotes(
    alloc: Allocator,
    seq: u64,
    turn: u64,
    last_turn_id: ?[]const u8,
    open_turn: []const u8,
    checkpoint: []const u8,
) error{ OutOfMemory, SnapshotTooLarge }![]u8 {
    return encodeSnapshotWith(alloc, seq, turn, last_turn_id, open_turn, checkpoint, snapshot_notes_version);
}

/// Like `encodeSnapshot`, for an `open_turn` carrying durable tool-call `provenance`.
pub fn encodeSnapshotWithProvenance(
    alloc: Allocator,
    seq: u64,
    turn: u64,
    last_turn_id: ?[]const u8,
    open_turn: []const u8,
    checkpoint: []const u8,
) error{ OutOfMemory, SnapshotTooLarge }![]u8 {
    return encodeSnapshotWith(alloc, seq, turn, last_turn_id, open_turn, checkpoint, snapshot_provenance_version);
}

/// `open_turn_version` is the version a snapshot with an open turn gets.
fn encodeSnapshotWith(
    alloc: Allocator,
    seq: u64,
    turn: u64,
    last_turn_id: ?[]const u8,
    open_turn: ?[]const u8,
    checkpoint: []const u8,
    open_turn_version: u8,
) error{ OutOfMemory, SnapshotTooLarge }![]u8 {
    const id = last_turn_id orelse "";
    std.debug.assert(id.len <= max_turn_id_bytes);
    const open_bytes: usize = if (open_turn) |open| 4 + open.len else 0;
    if (open_turn) |open| if (open.len > std.math.maxInt(u32)) return error.SnapshotTooLarge;
    const bytes = try alloc.alloc(u8, snapshot_header_bytes + id.len + open_bytes + checkpoint.len);
    @memcpy(bytes[0..snapshot_magic.len], snapshot_magic);
    bytes[snapshot_magic.len] = if (open_turn == null) snapshot_version_quiet else open_turn_version;
    std.mem.writeInt(u64, bytes[snapshot_magic.len + 1 ..][0..8], seq, .little);
    std.mem.writeInt(u64, bytes[snapshot_magic.len + 9 ..][0..8], turn, .little);
    bytes[snapshot_header_bytes - 1] = @intCast(id.len);
    @memcpy(bytes[snapshot_header_bytes..][0..id.len], id);
    var at = snapshot_header_bytes + id.len;
    if (open_turn) |open| {
        std.mem.writeInt(u32, bytes[at..][0..4], @intCast(open.len), .little);
        @memcpy(bytes[at + 4 ..][0..open.len], open);
        at += open_bytes;
    }
    @memcpy(bytes[at..], checkpoint);
    return bytes;
}

pub fn parseSnapshot(bytes: []const u8) LoadError!Snapshot {
    if (bytes.len < snapshot_header_bytes or !std.mem.eql(u8, bytes[0..snapshot_magic.len], snapshot_magic)) {
        return error.InvalidJournal;
    }
    const found_version = bytes[snapshot_magic.len];
    if (found_version > snapshot_provenance_version) return error.UnsupportedJournalVersion;
    if (found_version == 0) return error.InvalidJournal;
    const has_open_turn = found_version != snapshot_version_quiet;
    const seq = std.mem.readInt(u64, bytes[snapshot_magic.len + 1 ..][0..8], .little);
    const turn = std.mem.readInt(u64, bytes[snapshot_magic.len + 9 ..][0..8], .little);
    if (seq == 0 or turn == 0 or seq > max_safe_position or turn > max_safe_position) return error.InvalidJournal;
    const id_len = bytes[snapshot_header_bytes - 1];
    if (id_len > max_turn_id_bytes or bytes.len - snapshot_header_bytes < id_len) return error.InvalidJournal;
    var at: usize = snapshot_header_bytes + id_len;
    var open_turn: ?[]const u8 = null;
    if (has_open_turn) {
        if (bytes.len - at < 4) return error.InvalidJournal;
        const open_len = std.mem.readInt(u32, bytes[at..][0..4], .little);
        at += 4;
        if (open_len == 0 or bytes.len - at < open_len) return error.InvalidJournal;
        open_turn = bytes[at..][0..open_len];
        at += open_len;
    }
    return .{
        .seq = seq,
        .turn = turn,
        .last_turn_id = if (id_len == 0) null else bytes[snapshot_header_bytes..][0..id_len],
        .open_turn = open_turn,
        .checkpoint = bytes[at..],
    };
}

/// Writes the turn that yielded, for a version 2 snapshot: its id, when the
/// host gave one, its progress as a `turn_progress` carries it, and the
/// deaths its `turn_resumed` counted (`crashes`), when there are any.
pub fn writeOpenTurn(writer: *std.Io.Writer, turn_id: ?[]const u8, progress: session_codec.RecoveryCheckpoint, crashes: u8) !void {
    return writeOpenTurnWith(writer, turn_id, progress, crashes, null);
}

/// Like `writeOpenTurn`, but names the images `stored` holds instead of
/// writing their bytes. Returns whether it named any, a dropped one too,
/// which makes the snapshot version 3 (`encodeSnapshotNamingImages`).
pub fn writeOpenTurnNamingImages(
    writer: *std.Io.Writer,
    turn_id: ?[]const u8,
    progress: session_codec.RecoveryCheckpoint,
    stored: *const session_codec.StoredImages,
    crashes: u8,
) !bool {
    try writeOpenTurnWith(writer, turn_id, progress, crashes, stored);
    return session_codec.checkpointNamesImages(progress, null, stored);
}

fn writeOpenTurnWith(
    writer: *std.Io.Writer,
    turn_id: ?[]const u8,
    progress: session_codec.RecoveryCheckpoint,
    crashes: u8,
    stored: ?*const session_codec.StoredImages,
) !void {
    try writer.writeByte('{');
    if (turn_id) |id| {
        std.debug.assert(id.len > 0 and id.len <= max_turn_id_bytes);
        try writer.writeAll("\"turnId\":");
        try text_utils.writeJsonCompact(id, writer);
        try writer.writeByte(',');
    }
    // Only a turn that counted a death writes the key, so an older fx reads the
    // same bytes it always did, and a reader that ignores it still reads the turn.
    if (crashes > 0) try fmt_rt.print(writer, "\"crashes\":{d},", .{crashes});
    try writer.writeAll("\"progress\":");
    if (stored) |names|
        try session_codec.writeRecoveryCheckpointNamingImages(writer, progress, .{ .stored = names })
    else
        try session_codec.writeRecoveryCheckpoint(writer, progress);
    try writer.writeByte('}');
}

const LoadError = Allocator.Error || error{
    /// An event is not the shape this version writes.
    InvalidJournal,
    /// An event was written by a newer fx.
    UnsupportedJournalVersion,
    /// A `seq` or `turn` is missing, repeated, or out of order.
    OutOfOrderJournalEvent,
    /// The events are more than one load holds.
    JournalTooLarge,
    /// The history is longer than a session restores.
    JournalTooManyTurns,
};

/// A session rebuilt from its events. Owns every slice.
const Folded = struct {
    history: []types.HistoryTurn,
    /// The turn a crash left open: progress with no commit or clear after it.
    open_turn: ?session_codec.RecoveryCheckpoint,
    /// Calls the open turn announced that no progress answers. Some may have
    /// started; the ones `finished` names ran to the end.
    running_calls: []types.ToolCall = &.{},
    /// What each finished call of `running_calls` returned, by call id.
    finished: []Finished = &.{},
    /// Steers the open turn accepted and has not placed or withdrawn, in the
    /// order they arrived.
    pending_inputs: []PendingInput = &.{},
    /// Every input id still tracked for the open turn (pending, placed, or
    /// withdrawn), matching `inputs` at the end of `foldFrom`.
    open_input_ids: [][]u8 = &.{},
    /// Follow-ups no turn has run yet, in the order they arrived.
    pending_follow_ups: []PendingInput = &.{},
    /// The host's id for the open turn, when it gave one.
    open_turn_id: ?[]u8 = null,
    /// The host's id for the last turn that ended, when it gave one.
    last_turn_id: ?[]u8 = null,
    /// The open turn stopped at the time the host gave it, with nothing
    /// after: it continues without being told it was interrupted.
    yielded: bool = false,
    /// The abrupt deaths the newest `turn_resumed` counted for the open turn,
    /// or 0. A snapshot keeps it as the open turn's `crashes` key.
    open_crashes: u8 = 0,
    /// The host cancelled the open turn (`turn_cancelling`): it ends as
    /// cancelled and is never continued, even when it yielded after the
    /// cancel. A snapshot never holds such a turn (libfx `Journal.yieldedQuiet`).
    open_cancelled: bool = false,
    cursor: Cursor,

    pub fn deinit(self: *Folded, alloc: Allocator) void {
        types.freeHistoryTurnSlice(alloc, self.history);
        if (self.open_turn) |*checkpoint| checkpoint.deinit(alloc);
        types.freeToolCallSlice(alloc, self.running_calls);
        freeFinished(alloc, self.finished);
        freePendingInputs(alloc, self.pending_inputs);
        types.freeRuntimeContext(alloc, self.open_input_ids);
        freePendingInputs(alloc, self.pending_follow_ups);
        if (self.open_turn_id) |id| alloc.free(id);
        if (self.last_turn_id) |id| alloc.free(id);
        self.* = undefined;
    }
};

/// A running call's recorded result. Owns its strings.
pub const Finished = struct {
    id: []u8,
    failed: bool,
    output: []u8,
    /// Owned. An image the host has yet to stage has no bytes, and the
    /// fold's resolver records it as missing.
    images: []types.ToolImage = &.{},
};

fn freeFinished(alloc: Allocator, finished: []Finished) void {
    freeFinishedEntries(alloc, finished);
    alloc.free(finished);
}

fn freeFinishedEntries(alloc: Allocator, finished: []const Finished) void {
    for (finished) |entry| {
        alloc.free(entry.id);
        alloc.free(entry.output);
        types.freeToolImages(alloc, entry.images);
    }
}

pub fn freePendingInputs(alloc: Allocator, inputs: []PendingInput) void {
    for (inputs) |input| {
        alloc.free(input.id);
        alloc.free(input.text);
    }
    alloc.free(inputs);
}

/// The current turn's inputs as the fold sees them. Borrows from the parse.
const InputState = struct {
    id: []const u8,
    text: []const u8,
    kind: InputKind,
    placed: bool = false,
    withdrawn: bool = false,

    fn pending(self: InputState, kind: InputKind) bool {
        return self.kind == kind and !self.placed and !self.withdrawn;
    }
};

/// At a turn's end its steers are gone; follow-ups still waiting stay.
fn endTurnInputs(inputs: *std.ArrayList(InputState)) void {
    var kept: usize = 0;
    for (inputs.items) |input| {
        if (!input.pending(.follow_up)) continue;
        inputs.items[kept] = input;
        kept += 1;
    }
    inputs.shrinkRetainingCapacity(kept);
}

fn findInput(inputs: []InputState, id: []const u8) ?*InputState {
    for (inputs) |*input| if (std.mem.eql(u8, input.id, id)) return input;
    return null;
}

fn announcedCall(calls: []const std.json.Value, id: []const u8) bool {
    for (calls) |call| {
        if (call != .object) continue;
        const call_id = call.object.get("id") orelse continue;
        if (call_id == .string and std.mem.eql(u8, call_id.string, id)) return true;
    }
    return false;
}

/// Owned copies of the newest recorded result of each call in `calls`, with
/// the images each names resolved through `sources`.
fn finishedOf(alloc: Allocator, calls: []const types.ToolCall, results: []const std.json.Value, sources: session_codec.ImageSources) LoadError![]Finished {
    var finished: std.ArrayList(Finished) = .empty;
    errdefer {
        freeFinishedEntries(alloc, finished.items);
        finished.deinit(alloc);
    }
    for (calls) |call| {
        var newest: ?std.json.Value = null;
        for (results) |result| {
            if (std.mem.eql(u8, result.object.get("id").?.string, call.id)) newest = result;
        }
        const result = newest orelse continue;
        const id = try alloc.dupe(u8, call.id);
        errdefer alloc.free(id);
        const output = try alloc.dupe(u8, result.object.get("output").?.string);
        errdefer alloc.free(output);
        const images: []types.ToolImage = if (result.object.get("images")) |list|
            session_codec.parseToolImages(alloc, list.array.items, sources) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidJournal,
            }
        else
            &.{};
        errdefer types.freeToolImages(alloc, images);
        try finished.append(alloc, .{
            .id = id,
            .failed = std.mem.eql(u8, result.object.get("status").?.string, "failure"),
            .output = output,
            .images = images,
        });
    }
    return finished.toOwnedSlice(alloc);
}

fn stringField(value: std.json.Value, name: []const u8) LoadError![]const u8 {
    if (value != .object) return error.InvalidJournal;
    const field = value.object.get(name) orelse return error.InvalidJournal;
    if (field != .string or field.string.len == 0) return error.InvalidJournal;
    return field.string;
}

/// Where a fold starts: an empty session, or a snapshot and the cursor after
/// it. A snapshot has no follow-up waiting; it is a quiet prefix, or a turn
/// that yielded with no input waiting for it.
pub const Base = struct {
    history: []const types.HistoryTurn = &.{},
    cursor: Cursor = .{},
    /// The id of the prefix's last turn.
    last_turn_id: ?[]const u8 = null,
    /// The turn that yielded, as `writeOpenTurn` wrote it.
    open_turn: ?[]const u8 = null,
    /// Resolves the images events name. Without it an event that names one
    /// is invalid; a name it cannot resolve is recorded there, and the fold
    /// is then only good for learning which images the host must stage.
    images: ?*session_codec.ImageResolver = null,
};

/// Rebuilds a session from `base` and the events after it.
pub fn foldFrom(alloc: Allocator, events_json: []const u8, base: Base) LoadError!Folded {
    if (events_json.len > max_load_bytes) return error.JournalTooLarge;
    if (base.history.len > max_history_turns) return error.JournalTooManyTurns;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), events_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJournal,
    };
    if (parsed != .array) return error.InvalidJournal;

    var history: std.ArrayList(types.HistoryTurn) = .empty;
    defer {
        for (history.items) |turn| types.freeHistoryTurn(alloc, turn);
        history.deinit(alloc);
    }
    try history.ensureTotalCapacity(alloc, base.history.len);
    for (base.history) |turn| history.appendAssumeCapacity(try types.dupeHistoryTurn(alloc, turn));
    var open: ?std.json.Value = null;
    // The `seq` of the progress `open` came from; null for a snapshot's.
    var open_seq: ?u64 = null;
    // The open turn's announced calls; the ones its progress answers are
    // dropped at the end.
    var running: std.ArrayList(std.json.Value) = .empty;
    defer running.deinit(alloc);
    // The results its calls recorded as each finished.
    var results: std.ArrayList(std.json.Value) = .empty;
    defer results.deinit(alloc);
    var inputs: std.ArrayList(InputState) = .empty;
    defer inputs.deinit(alloc);
    var open_id: ?[]const u8 = null;
    var last_id: ?[]const u8 = base.last_turn_id;
    var yielded = false;
    var crashes: u8 = 0;
    var cancelled = false;
    var cursor = base.cursor;
    if (base.open_turn) |text| {
        // The snapshot's turn stays open and yielded until the events after
        // it say otherwise.
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJournal,
        };
        if (value != .object) return error.InvalidJournal;
        const progress = value.object.get("progress") orelse return error.InvalidJournal;
        if (progress != .object) return error.InvalidJournal;
        open = progress;
        open_id = try turnIdOf(value.object.get("turnId"));
        crashes = try snapshotCrashesOf(value.object);
        yielded = true;
    }
    for (parsed.array.items) |value| {
        const event = try envelope(value, cursor);
        // A yield stands until the open turn advances, ends, or is cancelled;
        // queued input and history compaction do not move it.
        switch (event.kind) {
            .turn_yielded, .input_accepted, .input_withdrawn, .history_replaced => {},
            .turn_committed, .turn_progress, .tool_intent, .turn_progress_cleared, .tool_result, .turn_resumed, .turn_cancelling => yielded = false,
        }
        switch (event.kind) {
            .turn_committed => {
                const turn = try parseTurn(alloc, event.data orelse return error.InvalidJournal, base.images);
                // The same rule the session applies when it commits the turn.
                if (replacesHistory(turn)) {
                    for (history.items) |old| types.freeHistoryTurn(alloc, old);
                    history.clearRetainingCapacity();
                }
                history.append(alloc, turn) catch |err| {
                    types.freeHistoryTurn(alloc, turn);
                    return err;
                };
                open = null;
                crashes = 0;
                cancelled = false;
                open_seq = null;
                last_id = open_id;
                open_id = null;
                running.clearRetainingCapacity();
                results.clearRetainingCapacity();
                endTurnInputs(&inputs);
            },
            .turn_progress => {
                // A host may leave out a superseded progress's state as
                // `null`: a later progress in the turn, or its end, replaces
                // it. A progress that carries only what is new extends the
                // turn's progress right before it, which must have its state.
                const data = event.data orelse return error.InvalidJournal;
                if (data != .object and data != .null) return error.InvalidJournal;
                const seq = cursor.next_seq;
                if (event.base) |extended| {
                    if (open == null or open_seq != extended) return error.InvalidJournal;
                    // A superseded delta's state may be left out like any
                    // other's; one that has it needs its base's.
                    open = if (data == .null) data else try mergeDelta(arena_state.allocator(), open.?, data);
                } else {
                    // A turn's first progress names it.
                    if (open == null) open_id = try turnIdOf(event.turn_id);
                    open = data;
                }
                open_seq = seq;
                // Every progress records a step boundary after prior tool
                // batches settled, including when compaction drops their steps.
                running.clearRetainingCapacity();
                results.clearRetainingCapacity();
                // Each placed input was accepted in this turn and is placed once.
                if (event.inputs) |placed| {
                    if (placed != .array) return error.InvalidJournal;
                    for (placed.array.items) |id| {
                        if (id != .string) return error.InvalidJournal;
                        const input = findInput(inputs.items, id.string) orelse return error.InvalidJournal;
                        if (input.placed or input.withdrawn) return error.InvalidJournal;
                        input.placed = true;
                    }
                }
            },
            .tool_intent => {
                const data = event.data orelse return error.InvalidJournal;
                if (data != .array or data.array.items.len == 0) return error.InvalidJournal;
                // An intent belongs to an open turn.
                if (open == null) return error.InvalidJournal;
                try running.appendSlice(alloc, data.array.items);
            },
            .turn_progress_cleared => {
                if (event.data != null) return error.InvalidJournal;
                open = null;
                crashes = 0;
                cancelled = false;
                open_seq = null;
                last_id = open_id;
                open_id = null;
                running.clearRetainingCapacity();
                results.clearRetainingCapacity();
                endTurnInputs(&inputs);
            },
            .tool_result => {
                const data = event.data orelse return error.InvalidJournal;
                // A result belongs to a call the open turn announced.
                if (open == null) return error.InvalidJournal;
                // A host may leave out the state of one a later progress
                // answers, as `null`.
                if (data != .null) {
                    const id = try stringField(data, "id");
                    _ = try stringField(data, "name");
                    const status = try stringField(data, "status");
                    if (!std.mem.eql(u8, status, "success") and !std.mem.eql(u8, status, "failure")) return error.InvalidJournal;
                    const output = data.object.get("output") orelse return error.InvalidJournal;
                    if (output != .string) return error.InvalidJournal;
                    if (data.object.get("images")) |images| if (images != .array) return error.InvalidJournal;
                    // One for a call no intent announced answers nothing.
                    if (announcedCall(running.items, id)) try results.append(alloc, data);
                }
            },
            .input_accepted => {
                const data = event.data orelse return error.InvalidJournal;
                const id = try stringField(data, "id");
                const text = try stringField(data, "text");
                const kind: InputKind = if (data.object.get("kind")) |kind_value| parsed_kind: {
                    if (kind_value != .string) return error.InvalidJournal;
                    break :parsed_kind std.meta.stringToEnum(InputKind, kind_value.string) orelse return error.InvalidJournal;
                } else .steer;
                if (findInput(inputs.items, id) != null) return error.InvalidJournal;
                try inputs.append(alloc, .{ .id = id, .text = text, .kind = kind });
            },
            .input_withdrawn => {
                const data = event.data orelse return error.InvalidJournal;
                const input = findInput(inputs.items, try stringField(data, "id")) orelse return error.InvalidJournal;
                if (input.placed or input.withdrawn) return error.InvalidJournal;
                input.withdrawn = true;
            },
            .turn_yielded => {
                if (event.data != null) return error.InvalidJournal;
                // Only an open turn yields.
                if (open == null) return error.InvalidJournal;
                yielded = true;
            },
            .turn_resumed => {
                const data = event.data orelse return error.InvalidJournal;
                // Only an open turn is resumed.
                if (open == null) return error.InvalidJournal;
                crashes = try crashesOf(data);
            },
            .turn_cancelling => {
                if (event.data != null) return error.InvalidJournal;
                // Only an open turn is cancelled. The mark stands until the
                // turn ends, whatever the turn saved after it.
                if (open == null) return error.InvalidJournal;
                cancelled = true;
            },
            .history_replaced => {
                const data = event.data orelse return error.InvalidJournal;
                if (data != .array) return error.InvalidJournal;
                if (data.array.items.len > max_history_turns) return error.JournalTooManyTurns;
                var replacement: std.ArrayList(types.HistoryTurn) = .empty;
                errdefer {
                    for (replacement.items) |turn| types.freeHistoryTurn(alloc, turn);
                    replacement.deinit(alloc);
                }
                try replacement.ensureTotalCapacity(alloc, data.array.items.len);
                for (data.array.items) |item| replacement.appendAssumeCapacity(try parseTurn(alloc, item, base.images));
                for (history.items) |turn| types.freeHistoryTurn(alloc, turn);
                history.deinit(alloc);
                history = replacement;
            },
        }
        if (history.items.len > max_history_turns) return error.JournalTooManyTurns;
        cursor = .{
            .next_seq = cursor.next_seq + 1,
            .turn = if (event.kind == .turn_committed) cursor.turn + 1 else cursor.turn,
        };
    }

    var open_turn: ?session_codec.RecoveryCheckpoint = null;
    if (open) |data| open_turn = if (data == .null) return error.InvalidJournal else session_codec.parseRecoveryCheckpointWithImages(alloc, data, .{ .names = base.images }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJournal,
    };
    errdefer if (open_turn) |*checkpoint| checkpoint.deinit(alloc);
    const announced = session_codec.parseToolCalls(alloc, .{
        .array = std.json.Array.fromOwnedSlice(alloc, running.items),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJournal,
    };
    const execution: types.ExecutionMemory = if (open_turn) |checkpoint| checkpoint.execution else .{};
    const unanswered = dropAnswered(alloc, announced, execution) catch |err| {
        types.freeToolCallSlice(alloc, announced);
        return err;
    };
    errdefer types.freeToolCallSlice(alloc, unanswered);
    const finished = try finishedOf(alloc, unanswered, results.items, .{ .names = base.images });
    errdefer freeFinished(alloc, finished);
    const pending = try pendingInputsOf(alloc, if (open_turn != null) inputs.items else &.{}, .steer);
    errdefer freePendingInputs(alloc, pending);
    const open_ids = try arena_state.allocator().alloc([]const u8, if (open_turn != null) inputs.items.len else 0);
    for (inputs.items[0..open_ids.len], open_ids) |input, *id| id.* = input.id;
    const open_input_ids = try types.dupeRuntimeContext(alloc, open_ids);
    errdefer types.freeRuntimeContext(alloc, open_input_ids);
    const follow_ups = try pendingInputsOf(alloc, inputs.items, .follow_up);
    errdefer freePendingInputs(alloc, follow_ups);
    const open_turn_id = if (open_id) |id| try alloc.dupe(u8, id) else null;
    errdefer if (open_turn_id) |id| alloc.free(id);
    const last_turn_id = if (last_id) |id| try alloc.dupe(u8, id) else null;
    errdefer if (last_turn_id) |id| alloc.free(id);
    const owned = try history.toOwnedSlice(alloc);
    return .{
        .history = owned,
        .open_turn = open_turn,
        .running_calls = unanswered,
        .finished = finished,
        .pending_inputs = pending,
        .open_input_ids = open_input_ids,
        .pending_follow_ups = follow_ups,
        .open_turn_id = open_turn_id,
        .last_turn_id = last_turn_id,
        .yielded = yielded and open_turn != null,
        .open_crashes = crashes,
        .open_cancelled = cancelled and open_turn != null,
        .cursor = cursor,
    };
}

/// Owned copies of the `kind` inputs neither placed nor withdrawn.
fn pendingInputsOf(alloc: Allocator, inputs: []const InputState, kind: InputKind) Allocator.Error![]PendingInput {
    var count: usize = 0;
    for (inputs) |input| {
        if (input.pending(kind)) count += 1;
    }
    const pending = try alloc.alloc(PendingInput, count);
    var filled: usize = 0;
    errdefer {
        for (pending[0..filled]) |input| {
            alloc.free(input.id);
            alloc.free(input.text);
        }
        alloc.free(pending);
    }
    for (inputs) |input| {
        if (!input.pending(kind)) continue;
        const id = try alloc.dupe(u8, input.id);
        errdefer alloc.free(id);
        pending[filled] = .{ .id = id, .text = try alloc.dupe(u8, input.text) };
        filled += 1;
    }
    return pending;
}

/// Returns the calls in `calls` with no result in `execution`, each id once,
/// in announcement order. On success it takes `calls`, freeing the rest and
/// the slice; on failure the caller still owns `calls`.
fn dropAnswered(alloc: Allocator, calls: []types.ToolCall, execution: types.ExecutionMemory) Allocator.Error![]types.ToolCall {
    var count: usize = 0;
    for (calls, 0..) |_, index| {
        if (keepCall(calls, index, execution)) count += 1;
    }
    const kept = try alloc.alloc(types.ToolCall, count);
    var next: usize = 0;
    for (calls, 0..) |call, index| {
        if (!keepCall(calls, index, execution)) continue;
        kept[next] = call;
        next += 1;
    }
    // Each decision reads only earlier calls, so freeing from the end keeps
    // every call a later decision reads alive.
    var index = calls.len;
    while (index > 0) {
        index -= 1;
        if (!keepCall(calls, index, execution)) types.freeToolCall(alloc, calls[index]);
    }
    alloc.free(calls);
    return kept;
}

fn keepCall(calls: []const types.ToolCall, index: usize, execution: types.ExecutionMemory) bool {
    for (calls[0..index]) |prior| if (std.mem.eql(u8, prior.id, calls[index].id)) return false;
    return !hasResult(execution, calls[index].id);
}

fn hasResult(execution: types.ExecutionMemory, call_id: []const u8) bool {
    for (execution.tool_steps) |step| {
        for (step.tool_results) |result| if (std.mem.eql(u8, result.tool_call_id, call_id)) return true;
    }
    return false;
}

const Envelope = struct {
    kind: EventType,
    data: ?std.json.Value,
    /// The inputs a `turn_progress` places.
    inputs: ?std.json.Value,
    /// The host's id for the turn a first `turn_progress` starts.
    turn_id: ?std.json.Value,
    /// The `seq` of the progress a `turn_progress` extends, when it carries
    /// only what is new.
    base: ?u64,
};

/// Checks one event's envelope against the cursor it must continue.
fn envelope(value: std.json.Value, cursor: Cursor) LoadError!Envelope {
    if (value != .object) return error.InvalidJournal;
    const object = value.object;
    const event_version = try integerField(object, "v");
    if (event_version > version) return error.UnsupportedJournalVersion;
    if (event_version < plain_version) return error.InvalidJournal;
    if (try integerField(object, "seq") != cursor.next_seq) return error.OutOfOrderJournalEvent;
    if (try integerField(object, "turn") != cursor.turn) return error.OutOfOrderJournalEvent;
    const kind_value = object.get("type") orelse return error.InvalidJournal;
    if (kind_value != .string) return error.InvalidJournal;
    const kind = std.meta.stringToEnum(EventType, kind_value.string) orelse return error.InvalidJournal;
    const base: ?u64 = if (object.get("base") != null) try integerField(object, "base") else null;
    // Version 1 has neither a delta progress nor a call's result.
    if (event_version == plain_version and (base != null or kind == .tool_result)) return error.InvalidJournal;
    if (base != null and kind != .turn_progress) return error.InvalidJournal;
    return .{ .kind = kind, .data = object.get("data"), .inputs = object.get("inputs"), .turn_id = object.get("turnId"), .base = base };
}

/// `delta`'s fields over `base`'s, a progress's state that `delta` extends:
/// `base`'s user turn, and each execution list as `base`'s items then
/// `delta`'s. Allocates in `arena`, borrows from `delta`, and consumes `base`'s
/// execution arrays in place; both must have been allocated in `arena`.
fn mergeDelta(arena: Allocator, base: std.json.Value, delta: std.json.Value) LoadError!std.json.Value {
    if (base != .object or delta != .object) return error.InvalidJournal;
    if (delta.object.get("user") != null) return error.InvalidJournal;
    const user = base.object.get("user") orelse return error.InvalidJournal;
    const base_execution = base.object.get("execution") orelse return error.InvalidJournal;
    const delta_execution = delta.object.get("execution") orelse return error.InvalidJournal;
    if (base_execution != .object or delta_execution != .object) return error.InvalidJournal;
    var execution = try delta_execution.object.clone(arena);
    for ([_][]const u8{ "tool_steps", "files", "steering" }) |name| {
        const earlier = base_execution.object.get(name) orelse return error.InvalidJournal;
        const later = delta_execution.object.get(name) orelse return error.InvalidJournal;
        if (earlier != .array or later != .array) return error.InvalidJournal;
        var items = earlier.array;
        if (later.array.items.len > 0) try items.appendSlice(later.array.items);
        try execution.put(arena, name, .{ .array = items });
    }
    var merged = try delta.object.clone(arena);
    try merged.put(arena, "user", user);
    try merged.put(arena, "execution", .{ .object = execution });
    return .{ .object = merged };
}

/// A progress's `turnId`, if it has one. Borrows from the parse.
fn turnIdOf(value: ?std.json.Value) LoadError!?[]const u8 {
    const id = value orelse return null;
    if (id != .string or id.string.len == 0 or id.string.len > max_turn_id_bytes) return error.InvalidJournal;
    return id.string;
}

fn integerField(object: std.json.ObjectMap, name: []const u8) LoadError!u64 {
    const value = object.get(name) orelse return error.InvalidJournal;
    if (value != .integer or value.integer < 0) return error.InvalidJournal;
    return @intCast(value.integer);
}

/// The abrupt deaths a `turn_resumed` event holds: one byte, so a larger
/// count is not one fx wrote.
fn crashesOf(data: std.json.Value) LoadError!u8 {
    if (data != .object) return error.InvalidJournal;
    const count = try integerField(data.object, "crashes");
    return std.math.cast(u8, count) orelse error.InvalidJournal;
}

/// The deaths a snapshot's open turn keeps, zero when it keeps none (a turn
/// that never counted one, or a snapshot from before the key existed).
fn snapshotCrashesOf(object: std.json.ObjectMap) LoadError!u8 {
    const value = object.get("crashes") orelse return 0;
    if (value != .integer or value.integer < 0) return error.InvalidJournal;
    return std.math.cast(u8, value.integer) orelse error.InvalidJournal;
}

test "a journal crash count reads or is refused on fuzzed bytes, and what reads writes back the same" {
    try std.testing.fuzz({}, fuzzCrashCount, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            // A `turn_resumed` event's data and a snapshot's open turn, as fx
            // writes them, and ones fx refuses.
            "{\"crashes\":2}",
            "{\"crashes\":0}",
            "{\"crashes\":255}",
            "{\"crashes\":256}",
            "{\"crashes\":-1}",
            "{\"crashes\":2.5}",
            "{\"crashes\":true}",
            "{\"crashes\":2,\"crashes\":3}",
            "[2]",
            "2",
        }) ++ @import("fuzz_corpus").journal_crash_count.*),
    });
}

test "every saved input of the journal_crash_count fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").journal_crash_count, journal_crash_count_buffer_bytes);
}

/// The most bytes of an input that `fuzzCrashCount` reads. A saved input past it
/// reads as empty.
const journal_crash_count_buffer_bytes = 512;

/// Reads the bytes as a `turn_resumed` event's data and as a snapshot's open
/// turn, as a journal load does: a count it reads writes back as the same.
fn fuzzCrashCount(_: void, smith: *std.testing.Smith) !void {
    var buffer: [journal_crash_count_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, buffer[0..len], .{}) catch return;
    if (crashesOf(value)) |crashes| {
        const written = try a.print("{{\"crashes\":{d}}}", .{crashes});
        const again = try std.json.parseFromSliceLeaky(std.json.Value, a, written, .{});
        try std.testing.expectEqual(crashes, try crashesOf(again));
        try std.testing.expectEqual(crashes, try snapshotCrashesOf(again.object));
    } else |_| {}
    if (value == .object) {
        if (snapshotCrashesOf(value.object)) |crashes| {
            const written = try a.print("{{\"crashes\":{d}}}", .{crashes});
            const again = try std.json.parseFromSliceLeaky(std.json.Value, a, written, .{});
            try std.testing.expectEqual(crashes, try snapshotCrashesOf(again.object));
        } else |_| {}
    }
}

/// A current compaction summary stands for every turn before it.
fn replacesHistory(turn: types.HistoryTurn) bool {
    return switch (turn) {
        .compacted_summary => |entry| compactor.replacesPriorContext(entry.summary),
        else => false,
    };
}

fn parseTurn(alloc: Allocator, value: std.json.Value, images: ?*session_codec.ImageResolver) LoadError!types.HistoryTurn {
    return session_codec.parseHistoryTurnWithImages(alloc, value, .{ .names = images }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJournal,
    };
}

fn testTurn(alloc: Allocator, prompt: []const u8, answer: []const u8) !types.HistoryTurn {
    return .{ .assistant = .{
        .user = .{ .text = try alloc.dupe(u8, prompt) },
        .assistant = try alloc.dupe(u8, answer),
    } };
}

fn testProgress(alloc: Allocator, prompt: []const u8) !session_codec.RecoveryCheckpoint {
    return .{
        .turn_id = 7,
        .user = .{ .text = try alloc.dupe(u8, prompt) },
        .assistant_source = try alloc.dupe(u8, ""),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = .gateway, .model = try alloc.dupe(u8, "fake/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 0,
    };
}

/// Writes `events` as a journal array, the way a host hands them back.
fn testJournal(alloc: Allocator, events: []const Event) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var cursor: Cursor = .{};
    try out.writer.writeByte('[');
    for (events, 0..) |event, index| {
        if (index > 0) try out.writer.writeByte(',');
        cursor = try cursor.write(&out.writer, event);
    }
    try out.writer.writeByte(']');
    return out.toOwnedSlice();
}

test "a journal folds back into the history it recorded" {
    const alloc = std.testing.allocator;
    const first = try testTurn(alloc, "list files", "two files");
    defer types.freeHistoryTurn(alloc, first);
    const second = try testTurn(alloc, "read one", "it says hi");
    defer types.freeHistoryTurn(alloc, second);
    var progress = try testProgress(alloc, "read one");
    defer progress.deinit(alloc);

    const bytes = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_committed = first },
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_committed = second },
    });
    defer alloc.free(bytes);

    var folded = try foldFrom(alloc, bytes, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), folded.history.len);
    try std.testing.expectEqualStrings("list files", folded.history[0].assistant.user.text);
    try std.testing.expectEqualStrings("it says hi", folded.history[1].assistant.assistant);
    try std.testing.expect(folded.open_turn == null);
    try std.testing.expectEqual(Cursor{ .next_seq = 5, .turn = 3 }, folded.cursor);
}

test "progress after the last commit is the turn a crash left open" {
    const alloc = std.testing.allocator;
    const first = try testTurn(alloc, "hello", "hi");
    defer types.freeHistoryTurn(alloc, first);
    var progress = try testProgress(alloc, "send the email");
    defer progress.deinit(alloc);

    const open_bytes = try testJournal(alloc, &.{ .{ .turn_committed = first }, .{ .turn_progress = .{ .checkpoint = progress } } });
    defer alloc.free(open_bytes);
    var open = try foldFrom(alloc, open_bytes, .{});
    defer open.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), open.history.len);
    try std.testing.expectEqualStrings("send the email", open.open_turn.?.user.text);
    try std.testing.expectEqual(Cursor{ .next_seq = 3, .turn = 2 }, open.cursor);

    // A clear means the turn ended on purpose, so nothing is left to resume.
    const cleared_bytes = try testJournal(alloc, &.{ .{ .turn_committed = first }, .{ .turn_progress = .{ .checkpoint = progress } }, .turn_progress_cleared });
    defer alloc.free(cleared_bytes);
    var cleared = try foldFrom(alloc, cleared_bytes, .{});
    defer cleared.deinit(alloc);
    try std.testing.expect(cleared.open_turn == null);
    try std.testing.expectEqual(Cursor{ .next_seq = 4, .turn = 2 }, cleared.cursor);
}

test "compaction replaces the folded history" {
    const alloc = std.testing.allocator;
    const old = try testTurn(alloc, "old", "old answer");
    defer types.freeHistoryTurn(alloc, old);
    const kept = try testTurn(alloc, "kept", "kept answer");
    defer types.freeHistoryTurn(alloc, kept);

    const bytes = try testJournal(alloc, &.{
        .{ .turn_committed = old },
        .{ .turn_committed = kept },
        .{ .history_replaced = &.{kept} },
    });
    defer alloc.free(bytes);
    var folded = try foldFrom(alloc, bytes, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), folded.history.len);
    try std.testing.expectEqualStrings("kept", folded.history[0].assistant.user.text);
    try std.testing.expectEqual(Cursor{ .next_seq = 4, .turn = 3 }, folded.cursor);
}

test "compaction during a turn leaves the turn open" {
    const alloc = std.testing.allocator;
    const kept = try testTurn(alloc, "kept", "kept answer");
    defer types.freeHistoryTurn(alloc, kept);
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);

    const open_bytes = try testJournal(alloc, &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .history_replaced = &.{kept} } });
    defer alloc.free(open_bytes);
    var open = try foldFrom(alloc, open_bytes, .{});
    defer open.deinit(alloc);
    try std.testing.expectEqualStrings("long task", open.open_turn.?.user.text);

    // Only a commit or a clear ends it.
    const cleared_bytes = try testJournal(alloc, &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .history_replaced = &.{kept} }, .turn_progress_cleared });
    defer alloc.free(cleared_bytes);
    var cleared = try foldFrom(alloc, cleared_bytes, .{});
    defer cleared.deinit(alloc);
    try std.testing.expect(cleared.open_turn == null);
}

test "a committed compaction summary replaces the turns before it" {
    const alloc = std.testing.allocator;
    const old = try testTurn(alloc, "old", "old answer");
    defer types.freeHistoryTurn(alloc, old);
    const summary: types.HistoryTurn = .{ .compacted_summary = .{
        .summary = try alloc.dupe(u8, "<context_handoff>\n## Conversation summary\n> earlier\n</context_handoff>"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } };
    defer types.freeHistoryTurn(alloc, summary);
    const next = try testTurn(alloc, "next", "next answer");
    defer types.freeHistoryTurn(alloc, next);

    const bytes = try testJournal(alloc, &.{
        .{ .turn_committed = old },
        .{ .turn_committed = summary },
        .{ .turn_committed = next },
    });
    defer alloc.free(bytes);
    var folded = try foldFrom(alloc, bytes, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), folded.history.len);
    try std.testing.expect(folded.history[0] == .compacted_summary);
    try std.testing.expectEqualStrings("next", folded.history[1].assistant.user.text);
}

test "announced calls without a result are what a crash left running" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "send two emails");
    defer progress.deinit(alloc);
    const calls = [_]types.ToolCall{
        .{ .id = "call-a", .name = "send_email", .arguments_json = "{}" },
        .{ .id = "call-b", .name = "send_email", .arguments_json = "{}" },
    };

    const bytes = try testJournal(alloc, &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .tool_intent = &calls } });
    defer alloc.free(bytes);
    var folded = try foldFrom(alloc, bytes, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), folded.running_calls.len);
    try std.testing.expectEqualStrings("call-a", folded.running_calls[0].id);
    try std.testing.expectEqualStrings("send_email", folded.running_calls[1].name);
}

test "a call the open turn already answered is no longer running" {
    const alloc = std.testing.allocator;
    var before = try testProgress(alloc, "read then send");
    defer before.deinit(alloc);
    var after = try testProgress(alloc, "read then send");
    defer after.deinit(alloc);
    const read_calls = [_]types.ToolCall{.{ .id = "call-read", .name = "read_file", .arguments_json = "{}" }};
    const send_calls = [_]types.ToolCall{.{ .id = "call-send", .name = "send_email", .arguments_json = "{}" }};
    // Progress before the second request holds the read's result.
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("contents"),
        .output_bytes = 8,
        .stored_output_bytes = 8,
    }};
    const steps = [_]types.ToolExecutionStep{.{
        .tool_calls = try types.dupeToolCallSlice(alloc, &read_calls),
        .tool_results = try types.dupePersistedToolResults(alloc, &results),
    }};
    after.execution.tool_steps = try alloc.dupe(types.ToolExecutionStep, &steps);

    const bytes = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = before } },
        .{ .tool_intent = &read_calls },
        .{ .tool_intent = &read_calls },
        .{ .turn_progress = .{ .checkpoint = after } },
        .{ .tool_intent = &send_calls },
    });
    defer alloc.free(bytes);
    var folded = try foldFrom(alloc, bytes, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), folded.running_calls.len);
    try std.testing.expectEqualStrings("call-send", folded.running_calls[0].id);
}

/// The open turn of `bytes`, folded, as a progress writes it.
fn foldedOpenTurn(alloc: Allocator, bytes: []const u8) ![]u8 {
    var folded = try foldFrom(alloc, bytes, .{});
    defer folded.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try session_codec.writeRecoveryCheckpoint(&out.writer, folded.open_turn.?);
    return out.toOwnedSlice();
}

test "a progress that carries only what is new folds into the same turn as one that carries all of it" {
    const alloc = std.testing.allocator;
    var before = try testProgress(alloc, "read then send");
    defer before.deinit(alloc);
    var after = try testProgress(alloc, "read then send");
    defer after.deinit(alloc);
    const read_calls = [_]types.ToolCall{.{ .id = "call-read", .name = "read_file", .arguments_json = "{}" }};
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("contents"),
        .output_bytes = 8,
        .stored_output_bytes = 8,
    }};
    const steps = [_]types.ToolExecutionStep{.{
        .tool_calls = try types.dupeToolCallSlice(alloc, &read_calls),
        .tool_results = try types.dupePersistedToolResults(alloc, &results),
    }};
    after.execution.tool_steps = try alloc.dupe(types.ToolExecutionStep, &steps);

    const whole = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = before } },
        .{ .tool_intent = &read_calls },
        .{ .turn_progress = .{ .checkpoint = after } },
    });
    defer alloc.free(whole);
    const extended = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = before } },
        .{ .tool_intent = &read_calls },
        .{ .turn_progress = .{ .checkpoint = after, .delta = .{ .base_seq = 1, .from = .{} } } },
    });
    defer alloc.free(extended);
    const delta = extended[std.mem.findLast(u8, extended, "{\"v\":8").?..];
    try std.testing.expect(std.mem.find(u8, delta, "\"base\":1,\"steps\":1") != null);
    try std.testing.expect(std.mem.find(u8, delta, "\"user\"") == null);

    const expected = try foldedOpenTurn(alloc, whole);
    defer alloc.free(expected);
    const actual = try foldedOpenTurn(alloc, extended);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    var folded = try foldFrom(alloc, extended, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), folded.running_calls.len);

    // A version 1 event never extends another, and a delta extends only the
    // progress right before it, whose state it needs.
    const as_v1 = try std.mem.replaceOwned(u8, alloc, extended, ",{\"v\":8,\"seq\":3", ",{\"v\":1,\"seq\":3");
    defer alloc.free(as_v1);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, as_v1, .{}));
    const wrong_base = try std.mem.replaceOwned(u8, alloc, extended, "\"base\":1", "\"base\":2");
    defer alloc.free(wrong_base);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, wrong_base, .{}));
    const first = extended[0..std.mem.find(u8, extended, ",{\"v\":8,\"seq\":2").?];
    const base_left_out = try std.mem.concat(alloc, u8, &.{
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_progress\",\"data\":null}",
        extended[first.len..],
    });
    defer alloc.free(base_left_out);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, base_left_out, .{}));
}

fn testDeltaStep(alloc: Allocator, index: usize) !types.ToolExecutionStep {
    return .{ .assistant = try alloc.print("s{d}", .{index}) };
}

fn testDeltaFile(alloc: Allocator, index: usize) !types.FileEvidence {
    return .{
        .path = try alloc.print("f{d}.txt", .{index}),
        .tool_call_id = try alloc.print("c{d}", .{index}),
        .tool_name = try alloc.dupe(u8, "read_file"),
        .action = .read,
    };
}

fn testDeltaSteering(alloc: Allocator, index: usize, after_steps: usize) !types.PersistedSteering {
    return .{
        .text = try alloc.print("g{d}", .{index}),
        .after_tool_step_count = after_steps,
    };
}

test "chained journal progress deltas preserve order and bound allocations" {
    const gpa = std.testing.allocator;
    var build_arena = std.heap.ArenaAllocator.init(gpa);
    defer build_arena.deinit();
    const arena = build_arena.allocator();

    const base_steps: usize = 2000;
    const base_files: usize = 20;
    const base_steering: usize = 20;
    const deltas: usize = 500;
    const extra_every: usize = 50;
    const total_steps = base_steps + deltas / extra_every;
    const total_files = base_files + deltas / extra_every;
    const total_steering = base_steering + deltas / extra_every;

    const all_steps = try arena.alloc(types.ToolExecutionStep, total_steps);
    for (all_steps, 0..) |*step, i| step.* = try testDeltaStep(arena, i);
    const all_files = try arena.alloc(types.FileEvidence, total_files);
    for (all_files, 0..) |*file, i| file.* = try testDeltaFile(arena, i);
    const all_steering = try arena.alloc(types.PersistedSteering, total_steering);
    for (all_steering, 0..) |*item, i| item.* = try testDeltaSteering(arena, i, @min(i, base_steps));

    var progress = try testProgress(arena, "chained deltas");
    var counts: session_codec.ExecutionCounts = .{
        .tool_steps = base_steps,
        .files = base_files,
        .steering = base_steering,
    };
    progress.execution.tool_steps = all_steps[0..counts.tool_steps];
    progress.execution.files = all_files[0..counts.files];
    progress.execution.steering = all_steering[0..counts.steering];

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var cursor: Cursor = .{};
    try out.writer.writeByte('[');
    cursor = try cursor.write(&out.writer, .{ .turn_progress = .{ .checkpoint = progress } });
    for (0..deltas) |i| {
        const from = counts;
        if ((i + 1) % extra_every == 0) {
            counts.tool_steps += 1;
            counts.files += 1;
            counts.steering += 1;
            progress.execution.tool_steps = all_steps[0..counts.tool_steps];
            progress.execution.files = all_files[0..counts.files];
            progress.execution.steering = all_steering[0..counts.steering];
        }
        try out.writer.writeByte(',');
        cursor = try cursor.write(&out.writer, .{
            .turn_progress = .{
                .checkpoint = progress,
                .delta = .{ .base_seq = cursor.next_seq - 1, .from = from },
            },
        });
    }
    try out.writer.writeByte(']');

    var base_only_out: std.Io.Writer.Allocating = .init(gpa);
    defer base_only_out.deinit();
    try base_only_out.writer.writeByte('[');
    progress.execution.tool_steps = all_steps[0..base_steps];
    progress.execution.files = all_files[0..base_files];
    progress.execution.steering = all_steering[0..base_steering];
    _ = try (Cursor{}).write(&base_only_out.writer, .{ .turn_progress = .{ .checkpoint = progress } });
    try base_only_out.writer.writeByte(']');

    var base_counted: testing_allocator.LiveBytes = .{ .child = gpa };
    {
        var base_folded = try foldFrom(base_counted.allocator(), base_only_out.written(), .{});
        base_folded.deinit(base_counted.allocator());
    }

    var counted: testing_allocator.LiveBytes = .{ .child = gpa };
    var folded = try foldFrom(counted.allocator(), out.written(), .{});
    defer folded.deinit(counted.allocator());

    const exec = folded.open_turn.?.execution;
    try std.testing.expectEqual(total_steps, exec.tool_steps.len);
    for (exec.tool_steps, 0..) |step, i| {
        try std.testing.expectEqualStrings(all_steps[i].assistant.?, step.assistant.?);
    }
    try std.testing.expectEqual(total_files, exec.files.len);
    for (exec.files, 0..) |file, i| {
        try std.testing.expectEqualStrings(all_files[i].path, file.path);
    }
    try std.testing.expectEqual(total_steering, exec.steering.len);
    for (exec.steering, 0..) |item, i| {
        try std.testing.expectEqualStrings(all_steering[i].text, item.text);
    }

    // Reusing base's execution arrays keeps folding peak memory close to the
    // parsed input size instead of scaling with steps * deltas.
    const extra_peak = counted.peak -| base_counted.peak;
    try std.testing.expect(extra_peak < 8 * 1024 * 1024);
}

test "random journal progress delta chains fold like one full progress" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed_de17_a123_4567);
    const random = prng.random();

    for (0..32) |trial| {
        var build_arena = std.heap.ArenaAllocator.init(gpa);
        defer build_arena.deinit();
        const arena = build_arena.allocator();

        const chain_len = 1 + random.uintLessThan(usize, 24);
        var steps: std.ArrayList(types.ToolExecutionStep) = .empty;
        var files: std.ArrayList(types.FileEvidence) = .empty;
        var steering: std.ArrayList(types.PersistedSteering) = .empty;

        var progress = try testProgress(arena, try arena.print("trial-{d}", .{trial}));
        var chained_out: std.Io.Writer.Allocating = .init(gpa);
        defer chained_out.deinit();
        try chained_out.writer.writeByte('[');
        var cursor: Cursor = .{};
        var prev_counts: session_codec.ExecutionCounts = .{};
        var has_base = false;

        for (0..chain_len) |idx| {
            const add_steps = if (random.boolean()) random.uintLessThan(usize, 7) else 0;
            const add_files = if (random.boolean()) random.uintLessThan(usize, 4) else 0;
            const add_steering = if (random.boolean()) random.uintLessThan(usize, 4) else 0;
            for (0..add_steps) |_| try steps.append(arena, try testDeltaStep(arena, steps.items.len));
            for (0..add_files) |_| try files.append(arena, try testDeltaFile(arena, files.items.len));
            for (0..add_steering) |_| try steering.append(arena, try testDeltaSteering(arena, steering.items.len, steps.items.len));

            progress.execution.tool_steps = steps.items;
            progress.execution.files = files.items;
            progress.execution.steering = steering.items;
            progress.assistant_source = try arena.print("draft-{d}-{d}", .{ trial, idx });
            progress.consumed_provider_attempts = @intCast(idx % 4);

            if (idx > 0) try chained_out.writer.writeByte(',');
            const use_delta = has_base and random.uintLessThan(u8, 6) != 0;
            if (use_delta) {
                cursor = try cursor.write(&chained_out.writer, .{
                    .turn_progress = .{
                        .checkpoint = progress,
                        .delta = .{ .base_seq = cursor.next_seq - 1, .from = prev_counts },
                    },
                });
            } else {
                cursor = try cursor.write(&chained_out.writer, .{
                    .turn_progress = .{ .checkpoint = progress },
                });
            }
            prev_counts = .{
                .tool_steps = steps.items.len,
                .files = files.items.len,
                .steering = steering.items.len,
            };
            has_base = true;
        }
        try chained_out.writer.writeByte(']');

        var flat_out: std.Io.Writer.Allocating = .init(gpa);
        defer flat_out.deinit();
        try flat_out.writer.writeByte('[');
        _ = try (Cursor{}).write(&flat_out.writer, .{ .turn_progress = .{ .checkpoint = progress } });
        try flat_out.writer.writeByte(']');

        const expected = try foldedOpenTurn(gpa, flat_out.written());
        defer gpa.free(expected);
        const actual = try foldedOpenTurn(gpa, chained_out.written());
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "journal progress deltas reject invalid base and delta fields" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        // Delta carrying a user turn.
        \\[{"v":1,"seq":1,"turn":1,"type":"turn_progress","data":{"user":{},"execution":{"tool_steps":[],"files":[],"steering":[]}}},{"v":2,"seq":2,"turn":1,"type":"turn_progress","base":1,"data":{"user":{},"execution":{"tool_steps":[],"files":[],"steering":[]}}}]
        ,
        // Base missing user.
        \\[{"v":1,"seq":1,"turn":1,"type":"turn_progress","data":{"execution":{"tool_steps":[],"files":[],"steering":[]}}},{"v":2,"seq":2,"turn":1,"type":"turn_progress","base":1,"data":{"execution":{"tool_steps":[],"files":[],"steering":[]}}}]
        ,
        // Delta execution not an object.
        \\[{"v":1,"seq":1,"turn":1,"type":"turn_progress","data":{"user":{},"execution":{"tool_steps":[],"files":[],"steering":[]}}},{"v":2,"seq":2,"turn":1,"type":"turn_progress","base":1,"data":{"execution":[]}}]
        ,
        // Base missing files.
        \\[{"v":1,"seq":1,"turn":1,"type":"turn_progress","data":{"user":{},"execution":{"tool_steps":[],"steering":[]}}},{"v":2,"seq":2,"turn":1,"type":"turn_progress","base":1,"data":{"execution":{"tool_steps":[],"files":[],"steering":[]}}}]
        ,
        // Delta steering not an array.
        \\[{"v":1,"seq":1,"turn":1,"type":"turn_progress","data":{"user":{},"execution":{"tool_steps":[],"files":[],"steering":[]}}},{"v":2,"seq":2,"turn":1,"type":"turn_progress","base":1,"data":{"execution":{"tool_steps":[],"files":[],"steering":{}}}}]
        ,
        // Delta missing tool_steps after valid base items.
        \\[{"v":1,"seq":1,"turn":1,"type":"turn_progress","data":{"user":{},"execution":{"tool_steps":[1,2],"files":[],"steering":[]}}},{"v":2,"seq":2,"turn":1,"type":"turn_progress","base":1,"data":{"execution":{"files":[],"steering":[]}}}]
        ,
    };
    for (cases) |bytes| try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, bytes, .{}));

    // A superseded delta whose data is null is accepted when replaced later,
    // and rejected as the base of a following delta.
    var final_progress = try testProgress(alloc, "after null delta");
    defer final_progress.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(
        \\[{"v":1,"seq":1,"turn":1,"type":"turn_progress","data":{"user":{},"execution":{"tool_steps":[],"files":[],"steering":[]}}},
        \\{"v":2,"seq":2,"turn":1,"type":"turn_progress","base":1,"data":null},
    );
    var cursor: Cursor = .{ .next_seq = 3, .turn = 1 };
    _ = try cursor.write(&out.writer, .{ .turn_progress = .{ .checkpoint = final_progress } });
    try out.writer.writeByte(']');
    var folded = try foldFrom(alloc, out.written(), .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings("after null delta", folded.open_turn.?.user.text);

    const chained_after_null =
        \\[{"v":1,"seq":1,"turn":1,"type":"turn_progress","data":{"user":{},"execution":{"tool_steps":[],"files":[],"steering":[]}}},{"v":2,"seq":2,"turn":1,"type":"turn_progress","base":1,"data":null},{"v":2,"seq":3,"turn":1,"type":"turn_progress","base":2,"data":{"execution":{"tool_steps":[],"files":[],"steering":[]}}}]
    ;
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, chained_after_null, .{}));
}

test "a call whose result was recorded as it finished is answered by it" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "send two emails");
    defer progress.deinit(alloc);
    const calls = [_]types.ToolCall{
        .{ .id = "call-a", .name = "send_email", .arguments_json = "{}" },
        .{ .id = "call-b", .name = "send_email", .arguments_json = "{}" },
    };
    const bytes = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .tool_intent = &calls },
        .{ .tool_result = .{ .id = "call-a", .name = "send_email", .failed = false, .output = "sent" } },
        .{ .tool_result = .{ .id = "call-x", .name = "send_email", .failed = true, .output = "never announced" } },
    });
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "{\"v\":2,\"seq\":3,\"turn\":1,\"type\":\"tool_result\"") != null);
    var folded = try foldFrom(alloc, bytes, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), folded.running_calls.len);
    try std.testing.expectEqual(@as(usize, 1), folded.finished.len);
    try std.testing.expectEqualStrings("call-a", folded.finished[0].id);
    try std.testing.expectEqualStrings("sent", folded.finished[0].output);
    try std.testing.expect(!folded.finished[0].failed);

    // A host may leave out a result's state; it then answers nothing.
    const left_out = try std.mem.replaceOwned(u8, alloc, bytes, "\"data\":{\"id\":\"call-a\",\"name\":\"send_email\",\"status\":\"success\",\"output\":\"sent\"}", "\"data\":null");
    defer alloc.free(left_out);
    try std.testing.expect(!std.mem.eql(u8, left_out, bytes));
    var without = try foldFrom(alloc, left_out, .{});
    defer without.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), without.finished.len);
    try std.testing.expectEqual(@as(usize, 2), without.running_calls.len);
}

test "a commit ends the turn's intents, and an intent needs an open turn" {
    const alloc = std.testing.allocator;
    const turn = try testTurn(alloc, "hello", "hi");
    defer types.freeHistoryTurn(alloc, turn);
    var progress = try testProgress(alloc, "hello");
    defer progress.deinit(alloc);
    const calls = [_]types.ToolCall{.{ .id = "call-a", .name = "lookup", .arguments_json = "{}" }};

    const committed = try testJournal(alloc, &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .tool_intent = &calls }, .{ .turn_committed = turn } });
    defer alloc.free(committed);
    var folded = try foldFrom(alloc, committed, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), folded.running_calls.len);
    try std.testing.expect(folded.open_turn == null);

    const orphan = try testJournal(alloc, &.{.{ .tool_intent = &calls }});
    defer alloc.free(orphan);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, orphan, .{}));
}

test "a yield stands until the open turn does anything more, and needs an open turn" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "long task", "done");
    defer types.freeHistoryTurn(alloc, turn);

    const yielded = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .turn_yielded,
    });
    defer alloc.free(yielded);
    var open = try foldFrom(alloc, yielded, .{});
    defer open.deinit(alloc);
    try std.testing.expect(open.open_turn != null);
    try std.testing.expect(open.yielded);

    // The resumed turn's next progress, or its end, supersedes the yield.
    const resumed = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .turn_yielded,
        .{ .turn_progress = .{ .checkpoint = progress } },
    });
    defer alloc.free(resumed);
    var continued = try foldFrom(alloc, resumed, .{});
    defer continued.deinit(alloc);
    try std.testing.expect(continued.open_turn != null);
    try std.testing.expect(!continued.yielded);

    const ended = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .turn_yielded,
        .{ .turn_committed = turn },
    });
    defer alloc.free(ended);
    var committed = try foldFrom(alloc, ended, .{});
    defer committed.deinit(alloc);
    try std.testing.expect(committed.open_turn == null);
    try std.testing.expect(!committed.yielded);

    const orphan = try testJournal(alloc, &.{.turn_yielded});
    defer alloc.free(orphan);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, orphan, .{}));
}

test "a journal with a turn_resumed event is version 5 and folds back its count" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);

    const resumed = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 2 },
    });
    defer alloc.free(resumed);
    try std.testing.expect(std.mem.find(u8, resumed, "{\"v\":5,\"seq\":2,\"turn\":1,\"type\":\"turn_resumed\",\"data\":{\"crashes\":2}}") != null);
    var folded = try foldFrom(alloc, resumed, .{});
    defer folded.deinit(alloc);
    try std.testing.expect(folded.open_turn != null);
    try std.testing.expectEqual(@as(u8, 2), folded.open_crashes);
}

test "a journal keeps the newest turn_resumed count of the open turn" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);

    const counted = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 1 },
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 3 },
    });
    defer alloc.free(counted);
    var folded = try foldFrom(alloc, counted, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 3), folded.open_crashes);
}

test "a journal turn that ends after a turn_resumed leaves the next turn at zero" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "long task", "done");
    defer types.freeHistoryTurn(alloc, turn);

    const committed = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 2 },
        .{ .turn_committed = turn },
        .{ .turn_progress = .{ .checkpoint = progress } },
    });
    defer alloc.free(committed);
    var next = try foldFrom(alloc, committed, .{});
    defer next.deinit(alloc);
    try std.testing.expect(next.open_turn != null);
    try std.testing.expectEqual(@as(u8, 0), next.open_crashes);

    const cleared = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 2 },
        .turn_progress_cleared,
        .{ .turn_progress = .{ .checkpoint = progress } },
    });
    defer alloc.free(cleared);
    var after_clear = try foldFrom(alloc, cleared, .{});
    defer after_clear.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 0), after_clear.open_crashes);
}

test "a turn_cancelling event is version 6, which an fx that reads up to version 5 reports as newer (D108)" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);

    const marked = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .turn_cancelling,
    });
    defer alloc.free(marked);
    try std.testing.expect(std.mem.find(u8, marked, "{\"v\":6,\"seq\":2,\"turn\":1,\"type\":\"turn_cancelling\"}") != null);
    // An fx that reads up to version 5 returns UnsupportedJournalVersion for
    // it, which libfx reports as FxJournalVersionError, instead of skipping
    // the mark and continuing the turn.
    try std.testing.expect(cancelling_version > resumed_version);
    try std.testing.expect(cancelling_version <= version);
    var folded = try foldFrom(alloc, marked, .{});
    defer folded.deinit(alloc);
    try std.testing.expect(folded.open_turn != null);
    try std.testing.expect(folded.open_cancelled);
}

test "an event with a steering handoff is a version an fx that reads up to version 6 reports as newer" {
    const alloc = std.testing.allocator;
    const plain = try testTurn(alloc, "prompt", "answer");
    defer types.freeHistoryTurn(alloc, plain);
    const handoff: types.HistoryTurn = .{ .interrupted = .{ .user = .{ .text = @constCast("start") }, .steering_handoff = true } };

    const committed = try testJournal(alloc, &.{.{ .turn_committed = handoff }});
    defer alloc.free(committed);
    const replaced = try testJournal(alloc, &.{.{ .history_replaced = &.{ plain, handoff } }});
    defer alloc.free(replaced);
    for ([_][]const u8{ committed, replaced }) |journal| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, journal, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.array.items[0].object.get("v").?.integer > cancelling_version);
        var folded = try foldFrom(alloc, journal, .{});
        defer folded.deinit(alloc);
        try std.testing.expect(folded.history[folded.history.len - 1].interrupted.steering_handoff);
    }
}

test "a journal's cancel mark stands until the turn ends, whatever the turn saved after it" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "long task", "done");
    defer types.freeHistoryTurn(alloc, turn);

    // A progress, a result, or a yield after the cancel leaves the turn
    // cancelled: a yield that raced the cancel is no reason to continue it.
    const later = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .turn_cancelling,
        .{ .turn_progress = .{ .checkpoint = progress } },
        .turn_yielded,
    });
    defer alloc.free(later);
    var raced = try foldFrom(alloc, later, .{});
    defer raced.deinit(alloc);
    try std.testing.expect(raced.open_turn != null);
    try std.testing.expect(raced.open_cancelled);

    // The turn's end clears it, so the next turn is not cancelled.
    for ([_]Event{ .{ .turn_committed = turn }, .turn_progress_cleared }) |end| {
        const ended = try testJournal(alloc, &.{
            .{ .turn_progress = .{ .checkpoint = progress } },
            .turn_cancelling,
            end,
            .{ .turn_progress = .{ .checkpoint = progress } },
        });
        defer alloc.free(ended);
        var next = try foldFrom(alloc, ended, .{});
        defer next.deinit(alloc);
        try std.testing.expect(next.open_turn != null);
        try std.testing.expect(!next.open_cancelled);
    }

    // A turn that never had the mark is not cancelled.
    const plain = try testJournal(alloc, &.{.{ .turn_progress = .{ .checkpoint = progress } }});
    defer alloc.free(plain);
    var unmarked = try foldFrom(alloc, plain, .{});
    defer unmarked.deinit(alloc);
    try std.testing.expect(!unmarked.open_cancelled);
}

test "a journal refuses a turn_cancelling event with no open turn or with data" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "long task", "done");
    defer types.freeHistoryTurn(alloc, turn);

    const orphan = try testJournal(alloc, &.{.turn_cancelling});
    defer alloc.free(orphan);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, orphan, .{}));

    const after_commit = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_committed = turn },
        .turn_cancelling,
    });
    defer alloc.free(after_commit);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, after_commit, .{}));

    const progress_only = try testJournal(alloc, &.{.{ .turn_progress = .{ .checkpoint = progress } }});
    defer alloc.free(progress_only);
    const with_data = try alloc.print("{s},{{\"v\":6,\"seq\":2,\"turn\":1,\"type\":\"turn_cancelling\",\"data\":{{}}}}]", .{progress_only[0 .. progress_only.len - 1]});
    defer alloc.free(with_data);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, with_data, .{}));
}

test "a journal without a turn_resumed event reads zero crashes" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);
    const bytes = try testJournal(alloc, &.{.{ .turn_progress = .{ .checkpoint = progress } }});
    defer alloc.free(bytes);
    var folded = try foldFrom(alloc, bytes, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 0), folded.open_crashes);
}

test "a journal refuses a turn_resumed event with no open turn or a count past one byte" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "long task", "done");
    defer types.freeHistoryTurn(alloc, turn);

    const orphan = try testJournal(alloc, &.{.{ .turn_resumed = 1 }});
    defer alloc.free(orphan);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, orphan, .{}));

    const after_commit = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_committed = turn },
        .{ .turn_resumed = 1 },
    });
    defer alloc.free(after_commit);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, after_commit, .{}));

    const progress_only = try testJournal(alloc, &.{.{ .turn_progress = .{ .checkpoint = progress } }});
    defer alloc.free(progress_only);
    const too_big = try alloc.print("{s},{{\"v\":5,\"seq\":2,\"turn\":1,\"type\":\"turn_resumed\",\"data\":{{\"crashes\":256}}}}]", .{progress_only[0 .. progress_only.len - 1]});
    defer alloc.free(too_big);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, too_big, .{}));
}

test "an empty journal is a new session" {
    var folded = try foldFrom(std.testing.allocator, "[]", .{});
    defer folded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), folded.history.len);
    try std.testing.expectEqual(Cursor{}, folded.cursor);
}

test "a journal with a gap, a repeat, or a wrong turn is rejected" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        // seq starts at 1
        \\[{"v":1,"seq":2,"turn":1,"type":"turn_progress_cleared"}]
        ,
        // a stored event repeated by a retried append
        \\[{"v":1,"seq":1,"turn":1,"type":"turn_progress_cleared"},{"v":1,"seq":1,"turn":1,"type":"turn_progress_cleared"}]
        ,
        // the turn number must follow commits
        \\[{"v":1,"seq":1,"turn":2,"type":"turn_progress_cleared"}]
        ,
    };
    for (cases) |bytes| try std.testing.expectError(error.OutOfOrderJournalEvent, foldFrom(alloc, bytes, .{}));
}

test "a journal from a newer fx or with a malformed event is rejected" {
    const alloc = std.testing.allocator;
    const newer = try alloc.print("[{{\"v\":{d},\"seq\":1,\"turn\":1,\"type\":\"turn_progress_cleared\"}}]", .{version + 1});
    defer alloc.free(newer);
    try std.testing.expectError(error.UnsupportedJournalVersion, foldFrom(alloc, newer, .{}));
    const malformed = [_][]const u8{
        "{}",
        "[1]",
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"unknown\"}]",
        "[{\"v\":1,\"seq\":-1,\"turn\":1,\"type\":\"turn_progress_cleared\"}]",
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_committed\"}]",
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_committed\",\"data\":{\"kind\":\"nope\"}}]",
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_progress\",\"data\":{}}]",
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_progress_cleared\",\"data\":1}]",
        "[{\"v\":0,\"seq\":1,\"turn\":1,\"type\":\"turn_progress_cleared\"}]",
        "not json",
    };
    for (malformed) |bytes| try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, bytes, .{}));
}

test "a fold that runs out of memory frees what it built" {
    const alloc = std.testing.allocator;
    const first = try testTurn(alloc, "hello", "hi");
    defer types.freeHistoryTurn(alloc, first);
    var progress = try testProgress(alloc, "next");
    defer progress.deinit(alloc);
    const calls = [_]types.ToolCall{.{ .id = "call-a", .name = "lookup", .arguments_json = "{}" }};
    const bytes = try testJournal(alloc, &.{
        .{ .turn_committed = first },
        .{ .history_replaced = &.{first} },
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .tool_intent = &calls },
    });
    defer alloc.free(bytes);
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, foldAndFree, .{bytes});
}

fn foldAndFree(alloc: Allocator, bytes: []const u8) !void {
    var folded = try foldFrom(alloc, bytes, .{});
    folded.deinit(alloc);
}

test "an accepted steer stays pending until a progress places it" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "write it");
    defer progress.deinit(alloc);
    const one = Input{ .id = "in_1", .text = "use tabs" };
    const two = Input{ .id = "in_2", .text = "skip tests" };
    const three = Input{ .id = "in_3", .text = "be brief" };

    const accepted = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .input_accepted = one },
        .{ .input_accepted = two },
        .{ .input_accepted = three },
        .{ .input_withdrawn = "in_2" },
    });
    defer alloc.free(accepted);
    var folded = try foldFrom(alloc, accepted, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), folded.pending_inputs.len);
    try std.testing.expectEqualStrings("in_1", folded.pending_inputs[0].id);
    try std.testing.expectEqualStrings("use tabs", folded.pending_inputs[0].text);
    try std.testing.expectEqualStrings("in_3", folded.pending_inputs[1].id);

    const placed = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .input_accepted = one },
        .{ .input_accepted = two },
        .{ .input_withdrawn = "in_2" },
        .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } },
        .{ .input_accepted = three },
    });
    defer alloc.free(placed);
    try std.testing.expect(std.mem.find(u8, placed, "\"inputs\":[\"in_1\"]") != null);
    var after = try foldFrom(alloc, placed, .{});
    defer after.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), after.pending_inputs.len);
    try std.testing.expectEqualStrings("in_3", after.pending_inputs[0].id);
    try std.testing.expectEqual(@as(usize, 3), after.open_input_ids.len);
    try std.testing.expectEqualStrings("in_1", after.open_input_ids[0]);
    try std.testing.expectEqualStrings("in_2", after.open_input_ids[1]);
    try std.testing.expectEqualStrings("in_3", after.open_input_ids[2]);
}

test "a turn that ends drops the inputs it never placed" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "write it");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "write it", "done");
    defer types.freeHistoryTurn(alloc, turn);
    const steer = Input{ .id = "in_1", .text = "use tabs" };
    for ([_]Event{ .{ .turn_committed = turn }, .turn_progress_cleared }) |end| {
        const bytes = try testJournal(alloc, &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .input_accepted = steer }, end });
        defer alloc.free(bytes);
        var folded = try foldFrom(alloc, bytes, .{});
        defer folded.deinit(alloc);
        try std.testing.expect(folded.open_turn == null);
        try std.testing.expectEqual(@as(usize, 0), folded.pending_inputs.len);
        try std.testing.expectEqual(@as(usize, 0), folded.open_input_ids.len);

        const next_bytes = try testJournal(alloc, &.{
            .{ .turn_progress = .{ .checkpoint = progress } },
            .{ .input_accepted = steer },
            end,
            .{ .turn_progress = .{ .checkpoint = progress } },
            .{ .input_accepted = .{ .id = "in_2", .text = "be brief" } },
        });
        defer alloc.free(next_bytes);
        var next_folded = try foldFrom(alloc, next_bytes, .{});
        defer next_folded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), next_folded.open_input_ids.len);
        try std.testing.expectEqualStrings("in_2", next_folded.open_input_ids[0]);
    }
}

test "a journal that places or withdraws an input it never accepted is refused" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "write it");
    defer progress.deinit(alloc);
    const steer = Input{ .id = "in_1", .text = "use tabs" };
    const cases = [_][]const Event{
        &.{.{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_9"} } }},
        &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .input_withdrawn = "in_9" } },
        &.{ .{ .input_accepted = steer }, .{ .input_accepted = steer } },
        &.{ .{ .input_accepted = steer }, .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } }, .{ .input_withdrawn = "in_1" } },
        &.{ .{ .input_accepted = steer }, .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } }, .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } } },
        &.{ .{ .input_accepted = steer }, .{ .input_withdrawn = "in_1" }, .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } } },
    };
    for (cases) |events| {
        const bytes = try testJournal(alloc, events);
        defer alloc.free(bytes);
        try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, bytes, .{}));
    }
}

test "a follow-up waits across turns until the turn that runs it places it" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "write it");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "write it", "done");
    defer types.freeHistoryTurn(alloc, turn);
    const later = Input{ .id = "in_1", .text = "then add tests", .kind = .follow_up };
    const steer = Input{ .id = "in_2", .text = "be brief" };

    const queued = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .input_accepted = later },
        .{ .input_accepted = steer },
        .{ .turn_committed = turn },
    });
    defer alloc.free(queued);
    try std.testing.expect(std.mem.find(u8, queued, "\"kind\":\"follow_up\"") != null);
    var waiting = try foldFrom(alloc, queued, .{});
    defer waiting.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), waiting.pending_inputs.len);
    try std.testing.expectEqual(@as(usize, 1), waiting.pending_follow_ups.len);
    try std.testing.expectEqualStrings("then add tests", waiting.pending_follow_ups[0].text);

    const ran = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .input_accepted = later },
        .{ .turn_committed = turn },
        .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } },
    });
    defer alloc.free(ran);
    var running = try foldFrom(alloc, ran, .{});
    defer running.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), running.pending_follow_ups.len);
}

test "a snapshot and the events after it fold into the same session as every event" {
    const alloc = std.testing.allocator;
    const first = try testTurn(alloc, "list files", "two files");
    defer types.freeHistoryTurn(alloc, first);
    const second = try testTurn(alloc, "read one", "it says hi");
    defer types.freeHistoryTurn(alloc, second);
    var progress = try testProgress(alloc, "read the other");
    defer progress.deinit(alloc);
    const events = [_]Event{
        .{ .turn_committed = first },
        .{ .turn_committed = second },
        .{ .turn_progress = .{ .checkpoint = progress } },
    };

    const full = try testJournal(alloc, &events);
    defer alloc.free(full);
    var replayed = try foldFrom(alloc, full, .{});
    defer replayed.deinit(alloc);

    // A snapshot after the first commit, then the tail from seq 2.
    const snapshot = try encodeSnapshot(alloc, 1, 2, null, null, "checkpoint-bytes");
    defer alloc.free(snapshot);
    const parsed = try parseSnapshot(snapshot);
    try std.testing.expectEqual(@as(u64, 1), parsed.seq);
    try std.testing.expectEqual(@as(u64, 2), parsed.turn);
    try std.testing.expect(parsed.last_turn_id == null);
    try std.testing.expectEqualStrings("checkpoint-bytes", parsed.checkpoint);
    var tail_out: std.Io.Writer.Allocating = .init(alloc);
    defer tail_out.deinit();
    var cursor: Cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn };
    try tail_out.writer.writeByte('[');
    for (events[1..], 0..) |event, index| {
        if (index > 0) try tail_out.writer.writeByte(',');
        cursor = try cursor.write(&tail_out.writer, event);
    }
    try tail_out.writer.writeByte(']');
    var resumed = try foldFrom(alloc, tail_out.written(), .{
        .history = &.{first},
        .cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn },
    });
    defer resumed.deinit(alloc);

    try std.testing.expectEqual(replayed.history.len, resumed.history.len);
    try std.testing.expectEqualStrings(replayed.history[1].assistant.assistant, resumed.history[1].assistant.assistant);
    try std.testing.expectEqual(replayed.cursor, resumed.cursor);
    try std.testing.expect(resumed.open_turn != null);
    try std.testing.expectEqualStrings("read the other", resumed.open_turn.?.user.text);

    // The tail must continue the snapshot.
    try std.testing.expectError(error.OutOfOrderJournalEvent, foldFrom(alloc, full, .{
        .history = &.{first},
        .cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn },
    }));
}

test "a superseded progress may leave out its state, the open turn's last may not" {
    const alloc = std.testing.allocator;
    var first = try testProgress(alloc, "first state");
    defer first.deinit(alloc);
    var last = try testProgress(alloc, "last state");
    defer last.deinit(alloc);
    const events = [_]Event{ .{ .turn_progress = .{ .checkpoint = first } }, .{ .turn_progress = .{ .checkpoint = last } } };
    const full = try testJournal(alloc, &events);
    defer alloc.free(full);
    const marker = "\"data\":{";
    const first_data = std.mem.find(u8, full, marker).?;
    const second_event = std.mem.find(u8, full[first_data..], "},{\"v\"").? + first_data;
    const stripped = try std.mem.concat(alloc, u8, &.{ full[0..first_data], "\"data\":null}", full[second_event + 1 ..] });
    defer alloc.free(stripped);
    var folded = try foldFrom(alloc, stripped, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings("last state", folded.open_turn.?.user.text);

    const only_null = "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_progress\",\"data\":null}]";
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, only_null, .{}));
}

test "a progress event names the model its request goes to" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "look at this");
    defer progress.deinit(alloc);
    const events = [_]Event{.{ .turn_progress = .{ .checkpoint = progress, .model = "provider/model-a" } }};
    const written = try testJournal(alloc, &events);
    defer alloc.free(written);
    try std.testing.expect(std.mem.find(u8, written, "\"model\":\"provider/model-a\"") != null);
    var folded = try foldFrom(alloc, written, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings("look at this", folded.open_turn.?.user.text);
}

test "a snapshot carries the last turn's id to the turns after it" {
    const alloc = std.testing.allocator;
    const snapshot = try encodeSnapshot(alloc, 4, 3, "turn-a", null, "checkpoint-bytes");
    defer alloc.free(snapshot);
    const parsed = try parseSnapshot(snapshot);
    try std.testing.expectEqualStrings("turn-a", parsed.last_turn_id.?);
    try std.testing.expectEqualStrings("checkpoint-bytes", parsed.checkpoint);

    // A turn opened after the snapshot leaves the snapshot's last turn as the last.
    var progress = try testProgress(alloc, "keep going");
    defer progress.deinit(alloc);
    var tail_out: std.Io.Writer.Allocating = .init(alloc);
    defer tail_out.deinit();
    const cursor: Cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn };
    try tail_out.writer.writeByte('[');
    _ = try cursor.write(&tail_out.writer, .{ .turn_progress = .{ .checkpoint = progress, .turn_id = "turn-b" } });
    try tail_out.writer.writeByte(']');
    var folded = try foldFrom(alloc, tail_out.written(), .{ .cursor = cursor, .last_turn_id = parsed.last_turn_id });
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings("turn-a", folded.last_turn_id.?);
    try std.testing.expectEqualStrings("turn-b", folded.open_turn_id.?);

    // An id length that runs past the bytes is refused.
    const cut = try alloc.dupe(u8, snapshot[0 .. snapshot_header_bytes + 2]);
    defer alloc.free(cut);
    cut[snapshot_header_bytes - 1] = 3;
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(cut));
}

test "a snapshot where a turn yielded restores the turn, and the events after it continue it" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "keep going");
    defer progress.deinit(alloc);
    var open_out: std.Io.Writer.Allocating = .init(alloc);
    defer open_out.deinit();
    try writeOpenTurn(&open_out.writer, "turn-y", progress, 0);
    const snapshot = try encodeSnapshot(alloc, 5, 2, "turn-a", open_out.written(), "checkpoint-bytes");
    defer alloc.free(snapshot);
    const parsed = try parseSnapshot(snapshot);
    try std.testing.expectEqualStrings("checkpoint-bytes", parsed.checkpoint);
    try std.testing.expectEqualStrings(open_out.written(), parsed.open_turn.?);
    const base: Base = .{
        .cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn },
        .last_turn_id = parsed.last_turn_id,
        .open_turn = parsed.open_turn,
    };

    // With nothing after it, the turn is open, yielded, and keeps its name.
    var alone = try foldFrom(alloc, "[]", base);
    defer alone.deinit(alloc);
    try std.testing.expect(alone.yielded);
    try std.testing.expectEqualStrings("keep going", alone.open_turn.?.user.text);
    try std.testing.expectEqualStrings("turn-y", alone.open_turn_id.?);
    try std.testing.expectEqualStrings("turn-a", alone.last_turn_id.?);

    // A steer accepted after it is placed by the next progress, and the
    // turn then commits under its name.
    const turn = try testTurn(alloc, "keep going", "done");
    defer types.freeHistoryTurn(alloc, turn);
    var tail_out: std.Io.Writer.Allocating = .init(alloc);
    defer tail_out.deinit();
    var cursor = base.cursor;
    try tail_out.writer.writeByte('[');
    cursor = try cursor.write(&tail_out.writer, .{ .input_accepted = .{ .id = "s1", .text = "also this" } });
    try tail_out.writer.writeByte(',');
    cursor = try cursor.write(&tail_out.writer, .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"s1"} } });
    const steered_end = tail_out.written().len;
    try tail_out.writer.writeByte(',');
    _ = try cursor.write(&tail_out.writer, .{ .turn_committed = turn });
    try tail_out.writer.writeByte(']');

    const steered_json = try std.mem.concat(alloc, u8, &.{ tail_out.written()[0..steered_end], "]" });
    defer alloc.free(steered_json);
    var steered = try foldFrom(alloc, steered_json, base);
    defer steered.deinit(alloc);
    try std.testing.expect(!steered.yielded);
    try std.testing.expectEqualStrings("turn-y", steered.open_turn_id.?);
    try std.testing.expectEqual(@as(usize, 0), steered.pending_inputs.len);

    var ended = try foldFrom(alloc, tail_out.written(), base);
    defer ended.deinit(alloc);
    try std.testing.expect(ended.open_turn == null);
    try std.testing.expectEqual(@as(usize, 1), ended.history.len);
    try std.testing.expectEqualStrings("turn-y", ended.last_turn_id.?);
    try std.testing.expectEqual(parsed.turn + 1, ended.cursor.turn);
}

test "a journal snapshot of a yielded turn keeps its open turn's crash count" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "keep going");
    defer progress.deinit(alloc);
    const yielded = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 2 },
        .turn_yielded,
    });
    defer alloc.free(yielded);
    var folded = try foldFrom(alloc, yielded, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 2), folded.open_crashes);

    var open_out: std.Io.Writer.Allocating = .init(alloc);
    defer open_out.deinit();
    try writeOpenTurn(&open_out.writer, "turn-y", progress, folded.open_crashes);
    const snapshot = try encodeSnapshot(alloc, 3, 1, "turn-a", open_out.written(), "checkpoint-bytes");
    defer alloc.free(snapshot);
    const parsed = try parseSnapshot(snapshot);
    const base: Base = .{
        .cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn },
        .last_turn_id = parsed.last_turn_id,
        .open_turn = parsed.open_turn,
    };
    var restored = try foldFrom(alloc, "[]", base);
    defer restored.deinit(alloc);
    try std.testing.expect(restored.yielded);
    try std.testing.expectEqual(@as(u8, 2), restored.open_crashes);
}

test "a snapshot's open turn that is cut short, empty, or not a turn is refused" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "keep going");
    defer progress.deinit(alloc);
    var open_out: std.Io.Writer.Allocating = .init(alloc);
    defer open_out.deinit();
    try writeOpenTurn(&open_out.writer, null, progress, 0);
    const snapshot = try encodeSnapshot(alloc, 5, 2, null, open_out.written(), "");
    defer alloc.free(snapshot);
    // A quiet snapshot stays version 1; one with an open turn is version 2.
    try std.testing.expectEqual(snapshot_version, snapshot[snapshot_magic.len]);
    const quiet = try encodeSnapshot(alloc, 5, 2, null, null, "");
    defer alloc.free(quiet);
    try std.testing.expectEqual(snapshot_version_quiet, quiet[snapshot_magic.len]);
    try std.testing.expect((try parseSnapshot(quiet)).open_turn == null);

    // The open turn's length runs past the bytes.
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(snapshot[0 .. snapshot.len - 1]));
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(snapshot[0 .. snapshot_header_bytes + 2]));
    // An empty open turn.
    const empty = try alloc.dupe(u8, snapshot);
    defer alloc.free(empty);
    std.mem.writeInt(u32, empty[snapshot_header_bytes..][0..4], 0, .little);
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(empty));
    // An open turn with no progress, or a turn id that is not one.
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, "[]", .{ .cursor = .{ .next_seq = 6, .turn = 2 }, .open_turn = "{}" }));
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, "[]", .{ .cursor = .{ .next_seq = 6, .turn = 2 }, .open_turn = "{\"turnId\":7,\"progress\":{}}" }));
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, "[]", .{ .cursor = .{ .next_seq = 6, .turn = 2 }, .open_turn = "not json" }));
}

test "a snapshot past the positions a JavaScript host can hold is refused" {
    const alloc = std.testing.allocator;
    const far = try encodeSnapshot(alloc, max_safe_position + 1, 2, null, null, "");
    defer alloc.free(far);
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(far));
    const late = try encodeSnapshot(alloc, 3, max_safe_position + 1, null, null, "");
    defer alloc.free(late);
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(late));
    const edge = try encodeSnapshot(alloc, max_safe_position, max_safe_position, null, null, "");
    defer alloc.free(edge);
    _ = try parseSnapshot(edge);
}

test "a snapshot that is not one, or comes from a newer fx, is refused" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidJournal, parseSnapshot("FXCP"));
    try std.testing.expectError(error.InvalidJournal, parseSnapshot("FXSN"));
    const zero = try encodeSnapshot(alloc, 0, 1, null, null, "");
    defer alloc.free(zero);
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(zero));
    const newer = try encodeSnapshot(alloc, 3, 2, null, null, "");
    defer alloc.free(newer);
    newer[snapshot_magic.len] = snapshot_provenance_version + 1;
    try std.testing.expectError(error.UnsupportedJournalVersion, parseSnapshot(newer));
}

test "a turn's first progress names it, and the turn keeps that name until it ends" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "write it");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "list", "done");
    defer types.freeHistoryTurn(alloc, turn);
    const bytes = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress, .turn_id = "t1" } },
        .{ .turn_committed = turn },
        .{ .turn_progress = .{ .checkpoint = progress, .turn_id = "t2" } },
        // A later progress of the same turn does not rename it.
        .{ .turn_progress = .{ .checkpoint = progress, .turn_id = "other" } },
    });
    defer alloc.free(bytes);
    var folded = try foldFrom(alloc, bytes, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings("t1", folded.last_turn_id.?);
    try std.testing.expectEqualStrings("t2", folded.open_turn_id.?);

    // A turn the host gave no id leaves none, and a cleared turn ends like a commit.
    const unnamed = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress, .turn_id = "t1" } },
        .turn_progress_cleared,
        .{ .turn_progress = .{ .checkpoint = progress } },
    });
    defer alloc.free(unnamed);
    var later = try foldFrom(alloc, unnamed, .{});
    defer later.deinit(alloc);
    try std.testing.expectEqualStrings("t1", later.last_turn_id.?);
    try std.testing.expect(later.open_turn_id == null);

    const named = try testJournal(alloc, &.{.{ .turn_progress = .{ .checkpoint = progress, .turn_id = "x" } }});
    defer alloc.free(named);
    const at = std.mem.find(u8, named, "\"turnId\":\"x\"").?;
    const wrong = try std.mem.concat(alloc, u8, &.{ named[0..at], "\"turnId\":7", named[at + "\"turnId\":\"x\"".len ..] });
    defer alloc.free(wrong);
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, wrong, .{}));
}

fn testImageUser(alloc: Allocator, png: []const u8) !types.UserTurn {
    const name = session_codec.imageNameOf(png);
    const images = try alloc.alloc(types.ImageAttachment, 1);
    images[0] = .{
        .id = 1,
        .path = try alloc.dupe(u8, "inline://image-1"),
        .media_type = try alloc.dupe(u8, "image/png"),
        .snapshot_sha256 = try alloc.dupe(u8, &name),
        .inline_data = try alloc.dupe(u8, png),
    };
    return .{ .text = try alloc.dupe(u8, "[Image #1]"), .images = images };
}

fn testImageTurn(alloc: Allocator, png: []const u8) !types.HistoryTurn {
    return .{ .assistant = .{ .user = try testImageUser(alloc, png), .assistant = try alloc.dupe(u8, "seen") } };
}

test "a journal names the images the host stored and folds them back from its copies" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\njournal-named";
    const name = session_codec.imageNameOf(png);
    const turn = try testImageTurn(alloc, png);
    defer types.freeHistoryTurn(alloc, turn);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, name);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('[');
    _ = try (Cursor{}).writeNamingImages(&out.writer, .{ .turn_committed = turn }, &stored);
    try out.writer.writeByte(']');
    const events = out.written();
    // The event names the image and holds none of its bytes.
    try std.testing.expect(std.mem.startsWith(u8, events, "[{\"v\":3,"));
    try std.testing.expect(std.mem.find(u8, events, "\"inline_ref\":\"" ++ name ++ "\"") != null);
    try std.testing.expect(std.mem.find(u8, events, "journal-named") == null);
    try std.testing.expect(std.mem.find(u8, events, "\"inline_data\"") == null);

    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, events, .{}));

    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    try staged.add(alloc, name, try alloc.dupe(u8, png));
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    var folded = try foldFrom(alloc, events, .{ .images = &resolver });
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings(png, folded.history[0].assistant.user.images[0].inline_data.?);
    try std.testing.expectEqual(@as(usize, 0), resolver.missing.count());
    try std.testing.expect(resolver.resolved.contains(name));
}

test "an event that names no image is version 1, byte for byte" {
    const alloc = std.testing.allocator;
    const turn = try testImageTurn(alloc, "\x89PNG\r\n\x1a\nnot-stored");
    defer types.freeHistoryTurn(alloc, turn);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, session_codec.imageNameOf("another image"));

    var plain: std.Io.Writer.Allocating = .init(alloc);
    defer plain.deinit();
    _ = try (Cursor{}).write(&plain.writer, .{ .turn_committed = turn });
    var named: std.Io.Writer.Allocating = .init(alloc);
    defer named.deinit();
    _ = try (Cursor{}).writeNamingImages(&named.writer, .{ .turn_committed = turn }, &stored);
    try std.testing.expectEqualStrings(plain.written(), named.written());
    try std.testing.expect(std.mem.startsWith(u8, named.written(), "{\"v\":1,"));
}

test "a turn with context notes or a saved runtime context is a version 4 event an older fx reports as newer (D93, D94)" {
    const alloc = std.testing.allocator;
    const plain_turn = try testTurn(alloc, "prompt", "answer");
    defer types.freeHistoryTurn(alloc, plain_turn);
    var with_context = try testTurn(alloc, "prompt", "answer");
    defer types.freeHistoryTurn(alloc, with_context);
    const runtime_context = try alloc.alloc([]u8, 1);
    runtime_context[0] = try alloc.dupe(u8, "Runtime context: permission mode is auto.");
    with_context.assistant.execution.runtime_context = runtime_context;
    var with_note = try testTurn(alloc, "prompt", "answer");
    defer types.freeHistoryTurn(alloc, with_note);
    const notes = try alloc.alloc(types.PersistedContextNote, 1);
    notes[0] = .{ .text = try alloc.dupe(u8, "<scoped-rules from=\"sub/AGENTS.md\" scope=\"sub\">\nR\n</scoped-rules>"), .after_tool_step_count = 0 };
    with_note.assistant.execution.context_notes = notes;

    var plain: std.Io.Writer.Allocating = .init(alloc);
    defer plain.deinit();
    _ = try (Cursor{}).write(&plain.writer, .{ .turn_committed = plain_turn });
    try std.testing.expect(std.mem.startsWith(u8, plain.written(), "{\"v\":1,"));
    for ([_]types.HistoryTurn{ with_context, with_note }) |turn| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeByte('[');
        _ = try (Cursor{}).write(&out.writer, .{ .turn_committed = turn });
        try out.writer.writeByte(']');
        // An fx that reads up to version 3 returns UnsupportedJournalVersion
        // for it, which libfx reports as FxJournalVersionError.
        try std.testing.expect(std.mem.startsWith(u8, out.written(), "[{\"v\":4,"));
        var folded = try foldFrom(alloc, out.written(), .{});
        defer folded.deinit(alloc);
        try std.testing.expect(session_codec.turnUsesNotesSchema(folded.history[0]));
    }
    var replaced: std.Io.Writer.Allocating = .init(alloc);
    defer replaced.deinit();
    _ = try (Cursor{}).write(&replaced.writer, .{ .history_replaced = &.{ plain_turn, with_note } });
    try std.testing.expect(std.mem.startsWith(u8, replaced.written(), "{\"v\":4,"));

    // A checkpoint of that history, and a snapshot whose open turn has them.
    const plain_checkpoint = try checkpoint_codec.encode(alloc, &.{plain_turn}, .{}, .{});
    defer alloc.free(plain_checkpoint);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, plain_checkpoint[4..6], .little));
    const noted_checkpoint = try checkpoint_codec.encode(alloc, &.{ plain_turn, with_context }, .{}, .{});
    defer alloc.free(noted_checkpoint);
    try std.testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, noted_checkpoint[4..6], .little));
    var decoded = try checkpoint_codec.decode(alloc, noted_checkpoint);
    defer decoded.deinit(alloc);
    try std.testing.expect(decoded.history[1].assistant.execution.runtime_context != null);
    const snapshot = try encodeSnapshotWithNotes(alloc, 2, 2, null, "{}", noted_checkpoint);
    defer alloc.free(snapshot);
    try std.testing.expectEqual(snapshot_notes_version, snapshot[snapshot_magic.len]);
    try std.testing.expectEqualStrings("{}", (try parseSnapshot(snapshot)).open_turn.?);
}

test "tool call provenance survives journal events, compaction replacement, and checkpoints" {
    const alloc = std.testing.allocator;
    const prov_call: types.ToolCall = .{ .id = "p1", .name = "ask_user_question", .arguments_json = "{}", .provenance = .provider_executed };
    const local_call: types.ToolCall = .{ .id = "l1", .name = "ask_user_question", .arguments_json = "{}", .provenance = .fx_local };
    const answers = "[{\"question\":\"Q?\",\"answer\":\"A\"}]";
    var calls = [_]types.ToolCall{ prov_call, local_call };
    var results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("p1"), .tool_name = @constCast("ask_user_question"), .status = .success, .output = @constCast(answers), .output_bytes = answers.len, .stored_output_bytes = answers.len },
        .{ .tool_call_id = @constCast("l1"), .tool_name = @constCast("ask_user_question"), .status = .success, .output = @constCast(answers), .output_bytes = answers.len, .stored_output_bytes = answers.len },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("ask") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = &steps },
    } };
    const summary: types.HistoryTurn = .{ .compacted_summary = .{
        .summary = @constCast("sum"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var cursor: Cursor = .{};
    try out.writer.writeByte('[');
    cursor = try cursor.write(&out.writer, .{ .turn_committed = turn });
    try out.writer.writeByte(',');
    cursor = try cursor.write(&out.writer, .{ .history_replaced = &.{ summary, turn } });
    try out.writer.writeByte(',');
    cursor = try cursor.write(&out.writer, .{ .turn_progress = .{ .checkpoint = .{
        .turn_id = 2,
        .user = .{ .text = @constCast("open") },
        .assistant_source = @constCast(""),
        .execution = .{ .tool_steps = &steps },
        .cause = .response_interrupted,
        .action = .continuing_response,
        .authority = .{ .provider = .gateway, .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 2,
        .consumed_provider_attempts = 1,
    } } });
    try out.writer.writeByte(',');
    const pending_prov: types.ToolCall = .{ .id = "p2", .name = "ask_user_question", .arguments_json = "{}", .provenance = .provider_executed };
    const pending_local: types.ToolCall = .{ .id = "l2", .name = "ask_user_question", .arguments_json = "{}", .provenance = .fx_local };
    _ = try cursor.write(&out.writer, .{ .tool_intent = &.{ pending_prov, pending_local } });
    try out.writer.writeByte(']');

    var folded = try foldFrom(alloc, out.written(), .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, folded.history[1].assistant.execution.tool_steps[0].tool_calls[0].provenance);
    try std.testing.expectEqual(types.ToolExecutionProvenance.fx_local, folded.history[1].assistant.execution.tool_steps[0].tool_calls[1].provenance);
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, folded.open_turn.?.execution.tool_steps[0].tool_calls[0].provenance);
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, folded.running_calls[0].provenance);
    try std.testing.expectEqual(types.ToolExecutionProvenance.fx_local, folded.running_calls[1].provenance);

    const cp = try checkpoint_codec.encode(alloc, folded.history, .{}, .{});
    defer alloc.free(cp);
    try std.testing.expect(std.mem.readInt(u16, cp[4..6], .little) > 5);
    var decoded = try checkpoint_codec.decode(alloc, cp);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, decoded.history[1].assistant.execution.tool_steps[0].tool_calls[0].provenance);
    try std.testing.expectEqual(types.ToolExecutionProvenance.fx_local, decoded.history[1].assistant.execution.tool_steps[0].tool_calls[1].provenance);

    // Older readers reject events/snapshots/checkpoints carrying durable provenance
    // as newer versions, and a legacy turn without recorded provenance stays version 1/2.
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "[{\"v\":8,"));
    try std.testing.expectError(error.UnsupportedJournalVersion, foldFrom(alloc, "[{\"v\":9,\"seq\":1,\"turn\":1,\"type\":\"turn_progress_cleared\"}]", .{}));
    const future_cp = try alloc.dupe(u8, cp);
    defer alloc.free(future_cp);
    std.mem.writeInt(u16, future_cp[4..6], std.mem.readInt(u16, cp[4..6], .little) + 1, .little);
    try std.testing.expectError(error.UnsupportedCheckpointVersion, checkpoint_codec.decode(alloc, future_cp));
    const snap = try encodeSnapshotWithProvenance(alloc, 2, 2, null, "{}", cp);
    defer alloc.free(snap);
    try std.testing.expectEqual(snapshot_provenance_version, snap[snapshot_magic.len]);
    try std.testing.expectEqualStrings("{}", (try parseSnapshot(snap)).open_turn.?);
    snap[snapshot_magic.len] = snapshot_provenance_version + 1;
    try std.testing.expectError(error.UnsupportedJournalVersion, parseSnapshot(snap));
    var legacy_calls = [_]types.ToolCall{.{ .id = "old", .name = "read_file", .arguments_json = "{}", .provenance_known = false }};
    var legacy_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &legacy_calls, .tool_results = results[0..1] }};
    const legacy_turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("old") }, .assistant = @constCast("ok"), .execution = .{ .tool_steps = &legacy_steps } } };
    var legacy_out: std.Io.Writer.Allocating = .init(alloc);
    defer legacy_out.deinit();
    _ = try (Cursor{}).write(&legacy_out.writer, .{ .turn_committed = legacy_turn });
    try std.testing.expect(std.mem.startsWith(u8, legacy_out.written(), "{\"v\":1,"));
    const legacy_cp = try checkpoint_codec.encode(alloc, &.{legacy_turn}, .{}, .{});
    defer alloc.free(legacy_cp);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, legacy_cp[4..6], .little));
}

test "a turn with a saved effort and a tool result folds back from a version 4 event and checkpoint (D106)" {
    // The codec writes this turn's execution as schema 14, and the journal
    // and checkpoint read it back through the codec.
    const alloc = std.testing.allocator;
    var turn = try testTurn(alloc, "read", "done");
    defer types.freeHistoryTurn(alloc, turn);
    const calls = [_]types.ToolCall{.{ .id = "call-read", .name = "read_file", .arguments_json = "{}" }};
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("contents"),
        .output_bytes = 8,
        .stored_output_bytes = 8,
    }};
    const steps = [_]types.ToolExecutionStep{.{
        .tool_calls = try types.dupeToolCallSlice(alloc, &calls),
        .tool_results = try types.dupePersistedToolResults(alloc, &results),
    }};
    turn.assistant.execution.tool_steps = try alloc.dupe(types.ToolExecutionStep, &steps);
    turn.assistant.execution.turn_effort = types.ReasoningEffort.literal("low");
    turn.assistant.execution.effort_update = types.ReasoningEffort.literal("low");

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('[');
    _ = try (Cursor{}).write(&out.writer, .{ .turn_committed = turn });
    try out.writer.writeByte(']');
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "[{\"v\":8,"));
    var folded = try foldFrom(alloc, out.written(), .{});
    defer folded.deinit(alloc);

    const checkpoint = try checkpoint_codec.encode(alloc, &.{turn}, .{}, .{});
    defer alloc.free(checkpoint);
    try std.testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, checkpoint[4..6], .little));
    var decoded = try checkpoint_codec.decode(alloc, checkpoint);
    defer decoded.deinit(alloc);

    for ([_]types.HistoryTurn{ folded.history[0], decoded.history[0] }) |read| {
        const execution = read.assistant.execution;
        try std.testing.expectEqualStrings("low", execution.turn_effort.?.label());
        try std.testing.expectEqualStrings("low", execution.effort_update.?.label());
        try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
        try std.testing.expectEqualStrings("contents", execution.tool_steps[0].tool_results[0].output);
    }
}

test "one fold names every image the host did not stage" {
    const alloc = std.testing.allocator;
    const first_png = "\x89PNG\r\n\x1a\nfirst-missing";
    const second_png = "\x89PNG\r\n\x1a\nsecond-missing";
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, session_codec.imageNameOf(first_png));
    try stored.add(alloc, session_codec.imageNameOf(second_png));

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('[');
    var cursor: Cursor = .{};
    const first = try testImageTurn(alloc, first_png);
    defer types.freeHistoryTurn(alloc, first);
    cursor = try cursor.writeNamingImages(&out.writer, .{ .turn_committed = first }, &stored);
    try out.writer.writeByte(',');
    var progress = try testProgress(alloc, "");
    defer progress.deinit(alloc);
    types.freeUserTurn(alloc, progress.user);
    progress.user = try testImageUser(alloc, second_png);
    _ = try cursor.writeNamingImages(&out.writer, .{ .turn_progress = .{ .checkpoint = progress } }, &stored);
    try out.writer.writeByte(']');

    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    var folded = try foldFrom(alloc, out.written(), .{ .images = &resolver });
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), resolver.missing.count());
    try std.testing.expect(resolver.missing.contains(session_codec.imageNameOf(first_png)));
    try std.testing.expect(resolver.missing.contains(session_codec.imageNameOf(second_png)));
}

test "a recorded tool result keeps its images, naming the stored one" {
    const alloc = std.testing.allocator;
    const stored_png = image_data.testPngHeader(1, 1);
    const inline_png = image_data.testPngHeader(2, 1);
    const name = session_codec.imageNameOf(&stored_png);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, name);
    var stored_data: [std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(stored_png.len)]u8 = undefined;
    var inline_data: [std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(inline_png.len)]u8 = undefined;
    const images = [_]types.ToolImage{
        .{ .data = @constCast(std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(&stored_data, &stored_png)), .mime_type = @constCast("image/png"), .name = name },
        .{ .data = @constCast(std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(&inline_data, &inline_png)), .mime_type = @constCast("image/png") },
    };
    var progress = try testProgress(alloc, "take two shots");
    defer progress.deinit(alloc);
    const calls = [_]types.ToolCall{.{ .id = "call-a", .name = "screenshot", .arguments_json = "{}" }};

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('[');
    var cursor: Cursor = .{};
    cursor = try cursor.writeNamingImages(&out.writer, .{ .turn_progress = .{ .checkpoint = progress } }, &stored);
    try out.writer.writeByte(',');
    cursor = try cursor.writeNamingImages(&out.writer, .{ .tool_intent = &calls }, &stored);
    try out.writer.writeByte(',');
    _ = try cursor.writeNamingImages(&out.writer, .{ .tool_result = .{ .id = "call-a", .name = "screenshot", .failed = false, .output = "two shots", .images = &images } }, &stored);
    try out.writer.writeByte(']');
    const bytes = out.written();
    // It names the stored image, which makes it a naming event, and holds the
    // other's bytes.
    try std.testing.expect(std.mem.find(u8, bytes, "{\"v\":3,\"seq\":3,\"turn\":1,\"type\":\"tool_result\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, images[0].data) == null);
    try std.testing.expect(std.mem.find(u8, bytes, images[1].data) != null);

    // An open that has yet to stage the stored image names it as missing.
    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    var discover: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer discover.deinit();
    var unstaged = try foldFrom(alloc, bytes, .{ .images = &discover });
    defer unstaged.deinit(alloc);
    try std.testing.expect(discover.missing.contains(name));

    // Staged, the call is answered with both images.
    try staged.add(alloc, name, try alloc.dupe(u8, &stored_png));
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    var folded = try foldFrom(alloc, bytes, .{ .images = &resolver });
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), resolver.missing.count());
    try std.testing.expectEqual(@as(usize, 1), folded.finished.len);
    try std.testing.expectEqualStrings("two shots", folded.finished[0].output);
    try std.testing.expectEqual(@as(usize, 2), folded.finished[0].images.len);
    try std.testing.expectEqualStrings(images[0].data, folded.finished[0].images[0].data);
    try std.testing.expectEqualStrings(images[1].data, folded.finished[0].images[1].data);
}

test "a yielded snapshot names its open turn's stored images" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\nyielded-turn";
    const name = session_codec.imageNameOf(png);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, name);
    var progress = try testProgress(alloc, "");
    defer progress.deinit(alloc);
    types.freeUserTurn(alloc, progress.user);
    progress.user = try testImageUser(alloc, png);

    var open_out: std.Io.Writer.Allocating = .init(alloc);
    defer open_out.deinit();
    try std.testing.expect(try writeOpenTurnNamingImages(&open_out.writer, "turn-y", progress, &stored, 0));
    try std.testing.expect(std.mem.find(u8, open_out.written(), "yielded-turn") == null);
    const snapshot = try encodeSnapshotNamingImages(alloc, 5, 2, null, open_out.written(), "");
    defer alloc.free(snapshot);
    try std.testing.expectEqual(snapshot_naming_version, snapshot[snapshot_magic.len]);
    const parsed = try parseSnapshot(snapshot);

    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    try staged.add(alloc, name, try alloc.dupe(u8, png));
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    var folded = try foldFrom(alloc, "[]", .{ .cursor = .{ .next_seq = 6, .turn = 2 }, .open_turn = parsed.open_turn, .images = &resolver });
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings(png, folded.open_turn.?.user.images[0].inline_data.?);
    try std.testing.expect(folded.yielded);
}

test "queued input and history compaction keep a yielded turn yielded" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "long task", "done");
    defer types.freeHistoryTurn(alloc, turn);
    const kept = try testTurn(alloc, "earlier", "ok");
    defer types.freeHistoryTurn(alloc, kept);
    const steer: Input = .{ .id = "in-1", .text = "note", .kind = .steer };
    const follow_up: Input = .{ .id = "in-2", .text = "next", .kind = .follow_up };
    const calls = [_]types.ToolCall{.{ .id = "call-1", .name = "lookup", .arguments_json = "{}" }};

    const stays_yielded = [_][]const Event{
        &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .turn_yielded, .{ .input_accepted = steer } },
        &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .turn_yielded, .{ .input_accepted = follow_up } },
        &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .turn_yielded, .{ .input_accepted = steer }, .{ .input_withdrawn = "in-1" } },
        &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .turn_yielded, .{ .history_replaced = &.{kept} } },
    };
    for (stays_yielded) |events| {
        const bytes = try testJournal(alloc, events);
        defer alloc.free(bytes);
        var folded = try foldFrom(alloc, bytes, .{});
        defer folded.deinit(alloc);
        try std.testing.expect(folded.yielded);
    }

    // A yielded snapshot stays yielded across the same non-advancing events.
    var open_out: std.Io.Writer.Allocating = .init(alloc);
    defer open_out.deinit();
    try writeOpenTurn(&open_out.writer, "turn-y", progress, 0);
    const base: Base = .{ .cursor = .{ .next_seq = 4, .turn = 2 }, .open_turn = open_out.written() };
    var tail: std.Io.Writer.Allocating = .init(alloc);
    defer tail.deinit();
    var cursor = base.cursor;
    try tail.writer.writeByte('[');
    cursor = try cursor.write(&tail.writer, .{ .input_accepted = steer });
    try tail.writer.writeByte(',');
    cursor = try cursor.write(&tail.writer, .{ .input_withdrawn = "in-1" });
    try tail.writer.writeByte(',');
    _ = try cursor.write(&tail.writer, .{ .history_replaced = &.{kept} });
    try tail.writer.writeByte(']');
    var from_snap = try foldFrom(alloc, tail.written(), base);
    defer from_snap.deinit(alloc);
    try std.testing.expect(from_snap.yielded);

    const clears_yielded = [_]Event{
        .{ .turn_resumed = 0 },
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_committed = turn },
        .turn_progress_cleared,
        .{ .tool_intent = &calls },
        .turn_cancelling,
    };
    for (clears_yielded) |after| {
        const bytes = try testJournal(alloc, &.{
            .{ .turn_progress = .{ .checkpoint = progress } },
            .turn_yielded,
            after,
        });
        defer alloc.free(bytes);
        var folded = try foldFrom(alloc, bytes, .{});
        defer folded.deinit(alloc);
        try std.testing.expect(!folded.yielded);
    }
}

test "a later progress clears earlier tool intents even after compaction" {
    const alloc = std.testing.allocator;
    var empty = try testProgress(alloc, "compact me");
    defer empty.deinit(alloc);
    var with_step = try testProgress(alloc, "compact me");
    defer with_step.deinit(alloc);
    const calls = [_]types.ToolCall{.{ .id = "call-1", .name = "lookup", .arguments_json = "{}" }};
    const next_calls = [_]types.ToolCall{.{ .id = "call-2", .name = "lookup", .arguments_json = "{}" }};
    const step_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("lookup"),
        .status = .success,
        .output = @constCast("ok"),
        .output_bytes = 2,
        .stored_output_bytes = 2,
    }};
    const steps = [_]types.ToolExecutionStep{.{
        .tool_calls = try types.dupeToolCallSlice(alloc, &calls),
        .tool_results = try types.dupePersistedToolResults(alloc, &step_results),
    }};
    with_step.execution.tool_steps = try alloc.dupe(types.ToolExecutionStep, &steps);
    const summary: types.HistoryTurn = .{ .compacted_summary = .{
        .summary = @constCast("sum"),
        .removed_turn_count = 0,
        .compaction_count = 1,
    } };
    const recorded: ToolResult = .{ .id = "call-1", .name = "lookup", .failed = false, .output = "ok" };

    // Full compaction path: prior progress had the step, history_replaced and
    // a full turn_progress with empty tool_steps follow.
    const compacted = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = empty } },
        .{ .tool_intent = &calls },
        .{ .tool_result = recorded },
        .{ .turn_progress = .{ .checkpoint = with_step, .delta = .{ .base_seq = 1, .from = .{} } } },
        .{ .history_replaced = &.{summary} },
        .{ .turn_progress = .{ .checkpoint = empty } },
    });
    defer alloc.free(compacted);
    var folded = try foldFrom(alloc, compacted, .{});
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), folded.running_calls.len);
    try std.testing.expectEqual(@as(usize, 0), folded.finished.len);

    // Same sequence after superseded progress and tool_result payloads are nulled.
    const null_result = try std.mem.replaceOwned(u8, alloc, compacted, "\"data\":{\"id\":\"call-1\",\"name\":\"lookup\",\"status\":\"success\",\"output\":\"ok\"}", "\"data\":null");
    defer alloc.free(null_result);
    var stripped = try foldFrom(alloc, null_result, .{});
    defer stripped.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), stripped.running_calls.len);
    try std.testing.expectEqual(@as(usize, 0), stripped.finished.len);

    // Direct full progress and delta progress with empty tool_steps behave identically.
    const direct_full = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = empty } },
        .{ .tool_intent = &calls },
        .{ .tool_result = recorded },
        .{ .turn_progress = .{ .checkpoint = empty } },
    });
    defer alloc.free(direct_full);
    var folded_full = try foldFrom(alloc, direct_full, .{});
    defer folded_full.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), folded_full.running_calls.len);
    try std.testing.expectEqual(@as(usize, 0), folded_full.finished.len);

    const direct_delta = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = empty } },
        .{ .tool_intent = &calls },
        .{ .turn_progress = .{ .checkpoint = empty, .delta = .{ .base_seq = 1, .from = .{} } } },
    });
    defer alloc.free(direct_delta);
    var folded_delta = try foldFrom(alloc, direct_delta, .{});
    defer folded_delta.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), folded_delta.running_calls.len);

    // A reused call id announced after compaction does not inherit the stale result.
    const reused = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = empty } },
        .{ .tool_intent = &calls },
        .{ .tool_result = recorded },
        .{ .turn_progress = .{ .checkpoint = empty } },
        .{ .tool_intent = &calls },
    });
    defer alloc.free(reused);
    var folded_reused = try foldFrom(alloc, reused, .{});
    defer folded_reused.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), folded_reused.running_calls.len);
    try std.testing.expectEqualStrings("call-1", folded_reused.running_calls[0].id);
    try std.testing.expectEqual(@as(usize, 0), folded_reused.finished.len);

    // An in-flight tool_intent with no later progress (including after input or resume) stays running.
    const in_flight = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = empty } },
        .{ .tool_intent = &calls },
        .{ .input_accepted = .{ .id = "s1", .text = "wait" } },
        .{ .turn_resumed = 1 },
    });
    defer alloc.free(in_flight);
    var folded_running = try foldFrom(alloc, in_flight, .{});
    defer folded_running.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), folded_running.running_calls.len);
    try std.testing.expectEqualStrings("call-1", folded_running.running_calls[0].id);
    try std.testing.expectEqual(@as(usize, 0), folded_running.finished.len);

    // A new intent after compaction is kept without resurrecting the compacted one.
    const after_compact = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = empty } },
        .{ .tool_intent = &calls },
        .{ .turn_progress = .{ .checkpoint = empty } },
        .{ .tool_intent = &next_calls },
    });
    defer alloc.free(after_compact);
    var folded_next = try foldFrom(alloc, after_compact, .{});
    defer folded_next.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), folded_next.running_calls.len);
    try std.testing.expectEqualStrings("call-2", folded_next.running_calls[0].id);
}

test "random event sequences preserve yielded across non-advancing events" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "task");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "task", "done");
    defer types.freeHistoryTurn(alloc, turn);
    const kept = try testTurn(alloc, "old", "ok");
    defer types.freeHistoryTurn(alloc, kept);
    var prng = std.Random.DefaultPrng.init(0x5eed_1234);
    const rng = prng.random();
    var id_buf: [32][16]u8 = undefined;

    for (0..200) |_| {
        const len = rng.intRangeAtMost(usize, 1, 32);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var cursor: Cursor = .{};
        try out.writer.writeByte('[');
        var open = false;
        var expected_yielded = false;
        var next_input: usize = 0;
        var active_inputs: [32][]const u8 = undefined;
        var active_len: usize = 0;
        for (0..len) |step| {
            if (step > 0) try out.writer.writeByte(',');
            const choice = rng.uintLessThan(u8, 8);
            const event: Event = switch (choice) {
                0 => blk: {
                    open = true;
                    expected_yielded = false;
                    break :blk .{ .turn_progress = .{ .checkpoint = progress } };
                },
                1 => blk: {
                    if (!open) {
                        open = true;
                        expected_yielded = false;
                        break :blk .{ .turn_progress = .{ .checkpoint = progress } };
                    }
                    expected_yielded = true;
                    break :blk .turn_yielded;
                },
                2 => blk: {
                    const id = std.mem.print(&id_buf[next_input], "in-{d}", .{next_input}) catch unreachable;
                    next_input += 1;
                    active_inputs[active_len] = id;
                    active_len += 1;
                    break :blk .{ .input_accepted = .{ .id = id, .text = "msg", .kind = if (rng.boolean()) .steer else .follow_up } };
                },
                3 => blk: {
                    if (active_len == 0) {
                        open = true;
                        expected_yielded = false;
                        break :blk .{ .turn_progress = .{ .checkpoint = progress } };
                    }
                    const pick = rng.uintLessThan(usize, active_len);
                    const id = active_inputs[pick];
                    active_inputs[pick] = active_inputs[active_len - 1];
                    active_len -= 1;
                    break :blk .{ .input_withdrawn = id };
                },
                4 => .{ .history_replaced = &.{kept} },
                5 => blk: {
                    if (!open) {
                        open = true;
                        expected_yielded = false;
                        break :blk .{ .turn_progress = .{ .checkpoint = progress } };
                    }
                    expected_yielded = false;
                    break :blk .{ .turn_resumed = rng.intRangeAtMost(u8, 0, 2) };
                },
                6 => blk: {
                    if (!open) {
                        open = true;
                        expected_yielded = false;
                        break :blk .{ .turn_progress = .{ .checkpoint = progress } };
                    }
                    expected_yielded = false;
                    break :blk .turn_cancelling;
                },
                else => blk: {
                    open = false;
                    expected_yielded = false;
                    // Ending a turn drops pending steers, so stop withdrawing prior ids.
                    active_len = 0;
                    break :blk if (rng.boolean()) .{ .turn_committed = turn } else .turn_progress_cleared;
                },
            };
            cursor = try cursor.write(&out.writer, event);
        }
        try out.writer.writeByte(']');
        var folded = try foldFrom(alloc, out.written(), .{});
        defer folded.deinit(alloc);
        try std.testing.expectEqual(expected_yielded, folded.yielded);
    }
}
