//! The running turn's copy, and the replay a joined client gets of it: what each update
//! of the turn sent, the notice when the copy dropped part of the turn, and the progress.
//! A joiner is named by a `Joiner` value, not by a connection's record, so this file never
//! sees `Member` or `Host`. `server.zig` builds the value and keeps the copy's write side.

const std = @import("std");
const jsonrpc = @import("../protocol/jsonrpc.zig");
const acp_types = @import("../protocol/acp/types.zig");
const connection = @import("../protocol/libfx/connection.zig");
const frame_writer = @import("../protocol/libfx/writer.zig");
const fx_messages = @import("../protocol/libfx/fx_messages.zig");
const turn_sink = @import("../protocol/libfx/sink.zig");
const sh_fx = @import("../protocol/fx/sh_fx.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");

const Allocator = std.mem.Allocator;
const ConnectionId = connection.ConnectionId;
const Need = turn_sink.Need;
const UserChunk = turn_sink.UserChunk;
const follow_supported = connection.follow_supported;

/// What the copy's replay reads of a joined client: where its frames go, and what it listed.
/// `Member.joiner` builds it from a connection's record.
pub const Joiner = struct {
    connection_id: ConnectionId,
    writer: *frame_writer.Writer,
    extensions: sh_fx.Set,
    client_notices: bool,
    client_compaction: bool,

    pub fn sendsSteerInput(self: Joiner) bool {
        return sendsSteerInputFor(self.extensions);
    }
};

/// Whether steering updates carry `sh.fx/steerInput`: `fx acp`'s clients list
/// `sh.fx/promptDelivery`, and a libfx host lists `sh.fx/hostSteering`.
pub fn sendsSteerInputFor(extensions: sh_fx.Set) bool {
    return extensions.contains(.prompt_delivery) or extensions.contains(.host_steering);
}

/// What a connection that joins a running turn is told when the copy dropped
/// part of the turn's output (`RunningCopy.dropped`). The copy keeps the turn's
/// start, so the part after the limit, up to the join, is what is not shown.
const partial_copy_notice = "fx kept only the start of this turn's output, so part of it isn't shown.";

/// What a client that joins a running turn needs to see of it: each update the
/// turn has sent, in order, with the params each kind of client takes. It is
/// freed when the save that commits the turn to the log runs, and again when the
/// turn ends. A joining client reads the log and this copy under
/// `session_write_mutex`, so it never sees the turn in both.
pub const RunningCopy = struct {
    /// Past this many bytes the copy stops: a joiner is told that the earlier
    /// output is not shown, and no later update of the turn is kept.
    pub const limit_bytes: usize = 16 << 20;

    pub const Entry = struct {
        /// A static method name: `session/update` or an `sh.fx` method.
        method: []const u8,
        need: Need,
        /// The params a member takes when `need` covers it.
        with: []u8,
        /// The params the other members take; null when they take nothing.
        without: ?[]u8,
        /// A user chunk kept as its inputs, in place of `with` and `without`. Replay builds the
        /// version each joiner's client takes. Null for every other entry.
        chunk: ?UserChunk = null,
    };

    /// Why the copy is freed. The save that commits the turn frees it, since the
    /// log then holds every update the turn sent; the turn's end frees the rest.
    pub const Reason = enum {
        /// The save committed the turn to the log.
        turn_saved,
        /// The turn ended.
        turn_ended,
        /// The session is being destroyed.
        session_released,
    };

    entries: std.ArrayList(Entry) = .empty,
    /// The bytes the entries hold.
    bytes: usize = 0,
    /// Entries that were not kept. Once one is dropped, every later entry is
    /// dropped too, so the copy is always an exact prefix of what the turn sent.
    dropped: usize = 0,
    /// The turn's latest progress params. A joiner that lists `sh.fx/turnProgress`
    /// gets them after the entries.
    progress: ?[]u8 = null,

    /// Keeps one entry with its own copies of the bytes. Past the limit, or when
    /// an allocation fails, the entry is dropped and logged.
    pub fn add(
        self: *RunningCopy,
        alloc: Allocator,
        method: []const u8,
        need: Need,
        with: []const u8,
        without: ?[]const u8,
    ) void {
        // Only a joined connection reads the copy, and one exists only where
        // `follow_supported` holds, so nothing is kept without it.
        if (comptime !follow_supported) return;
        const size = with.len + (if (without) |bytes| bytes.len else 0);
        if (self.dropped > 0 or self.bytes + size > limit_bytes) return self.drop(method, "limit");
        const kept_with = alloc.dupe(u8, with) catch return self.drop(method, "out_of_memory");
        var kept_without: ?[]u8 = null;
        if (without) |bytes| {
            kept_without = alloc.dupe(u8, bytes) catch {
                alloc.free(kept_with);
                return self.drop(method, "out_of_memory");
            };
        }
        self.entries.append(alloc, .{ .method = method, .need = need, .with = kept_with, .without = kept_without }) catch {
            alloc.free(kept_with);
            if (kept_without) |bytes| alloc.free(bytes);
            return self.drop(method, "out_of_memory");
        };
        self.bytes += size;
    }

    /// Records that an entry was not kept. Only the first drop is logged; the
    /// later ones are counted in `dropped`, which `release` logs.
    fn drop(self: *RunningCopy, method: []const u8, reason: []const u8) void {
        if (self.dropped == 0) debug_trace.logf(
            "acp",
            "event=running_copy_dropped method={s} reason={s} kept_bytes={d} later_updates=dropped",
            .{ method, reason, self.bytes },
        );
        self.dropped += 1;
    }

    /// Keeps one user chunk as its inputs, with its own copies. Past the limit, or when an allocation
    /// fails, the chunk is dropped and logged, as `add` does.
    pub fn addChunk(self: *RunningCopy, alloc: Allocator, chunk: UserChunk) void {
        // Only a joined connection replays the copy, and one exists only where `follow_supported` holds.
        if (comptime !follow_supported) return;
        const size = chunk.size();
        if (self.dropped > 0 or self.bytes + size > limit_bytes) return self.drop("session/update", "limit");
        const kept = dupeUserChunk(alloc, chunk) catch return self.drop("session/update", "out_of_memory");
        self.entries.append(alloc, .{ .method = "session/update", .need = .none, .with = &.{}, .without = null, .chunk = kept }) catch {
            freeUserChunk(alloc, kept);
            return self.drop("session/update", "out_of_memory");
        };
        self.bytes += size;
    }
    /// Keeps `params` as the turn's latest progress, in place of an earlier one.
    pub fn setProgress(self: *RunningCopy, alloc: Allocator, params: []const u8) void {
        // Only a joined connection replays the progress; see `follow_supported`.
        if (comptime !follow_supported) return;
        if (self.progress) |current| if (std.mem.eql(u8, current, params)) return;
        const kept = alloc.dupe(u8, params) catch {
            debug_trace.logf(
                "acp",
                "event=running_copy_dropped method={s} reason=out_of_memory kept_bytes={d}",
                .{ sh_fx.method.session_turn_progress, self.bytes },
            );
            return;
        };
        if (self.progress) |old| alloc.free(old);
        self.progress = kept;
    }

    /// Frees every entry and the progress. A copy that is freed unsaved logs what
    /// it held: those updates reached the owner, and no joiner can see them now.
    pub fn release(self: *RunningCopy, alloc: Allocator, reason: Reason) void {
        // Nothing is kept without `follow_supported`, so there is nothing to free.
        if (comptime !follow_supported) return;
        if (self.entries.items.len > 0 or self.dropped > 0) {
            debug_trace.logf(
                "acp",
                "event=running_copy_released reason={s} entries={d} bytes={d} dropped={d}",
                .{ @tagName(reason), self.entries.items.len, self.bytes, self.dropped },
            );
        }
        for (self.entries.items) |entry| {
            if (entry.chunk) |chunk| {
                freeUserChunk(alloc, chunk);
                continue;
            }
            alloc.free(entry.with);
            if (entry.without) |bytes| alloc.free(bytes);
        }
        self.entries.deinit(alloc);
        self.entries = .empty;
        if (self.progress) |bytes| alloc.free(bytes);
        self.progress = null;
        self.bytes = 0;
        self.dropped = 0;
    }
};

/// Copies `chunk` into memory that the running copy owns. Free it with `freeUserChunk`.
fn dupeUserChunk(alloc: Allocator, chunk: UserChunk) !UserChunk {
    var owned = UserChunk{ .sender = chunk.sender, .message_id = &.{}, .content = .{ .text = &.{} } };
    errdefer freeUserChunk(alloc, owned);
    owned.message_id = try alloc.dupe(u8, chunk.message_id);
    switch (chunk.content) {
        .text => |text| owned.content = .{ .text = try alloc.dupe(u8, text) },
        .image => |image| {
            owned.content = .{ .image = .{ .media_type = &.{}, .bytes = &.{} } };
            owned.content.image.media_type = try alloc.dupe(u8, image.media_type);
            owned.content.image.bytes = try alloc.dupe(u8, image.bytes);
        },
        .steer => |steer| {
            owned.content = .{ .steer = .{ .text = &.{}, .request_id = null, .input_id = null } };
            owned.content.steer.text = try alloc.dupe(u8, steer.text);
            owned.content.steer.request_id = if (steer.request_id) |id| try jsonrpc.dupeRequestId(alloc, id) else null;
            owned.content.steer.input_id = if (steer.input_id) |id| try alloc.dupe(u8, id) else null;
        },
    }
    return owned;
}

/// Frees a chunk that `dupeUserChunk` made.
fn freeUserChunk(alloc: Allocator, chunk: UserChunk) void {
    alloc.free(chunk.message_id);
    switch (chunk.content) {
        .text => |text| alloc.free(text),
        .image => |image| {
            alloc.free(image.media_type);
            alloc.free(image.bytes);
        },
        .steer => |steer| {
            alloc.free(steer.text);
            if (steer.request_id) |id| jsonrpc.freeRequestId(alloc, id);
            if (steer.input_id) |id| alloc.free(id);
        },
    }
}

/// Whether a prompt from `sender` is not echoed to `member`: the sender sees its own prompt in its own client.
fn takesPromptFrom(joiner: Joiner, sender: ?ConnectionId) bool {
    const id = sender orelse return true;
    return !connection.sameConnection(joiner.connection_id, id);
}

/// Whether `member` takes `chunk` at all. A steer goes to every member; a prompt is not echoed to its sender.
pub fn takesUserChunk(joiner: Joiner, chunk: UserChunk) bool {
    if (std.meta.activeTag(chunk.content) == .steer) return true;
    return takesPromptFrom(joiner, chunk.sender);
}

/// The `session/update` params of `chunk` for a member that lists `sh.fx/sessionClients` as `listed`
/// and takes `sh.fx/steerInput` as `steer_input`. `sh.fx/client` names the sender when `listed`.
/// The caller frees the bytes.
pub fn userChunkParams(alloc: Allocator, session_id: []const u8, chunk: UserChunk, listed: bool, steer_input: bool) ![]u8 {
    const client: ?u64 = if (listed) if (chunk.sender) |sender| connection.clientNumber(sender) else null else null;
    var update: std.Io.Writer.Allocating = .init(alloc);
    defer update.deinit();
    switch (chunk.content) {
        .text => |text| try acp_types.writeUserMessageChunkFrom(&update.writer, chunk.message_id, text, client),
        .image => |image| try acp_types.writeUserImageChunkFrom(&update.writer, chunk.message_id, image.media_type, image.bytes, client),
        .steer => |steer| try acp_types.writeSteeringUserMessageChunk(&update.writer, chunk.message_id, steer.text, steer.request_id, steer.input_id, steer_input, client),
    }
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    try acp_types.writeSessionUpdate(&params.writer, session_id, update.writer.buffered());
    return params.toOwnedSlice();
}

/// Whether `member` takes the `with` params of an entry that needs `need`.
pub fn memberTakes(joiner: Joiner, need: Need) bool {
    return switch (need) {
        .none => true,
        .extension => |extension| joiner.extensions.contains(extension),
        .notices => joiner.client_notices,
        .compaction => joiner.client_compaction,
        .prompt_chunk => |chunk| joiner.extensions.contains(.session_clients) == chunk.listed and takesPromptFrom(joiner, chunk.sender),
        .steer_chunk => |chunk| joiner.extensions.contains(.session_clients) == chunk.listed and
            joiner.sendsSteerInput() == chunk.steer_input,
        .context_text => |text| !joiner.client_notices and joiner.extensions.contains(.context_notice) == text.listed,
        .except_sender => |sender| !connection.sameConnection(joiner.connection_id, sender),
    };
}

/// Replays the running turn's copy to `member`, a connection that joins the
/// session: each kept update in the version `member` takes, then the latest
/// progress when `member` lists `sh.fx/turnProgress`, then one notice when the
/// copy dropped updates. The caller holds the session's `session_write_mutex`
/// and `audience_mutex`, so the copy is not changed while it is replayed.
pub fn replayRunningCopy(joiner: Joiner, alloc: Allocator, session_id: []const u8, copy: *const RunningCopy) !void {
    // A joined connection replays the copy, and one exists only where `follow_supported` holds.
    if (comptime !follow_supported) return;
    for (copy.entries.items) |entry| {
        if (entry.chunk) |chunk| {
            if (!takesUserChunk(joiner, chunk)) continue;
            const params = try userChunkParams(alloc, session_id, chunk, joiner.extensions.contains(.session_clients), joiner.sendsSteerInput());
            defer alloc.free(params);
            try joiner.writer.writeNotification(alloc, entry.method, params);
            continue;
        }
        const params = (if (memberTakes(joiner, entry.need)) entry.with else entry.without) orelse continue;
        try joiner.writer.writeNotification(alloc, entry.method, params);
    }
    if (joiner.extensions.contains(.turn_progress)) {
        if (copy.progress) |params| try joiner.writer.writeNotification(alloc, sh_fx.method.session_turn_progress, params);
    }
    if (copy.dropped > 0) try writePartialCopyNotice(joiner, alloc, session_id);
}

/// Writes the partial-copy notice to `member`: an ACP notice when its client
/// shows them, otherwise an agent message.
fn writePartialCopyNotice(joiner: Joiner, alloc: Allocator, session_id: []const u8) !void {
    var update: std.Io.Writer.Allocating = .init(alloc);
    defer update.deinit();
    if (joiner.client_notices) {
        try acp_types.writeNotice(&update.writer, "info", partial_copy_notice);
    } else {
        var message_id_storage: acp_types.MessageIdBuffer = undefined;
        const message_id = fx_messages.generateMessageId(&message_id_storage);
        try acp_types.writeAgentMessageChunk(&update.writer, message_id, partial_copy_notice);
    }
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    try acp_types.writeSessionUpdate(&params.writer, session_id, update.writer.buffered());
    try joiner.writer.writeNotification(alloc, "session/update", params.writer.buffered());
}
