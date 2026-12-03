//! A libfx session's checkpoint, restore and snapshot: `_sh.fx/session/checkpoint`,
//! `_sh.fx/session/restore` and `_sh.fx/journal/snapshot`. The ACP server parses
//! the request, finds the session, and writes the answer; these read and change
//! only what `JournalSession` hands them.
const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");
const libfx_journal = @import("libfx_journal.zig");
const agent_runtime = @import("../../libfx/lib.zig").agent_runtime;
const agent_checkpoint = @import("../../libfx/lib.zig").agent_checkpoint;
const host_attachments = @import("../../libfx/lib.zig").host_attachments;
const journal_events = @import("../../libfx/lib.zig").journal;
const session_codec = @import("../../libfx/lib.zig").session_codec;
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const io_mod = @import("../../libfx/lib.zig").io_mod;

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;

/// What the journal methods read and change of one ACP session, filled by the
/// server. The pointers are the session's own; `write_mutex` is the session's
/// write lock, which every progress of its journal takes.
pub const JournalSession = struct {
    agent: *agent_runtime.Agent,
    journal: *?libfx_journal.Journal,
    write_mutex: *std.Io.Mutex,
    /// The host's attachment store, or null when the host keeps none.
    attachments: ?host_attachments.Store,
};

/// A journal method's answer: the response's result, owned by the allocator
/// the method was given, or the error to answer with.
pub const Answer = union(enum) {
    result: []u8,
    failed: jsonrpc.RpcError,

    pub fn deinit(self: Answer, alloc: Allocator) void {
        switch (self) {
            .result => |body| alloc.free(body),
            .failed => {},
        }
    }
};

fn answerWith(alloc: Allocator, body: []const u8) Allocator.Error!Answer {
    return .{ .result = try alloc.dupe(u8, body) };
}

/// The host's `checkpointMeta` in libfx `params`, borrowed from them: what a
/// checkpoint records about the agent that saves it. Params without one
/// record none; null when it is malformed.
fn checkpointMetaParam(params: std.json.Value) ?agent_checkpoint.Meta {
    const value = params.object.get("checkpointMeta") orelse return .{};
    return agent_checkpoint.metaFromJson(value) catch null;
}

const invalid_checkpoint_meta: jsonrpc.RpcError = .{
    .code = ErrorCode.invalid_params,
    .message = "Invalid checkpoint meta",
};

/// `_sh.fx/session/checkpoint`: saves the state of a session that has no
/// running turn as the bytes of one binary attachment, which the host stores.
pub fn checkpoint(alloc: Allocator, session: JournalSession, params: std.json.Value) !Answer {
    const unavailable: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_request,
        .message = "Checkpoint is unavailable",
    };
    const meta = checkpointMetaParam(params) orelse return .{ .failed = invalid_checkpoint_meta };
    const store = session.attachments orelse return .{ .failed = unavailable };
    const bytes = session.agent.checkpoint(alloc, meta) catch
        return .{ .failed = unavailable };
    defer alloc.free(bytes);
    // The checkpoint leaves as raw bytes beside the response frame.
    const attachment = store.put(bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AttachmentStoreFull => return .{ .failed = unavailable },
    };
    return .{ .result = try alloc.print("{{\"checkpointAttachment\":{d}}}", .{attachment}) };
}

/// `_sh.fx/session/restore`: loads a session's state from a checkpoint
/// attachment into the session that `_sh.fx/session/new` created.
pub fn restore(alloc: Allocator, session: JournalSession, params: std.json.Value) !Answer {
    const reference = params.object.get("checkpointAttachment") orelse
        return .{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = "Missing checkpoint",
        } };
    const invalid: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid checkpoint",
    };
    const attachment = host_attachments.idFromJson(reference) orelse
        return .{ .failed = invalid };
    const store = session.attachments orelse return .{ .failed = invalid };
    const bytes = store.take(alloc, attachment, agent_checkpoint.max_checkpoint_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AttachmentUnavailable => return .{ .failed = invalid },
        error.AttachmentTooLarge => return .{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = "Checkpoint is too large",
        } },
    };
    defer alloc.free(bytes);
    // A journaled session's history changes only through its journal.
    if (session.journal.* != null) return .{ .failed = .{
        .code = ErrorCode.invalid_request,
        .message = "A journaled session cannot restore a checkpoint",
    } };
    const saved = session.agent.restoreCheckpoint(alloc, bytes) catch |err|
        return .{
            .failed = .{
                .code = ErrorCode.invalid_params,
                // The host reports a newer checkpoint as it reports a newer journal.
                .message = if (err == error.UnsupportedCheckpointVersion)
                    "Checkpoint was written by a newer fx"
                else
                    "Invalid or non-fresh checkpoint",
            },
        };
    defer saved.free(alloc);
    if (saved.isEmpty()) return answerWith(alloc, "null");
    // What the checkpoint recorded about the agent that saved it, for the
    // host to compare with its own.
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer response.deinit();
    try response.writer.writeAll("{\"checkpointMeta\":");
    try saved.writeJson(&response.writer);
    try response.writer.writeByte('}');
    return answerWith(alloc, response.written());
}

/// A snapshot of the session for its journal to store, when it is quiet (no
/// turn open and no follow-up waiting) or at a turn that yielded with nothing
/// waiting for it, which the snapshot then carries. `null` otherwise; the
/// host asks again after a later turn. The snapshot covers every event
/// through `atSeq`.
pub fn snapshot(alloc: Allocator, session: JournalSession, params: std.json.Value) !Answer {
    const store = session.attachments orelse return .{ .failed = .{
        .code = ErrorCode.invalid_request,
        .message = "Snapshot is unavailable",
    } };
    const meta = checkpointMetaParam(params) orelse return .{ .failed = invalid_checkpoint_meta };
    const none = "{\"snapshotAttachment\":null}";
    session.write_mutex.lockUncancelable(io_mod.getIo());
    defer session.write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal.*) |*value| value else return answerWith(alloc, none);
    const yielded = journal.yieldedQuiet();
    if (!journal.quiet() and !yielded) return answerWith(alloc, none);
    // A session past a snapshot's bounds gets none until compaction brings it
    // back within them; the host learns why. Images the host stored are
    // named, not held.
    const stored = journal.storedImages();
    const encoded = if (stored) |names|
        session.agent.checkpointNamingImages(alloc, meta, names)
    else
        session.agent.checkpoint(alloc, meta);
    const checkpoint_bytes = encoded catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CheckpointTooLarge => return snapshotSkipped(alloc, if (session.agent.history.items.len > journal_events.max_history_turns) .too_many_turns else .too_large),
        else => return snapshotSkipped(alloc, .invalid),
    };
    defer alloc.free(checkpoint_bytes);
    const at_seq = journal.cursor.next_seq - 1;
    var open_turn: std.Io.Writer.Allocating = .init(alloc);
    defer open_turn.deinit();
    var open_turn_names_images = false;
    if (yielded) {
        if (stored) |names| {
            open_turn_names_images = try journal_events.writeOpenTurnNamingImages(&open_turn.writer, journal.open_turn_id.slice(), journal.pending_resume.?, names);
        } else {
            try journal_events.writeOpenTurn(&open_turn.writer, journal.open_turn_id.slice(), journal.pending_resume.?);
            // An image the session dropped is written by name even here.
            open_turn_names_images = session_codec.checkpointNamesImages(journal.pending_resume.?, null, null);
        }
    }
    const snapshot_bytes = if (yielded and session_codec.executionUsesNotesSchema(journal.pending_resume.?.execution))
        journal_events.encodeSnapshotWithNotes(alloc, at_seq, journal.cursor.turn, journal.last_turn_id.slice(), open_turn.written(), checkpoint_bytes)
    else if (open_turn_names_images)
        journal_events.encodeSnapshotNamingImages(alloc, at_seq, journal.cursor.turn, journal.last_turn_id.slice(), open_turn.written(), checkpoint_bytes)
    else
        journal_events.encodeSnapshot(alloc, at_seq, journal.cursor.turn, journal.last_turn_id.slice(), if (yielded) open_turn.written() else null, checkpoint_bytes);
    const bytes = snapshot_bytes catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SnapshotTooLarge => return snapshotSkipped(alloc, .too_large),
    };
    defer alloc.free(bytes);
    // A snapshot travels back as one host attachment.
    if (bytes.len > journal_events.max_snapshot_bytes) return snapshotSkipped(alloc, .too_large);
    const attachment = store.put(bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AttachmentStoreFull => return answerWith(alloc, none),
    };
    if (yielded) journal.noteOpenTurnSnapshot();
    return .{ .result = try alloc.print("{{\"snapshotAttachment\":{d},\"atSeq\":{d}}}", .{ attachment, at_seq }) };
}

/// Why a session past a snapshot's bounds gets none.
const SnapshotSkip = enum { too_large, too_many_turns, invalid };

fn snapshotSkipped(alloc: Allocator, reason: SnapshotSkip) Allocator.Error!Answer {
    debug_trace.logf("session", "event=libfx_snapshot_skipped reason={s}", .{@tagName(reason)});
    return .{ .result = try alloc.print("{{\"snapshotAttachment\":null,\"skipped\":\"{s}\"}}", .{@tagName(reason)}) };
}
