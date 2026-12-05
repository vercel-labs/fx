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
const tool_dispatch = @import("../../libfx/lib.zig").tool_dispatch;
const catalog_state = @import("../../libfx/lib.zig").catalog_state;
const tool_result_errors = @import("../../libfx/lib.zig").tool_result_errors;
const fx_messages = @import("../../protocol/libfx/fx_messages.zig");
const tui_reply_reader = @import("tui_reply_reader.zig");
const tui_tool_reader = @import("tui_tool_reader.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;

/// What only the TUI knows for a turn's messages: its tool registry and the
/// MCP tool a call runs, for a call's card, its history, for the next
/// compaction's number, and where the reply the messages carry is drawn.
pub const Reads = struct {
    context: *anyopaque,
    tool_registry: *const fn (context: *anyopaque) tool_dispatch.Registry,
    mcp_tool: *const fn (context: *anyopaque, arena: Allocator, name: []const u8, arguments_json: []const u8) ?types.McpToolName,
    history: *const fn (context: *anyopaque) []const types.HistoryTurn,
    draw: tui_reply_reader.Draw,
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
    .write_each = sinkDeliver,
    .deliver_user_chunk = sinkDeliverUserChunk,
    .keep_progress = sinkKeepProgress,
    .any_lists = sinkAnyLists,
    .lacks = sinkLacks,
    .reached_nobody = sinkReachedNobody,
};

fn stateOf(context: *anyopaque) *State {
    return @ptrCast(@alignCast(context));
}

fn sinkHold(context: *anyopaque) void {
    stateOf(context).write_mutex.lockUncancelable(io_mod.getIo());
}

fn sinkRelease(context: *anyopaque) void {
    stateOf(context).write_mutex.unlock(io_mod.getIo());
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

/// Whether the shadow's client takes the `with` params of a message that
/// needs `need`, by fx acp's rule for a member (`memberTakes` in
/// src/acp/server.zig) for a client that shows notices and compactions and
/// sends no prompt of its own here.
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

/// One message, in the version the shadow's client takes. The caller holds the sink.
fn sinkDeliver(context: *anyopaque, alloc: Allocator, method: []const u8, need: turn_sink.Need, with: []const u8, without: ?[]const u8) anyerror!void {
    const self = stateOf(context);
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

/// The TUI's own prompts and steers are its own: no other client gets them from it here.
fn sinkDeliverUserChunk(_: *anyopaque, _: Allocator, _: []const u8, _: turn_sink.UserChunk) anyerror!usize {
    return 0;
}

fn sinkKeepProgress(_: *anyopaque, _: []const u8) void {}

fn sinkAnyLists(_: *anyopaque, extension: sh_fx.Extension) bool {
    return listed_extensions.contains(extension);
}

fn sinkLacks(_: *anyopaque, need: turn_sink.Need) bool {
    return !takes(need);
}

fn sinkReachedNobody(_: *anyopaque) bool {
    return false;
}

/// The running turn's messages, made at its first hook. `reads` is kept for the turn.
fn turnOf(self: *State, reads: ?Reads) ?*turn_updates.TurnUpdates {
    self.turn_mutex.lockUncancelable(io_mod.getIo());
    defer self.turn_mutex.unlock(io_mod.getIo());
    if (reads) |value| self.reads = value;
    if (self.updates) |updates| return updates;
    const updates = std.heap.c_allocator.create(turn_updates.TurnUpdates) catch return null;
    updates.* = .{
        .alloc = std.heap.c_allocator,
        .session_id = "tui",
        .sink = .{ .context = self, .vtable = &sink_vtable },
        .command_running = commandRunning,
    };
    self.updates = updates;
    return updates;
}

/// The TUI's commands keep no held output for the shadow.
fn commandRunning(_: *turn_updates.TurnUpdates, _: []const u8) bool {
    return false;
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
    // Every card's state goes with its turn.
    self.write_mutex.lockUncancelable(io_mod.getIo());
    defer self.write_mutex.unlock(io_mod.getIo());
    self.cards.turnEnds(std.heap.c_allocator);
}

test "a unit test build makes no messages, and every hook does nothing" {
    try std.testing.expect(!enabled());
    endTurn(.completed, null, false);
    commandOutput(null, .stdout, "x");
}
