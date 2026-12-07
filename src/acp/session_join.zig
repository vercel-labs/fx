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
const debug_trace = @import("shared").debug_trace;
const session_info = @import("../protocol/libfx/session_info.zig");
const host_target = @import("shared").target;
const types = @import("shared").types;
const model_provider = @import("../libfx/model/model.zig").model_provider;
const configured_provider = @import("../libfx/model/model.zig").configured_provider;
const model_capabilities = @import("../libfx/model/model.zig").model_capabilities;
const model_catalog = @import("../core/gateway/model_catalog.zig");
const mode_registry = @import("../libfx/modes/modes.zig").mode_registry;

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
    /// The record that a join's ops act on, set only on a joiner the join made. Not read by the replay.
    handle: ?*anyopaque = null,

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
    /// What a leader-socket connection's queue (`frame_writer.Outbox`), and a joiner's outbox
    /// while its join replays, may hold. A member past it is dropped and its connection ends. The
    /// leader takes at most 16 connections, so the worst case is 16 x (4 + 4) MiB, the same order
    /// as one copy at its limit; a client 4 MiB behind a live turn's previews and deltas has
    /// stopped keeping up (s14a3 part 4).
    pub const outbox_limit_bytes: usize = 4 << 20;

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
        self.freeAll(alloc);
    }

    /// Copies every entry, the progress, and the drop count into `out`, which is empty. A join
    /// copies the copy in its first audience hold and replays it after (s14a3 part 4); the
    /// caller frees `out` with `deinit`. Bounded by `limit_bytes`.
    pub fn cloneInto(self: *const RunningCopy, alloc: Allocator, out: *RunningCopy) !void {
        errdefer out.deinit(alloc);
        try out.entries.ensureTotalCapacity(alloc, self.entries.items.len);
        for (self.entries.items) |entry| {
            if (entry.chunk) |chunk| {
                out.entries.appendAssumeCapacity(.{ .method = entry.method, .need = entry.need, .with = &.{}, .without = null, .chunk = try dupeUserChunk(alloc, chunk) });
                continue;
            }
            const with = try alloc.dupe(u8, entry.with);
            errdefer alloc.free(with);
            const without = if (entry.without) |bytes| try alloc.dupe(u8, bytes) else null;
            out.entries.appendAssumeCapacity(.{ .method = entry.method, .need = entry.need, .with = with, .without = without });
        }
        if (self.progress) |bytes| out.progress = try alloc.dupe(u8, bytes);
        out.bytes = self.bytes;
        out.dropped = self.dropped;
    }

    /// Frees a copy that `cloneInto` made. It traces nothing: the turn's own copy still holds it.
    pub fn deinit(self: *RunningCopy, alloc: Allocator) void {
        self.freeAll(alloc);
    }

    fn freeAll(self: *RunningCopy, alloc: Allocator) void {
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
        .context_text => |text| !joiner.client_notices and joiner.extensions.contains(.context_notice) == text.listed and
            joiner.extensions.contains(.fx_text) == text.fx_text,
        .fx_text_notice => |text| joiner.client_notices == text.notices and joiner.extensions.contains(.fx_text) == text.listed,
        .tool_card => |card| joiner.extensions.contains(.tool_call) == card.tool_call and
            (joiner.extensions.contains(.tool_call) and joiner.extensions.contains(.tool_presentation)) == card.presentation,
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

/// How a load or resume asks: a load replays the session's history, a resume does not.
pub const RestoreKind = enum {
    load,
    reconnect,

    pub fn replaysHistory(self: RestoreKind) bool {
        return self == .load;
    }
};

pub fn closingSessionRefused(session_id: []const u8) jsonrpc.RpcError {
    return jsonrpc.sessionNotFound("Session is closing; load it again", session_id);
}

/// The frames a joiner is sent while its join replays (s14a3 part 4): from the first hold, which
/// lists it as pending, to the second, which moves them into its connection's queue after its
/// answer. Each host's member record holds one while it is pending, and null once it is live.
pub const PendingFrames = struct {
    /// Owns the frames: the member record's allocator, since they outlive the call that adds one.
    alloc: Allocator,
    /// Owned frames, in order.
    frames: std.ArrayList([]u8) = .empty,
    bytes: usize = 0,
    /// What it held when it refused a frame, once it has.
    refused: ?frame_writer.Outbox.Refusal = null,

    pub fn deinit(self: *PendingFrames) void {
        for (self.frames.items) |frame| self.alloc.free(frame);
        self.frames.deinit(self.alloc);
    }
};

/// Sends one notification to a member from inside an audience hold, never waiting on its client:
/// into its pending frames while its join replays, or offered to its connection's queue once it
/// is live. `error.OutboxFull` means the member is past `RunningCopy.outbox_limit_bytes`: the
/// caller drops it (`traceOutboxFull`). A writer with no queue writes at once, as fx acp's own
/// standard output does (ruling (b) of R-S14a3-outbox).
pub fn offerNotificationToMember(pending: *?PendingFrames, writer: *frame_writer.Writer, alloc: Allocator, method: []const u8, params: []const u8) !void {
    if (pending.*) |*frames| return addPending(frames, .{ .notification = .{ .method = method, .params_json = params } });
    return writer.offerNotification(alloc, method, params);
}

/// `offerNotificationToMember` for a request.
pub fn offerRequestToMember(pending: *?PendingFrames, writer: *frame_writer.Writer, alloc: Allocator, id: jsonrpc.RequestId, method: []const u8, params: []const u8) !void {
    if (pending.*) |*frames| return addPending(frames, .{ .request = .{ .id = id, .method = method, .params_json = params } });
    return writer.offerRequest(alloc, id, method, params);
}

fn addPending(frames: *PendingFrames, frame: jsonrpc.OutgoingFrame) !void {
    const alloc = frames.alloc;
    const bytes = try frame_writer.encodeFrame(alloc, frame);
    if (frames.bytes > 0 and frames.bytes + bytes.len > RunningCopy.outbox_limit_bytes) {
        frames.refused = .{ .queued_bytes = frames.bytes, .frame_bytes = bytes.len };
        alloc.free(bytes);
        return error.OutboxFull;
    }
    frames.frames.append(alloc, bytes) catch |err| {
        alloc.free(bytes);
        return err;
    };
    frames.bytes += bytes.len;
}

/// Moves a joiner's pending frames into its connection's queue, in order, with `offer`. The
/// member is live after it. `error.OutboxFull`: the queue refused one, so the member is dropped.
pub fn movePendingToQueue(pending: *?PendingFrames, writer: *frame_writer.Writer) !void {
    var frames = pending.* orelse return;
    pending.* = null;
    defer frames.deinit();
    for (frames.frames.items) |frame| try writer.offerEncoded(frame);
}

/// Traces a member dropped because its pending frames or its connection's queue passed the limit,
/// with what was queued and the frame that did not fit.
pub fn traceOutboxFull(session_id: []const u8, connection_id: ConnectionId, pending: ?PendingFrames, writer: *frame_writer.Writer) void {
    const refused: frame_writer.Outbox.Refusal = (if (pending) |frames| frames.refused else null) orelse writer.refusal() orelse .{ .queued_bytes = 0, .frame_bytes = 0 };
    debug_trace.logf(
        "acp",
        "event=follower_dropped session={s} connection={d} reason=outbox_full bytes={d} dropped_bytes={d}",
        .{ session_id, connection.clientNumber(connection_id), refused.queued_bytes, refused.frame_bytes },
    );
}

/// A permission question a join gives its joiner: claimed in the first hold, written before the
/// answer. `params` is owned by the join's allocator.
pub const ClaimedQuestion = struct {
    request_id: u64,
    params: []u8,
};

/// The session a join serves, and the connection that asks. Each host fills it: its ops act on
/// the session's locks, its member list, and its connection records, which this file never names.
pub const View = struct {
    context: *anyopaque,
    ops: *const Ops,
    session_id: []const u8,
    running_copy: *RunningCopy,
    /// The asking connection's writer: its answer and its refusals go here.
    writer: *frame_writer.Writer,
    /// The allocator that owns member records.
    member_alloc: Allocator,

    /// The ops marked "hold" run with the audience lock held, and only touch memory there.
    pub const Ops = struct {
        lock_audience: *const fn (ctx: *anyopaque) void,
        unlock_audience: *const fn (ctx: *anyopaque) void,
        /// Hold.
        close_decided: *const fn (ctx: *anyopaque) bool,
        /// Hold.
        reserve_member: *const fn (ctx: *anyopaque) Allocator.Error!void,
        make_joiner: *const fn (ctx: *anyopaque, alloc: Allocator) anyerror!Joiner,
        /// Frees a joiner that is not listed.
        destroy_joiner: *const fn (ctx: *anyopaque, joiner: Joiner) void,
        /// Hold: lists the joiner as pending, owned by the audience from here on. False when its
        /// connection is listed already.
        list_pending: *const fn (ctx: *anyopaque, joiner: Joiner) bool,
        /// Hold: takes the connection's record out and frees it.
        unlist_joiner: *const fn (ctx: *anyopaque, connection_id: ConnectionId) void,
        /// Hold: the count of records in the session's log, where the walk stops.
        record_position: *const fn (ctx: *anyopaque) u64,
        /// Hold: the state a joiner that lists `sh.fx/sessionState` is told.
        capture_state: *const fn (ctx: *anyopaque) sh_fx.SessionState,
        /// Hold: claims the open permission question for the joiner, if one is open.
        claim_open_permission: *const fn (ctx: *anyopaque, joiner: Joiner, alloc: Allocator) anyerror!?ClaimedQuestion,
        /// Writes a claimed question to the joiner; a failure gives up the claim.
        write_open_permission: *const fn (ctx: *anyopaque, joiner: Joiner, alloc: Allocator, question: ClaimedQuestion) anyerror!void,
        drop_open_permission: *const fn (ctx: *anyopaque, connection_id: ConnectionId) void,
        /// Hold: moves the joiner's pending frames into its connection's queue and makes it live.
        /// False when it is no longer listed, or was dropped because its queue refused a frame.
        go_live: *const fn (ctx: *anyopaque, joiner: Joiner) bool,
        /// Hold.
        add_membership: *const fn (ctx: *anyopaque, joiner: Joiner) void,
        /// Hold.
        flush_clients_list: *const fn (ctx: *anyopaque) void,
        /// Hold, after the flush that tells the others: the list the joiner gets after its replay
        /// and before its answer (`src/protocol/spec/sh-fx.md`, the clients list), or null when it
        /// lists no `sh.fx/sessionClients`. The joiner gets no list from a flush until it is live.
        capture_clients_list: *const fn (ctx: *anyopaque, joiner: Joiner, alloc: Allocator) anyerror!?[]u8,
        /// The saved turns up to the log's record `position`, with no lock held.
        send_saved_history: *const fn (ctx: *anyopaque, joiner: Joiner, alloc: Allocator, position: u64) anyerror!void,
        send_session_info: *const fn (ctx: *anyopaque, joiner: Joiner, alloc: Allocator) anyerror!void,
    };
};

/// Joins the session of `view` for the connection `view.writer` belongs to. The caller holds
/// nothing. No client write runs while the audience lock is held, so a thread that takes it, such
/// as the TUI's UI thread at a commit, never waits on a client (s14a3 part 4;
/// `tests/tla/acp/AcpJoin.tla` NoWriteUnderHold, EachFrameOnceInOrder):
/// 1. A short hold: the joiner is listed as pending, the log's position and the running copy are
///    recorded, an open permission question is claimed for it, the others get the clients list,
///    and the joiner's own list is built. Live frames from here on wait in its pending frames.
/// 2. No lock: a load writes the saved turns up to that position, the session info, and the copy
///    as it was; then the state, the claimed question, and the clients list. These writes wait
///    only on this connection's own queue.
/// 3. The answer.
/// 4. A short hold: the pending frames move into the connection's queue, the joiner is live, and
///    a clients list that changed since step 1 goes out.
/// A join that fails after step 1 unlists its joiner in a short hold.
pub fn joinSession(
    view: View,
    alloc: Allocator,
    request_id: ?jsonrpc.RequestId,
    kind: RestoreKind,
    answer: []const u8,
) !void {
    // A join exists only where `follow_supported` holds.
    if (comptime !follow_supported) return;
    const ops = view.ops;
    const ctx = view.context;
    var copy: RunningCopy = .{};
    defer copy.deinit(alloc);
    var position: u64 = 0;
    var state: sh_fx.SessionState = .idle;
    var question: ?ClaimedQuestion = null;
    defer if (question) |claimed| alloc.free(claimed.params);
    var clients: ?[]u8 = null;
    defer if (clients) |bytes| alloc.free(bytes);
    var listed = false;
    const made_joiner: ?Joiner = joiner: {
        ops.lock_audience(ctx);
        defer ops.unlock_audience(ctx);
        // The decision to close is made in a hold of the audience lock, so a join either comes
        // before it, and the closer sees this member, or sees the mark and is refused.
        if (ops.close_decided(ctx)) break :joiner null;
        try ops.reserve_member(ctx);
        const made = try ops.make_joiner(ctx, view.member_alloc);
        errdefer if (!listed) ops.destroy_joiner(ctx, made);
        if (kind.replaysHistory()) {
            position = ops.record_position(ctx);
            try view.running_copy.cloneInto(alloc, &copy);
        }
        state = ops.capture_state(ctx);
        listed = ops.list_pending(ctx, made);
        errdefer if (listed) ops.unlist_joiner(ctx, made.connection_id);
        if (listed) {
            question = try ops.claim_open_permission(ctx, made, alloc);
            // The others learn of the joiner now, as before its answer.
            ops.flush_clients_list(ctx);
            clients = try ops.capture_clients_list(ctx, made, alloc);
        }
        break :joiner made;
    };
    const joiner = made_joiner orelse return view.writer.writeError(alloc, request_id, closingSessionRefused(view.session_id));
    // A connection that is listed already gets the replay and its answer, and no second membership.
    defer if (!listed) ops.destroy_joiner(ctx, joiner);
    errdefer if (listed) {
        if (question != null) ops.drop_open_permission(ctx, joiner.connection_id);
        ops.lock_audience(ctx);
        defer ops.unlock_audience(ctx);
        ops.unlist_joiner(ctx, joiner.connection_id);
        ops.flush_clients_list(ctx);
    };
    if (kind.replaysHistory()) {
        try ops.send_saved_history(ctx, joiner, alloc, position);
        try ops.send_session_info(ctx, joiner, alloc);
        try replayRunningCopy(joiner, alloc, view.session_id, &copy);
    }
    // The state, after the replay and before an open permission request and the answer.
    if (joiner.extensions.contains(.session_state)) {
        var params: std.Io.Writer.Allocating = .init(alloc);
        defer params.deinit();
        try sh_fx.writeStateUpdateParams(&params.writer, view.session_id, state, null);
        try joiner.writer.writeNotification(alloc, sh_fx.method.session_state_update, params.written());
    }
    if (question) |claimed| {
        question = null;
        defer alloc.free(claimed.params);
        try ops.write_open_permission(ctx, joiner, alloc, claimed);
    }
    if (clients) |bytes| try joiner.writer.writeNotification(alloc, sh_fx.method.session_clients_update, bytes);
    try view.writer.writeResponse(alloc, request_id, answer);
    if (!listed) return;
    ops.lock_audience(ctx);
    defer ops.unlock_audience(ctx);
    // A retire or a failed delivery may have dropped it meanwhile; it then gets nothing more.
    if (!ops.go_live(ctx, joiner)) return;
    ops.add_membership(ctx, joiner);
    ops.flush_clients_list(ctx);
}

/// The configuration values that a session's answer shows. The host reads them under its locks.
pub const EffortConfigState = struct {
    efforts: model_capabilities.ReasoningEffortOptions,
    current: types.ReasoningEffort,
};

pub const AnswerValues = struct {
    mode_id: []const u8,
    provider: model_provider.ProviderId,
    /// Null on a target without the custom provider option.
    provider_definitions: ?[]const configured_provider.Definition,
    model: []const u8,
    model_catalog: ?[]const model_catalog.ModelCatalogEntry,
    mode_registry: mode_registry.Registry,
    permission_mode: bool,
    effort: ?EffortConfigState,
    fast: ?bool,
    ultrafast: ?bool,
};

/// The `session/load` and `session/new` answer: the config options, the modes, and the folder.
/// The caller frees the bytes.
pub fn writeAnswer(alloc: Allocator, values: AnswerValues, folder: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"configOptions\":[");
    if (values.provider_definitions) |definitions| {
        try session_info.writeProviderConfigOption(&out.writer, values.provider, definitions);
        try out.writer.writeAll(",");
    }
    try session_info.writeModelConfigOption(&out.writer, values.model, values.model_catalog);
    try out.writer.writeAll(",");
    try session_info.writeModeConfigOption(&out.writer, values.mode_registry, values.mode_id, values.permission_mode);
    if (values.effort) |config| {
        try out.writer.writeAll(",");
        try session_info.writeEffortConfigOption(&out.writer, config.efforts, config.current);
    }
    if (values.fast) |current| {
        try out.writer.writeAll(",");
        try session_info.writeFastConfigOption(&out.writer, current);
    }
    if (values.ultrafast) |current| {
        try out.writer.writeAll(",");
        try session_info.writeUltrafastConfigOption(&out.writer, current);
    }
    try out.writer.writeAll("],\"modes\":{\"currentModeId\":");
    try jsonrpc.writeJsonStr(values.mode_id, &out.writer);
    try out.writer.writeAll(",\"availableModes\":");
    try session_info.writeModesArray(&out.writer, values.mode_registry);
    try out.writer.writeByte('}');
    if (folder) |path| {
        try out.writer.writeAll(",\"_meta\":{\"sh.fx/cwd\":");
        try jsonrpc.writeJsonStr(path, &out.writer);
        try out.writer.writeByte('}');
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}
