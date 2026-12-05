//! A saved session's history as the ACP updates one client gets when it
//! loads the session: its user text and images, the agent's text, its tool
//! calls, the steering its turns absorbed, its compactions, and the ids that
//! keep each saved message's id the same on every load. The host plans each
//! turn's frames with its tool registry and MCP catalog, and reads the saved
//! history and images (`src/acp/sessions.zig`).
const std = @import("std");
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const agent_frame = @import("../../libfx/lib.zig").agent_frame;
const recovery_prompt = @import("../../libfx/lib.zig").recovery_prompt;
const turn_continuation = @import("../../libfx/lib.zig").continuation;
const session_runtime = @import("../../libfx/lib.zig").session;
const frame_writer = @import("writer.zig");
const fx_messages = @import("fx_messages.zig");
const sh_fx = @import("../fx/sh_fx.zig");
const acp_types = @import("../acp/types.zig");
const writeJsonStr = @import("../jsonrpc.zig").writeJsonStr;

const Allocator = std.mem.Allocator;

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
