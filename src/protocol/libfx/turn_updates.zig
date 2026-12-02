//! A turn's messages to the clients of its session, and what the turn keeps
//! to send them: its tool-call cards, its commands' held output, its message
//! id, its progress, its compaction, and its edits' diffs. Every message goes
//! through the turn's sink (`sink.zig`). The fx host fills the rest of a
//! turn's work around it in `src/acp/prompt.zig`.
const std = @import("std");
const std_builtin = @import("builtin");
const io_mod = @import("../../libfx/lib.zig").io_mod;
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const types = @import("../../libfx/lib.zig").types;
const agent_runtime = @import("../../libfx/lib.zig").agent_runtime;
const display_width = @import("../../libfx/lib.zig").display_width;
const compaction_activity = @import("../../libfx/lib.zig").compaction_activity;
const command_output_content = @import("../../libfx/lib.zig").command_output_content;
const file_mutation_contract = @import("../../libfx/lib.zig").file_mutation_contract;
const tool_presentation = @import("../../libfx/lib.zig").tool_presentation;
const tool_result_errors = @import("../../libfx/lib.zig").tool_result_errors;
const acp_types = @import("../acp/types.zig");
const turn_sink = @import("sink.zig");
const connection = @import("connection.zig");
const fx_messages = @import("fx_messages.zig");
const tool_call_presentation = @import("tool_call_presentation.zig");
const CommandOutputText = @import("command_output_text.zig").CommandOutputText;

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const mapToolKind = tool_call_presentation.mapToolKind;

/// Where an announced tool-call card stands. A card is open until ACP sends
/// its final update; a provider-executed search waits for its terminal
/// lifecycle event instead of a tool result.
pub const ToolCallCard = enum {
    open,
    awaiting_provider_terminal,
    finished,
};

/// What one call's command output holds back, per stream.
const CommandOutputTail = struct {
    /// Owned.
    call_id: []u8,
    streams: std.EnumArray(command_output_content.Stream, CommandOutputText) = .initFill(.{}),

    fn held(self: *const CommandOutputTail) bool {
        for (self.streams.values) |output| {
            if (output.pending_len > 0) return true;
        }
        return false;
    }
};

const PublishedToolCall = struct {
    card: ToolCallCard,
    state: enum { announcing, published, failed } = .announcing,
    err: anyerror = error.Unexpected,
};

pub const AgentMessageKind = enum {
    assistant,
    operational,
};

/// A compaction a turn runs, as ACP v1's compaction updates report it
/// (`tests/tla/acp/AcpTurnEvents.tla` Lifecycle).
pub const LiveCompaction = struct {
    operation: compaction_activity.OperationId,
    /// The number the compaction gets once it is saved, which makes its id
    /// the one a replay gives it.
    number: usize,
    /// When the compaction began, in milliseconds: the start of its done line's time.
    began_ms: i64,
    /// `in_progress` went out: its summary or its saving started.
    started: bool = false,
};

/// A committed edit's diff, owned, for its call's completed update.
pub const CommittedDiff = struct {
    call_id: []u8,
    path: []u8,
    old_text: ?[]u8,
    new_text: []u8,

    pub fn view(self: CommittedDiff) acp_types.ToolDiff {
        return .{ .path = self.path, .old_text = self.old_text, .new_text = self.new_text };
    }

    pub fn deinit(self: CommittedDiff, alloc: Allocator) void {
        alloc.free(self.call_id);
        alloc.free(self.path);
        if (self.old_text) |text| alloc.free(text);
        alloc.free(self.new_text);
    }
};

pub const TurnUpdates = struct {
    alloc: Allocator,
    session_id: []const u8,
    /// Where the turn's messages go.
    sink: turn_sink.Sink,
    /// Whether the host still runs the command of `call_id`, whose held output then waits for
    /// its next bytes (`finishCommandOutput`).
    command_running: *const fn (updates: *TurnUpdates, call_id: []const u8) bool,
    /// Tool-call IDs already announced with a pending update, and where each
    /// card stands. Keys are owned copies of provider call ids so the ID
    /// stays stable from permission review through execution, and are freed
    /// only in `deinit` at turn end (`RULES.md` R3.9).
    published_tool_calls: std.StringHashMapUnmanaged(PublishedToolCall) = .empty,
    published_tool_calls_mutex: std.Io.Mutex = .init,
    /// Calls whose command output ended partway through a character. A
    /// command's worker thread sends its output, and keeps sending after
    /// `yield_time_ms` while the turn goes on, so this list has its own lock.
    /// The output path never touches `published_tool_calls`. A card's final
    /// update takes `command_output_mutex` and then, once it is released,
    /// `published_tool_calls_mutex`; no code holds one while it takes the other.
    command_output_tails: std.ArrayList(CommandOutputTail) = .empty,
    command_output_mutex: std.Io.Mutex = .init,
    published_tool_calls_cond: std.Io.Condition = .init,
    on_pending_wait: if (std_builtin.is_test) ?*const fn (?*anyopaque) void else void = if (std_builtin.is_test) null else {},
    on_pending_wait_ctx: if (std_builtin.is_test) ?*anyopaque else void = if (std_builtin.is_test) null else {},
    message_id: acp_types.MessageIdBuffer = undefined,
    message_kind: ?AgentMessageKind = null,
    /// The turn's progress, which `_sh.fx/session/turn_progress` sends whole
    /// each time it changes. Its provider is owned.
    progress: fx_messages.TurnProgress = .{},
    /// The params the last `_sh.fx/session/turn_progress` sent, owned, so a
    /// report that changes nothing sends nothing.
    progress_sent: ?[]u8 = null,
    /// The compaction the turn runs, for ACP v1's compaction updates.
    compaction: ?LiveCompaction = null,
    next_compaction_operation: u64 = 1,
    /// Committed edits' diffs, owned, each waiting for its call's completed
    /// update (`publishDeferredToolCompletion`).
    committed_diffs: std.ArrayList(CommittedDiff) = .empty,

    /// Frees the turn's tool-call state: it sends each call's held character
    /// escaped, as a finished call's output would, and frees the published
    /// cards. The host first detaches the turn from its commands' output, so
    /// no output reaches a freed turn.
    pub fn deinit(self: *TurnUpdates) void {
        const io = io_mod.getIo();
        {
            self.published_tool_calls_mutex.lockUncancelable(io);
            defer self.published_tool_calls_mutex.unlock(io);
            var keys = self.published_tool_calls.keyIterator();
            while (keys.next()) |key| self.alloc.free(key.*);
            self.published_tool_calls.deinit(self.alloc);
        }
        if (self.progress.provider) |provider| self.alloc.free(provider);
        self.progress.provider = null;
        if (self.progress_sent) |sent| self.alloc.free(sent);
        self.progress_sent = null;
        for (self.committed_diffs.items) |diff| {
            debug_trace.logf("acp", "dropped tool call diff call_id={s}: its call never got a completed update", .{diff.call_id});
            diff.deinit(self.alloc);
        }
        self.committed_diffs.deinit(self.alloc);
        // Taken only after the card lock is released, so the two never nest.
        self.command_output_mutex.lockUncancelable(io);
        defer self.command_output_mutex.unlock(io);
        while (self.command_output_tails.pop()) |popped| {
            var tail = popped;
            defer self.alloc.free(tail.call_id);
            for (&tail.streams.values) |*output| {
                if (output.pending_len == 0) continue;
                const text = output.finish(self.alloc) catch |err| {
                    debug_trace.logf("acp", "held command output dropped at turn end call_id={s} err={s}", .{ tail.call_id, @errorName(err) });
                    continue;
                };
                defer self.alloc.free(text);
                self.sendToolCallOutputText(tail.call_id, text) catch |err| {
                    debug_trace.logf("acp", "held command output not sent at turn end call_id={s} err={s}", .{ tail.call_id, @errorName(err) });
                };
            }
        }
        self.command_output_tails.deinit(self.alloc);
    }

    pub fn hasPublishedToolCall(self: *TurnUpdates, tool_call_id: []const u8) bool {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        const entry = self.published_tool_calls.get(tool_call_id) orelse return false;
        return entry.state == .published;
    }
    fn awaitPublishedToolCallLocked(self: *TurnUpdates, call_id: []const u8) !?[]const u8 {
        while (self.published_tool_calls.getEntry(call_id)) |entry| {
            switch (entry.value_ptr.state) {
                .announcing => {
                    if (comptime std_builtin.is_test) {
                        if (self.on_pending_wait) |hook| hook(self.on_pending_wait_ctx);
                    }
                    self.published_tool_calls_cond.waitUncancelable(io_mod.getIo(), &self.published_tool_calls_mutex);
                },
                .published => return entry.key_ptr.*,
                .failed => return entry.value_ptr.err,
            }
        }
        return null;
    }
    /// Keeps a committed edit's diff until the call's completed update.
    pub fn keepCommittedDiff(self: *TurnUpdates, call_id: []const u8, diff: acp_types.ToolDiff) !void {
        const owned: CommittedDiff = .{
            .call_id = try self.alloc.dupe(u8, call_id),
            .path = try self.alloc.dupe(u8, diff.path),
            .old_text = if (diff.old_text) |text| try self.alloc.dupe(u8, text) else null,
            .new_text = try self.alloc.dupe(u8, diff.new_text),
        };
        errdefer owned.deinit(self.alloc);
        try self.committed_diffs.append(self.alloc, owned);
    }
    /// The kept diff of `call_id`, which the caller then owns.
    pub fn takeCommittedDiff(self: *TurnUpdates, call_id: []const u8) ?CommittedDiff {
        for (self.committed_diffs.items, 0..) |diff, i| {
            if (std.mem.eql(u8, diff.call_id, call_id)) return self.committed_diffs.orderedRemove(i);
        }
        return null;
    }
    pub fn updateParams(self: *TurnUpdates, update_json: []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeSessionUpdate(&out.writer, self.session_id, update_json);
        return try out.toOwnedSlice();
    }
    /// Sends one `session/update` to every audience member, the owner first.
    /// Each member gets the same bytes, and the turn's copy keeps them.
    pub fn sendUpdate(self: *TurnUpdates, update_json: []const u8) !void {
        const params = try self.updateParams(update_json);
        defer self.alloc.free(params);
        const audience = self.sink.hold();
        defer audience.release();
        try audience.deliver(self.alloc, "session/update", .none, params, null);
    }

    /// What a pending tool-call card shows. Borrowed.
    pub const Card = struct {
        call_id: []const u8,
        /// A provider-executed search, whose card waits for its terminal lifecycle event.
        provider_search: bool,
        name: []const u8,
        title: []const u8,
        kind: acp_types.ToolCallKind,
        raw_input: ?std.json.Value,
        meta: acp_types.ToolCallMeta,
    };

    /// The id `call_id`'s card was announced under, or null when it has no card yet. Waits while
    /// another thread announces it, and returns the error its announcement failed with.
    pub fn publishedCallId(self: *TurnUpdates, call_id: []const u8) !?[]const u8 {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        return self.awaitPublishedToolCallLocked(call_id);
    }

    /// Announces `card` with a pending update to every client, and returns the id it is
    /// published under, which the turn owns. A second announcement of the same call waits for
    /// the first and returns its id.
    pub fn announceToolCall(self: *TurnUpdates, arena: Allocator, card: Card) ![]const u8 {
        // The card with and without `_meta`. Each member takes the one its own
        // `sh.fx/toolCall` setting asks for, and the turn's copy keeps both.
        // Without `follow_supported` no follower takes the other card, so only
        // the owner's is built. Both are built before the call is reserved, so
        // a failed build leaves no announcing entry for a lookup to wait on.
        const owner_meta: ?bool = if (comptime connection.follow_supported) null else owner: {
            const audience = self.sink.hold();
            defer audience.release();
            break :owner !audience.lacks(.{ .extension = .tool_call });
        };
        const with_params: ?[]u8 = if (owner_meta orelse true)
            try self.pendingCardParams(arena, card.call_id, card.name, card.title, card.kind, card.raw_input, card.meta)
        else
            null;
        defer if (with_params) |params| self.alloc.free(params);
        const without_params: ?[]u8 = if (!(owner_meta orelse false))
            try self.pendingCardParams(arena, card.call_id, card.name, card.title, card.kind, card.raw_input, null)
        else
            null;
        defer if (without_params) |params| self.alloc.free(params);

        const card_state: ToolCallCard = if (card.provider_search)
            .awaiting_provider_terminal
        else
            .open;
        const owned_id = blk: {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            if (try self.awaitPublishedToolCallLocked(card.call_id)) |published| return published;
            try self.published_tool_calls.ensureUnusedCapacity(self.alloc, 1);
            const id_copy = try self.alloc.dupe(u8, card.call_id);
            self.published_tool_calls.putAssumeCapacity(id_copy, .{ .card = card_state, .state = .announcing });
            break :blk id_copy;
        };

        const sent: anyerror!void = sent: {
            const audience = self.sink.hold();
            defer audience.release();
            const delivered = if (owner_meta != null)
                audience.deliver(self.alloc, "session/update", .none, (with_params orelse without_params).?, null)
            else
                audience.deliver(self.alloc, "session/update", .{ .extension = .tool_call }, with_params.?, without_params.?);
            delivered catch |err| break :sent err;
            // A closed client's writer drops the card without an error. A card that reached
            // no client was never announced, so its id is not published.
            if (audience.reachedNobody()) break :sent error.BrokenPipe;
            break :sent {};
        };
        if (sent) |_| {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            if (self.published_tool_calls.getPtr(owned_id)) |entry| entry.state = .published;
            self.published_tool_calls_cond.broadcast(io_mod.getIo());
            self.published_tool_calls_mutex.unlock(io_mod.getIo());
            return owned_id;
        } else |err| {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            if (self.published_tool_calls.getPtr(owned_id)) |entry| {
                entry.state = .failed;
                entry.err = err;
            }
            self.published_tool_calls_cond.broadcast(io_mod.getIo());
            self.published_tool_calls_mutex.unlock(io_mod.getIo());
            return err;
        }
    }

    /// The params of a pending tool-call card, with `meta` or without. The
    /// caller frees them.
    fn pendingCardParams(
        self: *TurnUpdates,
        arena: Allocator,
        call_id: []const u8,
        name: []const u8,
        title: []const u8,
        kind: acp_types.ToolCallKind,
        raw_input: ?std.json.Value,
        meta: ?acp_types.ToolCallMeta,
    ) ![]u8 {
        var card: std.Io.Writer.Allocating = .init(arena);
        defer card.deinit();
        fx_messages.writeToolCall(&card.writer, call_id, name, title, kind, .pending, raw_input, meta) catch return error.OutOfMemory;
        return self.updateParams(card.writer.buffered());
    }
    pub fn sendProviderTerminal(
        self: *TurnUpdates,
        tool_call_id: []const u8,
        outcome: types.ToolOutcome,
        result: ?[]const u8,
        /// Whether the completed or failed update carries `result` itself.
        shows_result: bool,
    ) !void {
        const card = blk: {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            const entry = self.published_tool_calls.get(tool_call_id) orelse return;
            if (entry.state != .published) return;
            break :blk entry.card;
        };
        if (card != .awaiting_provider_terminal) return;
        const status = providerTerminalStatus(outcome.kind) orelse return;

        const detail = if (shows_result) result else null;
        switch (status) {
            .completed => try self.sendToolCallCompletedWithCommandResult(tool_call_id, detail orelse "Web search completed", null),
            .failed => try self.sendToolCallErrorWithCommandResult(tool_call_id, detail orelse "Web search failed", null),
            .pending, .in_progress => unreachable,
        }
    }
    pub fn finalUpdateSent(self: *TurnUpdates, tool_call_id: []const u8) bool {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        const entry = self.published_tool_calls.get(tool_call_id) orelse return false;
        return entry.state == .published and entry.card == .finished;
    }
    pub fn markCardFinished(self: *TurnUpdates, tool_call_id: []const u8) void {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        if (self.published_tool_calls.getPtr(tool_call_id)) |entry| {
            if (entry.state == .published) entry.card = .finished;
        }
    }
    /// Sends a final failed update for every announced card that never got
    /// one. A cancel can stop a step before some of its calls run, and a
    /// failed or paused turn can end with a provider search still announced,
    /// so the turn's end is the last point where the client can learn that.
    pub fn finishOpenToolCalls(self: *TurnUpdates, text: []const u8) void {
        var open_ids: std.ArrayList([]const u8) = .empty;
        defer open_ids.deinit(self.alloc);
        {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            var cards = self.published_tool_calls.iterator();
            while (cards.next()) |entry| {
                if (entry.value_ptr.state != .published or entry.value_ptr.card == .finished) continue;
                open_ids.append(self.alloc, entry.key_ptr.*) catch |err| {
                    debug_trace.logf("acp", "tool call card finish list truncated call_id={s} err={s}", .{ entry.key_ptr.*, @errorName(err) });
                    break;
                };
            }
        }
        for (open_ids.items) |call_id| {
            self.sendToolCallError(call_id, text) catch |err| {
                debug_trace.logf("acp", "tool call card left open call_id={s} err={s}", .{ call_id, @errorName(err) });
            };
        }
    }
    /// Shows a subagent's report on the call that sent its work, after that
    /// call's own result.
    pub fn sendReportUpdate(self: *TurnUpdates, tool_call_id: []const u8, text: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeToolCallUpdate(&out.writer, tool_call_id, .completed, text);
        try self.sendUpdate(out.writer.buffered());
    }
    pub fn sendToolCallProgressText(self: *TurnUpdates, tool_call_id: []const u8, text: ?[]const u8) !void {
        const plain = if (text) |value| try stripAnsiAlloc(self.alloc, value) else null;
        defer if (plain) |value| if (text) |original| {
            if (value.ptr != original.ptr) self.alloc.free(value);
        };
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeToolCallUpdate(&out.writer, tool_call_id, .in_progress, plain);
        try self.sendUpdate(out.writer.buffered());
    }
    pub fn sendToolCallOutputText(self: *TurnUpdates, tool_call_id: []const u8, text: []const u8) !void {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) self.alloc.free(plain);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeToolCallContentUpdate(&out.writer, tool_call_id, plain);
        try self.sendUpdate(out.writer.buffered());
    }
    pub fn sendWebSearchProgress(self: *TurnUpdates, tool_call_id: []const u8, progress: types.WebSearchProgress) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try writeWebSearchProgressUpdate(self.alloc, &out.writer, tool_call_id, progress);
        try self.sendUpdate(out.writer.buffered());
    }
    pub fn sendWebFetchProgress(self: *TurnUpdates, tool_call_id: []const u8, progress: types.WebFetchProgress) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try writeWebFetchProgressUpdate(self.alloc, &out.writer, tool_call_id, progress);
        try self.sendUpdate(out.writer.buffered());
    }
    /// Sends one chunk of a command's output as content, holding back a
    /// character the chunk cuts off. Runs on the command's worker thread.
    /// No status: a yielded `run` can print after its card completed, and a status would reopen it.
    pub fn sendCommandOutput(self: *TurnUpdates, call_id: []const u8, stream: command_output_content.Stream, chunk: []const u8) !void {
        const io = io_mod.getIo();
        self.command_output_mutex.lockUncancelable(io);
        defer self.command_output_mutex.unlock(io);
        const held = self.commandOutputTailIndex(call_id);
        if (held == null and std.unicode.utf8ValidateSlice(chunk)) return self.sendToolCallOutputText(call_id, chunk);
        const index = held orelse index: {
            const owned_id = try self.alloc.dupe(u8, call_id);
            errdefer self.alloc.free(owned_id);
            try self.command_output_tails.append(self.alloc, .{ .call_id = owned_id });
            break :index self.command_output_tails.items.len - 1;
        };
        const tail = &self.command_output_tails.items[index];
        const text = try tail.streams.getPtr(stream).append(self.alloc, chunk);
        defer self.alloc.free(text);
        if (!tail.held()) self.alloc.free(self.command_output_tails.swapRemove(index).call_id);
        if (text.len > 0) try self.sendToolCallOutputText(call_id, text);
    }
    /// Sends what a call's command output held back, escaped, once its
    /// output ends or its card gets its final update. A yielded command that
    /// still runs keeps its held character: its next bytes complete it, and
    /// `deinitPublishedToolCalls` sends what is left at the turn's end.
    pub fn finishCommandOutput(self: *TurnUpdates, call_id: []const u8) !void {
        if (self.command_running(self, call_id)) return;
        const io = io_mod.getIo();
        self.command_output_mutex.lockUncancelable(io);
        defer self.command_output_mutex.unlock(io);
        const index = self.commandOutputTailIndex(call_id) orelse return;
        var tail = self.command_output_tails.swapRemove(index);
        defer self.alloc.free(tail.call_id);
        for (&tail.streams.values) |*output| {
            if (output.pending_len == 0) continue;
            const text = try output.finish(self.alloc);
            defer self.alloc.free(text);
            try self.sendToolCallOutputText(call_id, text);
        }
    }
    /// Caller holds `command_output_mutex`.
    fn commandOutputTailIndex(self: *const TurnUpdates, call_id: []const u8) ?usize {
        for (self.command_output_tails.items, 0..) |tail, index| {
            if (std.mem.eql(u8, tail.call_id, call_id)) return index;
        }
        return null;
    }
    pub fn sendToolCallCompletedWithCommandResult(self: *TurnUpdates, tool_call_id: []const u8, result_text: ?[]const u8, command_result_json: ?[]const u8) !void {
        try self.sendToolCallCompletedWithDiff(tool_call_id, null, result_text, command_result_json);
    }
    /// A shell call's command result, parsed for `sh.fx/commandResult`. The
    /// core hands it over as JSON in fx's own names; one that doesn't parse is
    /// left out of the update, and fx logs why.
    fn parsedCommandResult(arena: std.mem.Allocator, tool_call_id: []const u8, json: ?[]const u8) ?acp_types.CommandResult {
        const text = json orelse return null;
        return fx_messages.parseCommandResult(arena, text) catch |err| {
            debug_trace.logf("acp", "sh.fx/commandResult left out of tool call {s}: its command result did not parse err={s}", .{ tool_call_id, @errorName(err) });
            return null;
        };
    }
    pub fn sendToolCallCompletedWithDiff(self: *TurnUpdates, tool_call_id: []const u8, diff: ?acp_types.ToolDiff, result_text: ?[]const u8, command_result_json: ?[]const u8) !void {
        // The output a command still holds back goes out before its card's final update.
        try self.finishCommandOutput(tool_call_id);
        var arena_state: std.heap.ArenaAllocator = .init(self.alloc);
        defer arena_state.deinit();
        // Without `follow_supported` only the owner's result is built; it takes a command result only when it lists one.
        if (comptime !connection.follow_supported) {
            const lists_result = owner: {
                const audience = self.sink.hold();
                defer audience.release();
                break :owner !audience.lacks(.{ .extension = .command_result });
            };
            const command_result = if (lists_result) parsedCommandResult(arena_state.allocator(), tool_call_id, command_result_json) else null;
            var out: std.Io.Writer.Allocating = .init(self.alloc);
            defer out.deinit();
            try acp_types.writeToolCallUpdateWithDiff(&out.writer, tool_call_id, .completed, diff, result_text, command_result);
            try self.sendUpdate(out.writer.buffered());
            self.markCardFinished(tool_call_id);
            return;
        }
        const command_result = parsedCommandResult(arena_state.allocator(), tool_call_id, command_result_json);
        var with_result: std.Io.Writer.Allocating = .init(self.alloc);
        defer with_result.deinit();
        try acp_types.writeToolCallUpdateWithDiff(&with_result.writer, tool_call_id, .completed, diff, result_text, command_result);
        var without_result: std.Io.Writer.Allocating = .init(self.alloc);
        defer without_result.deinit();
        try acp_types.writeToolCallUpdateWithDiff(&without_result.writer, tool_call_id, .completed, diff, result_text, null);
        const with_params = try self.updateParams(with_result.writer.buffered());
        defer self.alloc.free(with_params);
        const without_params = try self.updateParams(without_result.writer.buffered());
        defer self.alloc.free(without_params);
        {
            const audience = self.sink.hold();
            defer audience.release();
            // A member takes the result when its own `sh.fx/commandResult` setting asks for it.
            try audience.deliver(self.alloc, "session/update", .{ .extension = .command_result }, with_params, without_params);
        }
        self.markCardFinished(tool_call_id);
    }
    pub fn sendToolCallError(self: *TurnUpdates, tool_call_id: []const u8, err_text: []const u8) !void {
        try self.sendToolCallErrorWithCommandResult(tool_call_id, err_text, null);
    }
    pub fn sendToolCallErrorWithCommandResult(self: *TurnUpdates, tool_call_id: []const u8, err_text: []const u8, command_result_json: ?[]const u8) !void {
        // The output a command still holds back goes out before its card's final update.
        try self.finishCommandOutput(tool_call_id);
        var arena_state: std.heap.ArenaAllocator = .init(self.alloc);
        defer arena_state.deinit();
        // Without `follow_supported` only the owner's result is built; it takes a command result only when it lists one.
        if (comptime !connection.follow_supported) {
            const lists_result = owner: {
                const audience = self.sink.hold();
                defer audience.release();
                break :owner !audience.lacks(.{ .extension = .command_result });
            };
            const command_result = if (lists_result) parsedCommandResult(arena_state.allocator(), tool_call_id, command_result_json) else null;
            var out: std.Io.Writer.Allocating = .init(self.alloc);
            defer out.deinit();
            try acp_types.writeToolCallUpdateWithCommandResult(&out.writer, tool_call_id, .failed, err_text, command_result);
            try self.sendUpdate(out.writer.buffered());
            self.markCardFinished(tool_call_id);
            return;
        }
        const command_result = parsedCommandResult(arena_state.allocator(), tool_call_id, command_result_json);
        var with_result: std.Io.Writer.Allocating = .init(self.alloc);
        defer with_result.deinit();
        try acp_types.writeToolCallUpdateWithCommandResult(&with_result.writer, tool_call_id, .failed, err_text, command_result);
        var without_result: std.Io.Writer.Allocating = .init(self.alloc);
        defer without_result.deinit();
        try acp_types.writeToolCallUpdateWithCommandResult(&without_result.writer, tool_call_id, .failed, err_text, null);
        const with_params = try self.updateParams(with_result.writer.buffered());
        defer self.alloc.free(with_params);
        const without_params = try self.updateParams(without_result.writer.buffered());
        defer self.alloc.free(without_params);
        {
            const audience = self.sink.hold();
            defer audience.release();
            // A member takes the result when its own `sh.fx/commandResult` setting asks for it.
            try audience.deliver(self.alloc, "session/update", .{ .extension = .command_result }, with_params, without_params);
        }
        self.markCardFinished(tool_call_id);
    }

    /// Sends a finished call's final update, or, for a committed file edit,
    /// leaves it to `publishDeferredToolCompletion`, which sends it with the
    /// edit's diff. Returns the result the turn goes on with.
    pub fn completeToolCall(
        self: *TurnUpdates,
        call: ToolCall,
        acp_id: []const u8,
        result: ToolExecutionResult,
    ) ToolExecutionResult {
        const shell_text = tool_call_presentation.shellUpdateContentText(
            self.alloc,
            call.name,
            result.display_output orelse result.model_output,
        ) catch null;
        defer if (shell_text) |text| self.alloc.free(text);
        const output_text = shell_text orelse toolUpdateContentText(result);
        if (result.status == .failure) {
            self.sendToolCallErrorWithCommandResult(
                acp_id,
                output_text,
                result.command_result_json,
            ) catch {};
            return result;
        }
        if (file_mutation_contract.isToolName(call.name) and
            result.committed_file_handoff != null)
        {
            var deferred = result;
            deferred.deferred_tool_completion = .{
                .transport_id = acp_id,
                .content_text = output_text,
                .command_result_json = result.command_result_json,
            };
            return deferred;
        }
        self.sendToolCallCompletedWithCommandResult(
            acp_id,
            output_text,
            result.command_result_json,
        ) catch {};
        return result;
    }
};

fn providerTerminalStatus(outcome: types.ToolOutcomeKind) ?acp_types.ToolCallStatus {
    return switch (outcome) {
        .completed => .completed,
        .denied, .cancelled, .failed => .failed,
        .deferred => null,
    };
}

fn writeWebSearchProgressUpdate(alloc: Allocator, writer: *std.Io.Writer, tool_call_id: []const u8, progress: types.WebSearchProgress) !void {
    const text = try tool_presentation.formatWebSearchProgressPlain(alloc, progress);
    defer alloc.free(text);
    try acp_types.writeToolCallUpdate(writer, tool_call_id, .in_progress, text);
}

fn writeWebFetchProgressUpdate(alloc: Allocator, writer: *std.Io.Writer, tool_call_id: []const u8, progress: types.WebFetchProgress) !void {
    const text = try tool_presentation.formatWebFetchProgressPlain(alloc, progress);
    defer alloc.free(text);
    try acp_types.writeToolCallUpdate(writer, tool_call_id, .in_progress, text);
}

pub fn toolUpdateContentText(result: ToolExecutionResult) []const u8 {
    return tool_call_presentation.toolUpdateContentText(
        result.status == .failure,
        if (result.status == .failure) (result.display_output orelse result.model_output) else result.model_output,
    );
}

const Osc8Link = struct {
    uri: []const u8,
    end: usize,
};

/// Parses an OSC-8 hyperlink sequence (`ESC ]8;params;uri ST`) starting at
/// `index`. An empty uri marks the end of a hyperlink span.
fn parseOsc8Link(text: []const u8, index: usize) ?Osc8Link {
    if (!std.mem.startsWith(u8, text[index..], "\x1b]8;")) return null;
    const end = display_width.ansiSequenceEnd(text, index);
    var body_end = end;
    if (body_end > index and text[body_end - 1] == 0x07) {
        body_end -= 1;
    } else if (body_end >= index + 2 and text[body_end - 2] == 0x1b and text[body_end - 1] == '\\') {
        body_end -= 2;
    }
    const body_start = index + "\x1b]8;".len;
    if (body_end < body_start) return null;
    const body = text[body_start..body_end];
    const separator = std.mem.findScalar(u8, body, ';') orelse return null;
    return .{ .uri = body[separator + 1 ..], .end = end };
}

/// Removes ANSI escape sequences so ACP clients receive Markdown-compatible
/// text. OSC-8 hyperlinks become Markdown links so their targets survive the
/// conversion. Returns the original slice when no escape byte is present;
/// callers free the result only when it differs from the input.
pub fn stripAnsiAlloc(alloc: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, text, 0x1b) == null) return text;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var open_link_uri: ?[]const u8 = null;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            if (parseOsc8Link(text, index)) |link| {
                if (link.uri.len > 0) {
                    if (open_link_uri == null) {
                        try out.append(alloc, '[');
                        open_link_uri = link.uri;
                    }
                } else if (open_link_uri) |uri| {
                    try appendMarkdownLinkClose(alloc, &out, uri);
                    open_link_uri = null;
                }
                index = link.end;
            } else {
                index = display_width.ansiSequenceEnd(text, index);
            }
        } else {
            try out.append(alloc, text[index]);
            index += 1;
        }
    }
    // A link left open by a chunk boundary still closes with its target so
    // the emitted Markdown stays balanced.
    if (open_link_uri) |uri| try appendMarkdownLinkClose(alloc, &out, uri);
    return try out.toOwnedSlice(alloc);
}

fn appendMarkdownLinkClose(alloc: Allocator, out: *std.ArrayList(u8), uri: []const u8) !void {
    try out.appendSlice(alloc, "](");
    try out.appendSlice(alloc, uri);
    try out.append(alloc, ')');
}

test "provider terminal status maps only terminal outcomes" {
    try std.testing.expectEqual(acp_types.ToolCallStatus.completed, providerTerminalStatus(.completed).?);
    try std.testing.expectEqual(acp_types.ToolCallStatus.failed, providerTerminalStatus(.failed).?);
    try std.testing.expectEqual(acp_types.ToolCallStatus.failed, providerTerminalStatus(.denied).?);
    try std.testing.expectEqual(acp_types.ToolCallStatus.failed, providerTerminalStatus(.cancelled).?);
    try std.testing.expect(providerTerminalStatus(.deferred) == null);
}

test "acp exposes web_search progress updates" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try writeWebSearchProgressUpdate(alloc, &out.writer, "call_search", .{ .results_received = .{
        .query = "current news",
        .result_count = 4,
    } });

    try std.testing.expect(std.mem.find(u8, out.written(), "\"toolCallId\":\"call_search\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"status\":\"in_progress\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "Found 4 results for current news") != null);
    try std.testing.expectEqual(acp_types.ToolCallKind.search, mapToolKind("web_search"));
}

test "ACP tool notifications preserve UTF-8 for clipped and unsafe output" {
    const alloc = std.testing.allocator;
    var model_output: [202]u8 = undefined;
    @memset(model_output[0..199], 'x');
    model_output[199] = 0xc3;
    model_output[200] = 0xa9;
    model_output[201] = 'z';

    const preview = toolUpdateContentText(.{
        .status = .failure,
        .model_output = model_output[0..],
    });
    try std.testing.expectEqual(@as(usize, 199), preview.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(preview));

    const unsafe_preview = toolUpdateContentText(.{
        .status = .success,
        .model_output = "command output: \xff",
    });
    try std.testing.expectEqualStrings(
        "binary or non-utf8 tool output omitted",
        unsafe_preview,
    );
    try std.testing.expect(std.unicode.utf8ValidateSlice(unsafe_preview));

    for ([_][]const u8{ preview, unsafe_preview }, 0..) |content, index| {
        var update: std.Io.Writer.Allocating = .init(alloc);
        defer update.deinit();
        try acp_types.writeToolCallUpdate(
            &update.writer,
            if (index == 0) "call_clipped" else "call_unsafe",
            if (index == 0) .failed else .completed,
            content,
        );

        var params: std.Io.Writer.Allocating = .init(alloc);
        defer params.deinit();
        try acp_types.writeSessionUpdate(
            &params.writer,
            "session_1",
            update.written(),
        );

        var notification: std.Io.Writer.Allocating = .init(alloc);
        defer notification.deinit();
        try notification.writer.writeAll(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":",
        );
        try notification.writer.writeAll(params.written());
        try notification.writer.writeByte('}');

        try std.testing.expect(std.unicode.utf8ValidateSlice(notification.written()));
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            alloc,
            notification.written(),
            .{},
        );
        defer parsed.deinit();
    }
}

test "ACP tool updates preserve typed permission failures without truncation" {
    const alloc = std.testing.allocator;
    const payload = try tool_result_errors.toolPermissionDeniedJson(alloc, "run_command", .permission_required);
    defer alloc.free(payload);

    const output_text = toolUpdateContentText(.{
        .status = .failure,
        .model_output = payload,
    });

    try std.testing.expectEqualStrings(payload, output_text);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, output_text, .{});
    defer parsed.deinit();
    const error_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("tool_permission_denied", error_obj.get("type").?.string);
    try std.testing.expectEqualStrings("run_command", error_obj.get("tool_name").?.string);
    try std.testing.expectEqualStrings("permission_required", error_obj.get("reason").?.string);
    try std.testing.expect(error_obj.get("denied").?.bool);
}

test "stripAnsiAlloc returns the original slice for clean text and strips escapes" {
    const alloc = std.testing.allocator;
    const clean = "plain **markdown** text\n";
    const untouched = try stripAnsiAlloc(alloc, clean);
    try std.testing.expect(untouched.ptr == clean.ptr);

    const stripped = try stripAnsiAlloc(alloc, "\x1b[31mred\x1b[0m and \x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\");
    defer alloc.free(stripped);
    try std.testing.expectEqualStrings("red and [link](https://example.com)", stripped);
    try std.testing.expect(std.mem.find(u8, stripped, "\x1b") == null);
}

test "stripAnsiAlloc drops an escape with intermediate bytes whole" {
    const alloc = std.testing.allocator;
    // Command output that resets its style as `tput sgr0` does.
    const stripped = try stripAnsiAlloc(alloc, "Build failed\x1b(B\x1b[m\n");
    defer alloc.free(stripped);
    try std.testing.expectEqualStrings("Build failed\n", stripped);
}

test "stripAnsiAlloc converts OSC-8 hyperlinks with params and BEL terminators" {
    const alloc = std.testing.allocator;
    const with_params = try stripAnsiAlloc(alloc, "\x1b]8;id=fx-1;https://ziglang.org/download/\x1b\\Zig downloads\x1b]8;;\x1b\\ ready");
    defer alloc.free(with_params);
    try std.testing.expectEqualStrings("[Zig downloads](https://ziglang.org/download/) ready", with_params);

    const bel_terminated = try stripAnsiAlloc(alloc, "\x1b]8;;https://example.com\x07docs\x1b]8;;\x07");
    defer alloc.free(bel_terminated);
    try std.testing.expectEqualStrings("[docs](https://example.com)", bel_terminated);

    const unterminated = try stripAnsiAlloc(alloc, "\x1b]8;;https://example.com\x1b\\split chunk");
    defer alloc.free(unterminated);
    try std.testing.expectEqualStrings("[split chunk](https://example.com)", unterminated);
}
