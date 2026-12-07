//! A saved session's history as the ACP updates one client gets when it
//! loads the session: its user text and images, the agent's text, its tool
//! calls, the steering its turns absorbed, its compactions, and the ids that
//! keep each saved message's id the same on every load. This file walks the
//! history, plans each turn's frames, masks what it encodes, and writes every
//! frame. The host gives facts only, through a `ReplayView`: the saved turns,
//! the display targets and saved-output sources, the MCP identities, and the
//! image bytes (`src/acp/sessions.zig` for fx acp, and the TUI leader).
const std = @import("std");
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const agent_frame = @import("../../libfx/lib.zig").agent_frame;
const recovery_prompt = @import("../../libfx/lib.zig").recovery_prompt;
const turn_continuation = @import("../../libfx/lib.zig").continuation;
const session_runtime = @import("../../libfx/lib.zig").session;
const types = @import("../../libfx/lib.zig").types;
const tool_dispatch = @import("../../libfx/lib.zig").tool_dispatch;
const catalog_state = @import("../../libfx/lib.zig").catalog_state;
const execution_memory = @import("../../libfx/lib.zig").execution_memory;
const tool_call_presentation = @import("tool_call_presentation.zig");
const frame_writer = @import("writer.zig");
const fx_messages = @import("fx_messages.zig");
const sh_fx = @import("../fx/sh_fx.zig");
const acp_types = @import("../acp/types.zig");
const writeJsonStr = @import("../jsonrpc.zig").writeJsonStr;

const Allocator = std.mem.Allocator;

/// The saved session one replay reads, the client it writes to, and the host
/// facts its frames need. The callbacks give facts only: this file plans the
/// frames from them, masks the text it encodes, and writes every frame.
pub const ReplayView = struct {
    context: *anyopaque,
    ops: *const Ops,
    session_id: []const u8,
    /// The client's tool registry: the default set when it gave no host tools.
    registry: tool_dispatch.Registry,
    client: ReplayClient,

    pub const Ops = struct {
        /// Calls `walk.appendNumbered` for each saved turn and `walk.compaction`
        /// for each saved compaction, in the order the log keeps them.
        visit_history: *const fn (ctx: *anyopaque, alloc: Allocator, walk: *HistoryWalk) anyerror!void,
        /// The display target of `call` when it reads an earlier call's saved
        /// output, named by the sources recorded so far in this replay; null
        /// for any other call. The arena owns the text.
        display_target: *const fn (ctx: *anyopaque, arena: Allocator, registry: tool_dispatch.Registry, call: types.ToolCall) anyerror!?[]const u8,
        /// Records `call` as the source of the output that `result` saved, for
        /// the reads that later turns of this replay make.
        record_source: *const fn (ctx: *anyopaque, registry: tool_dispatch.Registry, call: types.ToolCall, result: types.PersistedToolResult) Allocator.Error!void,
        /// The MCP identity of a tool outside the registry: the live catalog's,
        /// else the one recorded when the session made the call; null when the
        /// host serves no MCP. The arena owns it.
        mcp_identity: *const fn (ctx: *anyopaque, arena: Allocator, name: []const u8) Allocator.Error!?catalog_state.ToolIdentity,
        /// The verified bytes of a saved image. An error other than out of
        /// memory replays as the image's "unavailable" line.
        load_image: *const fn (ctx: *anyopaque, alloc: Allocator, attachment: types.ImageAttachment) anyerror!ReplayImage,
    };
};

/// A saved image's bytes for one replay. `bytes` is owned by the allocator
/// passed to `load_image`; `media_type` is static.
pub const ReplayImage = struct {
    media_type: []const u8,
    bytes: []u8,
};

/// What `ReplayView.Ops.visit_history` calls for each saved item. The saved
/// log's `visitHistory` takes it as its visitor.
pub const HistoryWalk = struct {
    view: ReplayView,
    alloc: Allocator,

    pub fn appendNumbered(self: *HistoryWalk, turn: types.HistoryTurn, number: ?u64) !void {
        if (number == null) debug_trace.logf("acp", "history replay turn has no log number; its messages get random ids", .{});
        try sendHistoryTurn(self.view, self.alloc, turn, number);
    }

    /// A saved session's log keeps each compaction in its place among the
    /// turns, as a summary `appendNumbered` never sees.
    pub fn compaction(self: *HistoryWalk, number: usize) !void {
        try sendCompactionHistory(self.view.client, self.alloc, self.view.session_id, number);
    }
};

/// Replays every saved turn and compaction of the view's session, in order.
pub fn sendSavedHistory(view: ReplayView, alloc: Allocator) !void {
    var walk: HistoryWalk = .{ .view = view, .alloc = alloc };
    return view.ops.visit_history(view.context, alloc, &walk);
}

/// Replays one saved turn. `number` is the turn's number in the session log,
/// which gives its messages their ids; null gives them random ids.
pub fn sendHistoryTurn(view: ReplayView, alloc: Allocator, turn: types.HistoryTurn, number: ?u64) !void {
    var ids: ReplayIds = .{ .turn = number };
    const client = view.client;
    const session_id = view.session_id;
    switch (turn) {
        .assistant => |assistant| try sendUserHistoryTurn(view, alloc, &ids, assistant.user),
        .interrupted => |interrupted| try sendUserHistoryTurn(view, alloc, &ids, interrupted.user),
        .compacted_summary => |summary| return sendCompactionHistory(client, alloc, session_id, summary.compaction_count),
    }

    switch (turn) {
        .assistant => |assistant| {
            try sendExecutionHistory(view, alloc, &ids, assistant.execution);
            try sendAgentHistoryChunk(client, alloc, session_id, &ids, assistant.assistant);
        },
        .interrupted => |i| {
            try sendExecutionHistory(view, alloc, &ids, i.execution);
            if (i.assistant) |assistant| {
                if (assistant.len > 0) try sendAgentHistoryChunk(client, alloc, session_id, &ids, assistant);
            }
            try sendAgentHistoryChunk(
                client,
                alloc,
                session_id,
                &ids,
                session_runtime.interruptedTurnNotice(i).body,
            );
        },
        .compacted_summary => {},
    }
}

fn sendUserHistoryTurn(
    view: ReplayView,
    alloc: Allocator,
    ids: *ReplayIds,
    user: types.UserTurn,
) !void {
    const client = view.client;
    const session_id = view.session_id;
    // A turn the terminal app sent to resume an interrupted request replays
    // as the line it showed, not as fx's note to the model.
    if (std.mem.eql(u8, user.text, session_runtime.resumed_request_prompt)) {
        return sendAgentHistoryChunk(client, alloc, session_id, ids, session_runtime.resumed_request_notice.body);
    }
    // A turn a subagent's report or message started is not the user's
    // words, so it never replays as theirs; the agent's reply still does.
    if (user.author != .user) {
        debug_trace.logf("acp", "history replay skipped non-user prompt author={s} bytes={d}", .{ @tagName(user.author), user.text.len });
        return;
    }
    const stable_message_id = ids.take();
    if (user.text.len > 0) {
        try sendUserHistoryChunk(client, alloc, session_id, stable_message_id, user.text);
    }
    for (user.images) |attachment| {
        const image = view.ops.load_image(view.context, alloc, attachment) catch |err| {
            if (err == error.OutOfMemory) return err;
            debug_trace.logf(
                "acp",
                "image history replay omitted id={d} err={s}",
                .{ attachment.id, @errorName(err) },
            );
            var unavailable: [96]u8 = undefined;
            const notice = try std.mem.print(
                &unavailable,
                "Image #{d} unavailable",
                .{attachment.id},
            );
            try sendUserHistoryChunk(client, alloc, session_id, stable_message_id, notice);
            continue;
        };
        defer alloc.free(image.bytes);
        try sendUserImageChunk(client, alloc, session_id, stable_message_id, image.media_type, image.bytes);
    }
}

fn sendExecutionHistory(
    view: ReplayView,
    alloc: Allocator,
    ids: *ReplayIds,
    execution: types.ExecutionMemory,
) !void {
    if (execution.isEmpty()) return;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const frames = try planExecutionReplay(arena_state.allocator(), view, execution);
    try sendReplayFrames(view.client, alloc, view.session_id, ids, frames);
}

fn replayStatus(result: ?types.PersistedToolResult) acp_types.ToolCallStatus {
    const r = result orelse return .pending;
    return switch (r.status) {
        .success => .completed,
        .failure => .failed,
    };
}

fn findToolResultIndex(results: []const types.PersistedToolResult, call_id: []const u8) ?usize {
    for (results, 0..) |result, i| {
        if (std.mem.eql(u8, result.tool_call_id, call_id)) return i;
    }
    return null;
}

/// Plans one saved call's frame. Only `view.context`, `view.ops` and
/// `view.registry` are read. Every text a host fact adds to the frame is
/// masked here, so a host that gives an unmasked secret still sends it masked.
pub fn planToolCallFrame(
    arena: Allocator,
    view: ReplayView,
    replayed_call: types.ToolCall,
    result: ?types.PersistedToolResult,
) !ReplayToolCall {
    const registry = view.registry;
    var call = replayed_call;
    call.resolved_display_target = if (try view.ops.display_target(view.context, arena, registry, call)) |target|
        try execution_memory.maskTextForDisplay(arena, target)
    else
        null;
    if (result) |saved| try view.ops.record_source(view.context, registry, call, saved);
    // A toolbox run replays as the tool it ran, as it was shown live.
    const shown = try tool_call_presentation.shownCall(arena, call);
    const name = tool_call_presentation.acpToolName(shown.name);
    // MCP identity comes from the live catalog, or from the identity recorded
    // when the session made the call; it is never guessed from the exposed
    // name.
    const mcp_identity: ?catalog_state.ToolIdentity = if (registry.lookup(shown.name) == null)
        try maskedIdentity(arena, try view.ops.mcp_identity(view.context, arena, shown.name))
    else
        null;
    const presentation = try tool_call_presentation.describeToolCall(registry, arena, shown, mcp_identity);
    const masked_arguments = try execution_memory.redactToolArgumentsJson(arena, shown.name, shown.arguments_json);
    // Parsed with the arena and returned in the frame; no deinit, the caller's
    // arena frees it in bulk.
    const parsed: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(
        std.json.Value,
        arena,
        masked_arguments,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    return .{
        .id = call.id,
        .name = name,
        .title = presentation.title,
        .meta = presentation.meta,
        .kind = tool_call_presentation.mapToolKind(name),
        .status = replayStatus(result),
        .raw_input = if (parsed) |p| p.value else null,
        // Result content follows the same unmasked tool-update content
        // contract as the live path; only arguments are masked for display
        // (redactToolArgumentsJson).
        .content_text = if (result) |r| blk: {
            const content = if (r.status == .failure) (r.display_output orelse r.output) else r.output;
            break :blk if (content.len > 0)
                try tool_call_presentation.shellUpdateContentText(arena, call.name, content) orelse
                    tool_call_presentation.toolUpdateContentText(r.status == .failure, content)
            else
                null;
        } else null,
    };
}

/// The identity with its display title masked, since the title is shown.
fn maskedIdentity(arena: Allocator, identity: ?catalog_state.ToolIdentity) Allocator.Error!?catalog_state.ToolIdentity {
    var masked = identity orelse return null;
    if (masked.title) |title| masked.title = try execution_memory.maskTextForDisplay(arena, title);
    return masked;
}

/// Maps a persisted execution memory onto the same session/update frame
/// sequence the live prompt path emits: interleaved assistant text plus one
/// tool_call announcement (and final tool_call_update) per tool call, with
/// absorbed steering replayed where the turn took it in. Only `view.context`,
/// `view.ops` and `view.registry` are read.
/// The returned frames borrow from `execution` and `arena`; the caller owns
/// the slice and must free it with the arena.
pub fn planExecutionReplay(
    arena: Allocator,
    view: ReplayView,
    execution: types.ExecutionMemory,
) ![]ReplayFrame {
    var frames: std.ArrayList(ReplayFrame) = .empty;
    var steering_index = try appendSteeringReplay(arena, &frames, execution.steering, 0, 0);
    for (execution.tool_steps, 0..) |step, step_index| {
        if (step.assistant) |assistant| {
            if (assistant.len > 0) try frames.append(arena, .{ .assistant_text = assistant });
        }
        const matched = try arena.alloc(bool, step.tool_results.len);
        @memset(matched, false);
        for (step.tool_calls) |call| {
            const result: ?types.PersistedToolResult = if (findToolResultIndex(step.tool_results, call.id)) |i| blk: {
                matched[i] = true;
                break :blk step.tool_results[i];
            } else null;
            try frames.append(arena, .{ .tool_call = try planToolCallFrame(arena, view, call, result) });
        }
        // Results without a surviving call record (e.g. trimmed history) still
        // replay as completed frames so the transcript stays faithful.
        for (step.tool_results, 0..) |result, i| {
            if (matched[i]) continue;
            const call: types.ToolCall = .{
                .id = result.tool_call_id,
                .name = result.tool_name,
                .arguments_json = "{}",
            };
            try frames.append(arena, .{ .tool_call = try planToolCallFrame(arena, view, call, result) });
        }
        steering_index = try appendSteeringReplay(arena, &frames, execution.steering, steering_index, step_index + 1);
    }
    // Entries past the last step still replay, in order, rather than vanish.
    _ = try appendSteeringReplay(arena, &frames, execution.steering, steering_index, null);
    // `execution.context_notes`, `execution.runtime_context`, the toolbox
    // records and `execution.turn_effort` never replay: they are fx's context
    // for the model, not messages of the conversation (D93, D94, D103, D106).
    return frames.toOwnedSlice(arena);
}

/// Appends the steering entries recorded after `completed_steps` tool steps
/// (every remaining entry when null), each preceded by the assistant text the
/// turn had streamed before absorbing it. Returns the next unreplayed index.
fn appendSteeringReplay(
    arena: Allocator,
    frames: *std.ArrayList(ReplayFrame),
    steering: []const types.PersistedSteering,
    start: usize,
    completed_steps: ?usize,
) !usize {
    var index = start;
    while (index < steering.len) : (index += 1) {
        const entry = steering[index];
        if (completed_steps) |count| if (entry.after_tool_step_count != count) break;
        if (entry.assistant_prefix) |prefix| {
            if (prefix.len > 0) try frames.append(arena, .{ .assistant_text = prefix });
        }
        if (entry.text.len > 0) try frames.append(arena, .{ .steering_text = entry.text });
    }
    return index;
}

/// The client one replay writes to: its frame writer and what it takes.
pub const ReplayClient = struct {
    writer: *frame_writer.Writer,
    extensions: sh_fx.Set,
    /// The client lists ACP's `session.compaction`.
    client_compaction: bool,
    /// The client reads steering as steer input (the host's `Member.sendsSteerInput`).
    steer_input: bool,

    fn sendsSteerInput(self: ReplayClient) bool {
        return self.steer_input;
    }
};

/// Gives each replayed message of one turn its id, `turn-{n}-{k}`: the
/// turn's number in the session log and the message's place in the turn's
/// replay, so every load gives a saved message the same id. A turn the
/// log gave no number gets fx's random ids, as a live message does. An id is
/// valid until the next `take`.
pub const ReplayIds = struct {
    turn: ?u64,
    next: usize = 0,
    buffer: acp_types.ReplayMessageIdBuffer = undefined,
    random: acp_types.MessageIdBuffer = undefined,

    pub fn take(self: *ReplayIds) []const u8 {
        defer self.next += 1;
        if (self.turn) |turn| return acp_types.writeReplayMessageId(&self.buffer, turn, self.next);
        return fx_messages.generateMessageId(&self.random);
    }
};

pub fn sendUserImageChunk(
    state: ReplayClient,
    alloc: Allocator,
    session_id: []const u8,
    stable_message_id: []const u8,
    media_type: []const u8,
    bytes: []const u8,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeUserImageChunk(
        &out.writer,
        stable_message_id,
        media_type,
        bytes,
    );
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

pub fn sendUserHistoryChunk(
    state: ReplayClient,
    alloc: Allocator,
    session_id: []const u8,
    message_id: []const u8,
    text: []const u8,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeUserMessageChunk(
        &out.writer,
        message_id,
        text,
    );
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

/// Sends a turn's planned replay frames in order: its text, the steering it
/// absorbed and its tool calls. Steering that is not the user's words is left
/// out or replayed as fx's notice.
pub fn sendReplayFrames(state: ReplayClient, alloc: Allocator, session_id: []const u8, ids: *ReplayIds, frames: []const ReplayFrame) !void {
    for (frames) |frame| {
        switch (frame) {
            .assistant_text => |text| try sendAgentHistoryChunk(state, alloc, session_id, ids, text),
            .steering_text => |text| {
                // A subagent's report a boundary took is not the user's
                // message, so it isn't replayed as one.
                if (agent_frame.isFrame(text)) {
                    debug_trace.logf("acp", "event=history_steering_skipped reason=subagent_frame bytes={d}", .{text.len});
                    continue;
                }
                // fx's resume notice is not the user's words: it replays as
                // the notice the terminal app shows.
                if (std.mem.eql(u8, text, turn_continuation.resume_notice)) {
                    try sendAgentHistoryChunk(state, alloc, session_id, ids, session_runtime.resumed_request_notice.body);
                    continue;
                }
                // Nor is fx's own prompt to a stalled turn.
                if (recovery_prompt.fromSaved(text) != null) {
                    debug_trace.logf("acp", "event=history_steering_skipped reason=recovery_prompt bytes={d}", .{text.len});
                    continue;
                }
                try sendSteeringHistoryChunk(state, alloc, session_id, ids, text);
            },
            .tool_call => |call| try sendHistoryToolCall(state, alloc, session_id, call),
        }
    }
}

pub const ReplayToolCall = struct {
    id: []const u8,
    name: []const u8,
    title: []const u8,
    meta: acp_types.ToolCallMeta,
    kind: acp_types.ToolCallKind,
    status: acp_types.ToolCallStatus,
    raw_input: ?std.json.Value,
    content_text: ?[]const u8,
};

pub const ReplayFrame = union(enum) {
    assistant_text: []const u8,
    /// A steering message the turn absorbed, replayed where it was inserted.
    steering_text: []const u8,
    tool_call: ReplayToolCall,
};

fn sendHistoryToolCall(
    state: ReplayClient,
    alloc: Allocator,
    session_id: []const u8,
    call: ReplayToolCall,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    const meta: ?acp_types.ToolCallMeta = if (state.extensions.contains(.tool_call)) call.meta else null;
    try fx_messages.writeToolCall(&out.writer, call.id, call.name, call.title, call.kind, .pending, call.raw_input, meta);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
    if (call.status == .pending) return;
    out.clearRetainingCapacity();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeToolCallUpdate(&out.writer, call.id, call.status, call.content_text);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

/// Replays absorbed steering. The original request ID is not persisted, so the
/// frame carries a null `requestId`.
fn sendSteeringHistoryChunk(state: ReplayClient, alloc: Allocator, session_id: []const u8, ids: *ReplayIds, text: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeSteeringUserMessageChunk(
        &out.writer,
        ids.take(),
        text,
        null,
        null,
        state.sendsSteerInput(),
        null,
    );
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

/// A saved compaction, replayed in its place as one `completed` update with
/// the id it had live, for a client that lists ACP's `session.compaction`
/// (`src/protocol/spec/sh-fx.md` "Turn events").
pub fn sendCompactionHistory(state: ReplayClient, alloc: Allocator, session_id: []const u8, number: usize) !void {
    if (!state.client_compaction) return;
    var id: [32]u8 = undefined;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeCompactionUpdate(&out.writer, try acp_types.writeCompactionId(&id, number), .completed, null);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

pub fn sendAgentHistoryChunk(state: ReplayClient, alloc: Allocator, session_id: []const u8, ids: *ReplayIds, text: []const u8) !void {
    return writeAgentHistoryChunk(state, alloc, session_id, ids, text, .may_drop);
}

/// Sends a history chunk as `sendAgentHistoryChunk` does, except that a chunk dropped for a closed
/// client comes back as `error.BrokenPipe`, so the caller knows that the client never got it.
pub fn sendAgentHistoryChunkChecked(state: ReplayClient, alloc: Allocator, session_id: []const u8, ids: *ReplayIds, text: []const u8) !void {
    return writeAgentHistoryChunk(state, alloc, session_id, ids, text, .must_reach);
}

const ChunkDrop = enum { may_drop, must_reach };

fn writeAgentHistoryChunk(state: ReplayClient, alloc: Allocator, session_id: []const u8, ids: *ReplayIds, text: []const u8, drop: ChunkDrop) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeAgentMessageChunk(
        &out.writer,
        ids.take(),
        text,
    );
    try out.writer.writeAll("}");
    switch (drop) {
        .may_drop => try state.writer.writeNotification(alloc, "session/update", out.writer.buffered()),
        .must_reach => try state.writer.writeNotificationChecked(alloc, "session/update", out.writer.buffered()),
    }
}

test "a replayed message takes its turn and place as its id" {
    var ids: ReplayIds = .{ .turn = 7 };
    try std.testing.expectEqualStrings("turn-7-0", ids.take());
    try std.testing.expectEqualStrings("turn-7-1", ids.take());

    // A turn the log gave no number keeps fx's random ids, one per message.
    var unnumbered: ReplayIds = .{ .turn = null };
    var first: acp_types.MessageIdBuffer = undefined;
    @memcpy(&first, unnumbered.take());
    var second: acp_types.MessageIdBuffer = undefined;
    @memcpy(&second, unnumbered.take());
    try std.testing.expect(!std.mem.eql(u8, &first, &second));
    for ([_]*const acp_types.MessageIdBuffer{ &first, &second }) |id| {
        for (id) |c| try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    }
}
