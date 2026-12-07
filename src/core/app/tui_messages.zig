//! The TUI's own turns as the protocol messages a joining client reads
//! (S14c). The main agent's turns build their messages with the same
//! functions fx acp uses (`src/protocol/libfx/turn_messages.zig`), at the
//! same hook points, in the order the turn sends them. The main agent's
//! reply is drawn from them (`tui_reply_reader.zig`, S14c-3); its tool cards
//! and the rest still come from its own worker events (`tests/tla/acp/
//! AcpTuiClient.tla` Mode "shadow"). The messages also put a file edit's
//! deferred completion on the TUI's turn, so the loop reaches the point
//! where fx acp sends that edit's completed update (`ReachesDeferred`).
//!
//! With `FX_TEST_TUI_MESSAGES` set to an absolute path, each message is also
//! written to that file as one JSON line, `{"method":...,"params":...}`, for
//! `tests/tla/drivers/acp/tui_client/driver.ts`. With `FX_TEST_TUI_ROWS` set
//! to an absolute path, each row and progress text the main agent's cards
//! show is written there with its bytes, for the row pins of
//! `tests/e2e/tool-rows.ts`. The libfx artifacts and the unit tests build
//! none of it.
//!
//! The client the messages are for lists every `sh.fx` extension that
//! changes only what a client is shown, shows notices and takes compaction
//! updates, as `tests/tla/drivers/acp/tui_client/driver.ts`'s fx acp client
//! does.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../../libfx/lib.zig").io_mod;
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const types = @import("../../libfx/lib.zig").types;
const agent_runtime = @import("../../libfx/lib.zig").agent_runtime;
const compaction_activity = @import("../../libfx/lib.zig").compaction_activity;
const command_output_content = @import("../../libfx/lib.zig").command_output_content;
const sh_fx = @import("../../protocol/fx/sh_fx.zig");
const turn_sink = @import("../../protocol/libfx/sink.zig");
const turn_updates = @import("../../protocol/libfx/turn_updates.zig");
const turn_messages = @import("../../protocol/libfx/turn_messages.zig");
const tool_call_presentation = @import("../../protocol/libfx/tool_call_presentation.zig");
const libfx_steering = @import("../../protocol/libfx/libfx_steering.zig");
const connection = @import("../../protocol/libfx/connection.zig");
const session_join = @import("../../acp/session_join.zig");
const tool_dispatch = @import("../../libfx/lib.zig").tool_dispatch;
const catalog_state = @import("../../libfx/lib.zig").catalog_state;
const tool_result_errors = @import("../../libfx/lib.zig").tool_result_errors;
const fx_messages = @import("../../protocol/libfx/fx_messages.zig");
const tui_reply_reader = @import("tui_reply_reader.zig");
const tui_tool_reader = @import("tui_tool_reader.zig");
const tui_served_session = @import("tui_served_session.zig");
const frame_writer = @import("../../protocol/libfx/writer.zig");
const session_adapter = @import("../../libfx/lib.zig").session_adapter;
const acp_types = @import("../../protocol/acp/types.zig");
const image_attachments = @import("../images/image_attachments.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const ServedSession = tui_served_session.ServedSession;

/// The session id in the messages of a turn whose session has no saved log. Such a session is not
/// served on the leader socket, so its messages reach only the TUI's own shadow.
const unsaved_session_id = "tui";

/// What only the TUI knows for a turn's messages: its tool registry and the
/// MCP tool a call runs, for a call's card, its history, for the next
/// compaction's number, where the reply the messages carry is drawn, and the
/// session its leader socket serves to joiners.
pub const Reads = struct {
    context: *anyopaque,
    tool_registry: *const fn (context: *anyopaque) tool_dispatch.Registry,
    mcp_tool: *const fn (context: *anyopaque, arena: Allocator, name: []const u8, arguments_json: []const u8) ?types.McpToolName,
    history: *const fn (context: *anyopaque) []const types.HistoryTurn,
    draw: tui_reply_reader.Draw,
    /// The leader socket's served session, which lives until the TUI's turns have ended, or null
    /// when the TUI has no leader socket.
    served: ?*ServedSession,
    /// The id of the session the turn runs in, lent for the call, or null when it has no saved log.
    session_id: *const fn (context: *anyopaque) ?[]const u8,
    /// Whether the TUI's managed executions still run the command of `call_id`'s call.
    command_running: *const fn (context: *anyopaque, call_id: []const u8) bool,
    /// Where the main agent's tool cards are drawn (`tui_tool_reader.zig`).
    cards: tui_tool_reader.Draw,
};

/// How the turn ended, kept from its end until its finished prompt brings the summary.
const TurnEnd = struct {
    outcome: types.TurnPresentationOutcome,
    disposition: ?types.ProviderCompletionDisposition,
    cancel_requested: bool,
};

const State = struct {
    /// The test file each message is written to, when `FX_TEST_TUI_MESSAGES` names one.
    file: ?std.Io.File = null,
    /// The test file each card row and progress text is written to, when `FX_TEST_TUI_ROWS`
    /// names one, with where each card event the screen draws came from. Held with `rows_mutex`.
    rows_file: ?std.Io.File = null,
    rows_mutex: std.Io.Mutex = .init,
    write_mutex: std.Io.Mutex = .init,
    turn_mutex: std.Io.Mutex = .init,
    /// The running turn's messages, made at its first hook.
    updates: ?*turn_updates.TurnUpdates = null,
    /// The host for the running turn, which reads through `reads`.
    reads: ?Reads = null,
    /// The source-limit notices the session showed, once each.
    notices: std.StringHashMapUnmanaged(void) = .empty,
    /// The running compaction's operation, as the turn's messages number it.
    compaction: ?compaction_activity.OperationId = null,
    /// Draws the reply from the messages. Held with `write_mutex`.
    reader: tui_reply_reader.Reader = .{},
    /// Draws the main agent's tool cards from the messages. Held with `write_mutex`.
    cards: tui_tool_reader.Reader = .{},
    /// The last turn's end, until its finished prompt.
    turn_end: ?TurnEnd = null,
    /// The running turn's session id, owned, made with its messages: the served session that its
    /// messages also go to, and the id in them. Null for a session with no saved log.
    session_id: ?[]u8 = null,
    /// Where the running turn's messages go besides the shadow: the leader socket's served session.
    served: ?*ServedSession = null,
    /// The served session's entry while a sender holds the sink: its audience lock is held, so a
    /// message, its copy, and the questions about its joiners see one audience (G5). Guarded by
    /// `write_mutex`.
    held: ?*ServedSession.Entry = null,
};

/// The note of the hook this thread runs, for the card reader: each hook
/// sends its messages on its own thread, before it returns.
threadlocal var current_note: ?tui_tool_reader.Note = null;

/// The one state, made with the process, so the TUI's reply always has its
/// messages to come from: nothing falls back to the engine's render path.
var state: State = .{};
var state_mutex: std.Io.Mutex = .init;
var checked = false;

/// The messages' state, or null in a libfx build or a unit test build.
fn active() ?*State {
    if (comptime build_options.libfx or builtin.is_test) return null;
    state_mutex.lockUncancelable(io_mod.getIo());
    defer state_mutex.unlock(io_mod.getIo());
    if (!checked) {
        checked = true;
        state.file = testFile("FX_TEST_TUI_MESSAGES");
        state.rows_file = testFile("FX_TEST_TUI_ROWS");
    }
    return &state;
}

/// The file the test variable `name` names, made empty, or null.
fn testFile(comptime name: []const u8) ?std.Io.File {
    const path = io_mod.getenvAbsolutePath(name) orelse return null;
    return std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{ .truncate = true }) catch |err| {
        debug_trace.logf("tui_messages", "event=open_failed err={s}", .{@errorName(err)});
        return null;
    };
}

/// Whether the TUI's turns build their messages.
pub fn enabled() bool {
    return active() != null;
}

const sink_vtable: turn_sink.Sink.VTable = .{
    .hold = sinkHold,
    .release = sinkRelease,
    .deliver = sinkDeliver,
    .write_each = sinkWriteEach,
    .deliver_user_chunk = sinkDeliverUserChunk,
    .keep_progress = sinkKeepProgress,
    .any_lists = sinkAnyLists,
    .lacks = sinkLacks,
    .reached_nobody = sinkReachedNobody,
};

fn stateOf(context: *anyopaque) *State {
    return @ptrCast(@alignCast(context));
}

/// Holds the shadow, then the served session's audience lock, so the sender's questions and its
/// messages see one audience of joiners. Both hold only memory (s14a3 part 4).
fn sinkHold(context: *anyopaque) void {
    const self = stateOf(context);
    self.write_mutex.lockUncancelable(io_mod.getIo());
    const served = self.served orelse return;
    self.held = served.holdSession(self.session_id orelse return);
}

fn sinkRelease(context: *anyopaque) void {
    const self = stateOf(context);
    if (self.held) |entry| self.served.?.releaseSession(entry);
    self.held = null;
    self.write_mutex.unlock(io_mod.getIo());
}

/// The `sh.fx` extensions the shadow's client lists: each one that changes
/// only what a client is shown. The journal, host steering, host tools,
/// hooks and keeping turns on a disconnect change what fx does, so it lists
/// none of them.
const listed_extensions = sh_fx.Set.initMany(&.{
    .prompt_delivery,
    .tool_call,
    .permission_mode,
    .model_response_recovery,
    .turn_progress,
    .model_calls,
    .usage,
    .command_result,
    .session_clients,
    .session_state,
    .list_changes,
    .context_notice,
    .fx_text,
    .raw_text,
    .tool_presentation,
});

/// The shadow's client as fx acp's audience sees a member: it lists
/// `listed_extensions`, shows notices and takes compaction updates. Its
/// connection id is one no connection gets, since ids count up from 1, so it
/// is never the sender. `memberTakes` reads no writer.
const shadow_joiner: session_join.Joiner = .{
    .connection_id = if (connection.follow_supported) std.math.maxInt(u64) else {},
    .writer = undefined,
    .extensions = listed_extensions,
    .client_notices = true,
    .client_compaction = true,
};

/// Whether the shadow's client takes the `with` params of a message that
/// needs `need`: fx acp's rule for a member (`memberTakes` in
/// src/acp/session_join.zig), except for the user's own chunks. The shadow
/// is the session's owner, the TUI itself, not a joiner: a prompt with no
/// sender is the TUI's own prompt, which the TUI shows itself, and the TUI
/// sends its steers in-process.
fn takes(need: turn_sink.Need) bool {
    return switch (need) {
        .prompt_chunk => |chunk| chunk.listed and chunk.sender != null,
        .steer_chunk => |chunk| chunk.listed and !chunk.steer_input,
        else => session_join.memberTakes(shadow_joiner, need),
    };
}

/// One message: each joiner of the served session gets the version it takes, the running copy
/// keeps both for a later joiner, and the shadow takes its own. The caller holds the sink.
fn sinkDeliver(context: *anyopaque, alloc: Allocator, method: []const u8, need: turn_sink.Need, with: []const u8, without: ?[]const u8) anyerror!void {
    const self = stateOf(context);
    if (self.held) |entry| self.served.?.deliverLocked(entry, alloc, method, need, with, without);
    try deliverToShadow(self, alloc, method, need, with, without);
}

/// One message as `sinkDeliver` sends it, which the running copy does not keep.
fn sinkWriteEach(context: *anyopaque, alloc: Allocator, method: []const u8, need: turn_sink.Need, with: []const u8, without: ?[]const u8) anyerror!void {
    const self = stateOf(context);
    if (self.held) |entry| entry.joiners.writeEachLocked(alloc, entry.id, method, need, with, without);
    try deliverToShadow(self, alloc, method, need, with, without);
}

/// One message, in the version the shadow's client takes.
fn deliverToShadow(self: *State, alloc: Allocator, method: []const u8, need: turn_sink.Need, with: []const u8, without: ?[]const u8) !void {
    const params = if (takes(need)) with else without orelse return;
    if (self.reads) |reads| {
        self.reader.message(alloc, reads.draw, method, params);
        self.cards.message(std.heap.c_allocator, reads.cards, current_note, method, params);
    }
    const file = self.file orelse return;
    const line = try alloc.print("{{\"method\":\"{s}\",\"params\":{s}}}\n", .{ method, params });
    defer alloc.free(line);
    try file.writeStreamingAll(io_mod.getIo(), line);
}

/// A user chunk of the TUI's turn goes to the served session's joiners and its running copy. The
/// shadow does not take it: the TUI shows its own prompt itself. Returns how many versions it built.
fn sinkDeliverUserChunk(context: *anyopaque, alloc: Allocator, _: []const u8, chunk: turn_sink.UserChunk) anyerror!usize {
    const self = stateOf(context);
    const entry = self.held orelse return 0;
    return self.served.?.deliverUserChunkLocked(entry, alloc, chunk);
}

fn sinkKeepProgress(context: *anyopaque, params: []const u8) void {
    const self = stateOf(context);
    if (self.held) |entry| self.served.?.keepProgressLocked(entry, params);
}

/// Whether the shadow or a joiner lists `extension`, as fx acp asks its owner and its members.
fn sinkAnyLists(context: *anyopaque, extension: sh_fx.Extension) bool {
    if (listed_extensions.contains(extension)) return true;
    const entry = stateOf(context).held orelse return false;
    return entry.joiners.anyListsLocked(extension);
}

/// Whether the shadow or a joiner does not take `need`'s `with` version.
fn sinkLacks(context: *anyopaque, need: turn_sink.Need) bool {
    if (!takes(need)) return true;
    const entry = stateOf(context).held orelse return false;
    return entry.joiners.someLacksLocked(need);
}

/// Whether the message just sent reached no client: there is no shadow and no joiner is listed.
/// While the TUI's turn runs, its shadow draws the reply, so a joiner that left never makes the
/// turn's messages count as lost.
fn sinkReachedNobody(context: *anyopaque) bool {
    const self = stateOf(context);
    if (self.reads != null) return false;
    const entry = self.held orelse return true;
    return entry.joiners.members.items.len == 0;
}

/// The running turn's messages, made at its first hook. `reads` is kept for the turn.
fn turnOf(self: *State, reads: ?Reads) ?*turn_updates.TurnUpdates {
    self.turn_mutex.lockUncancelable(io_mod.getIo());
    defer self.turn_mutex.unlock(io_mod.getIo());
    if (reads) |value| self.reads = value;
    if (self.updates) |updates| return updates;
    const updates = std.heap.c_allocator.create(turn_updates.TurnUpdates) catch return null;
    if (reads) |value| {
        self.served = value.served;
        if (value.session_id(value.context)) |id| self.session_id = std.heap.c_allocator.dupe(u8, id) catch {
            std.heap.c_allocator.destroy(updates);
            return null;
        };
    }
    beginServedTurn(self);
    updates.* = .{
        .alloc = std.heap.c_allocator,
        .session_id = self.session_id orelse unsaved_session_id,
        .sink = .{ .context = self, .vtable = &sink_vtable },
        .command_running = commandRunning,
    };
    self.updates = updates;
    return updates;
}

/// Whether `call_id`'s command still runs, from the TUI's managed executions, as fx acp asks its
/// own (`src/acp/prompt.zig` commandRunning): a running command's held bytes wait for its next
/// chunk, so no client gets a character cut (`tests/tla/acp/AcpTuiLeader.tla` HeldWhileRunning).
fn commandRunning(updates: *turn_updates.TurnUpdates, call_id: []const u8) bool {
    const reads = stateOf(updates.sink.context).reads orelse return false;
    return reads.command_running(reads.context, call_id);
}

const host_vtable: turn_messages.Host.VTable = .{
    .note_steering_phase = noteSteeringPhase,
    .note_steering_tools_phase = noteSteeringToolsPhase,
    .note_steering_tool = noteSteeringTool,
    .claim_context_notice = claimContextNotice,
    .keep_turn_summary = keepTurnSummary,
    .note_content_filter = noteContentFilter,
    .describe_call = describeCall,
    .next_compaction_number = nextCompactionNumber,
};

fn hostOf(self: *State) turn_messages.Host {
    return .{ .context = self, .vtable = &host_vtable, .minimal_kernel = false };
}

// The TUI keeps its own steering; the shadow only builds messages.
fn noteSteeringPhase(_: *anyopaque, _: u64, _: libfx_steering.Phase) void {}
fn noteSteeringToolsPhase(_: *anyopaque) void {}
fn noteSteeringTool(_: *anyopaque, _: []const u8, _: bool) void {}
fn noteContentFilter(_: *anyopaque) void {}

/// The turn's finished prompt: the prompt's answer, which fx acp sends its
/// client, is built here in memory, with the stop reason the turn's end gave
/// and the summary's usage, for the reader to end the reply. It goes to no
/// other client: a joiner gets its turn's end from the session (S14a-3).
fn keepTurnSummary(context: *anyopaque, summary: ?types.TurnSummary) void {
    const self = stateOf(context);
    const reads = self.reads orelse return;
    const ended = self.turn_end orelse return;
    self.turn_end = null;
    var reason = turn_messages.turnStopReason(.end_turn, ended.outcome, ended.disposition);
    if (ended.cancel_requested) reason = .cancelled;
    var answer: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer answer.deinit();
    fx_messages.writePromptResponseWithUsage(&answer.writer, reason, .{}, summary, true, .acp) catch |err| return traced("prompt_answer", err);
    self.write_mutex.lockUncancelable(io_mod.getIo());
    defer self.write_mutex.unlock(io_mod.getIo());
    self.reader.turnEnds(std.heap.c_allocator, reads.draw, answer.written());
}

/// A chunk of the reply that the response-language check holds back, local
/// to the TUI (`tests/tla/acp/AcpTuiClient.tla` LocalStaysLocal).
pub fn stagedSource(reads: Reads, chunk: []const u8) void {
    const self = active() orelse return;
    self.write_mutex.lockUncancelable(io_mod.getIo());
    defer self.write_mutex.unlock(io_mod.getIo());
    self.reader.stagedSource(std.heap.c_allocator, reads.draw, chunk);
}

/// The held reply was dropped, local to the TUI like `stagedSource`.
pub fn stagedDropped(reads: Reads) void {
    const self = active() orelse return;
    self.write_mutex.lockUncancelable(io_mod.getIo());
    defer self.write_mutex.unlock(io_mod.getIo());
    self.reader.stagedDropped(std.heap.c_allocator, reads.draw);
}

/// The shadow's own record of the notices it showed, so the TUI's own record is untouched.
fn claimContextNotice(context: *anyopaque, _: Allocator, text: []const u8) anyerror!bool {
    const self = stateOf(context);
    self.turn_mutex.lockUncancelable(io_mod.getIo());
    defer self.turn_mutex.unlock(io_mod.getIo());
    if (self.notices.contains(text)) return false;
    const owned = try std.heap.c_allocator.dupe(u8, text);
    errdefer std.heap.c_allocator.free(owned);
    try self.notices.put(std.heap.c_allocator, owned, {});
    return true;
}

/// A call's card title and metadata, from the TUI's registry and, for a
/// name outside it, the MCP tool the TUI's MCP host says the call runs. The
/// TUI's MCP host names no server title.
fn describeCall(context: *anyopaque, arena: Allocator, shown: ToolCall) Allocator.Error!tool_call_presentation.ToolCallPresentation {
    const reads = stateOf(context).reads.?;
    const registry = reads.tool_registry(reads.context);
    const identity: ?catalog_state.ToolIdentity = if (registry.lookup(shown.name) == null)
        if (reads.mcp_tool(reads.context, arena, shown.name, shown.arguments_json)) |name|
            .{ .server = @constCast(name.server), .tool = @constCast(name.tool) }
        else
            null
    else
        null;
    return tool_call_presentation.describeToolCall(registry, arena, shown, identity);
}

/// The number the session's next saved compaction gets, from the TUI's history.
fn nextCompactionNumber(context: *anyopaque) usize {
    const reads = stateOf(context).reads.?;
    var latest: usize = 0;
    for (reads.history(reads.context)) |turn| switch (turn) {
        .compacted_summary => |summary| latest = @max(latest, summary.compaction_count),
        else => {},
    };
    return latest + 1;
}

/// Writes a row or progress text the main agent's card shows, with its bytes, to the file
/// `FX_TEST_TUI_ROWS` names: one JSON line, `{"call":...,"progress":...}` or
/// `{"call":...,"end":...,"row":...}`. The screen thread calls it as it draws the card.
pub fn testRow(event: types.ToolLifecycleEvent) void {
    const self = active() orelse return;
    const file = self.rows_file orelse return;
    self.rows_mutex.lockUncancelable(io_mod.getIo());
    defer self.rows_mutex.unlock(io_mod.getIo());
    var line: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer line.deinit();
    const written = switch (event) {
        .progress => |progress| std.json.Stringify.value(.{ .call = progress.id.call_id, .progress = progress.text }, .{}, &line.writer),
        .terminal => |terminal| std.json.Stringify.value(.{ .call = terminal.id.call_id, .end = @tagName(terminal.outcome.kind), .row = terminal.outcome.summary }, .{}, &line.writer),
        .provisional, .authoritative_started, .turn_finished => return,
    };
    written catch |err| return traced("test_row", err);
    line.writer.writeByte('\n') catch |err| return traced("test_row", err);
    file.writeStreamingAll(io_mod.getIo(), line.written()) catch |err| traced("test_row", err);
}

/// Writes where a card event of the main agent's that the screen will draw
/// came from, `source`, to the file `FX_TEST_TUI_ROWS` names: one JSON line,
/// `{"call":...,"event":...,"source":...}`, as it is queued.
pub fn testSource(event: types.ToolLifecycleEvent, source: []const u8) void {
    const call_id = switch (event) {
        .provisional => |value| value.id.call_id,
        .authoritative_started => |value| value.id.call_id,
        .progress => |value| value.id.call_id,
        .terminal => |value| value.id.call_id,
        .turn_finished => return,
    };
    testSourceLine(call_id, @tagName(event), source);
}

/// `testSource` for a progress text known by its call id only.
pub fn testSourceProgress(call_id: []const u8, source: []const u8) void {
    testSourceLine(call_id, "progress", source);
}

/// `testSource` for an edit's diff block.
pub fn testSourceDiff(call_id: []const u8, source: []const u8) void {
    testSourceLine(call_id, "diff_block", source);
}

fn testSourceLine(call_id: []const u8, event: []const u8, source: []const u8) void {
    const self = active() orelse return;
    const file = self.rows_file orelse return;
    var line: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer line.deinit();
    std.json.Stringify.value(.{ .call = call_id, .event = event, .source = source }, .{}, &line.writer) catch |err| return traced("test_source", err);
    line.writer.writeByte('\n') catch |err| return traced("test_source", err);
    self.rows_mutex.lockUncancelable(io_mod.getIo());
    defer self.rows_mutex.unlock(io_mod.getIo());
    file.writeStreamingAll(io_mod.getIo(), line.written()) catch |err| traced("test_source", err);
}

fn traced(what: []const u8, err: anyerror) void {
    debug_trace.logf("tui_messages", "event=message_dropped hook={s} err={s}", .{ what, @errorName(err) });
}

/// The person's prompt that starts the turn, for the served session's joiners: its text, then each
/// image, under one message id, as fx acp's `announcePromptTurn` sends a prompt to its other clients
/// and keeps it in the running copy. It comes before the turn's first update.
pub fn announcePrompt(reads: Reads, text: []const u8, images: []const types.ImageAttachment) void {
    const self = active() orelse return;
    const updates = turnOf(self, reads) orelse return;
    _ = announcePromptTo(updates, text, images) catch |err| traced("prompt", err);
}

/// `announcePrompt` for `updates`. Returns how many versions of its chunks it built. An image whose
/// file cannot be read is announced as a notice in its place, as fx acp does.
fn announcePromptTo(updates: *turn_updates.TurnUpdates, text: []const u8, images: []const types.ImageAttachment) !usize {
    if (text.len == 0 and images.len == 0) return 0;
    var message_id_storage: acp_types.MessageIdBuffer = undefined;
    const message_id = fx_messages.generateMessageId(&message_id_storage);
    const alloc = updates.alloc;
    const audience = updates.sink.hold();
    defer audience.release();
    var built: usize = 0;
    if (text.len > 0) built += try audience.deliverUserChunk(alloc, updates.session_id, .{ .sender = null, .message_id = message_id, .content = .{ .text = text } });
    for (images) |attachment| {
        var snapshot = image_attachments.loadVerifiedSnapshot(alloc, attachment, .{}) catch |err| {
            if (err == error.OutOfMemory) return err;
            debug_trace.logf("tui_messages", "prompt image unavailable id={d} err={s}", .{ attachment.id, @errorName(err) });
            var unavailable: [96]u8 = undefined;
            const notice = try std.mem.print(&unavailable, "Image #{d} unavailable", .{attachment.id});
            built += try audience.deliverUserChunk(alloc, updates.session_id, .{ .sender = null, .message_id = message_id, .content = .{ .text = notice } });
            continue;
        };
        defer snapshot.deinit(alloc);
        built += try audience.deliverUserChunk(alloc, updates.session_id, .{ .sender = null, .message_id = message_id, .content = .{ .image = .{
            .media_type = snapshot.media_type,
            .bytes = snapshot.bytes,
        } } });
    }
    return built;
}

/// The loop's event (`turn_messages.emit`).
pub fn emit(reads: Reads, event: agent_runtime.TurnEvent) void {
    const self = active() orelse return;
    const updates = turnOf(self, reads) orelse return;
    current_note = noteOf(event);
    defer current_note = null;
    turn_messages.emit(updates, hostOf(self), event) catch |err| traced("emit", err);
}

/// The note for the messages of one of the loop's events: the drawing event
/// they stand for, the TUI's own id for the call, and the facts only the
/// leader's own screen shows. Null for an event whose messages draw no card.
fn noteOf(event: agent_runtime.TurnEvent) ?tui_tool_reader.Note {
    const worker = switch (event) {
        .worker => |value| value,
        else => return null,
    };
    return switch (worker) {
        .tool_lifecycle => |lifecycle| switch (lifecycle) {
            .provisional => |value| .{ .kind = .provisional, .id = value.id, .local_target = value.local_target, .local_arguments_json = value.local_arguments_json, .local_label_value = value.local_label_value },
            .authoritative_started => |value| .{ .kind = .started, .id = value.id, .local_arguments_json = value.local_arguments_json, .local_display_target = value.local_display_target },
            .progress => |value| if (value.subagent_preview != null) .{ .kind = .preview, .id = value.id } else null,
            .terminal => |value| .{ .kind = .terminal, .id = value.id, .opened_target = if (value.result_memory) |memory| if (memory.opened_record) |record| record.target else null else null },
            .turn_finished => null,
        },
        .command_output_complete => |id| if (id) |value| .{ .kind = .output_complete, .id = value } else null,
        else => null,
    };
}

/// A call that starts to run: its card and `in_progress` update. Returns the
/// id its later updates go under, which lives until the turn ends.
pub fn startCall(reads: Reads, call: ToolCall) ?[]const u8 {
    const self = active() orelse return null;
    const updates = turnOf(self, reads) orelse return null;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const id = turn_messages.startCall(updates, hostOf(self), arena_state.allocator(), call) catch |err| {
        traced("start_call", err);
        return null;
    };
    // The published id lives in the turn's card table; "call_unknown" is static.
    return (updates.publishedCallId(call.id) catch null) orelse id;
}

/// A call's result. A file edit's completed update waits for its hand-off:
/// this returns what `TurnUpdates.completeToolCall` marks for it, which the
/// TUI puts on the call's result so the loop reaches
/// `publishDeferredCompletion`, as fx acp's does. Null for every other call.
pub fn completeCall(call: ToolCall, id: ?[]const u8, result: agent_runtime.ToolExecutionResult) ?agent_runtime.DeferredToolCompletion {
    const self = active() orelse return null;
    const updates = self.updates orelse return null;
    return updates.completeToolCall(call, id orelse return null, result).deferred_tool_completion;
}

/// A file edit's completed update, with the diff `keepCommittedDiff` kept
/// (`turn_messages.publishDeferredCompletion`): the loop's
/// `publish_deferred_tool_completion` hook, after the file's hand-off.
pub fn publishDeferredCompletion(completion: agent_runtime.DeferredToolCompletion) agent_runtime.TransportPublicationOutcome {
    const self = active() orelse return .published;
    const updates = self.updates orelse {
        debug_trace.logf("tui_messages", "event=message_dropped hook=deferred_completion err=NoTurn call_id={s}", .{completion.transport_id});
        return .failed;
    };
    return turn_messages.publishDeferredCompletion(updates, completion);
}

/// A call that failed to run, with the error the model reads.
pub fn failCall(tool_name: []const u8, id: ?[]const u8, failure: anyerror) void {
    const self = active() orelse return;
    const updates = self.updates orelse return;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const err_text = tool_result_errors.formatToolExecutionErrorJson(arena_state.allocator(), tool_name, failure) catch |err| return traced("fail_call", err);
    updates.sendToolCallError(id orelse return, err_text) catch |err| traced("fail_call", err);
}

/// A call that never ran: the loop refused it, or the tool's own checks failed it before it
/// ran. Its card's failed update, with the result the model got, as fx acp's
/// `record_tool_call_rejected` and `record_tool_call_failed` hooks send it
/// (`turn_messages.finishUnrunCall`).
pub fn finishUnrunCall(reads: Reads, how: turn_messages.UnrunCall, call: ToolCall, model_output: []const u8, display_output: ?[]const u8, command_result_json: ?[]const u8) void {
    const self = active() orelse return;
    const updates = turnOf(self, reads) orelse return;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    turn_messages.finishUnrunCall(updates, hostOf(self), arena_state.allocator(), how, call, model_output, display_output, command_result_json) catch |err| traced("unrun_call", err);
}

/// A file edit's committed diff (`turn_messages.keepCommittedDiff`).
pub fn keepCommittedDiff(lifecycle_id: types.ToolLifecycleId, path: []const u8, display_path: ?[]const u8, old_text: ?[]const u8, new_text: []const u8) void {
    const call_id = lifecycle_id.call_id;
    const self = active() orelse return;
    const updates = self.updates orelse return;
    // The change, which the TUI shows as the edit's diff block, and its counts for the edit's row.
    current_note = .{ .kind = .diff, .id = lifecycle_id };
    defer current_note = null;
    _ = turn_messages.keepCommittedDiff(updates, call_id, .{ .path = path, .old_text = old_text, .new_text = new_text }, display_path);
}

/// A chunk of a command's output.
pub fn commandOutput(lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, chunk: []const u8) void {
    const self = active() orelse return;
    const updates = self.updates orelse return;
    const id = lifecycle_id orelse return;
    current_note = .{ .kind = .output, .id = id };
    defer current_note = null;
    updates.sendCommandOutput(id.call_id, stream, chunk) catch |err| traced("command_output", err);
}

/// An MCP tool's progress.
pub fn mcpProgress(lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
    const self = active() orelse return;
    const updates = self.updates orelse return;
    current_note = .{ .kind = .mcp_progress, .id = lifecycle_id };
    defer current_note = null;
    updates.sendToolCallProgressText(lifecycle_id.call_id, text) catch |err| traced("mcp_progress", err);
}

fn cardId(updates: *turn_updates.TurnUpdates, call_id: []const u8) []const u8 {
    return (updates.publishedCallId(call_id) catch null) orelse call_id;
}

/// A web search's progress.
pub fn webSearchProgress(call_id: []const u8, progress: types.WebSearchProgress) void {
    const self = active() orelse return;
    const updates = self.updates orelse return;
    current_note = .{ .kind = .web_progress, .id = .{ .turn_id = 0, .call_id = call_id } };
    defer current_note = null;
    updates.sendWebSearchProgress(cardId(updates, call_id), progress) catch |err| traced("web_search_progress", err);
}

/// A web fetch's progress.
pub fn webFetchProgress(call_id: []const u8, progress: types.WebFetchProgress) void {
    const self = active() orelse return;
    const updates = self.updates orelse return;
    current_note = .{ .kind = .web_progress, .id = .{ .turn_id = 0, .call_id = call_id } };
    defer current_note = null;
    updates.sendWebFetchProgress(cardId(updates, call_id), progress) catch |err| traced("web_fetch_progress", err);
}

/// A compaction starts.
pub fn beginCompaction(reads: Reads) void {
    const self = active() orelse return;
    const updates = turnOf(self, reads) orelse return;
    self.compaction = turn_messages.beginCompaction(updates, hostOf(self));
}

/// The running compaction's summary or its saving started.
pub fn runCompaction(stage: compaction_activity.Stage) void {
    const self = active() orelse return;
    const updates = self.updates orelse return;
    turn_updates.compactionRunning(updates, self.compaction orelse return, stage);
}

/// The running compaction's one end.
pub fn settleCompaction(feedback: compaction_activity.Feedback) void {
    const self = active() orelse return;
    const updates = self.updates orelse return;
    turn_updates.compactionSettle(updates, self.compaction orelse return, feedback);
    self.compaction = null;
}

/// The turn's end: its open cards close (`turn_messages.endTurn`), and its messages' state goes.
pub fn endTurn(outcome: types.TurnPresentationOutcome, disposition: ?types.ProviderCompletionDisposition, cancel_requested: bool) void {
    const self = active() orelse return;
    self.turn_end = .{ .outcome = outcome, .disposition = disposition, .cancel_requested = cancel_requested };
    self.turn_mutex.lockUncancelable(io_mod.getIo());
    const updates = self.updates orelse {
        self.turn_mutex.unlock(io_mod.getIo());
        return;
    };
    self.updates = null;
    self.turn_mutex.unlock(io_mod.getIo());
    turn_messages.endTurn(updates, outcome, cancel_requested);
    updates.deinit();
    std.heap.c_allocator.destroy(updates);
    // Every card's state goes with its turn. The turn's last messages, its open cards' final
    // updates among them, went to the shadow and the joiners in `turn_messages.endTurn` above.
    {
        self.write_mutex.lockUncancelable(io_mod.getIo());
        defer self.write_mutex.unlock(io_mod.getIo());
        self.cards.turnEnds(std.heap.c_allocator);
    }
    endServedTurn(self);
}

/// A new turn's start: whatever an earlier turn left in the served session's running copy is
/// freed, as a turn's start empties it (`tests/tla/acp/AcpJoin.tla` Start). The save frees the copy
/// in its commit's hold (G4); a turn whose save failed, or that saved nothing, leaves its updates
/// there, and a joiner of the next turn must not get them.
fn beginServedTurn(self: *State) void {
    const served = self.served orelse return;
    const entry = served.holdSession(self.session_id orelse return) orelse return;
    defer served.releaseSession(entry);
    served.releaseCopyLocked(entry);
}

/// Forgets the ended turn's session id and served session.
fn endServedTurn(self: *State) void {
    if (self.session_id) |id| std.heap.c_allocator.free(id);
    self.session_id = null;
    self.served = null;
}

test "a unit test build makes no messages, and every hook does nothing" {
    try std.testing.expect(!enabled());
    endTurn(.completed, null, false);
    commandOutput(null, .stdout, "x");
}

/// A served session, one listed joiner that lists no extension and keeps what it is sent, and a
/// shadow state whose turn sends to both, as the TUI's turn does.
const TestTurn = struct {
    served: *ServedSession,
    /// Only compared by the served session, never used: the test closes no session.
    handle: session_adapter.Session = undefined,
    joiner_bytes: std.ArrayList(u8) = .empty,
    joiner_writer: frame_writer.Writer = undefined,
    state: State = .{},
    updates: turn_updates.TurnUpdates = undefined,
    /// What the test's managed executions say about every call's command.
    command_runs: bool = false,

    const session_id = "s-test";

    fn init(self: *TestTurn) !void {
        const alloc = std.testing.allocator;
        self.* = .{ .served = try ServedSession.create(alloc) };
        errdefer self.served.destroy();
        try self.served.publishSession(&self.handle, session_id, "/w");
        self.joiner_writer = .initCallback(self, writeJoiner);
        const member = try alloc.create(tui_served_session.Member);
        member.* = .{ .connection_id = connection.newConnectionId(), .writer = &self.joiner_writer, .extensions = .empty, .client_notices = false, .client_compaction = false };
        const entry = self.served.current.?;
        entry.audience.lockUncancelable(io_mod.getIo());
        defer entry.audience.unlock(io_mod.getIo());
        entry.joiners.members.ensureUnusedCapacity(alloc, 1) catch |err| {
            member.destroy(alloc);
            return err;
        };
        _ = entry.joiners.listLocked(member);
        self.state = .{ .reads = testReads(self), .served = self.served, .session_id = try alloc.dupe(u8, session_id) };
        self.updates = .{ .alloc = alloc, .session_id = session_id, .sink = .{ .context = &self.state, .vtable = &sink_vtable }, .command_running = commandRunning };
    }

    fn deinit(self: *TestTurn) void {
        const alloc = std.testing.allocator;
        self.updates.deinit();
        self.state.cards.deinit(std.heap.c_allocator);
        alloc.free(self.state.session_id.?);
        _ = self.served.retireSession(&self.handle);
        self.served.destroy();
        self.joiner_bytes.deinit(alloc);
    }

    fn writeJoiner(raw: ?*anyopaque, frame: []const u8) !void {
        const self: *TestTurn = @ptrCast(@alignCast(raw.?));
        try self.joiner_bytes.appendSlice(std.testing.allocator, frame);
    }

    fn testReads(self: *TestTurn) Reads {
        return .{
            .context = self,
            .tool_registry = noTools,
            .mcp_tool = noMcpTool,
            .history = noHistory,
            .draw = .{ .ctx = self, .text = drawNothing, .semantic = null },
            .served = self.served,
            .session_id = sessionIdOf,
            .command_running = commandRuns,
            .cards = testCards(self),
        };
    }

    /// Cards the tests do not look at: the reader reads each card message and draws nothing.
    fn testCards(self: *TestTurn) tui_tool_reader.Draw {
        return .{
            .ctx = self,
            .lifecycle = noCardLifecycle,
            .command_output = noCardOutput,
            .command_output_complete = noCardOutputComplete,
            .mcp_progress = noCardMcpProgress,
            .web_fetch_progress = noCardWebFetchProgress,
            .web_search_progress = noCardWebSearchProgress,
            .diff_block = noCardDiff,
            .words = .{ .ctx = self, .describe_active = describeNothing, .describe_completed = describeNothing, .describe_denied = describeDeniedNothing },
            .registry = .{ .tools = &.{} },
        };
    }

    fn noCardLifecycle(_: *anyopaque, _: types.ToolLifecycleEvent) anyerror!void {}
    fn noCardOutput(_: *anyopaque, _: types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}
    fn noCardOutputComplete(_: *anyopaque, _: types.ToolLifecycleId) anyerror!void {}
    fn noCardMcpProgress(_: *anyopaque, _: types.ToolLifecycleId, _: []const u8) anyerror!void {}
    fn noCardWebFetchProgress(_: *anyopaque, _: types.ToolLifecycleId, _: types.WebFetchProgress) anyerror!void {}
    fn noCardWebSearchProgress(_: *anyopaque, _: types.ToolLifecycleId, _: types.WebSearchProgress) anyerror!void {}
    fn noCardDiff(_: *anyopaque, _: types.ToolLifecycleId, _: tui_tool_reader.FileChangeView) anyerror!void {}

    fn describeNothing(_: *anyopaque, _: Allocator, _: ToolCall, _: ?[]const u8, _: bool) anyerror![]const u8 {
        return "";
    }

    fn describeDeniedNothing(_: *anyopaque, _: Allocator, _: ToolCall, _: ?[]const u8, _: []const u8, _: bool) anyerror![]const u8 {
        return "";
    }

    fn commandRuns(context: *anyopaque, _: []const u8) bool {
        const self: *TestTurn = @ptrCast(@alignCast(context));
        return self.command_runs;
    }

    fn noTools(_: *anyopaque) tool_dispatch.Registry {
        return .{ .tools = &.{} };
    }

    fn noMcpTool(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8) ?types.McpToolName {
        return null;
    }

    fn noHistory(_: *anyopaque) []const types.HistoryTurn {
        return &.{};
    }

    fn drawNothing(_: *anyopaque, _: []const u8) anyerror!void {}

    fn sessionIdOf(_: *anyopaque) ?[]const u8 {
        return session_id;
    }

    /// The running copy's entries of the served session.
    fn copyEntries(self: *TestTurn) []const session_join.RunningCopy.Entry {
        return self.served.current.?.running_copy.entries.items;
    }
};

test "a turn with a tool call stores both versions of its card in the served copy, and the joiner gets its own with the session's id" {
    var turn: TestTurn = undefined;
    try turn.init();
    defer turn.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    _ = try turn_messages.startCall(&turn.updates, hostOf(&turn.state), arena_state.allocator(), .{ .id = "call_1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" });
    if (!connection.follow_supported) return;
    var card: ?session_join.RunningCopy.Entry = null;
    for (turn.copyEntries()) |entry| switch (entry.need) {
        .extension => |extension| if (extension == .tool_call) {
            card = entry;
        },
        else => {},
    };
    const kept = card orelse return error.TestCardNotKept;
    try std.testing.expect(std.mem.find(u8, kept.with, "sh.fx/toolCall") != null);
    try std.testing.expect(std.mem.find(u8, kept.without.?, "sh.fx/toolCall") == null);
    // The joiner lists no extension: it gets the card without the extension, under the real id.
    try std.testing.expect(std.mem.find(u8, turn.joiner_bytes.items, "\"tool_call\"") != null);
    try std.testing.expect(std.mem.find(u8, turn.joiner_bytes.items, "sh.fx/toolCall") == null);
    try std.testing.expect(std.mem.find(u8, turn.joiner_bytes.items, "\"sessionId\":\"s-test\"") != null);
    try std.testing.expect(std.mem.find(u8, turn.joiner_bytes.items, "\"sessionId\":\"tui\"") == null);
}

test "the TUI's prompt reaches a listed joiner once and stays first in the served copy, and the joiner is counted" {
    var turn: TestTurn = undefined;
    try turn.init();
    defer turn.deinit();
    const built = try announcePromptTo(&turn.updates, "Find the bug.", &.{});
    if (!connection.follow_supported) return;
    try std.testing.expectEqual(@as(usize, 1), built);
    const entries = turn.copyEntries();
    try std.testing.expect(entries.len == 1);
    try std.testing.expectEqualStrings("Find the bug.", entries[0].chunk.?.content.text);
    try std.testing.expect(std.mem.find(u8, turn.joiner_bytes.items, "\"user_message_chunk\"") != null);
    try std.testing.expect(std.mem.find(u8, turn.joiner_bytes.items, "Find the bug.") != null);
    try std.testing.expect(std.mem.find(u8, turn.joiner_bytes.items, "\"sessionId\":\"s-test\"") != null);
}

test "a running command's held bytes wait for its next chunk, so a listed joiner gets the character whole" {
    var turn: TestTurn = undefined;
    try turn.init();
    defer turn.deinit();
    turn.command_runs = true;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    _ = try turn_messages.startCall(&turn.updates, hostOf(&turn.state), arena_state.allocator(), .{ .id = "call_1", .name = "shell", .arguments_json = "{\"command\":\"printf\"}" });
    // The command's first chunk ends inside "\u{e9}"; its card gets its final update while the
    // command still runs (a yield); its next chunk completes the character.
    try turn.updates.sendCommandOutput("call_1", .stdout, "a\xc3");
    try turn.updates.finishCommandOutput("call_1");
    try turn.updates.sendCommandOutput("call_1", .stdout, "\xa9b");
    if (!connection.follow_supported) return;
    try std.testing.expect(std.mem.find(u8, turn.joiner_bytes.items, "\u{e9}b") != null);
}

test "the TUI's turn reaches nobody only with no shadow and no joiner" {
    var turn: TestTurn = undefined;
    try turn.init();
    defer turn.deinit();
    const sink: turn_sink.Sink = .{ .context = &turn.state, .vtable = &sink_vtable };
    {
        const held = sink.hold();
        defer held.release();
        try std.testing.expect(!held.reachedNobody());
    }
    // No shadow: the listed joiner still takes the turn's messages.
    turn.state.reads = null;
    {
        const held = sink.hold();
        defer held.release();
        try std.testing.expect(!held.reachedNobody());
    }
    const entry = turn.served.current.?;
    {
        entry.audience.lockUncancelable(io_mod.getIo());
        defer entry.audience.unlock(io_mod.getIo());
        entry.joiners.closeLocked(std.testing.allocator, entry.id);
    }
    const held = sink.hold();
    defer held.release();
    try std.testing.expect(held.reachedNobody());
}

test "a joiner of the turn after a failed save gets nothing of the earlier turn" {
    var turn: TestTurn = undefined;
    try turn.init();
    defer turn.deinit();
    _ = try announcePromptTo(&turn.updates, "First turn.", &.{});
    // The first turn's save fails: its commit hold ends without a commit, so the copy keeps it.
    turn.served.holdForCommit(&turn.handle).finish(false);
    if (connection.follow_supported) try std.testing.expect(turn.copyEntries().len == 1);
    // The next turn's messages are made, as `turnOf` makes them, and it sends its prompt.
    turn.updates.deinit();
    beginServedTurn(&turn.state);
    turn.updates = .{ .alloc = std.testing.allocator, .session_id = TestTurn.session_id, .sink = .{ .context = &turn.state, .vtable = &sink_vtable }, .command_running = commandRunning };
    _ = try announcePromptTo(&turn.updates, "Second turn.", &.{});
    if (!connection.follow_supported) return;
    const entries = turn.copyEntries();
    try std.testing.expect(entries.len == 1);
    try std.testing.expectEqualStrings("Second turn.", entries[0].chunk.?.content.text);
}

test "a call that the loop refused gets its failed update with the refusal's text at once" {
    var turn: TestTurn = undefined;
    try turn.init();
    defer turn.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{ .id = "call_bad_1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" };
    try turn_messages.finishUnrunCall(&turn.updates, hostOf(&turn.state), arena, .rejected, call, "{\"error\":{\"code\":\"invalid_shell_request\"}}", null, null);
    if (!connection.follow_supported) return;
    const bytes = turn.joiner_bytes.items;
    const card = std.mem.find(u8, bytes, "\"tool_call\"") orelse return error.TestNoCard;
    const failed = std.mem.find(u8, bytes, "\"status\":\"failed\"") orelse return error.TestNoFailedUpdate;
    try std.testing.expect(card < failed);
    try std.testing.expect(std.mem.find(u8, bytes, "invalid_shell_request") != null);
    // One final update: a second refusal of the same call sends nothing.
    const before = bytes.len;
    try turn_messages.finishUnrunCall(&turn.updates, hostOf(&turn.state), arena, .rejected, call, "again", null, null);
    try std.testing.expectEqual(before, turn.joiner_bytes.items.len);
}

test "takes gives the answers of the rule it had before it called memberTakes, for every Need" {
    if (comptime !connection.follow_supported) return error.SkipZigTest;
    const before = struct {
        fn takes(need: turn_sink.Need) bool {
            return switch (need) {
                .none => true,
                .extension => |extension| listed_extensions.contains(extension),
                .notices, .compaction => true,
                .prompt_chunk => |chunk| chunk.listed and chunk.sender != null,
                .steer_chunk => |chunk| chunk.listed and !chunk.steer_input,
                .context_text => false,
                .fx_text_notice => |text| text.notices and listed_extensions.contains(.fx_text) == text.listed,
                .tool_card => |card| listed_extensions.contains(.tool_call) == card.tool_call and
                    (listed_extensions.contains(.tool_call) and listed_extensions.contains(.tool_presentation)) == card.presentation,
                .except_sender => true,
            };
        }
    };
    var needs: std.ArrayList(turn_sink.Need) = .empty;
    defer needs.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;
    try needs.appendSlice(alloc, &.{ .none, .notices, .compaction });
    for (std.enums.values(sh_fx.Extension)) |extension| try needs.append(alloc, .{ .extension = extension });
    const senders = [_]connection.ConnectionId{ connection.no_connection, 1, 7 };
    for ([_]bool{ true, false }) |flag| {
        try needs.append(alloc, .{ .prompt_chunk = .{ .listed = flag, .sender = null } });
        for (senders) |sender| try needs.append(alloc, .{ .prompt_chunk = .{ .listed = flag, .sender = sender } });
        for ([_]bool{ true, false }) |steer_input| try needs.append(alloc, .{ .steer_chunk = .{ .listed = flag, .steer_input = steer_input } });
        for ([_]bool{ true, false }) |fx_text| try needs.append(alloc, .{ .context_text = .{ .listed = flag, .fx_text = fx_text } });
        for ([_]bool{ true, false }) |notices| try needs.append(alloc, .{ .fx_text_notice = .{ .notices = notices, .listed = flag } });
        for ([_]bool{ true, false }) |presentation| try needs.append(alloc, .{ .tool_card = .{ .tool_call = flag, .presentation = presentation } });
    }
    for (senders) |sender| try needs.append(alloc, .{ .except_sender = sender });

    var seen = std.EnumSet(std.meta.Tag(turn_sink.Need)).empty;
    for (needs.items) |need| {
        seen.insert(std.meta.activeTag(need));
        try std.testing.expectEqual(before.takes(need), takes(need));
    }
    try std.testing.expect(seen.eql(.full));
}
