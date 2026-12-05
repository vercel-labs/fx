//! A libfx session's checkpoint, restore, snapshot and journal open:
//! `_sh.fx/session/checkpoint`, `_sh.fx/session/restore`, `_sh.fx/journal/snapshot`,
//! `_sh.fx/journal/open` and `_sh.fx/journal/stage_images`. The ACP server parses
//! the request, finds the session, and writes the answer; these read and change
//! only what `JournalSession` hands them.
const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");
const libfx_journal = @import("libfx_journal.zig");
const frame_writer = @import("writer.zig");
const session_runtime = @import("../../libfx/lib.zig").session;
const agent_runtime = @import("../../libfx/lib.zig").agent_runtime;
const agent_checkpoint = @import("../../libfx/lib.zig").agent_checkpoint;
const host_attachments = @import("../../libfx/lib.zig").host_attachments;
const journal_events = @import("../../libfx/lib.zig").journal;
const session_codec = @import("../../libfx/lib.zig").session_codec;
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const io_mod = @import("../../libfx/lib.zig").io_mod;

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;
const writeJsonStr = jsonrpc.writeJsonStr;

/// What the journal methods read and change of one ACP session, filled by the
/// server. The pointers are the session's own; `write_mutex` is the session's
/// write lock, which every progress of its journal takes.
pub const JournalSession = struct {
    agent: *agent_runtime.Agent,
    /// The runtime that holds `agent`, which an open rebuilds.
    runtime: *session_runtime.SessionRuntime,
    journal: *?libfx_journal.Journal,
    write_mutex: *std.Io.Mutex,
    /// The host's attachment store, or null when the host keeps none.
    attachments: ?host_attachments.Store,
    /// The images the host staged for the next open, owned by the session's allocator.
    staged_images: *session_codec.StagedImages,
    /// What the last open that missed images needs staged (`StagingLimits`).
    staging_needed: *StagedTotals,
    staging_limits: StagingLimits,
};

pub const StagedTotals = struct { images: usize = 0, bytes: usize = 0 };

/// The most images, and image bytes, a host may stage for one open, and the
/// largest one image. An open that needs more may stage what it reported
/// missing (`JournalSession.staging_needed`). The server fills them from its
/// image rules.
pub const StagingLimits = struct {
    max_images: usize,
    max_bytes: usize,
    max_image_bytes: usize,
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

/// `_sh.fx/journal/open`: opens a new libfx session's journal from the events
/// its host stored, passed as one JSON array attachment. No attachment is an
/// empty journal. `session_alloc` owns what the session keeps, and the journal
/// writes its events with `writer`.
pub fn openJournal(
    alloc: Allocator,
    session_alloc: Allocator,
    writer: *frame_writer.Writer,
    session: JournalSession,
    params: std.json.Value,
) !Answer {
    const invalid: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid journal",
    };
    const too_large: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Journal is too large",
    };
    var events: ?[]u8 = null;
    defer if (events) |bytes| alloc.free(bytes);
    if (params.object.get("journalAttachment")) |reference| {
        const attachment = host_attachments.idFromJson(reference) orelse
            return .{ .failed = invalid };
        const store = session.attachments orelse return .{ .failed = invalid };
        events = store.take(alloc, attachment, libfx_journal.max_load_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AttachmentUnavailable => return .{ .failed = invalid },
            error.AttachmentTooLarge => return .{ .failed = too_large },
        };
    }

    var snapshot_bytes: ?[]u8 = null;
    defer if (snapshot_bytes) |bytes| alloc.free(bytes);
    if (params.object.get("snapshotAttachment")) |reference| {
        const attachment = host_attachments.idFromJson(reference) orelse
            return .{ .failed = invalid };
        const store = session.attachments orelse return .{ .failed = invalid };
        snapshot_bytes = store.take(alloc, attachment, journal_events.max_snapshot_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AttachmentUnavailable => return .{ .failed = invalid },
            error.AttachmentTooLarge => return .{ .failed = too_large },
        };
    }

    session.write_mutex.lockUncancelable(io_mod.getIo());
    defer session.write_mutex.unlock(io_mod.getIo());
    if (session.journal.* != null) return .{ .failed = .{
        .code = ErrorCode.invalid_request,
        .message = "Journal is already open",
    } };
    // A host that stores every input before handing it in, as libfx's
    // session executor does, needs no wait before a request carries one.
    const inputs_durable = if (params.object.get("inputsDurable")) |value| switch (value) {
        .bool => |durable| durable,
        else => return .{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid journal params",
        } },
    } else false;
    // A host that runs the inputs a turn ends with unplaced, as the durable layer does, gets them
    // withdrawn at the turn's end to run next. Otherwise the turn keeps them for its next turn.
    const host_runs_withdrawn = if (params.object.get("hostRunsWithdrawnInputs")) |value| switch (value) {
        .bool => |runs| runs,
        else => return .{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid journal params",
        } },
    } else false;
    // A host with an image store stores each prompt image before it sends
    // it, so the journal names stored images instead of holding their bytes.
    const image_store = if (params.object.get("imageStore")) |value| switch (value) {
        .bool => |enabled| enabled,
        else => return .{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid journal params",
        } },
    } else false;
    const window = imageWindowParam(params.object.get("imageWindow")) orelse return .{ .failed = .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid journal params",
    } };
    var images: session_codec.ImageResolver = .{ .alloc = alloc, .staged = session.staged_images };
    defer images.deinit();
    const journal, const opened = libfx_journal.open(
        alloc,
        session_alloc,
        writer,
        session.runtime,
        events orelse "[]",
        snapshot_bytes,
        inputs_durable,
        host_runs_withdrawn,
        &images,
        image_store,
        window,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The host stages them from its store, then opens again.
        error.ImagesMissing => {
            var needed: StagedTotals = .{ .images = session.staged_images.images.count(), .bytes = session.staged_images.bytes };
            for (images.missing.values()) |size| {
                needed.images +|= 1;
                needed.bytes +|= size;
            }
            session.staging_needed.* = needed;
            return imagesNeeded(alloc, images.missing.keys());
        },
        error.AgentNotFresh => return .{ .failed = .{
            .code = ErrorCode.invalid_request,
            .message = "A journal opens only on a new session",
        } },
        error.UnsupportedJournalVersion => return .{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = "Journal was written by a newer fx",
        } },
        error.OutOfOrderJournalEvent => return .{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = "Journal events are out of order",
        } },
        error.JournalTooLarge => return .{ .failed = too_large },
        error.JournalTooManyTurns => return .{ .failed = .{
            .code = ErrorCode.invalid_params,
            .message = std.fmt.comptimePrint("Journal holds more than {d} turns", .{journal_events.max_history_turns}),
        } },
        error.InvalidJournal => return .{ .failed = invalid },
    };
    defer opened.checkpoint_meta.free(alloc);
    session.journal.* = journal;
    // The history holds its own copies of every staged image it named.
    session.staged_images.clear(session_alloc);
    session.staging_needed.* = .{};
    // The host runs the follow-ups the journal held, after any resume.
    const follow_ups = session.journal.*.?.takeFollowUps();
    defer journal_events.freePendingInputs(session_alloc, follow_ups);
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer response.deinit();
    try response.writer.print("{{\"turns\":{d},\"resumable\":{s}", .{
        opened.turns,
        if (opened.resumable) "true" else "false",
    });
    // The open turn stopped at the host's time, not in a crash.
    if (opened.yielded) try response.writer.writeAll(",\"yielded\":true");
    if (!opened.checkpoint_meta.isEmpty()) {
        try response.writer.writeAll(",\"checkpointMeta\":");
        try opened.checkpoint_meta.writeJson(&response.writer);
    }
    // The host's ids for the open turn and the last one, so a retried prompt
    // can continue or skip its turn instead of running it twice.
    if (opened.open_turn_id.slice()) |id| {
        try response.writer.writeAll(",\"openTurnId\":");
        try writeJsonStr(id, &response.writer);
    }
    if (opened.last_turn_id.slice()) |id| {
        try response.writer.writeAll(",\"lastTurnId\":");
        try writeJsonStr(id, &response.writer);
    }
    // The calls the open turn left running, which the host may have the
    // resume run again instead of leaving them to the model.
    const running = session.journal.*.?.ambiguousCalls();
    if (running.len > 0) {
        try response.writer.writeAll(",\"runningCalls\":[");
        for (running, 0..) |call, index| {
            if (index > 0) try response.writer.writeByte(',');
            try response.writer.writeAll("{\"id\":");
            try writeJsonStr(call.id, &response.writer);
            try response.writer.writeAll(",\"name\":");
            try writeJsonStr(call.name, &response.writer);
            try response.writer.writeAll(",\"arguments\":");
            try writeJsonStr(call.arguments_json, &response.writer);
            try response.writer.writeByte('}');
        }
        try response.writer.writeByte(']');
    }
    try response.writer.writeAll(",\"followUps\":[");
    for (follow_ups, 0..) |follow_up, index| {
        if (index > 0) try response.writer.writeByte(',');
        try response.writer.writeAll("{\"id\":");
        try writeJsonStr(follow_up.id, &response.writer);
        try response.writer.writeAll(",\"text\":");
        try writeJsonStr(follow_up.text, &response.writer);
        try response.writer.writeByte('}');
    }
    try response.writer.writeAll("]}");
    return answerWith(alloc, response.written());
}

/// The answer to an open whose saved history names images the host has not
/// staged: every such name, so one round of staging serves the next open.
fn imagesNeeded(alloc: Allocator, names: []const session_codec.ImageName) !Answer {
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer response.deinit();
    try response.writer.writeAll("{\"imagesNeeded\":[");
    for (names, 0..) |name, index| {
        if (index > 0) try response.writer.writeByte(',');
        try response.writer.print("\"{s}\"", .{&name});
    }
    try response.writer.writeAll("]}");
    return answerWith(alloc, response.written());
}

/// The image window an open asks for, `{images, bytes}`, each at most the
/// default: a host may keep fewer images, never more than an open stages.
/// Null when the value is not one.
fn imageWindowParam(value: ?std.json.Value) ?session_codec.ImageWindow {
    const defaults: session_codec.ImageWindow = .{};
    const object = switch (value orelse return defaults) {
        .object => |object| object,
        else => return null,
    };
    var window = defaults;
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const limit = switch (entry.value_ptr.*) {
            .integer => |integer| std.math.cast(usize, integer) orelse return null,
            else => return null,
        };
        if (limit == 0) return null;
        if (std.mem.eql(u8, entry.key_ptr.*, "images")) {
            window.max_images = @min(limit, defaults.max_images);
        } else if (std.mem.eql(u8, entry.key_ptr.*, "bytes")) {
            window.max_bytes = @min(limit, defaults.max_bytes);
        } else return null;
    }
    return window;
}

/// `_sh.fx/journal/stage_images`: stages images from the host's store for the
/// journal the session opens next. `images` is `[{name, attachment}]`; each
/// attachment holds the bytes whose SHA-256 is the name. `session_alloc`
/// owns the staged bytes.
pub fn stageImages(alloc: Allocator, session_alloc: Allocator, session: JournalSession, params: std.json.Value) !Answer {
    const invalid: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid journal images",
    };
    const too_large: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Journal images are too large",
    };
    const limits = session.staging_limits;
    const store = session.attachments orelse return .{ .failed = invalid };
    const list = params.object.get("images") orelse return .{ .failed = invalid };
    if (list != .array or list.array.items.len == 0) return .{ .failed = invalid };

    session.write_mutex.lockUncancelable(io_mod.getIo());
    defer session.write_mutex.unlock(io_mod.getIo());
    if (session.journal.* != null) return .{ .failed = .{
        .code = ErrorCode.invalid_request,
        .message = "Journal is already open",
    } };
    for (list.array.items) |item| {
        if (item != .object) return .{ .failed = invalid };
        const name_value = item.object.get("name") orelse return .{ .failed = invalid };
        if (name_value != .string) return .{ .failed = invalid };
        const name = session_codec.imageName(name_value.string) orelse return .{ .failed = invalid };
        const reference = item.object.get("attachment") orelse return .{ .failed = invalid };
        const attachment = host_attachments.idFromJson(reference) orelse return .{ .failed = invalid };
        if (session.staged_images.images.count() >= @max(limits.max_images, session.staging_needed.images)) return .{ .failed = too_large };
        const bytes = store.take(session_alloc, attachment, limits.max_image_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AttachmentUnavailable => return .{ .failed = invalid },
            error.AttachmentTooLarge => return .{ .failed = too_large },
        };
        if (bytes.len > @max(limits.max_bytes, session.staging_needed.bytes) -| session.staged_images.bytes) {
            session_alloc.free(bytes);
            return .{ .failed = too_large };
        }
        session.staged_images.add(session_alloc, name, bytes) catch |err| {
            session_alloc.free(bytes);
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.ImageNameMismatch => .{ .failed = .{
                    .code = ErrorCode.invalid_params,
                    .message = "Image does not match its name",
                } },
            };
        };
    }
    return .{ .result = try alloc.print("{{\"staged\":{d}}}", .{session.staged_images.images.count()}) };
}
