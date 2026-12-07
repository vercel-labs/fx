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
const route_recovery_status = @import("../../libfx/lib.zig").route_recovery_status;
const agent_runtime = @import("../../libfx/lib.zig").agent_runtime;
const display_width = @import("../../libfx/lib.zig").display_width;
const compaction_activity = @import("../../libfx/lib.zig").compaction_activity;
const command_output_content = @import("../../libfx/lib.zig").command_output_content;
const file_mutation_contract = @import("../../libfx/lib.zig").file_mutation_contract;
const tool_presentation = @import("../../libfx/lib.zig").tool_presentation;
const tool_result_errors = @import("../../libfx/lib.zig").tool_result_errors;
const sh_fx = @import("../fx/sh_fx.zig");
const host_target = @import("../../libfx/lib.zig").host_target;
const activity_status = @import("../../libfx/lib.zig").activity_status;
const auth_runtime = @import("../../libfx/lib.zig").auth_runtime;
const acp_types = @import("../acp/types.zig");
const turn_sink = @import("sink.zig");
const connection = @import("connection.zig");
const fx_messages = @import("fx_messages.zig");
const tool_call_presentation = @import("tool_call_presentation.zig");
const CommandOutputText = @import("command_output_text.zig").CommandOutputText;
const diff_mod = @import("../../libfx/lib.zig").agent_runtime.file_change;
const jsonrpc = @import("../jsonrpc.zig");
const writeJsonStr = jsonrpc.writeJsonStr;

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
    /// Provisional cards: rows that stream before their call starts, which only members that
    /// list `sh.fx/toolPresentation` get. Apart from `published_tool_calls`, so no other client
    /// ever gets an update for them. Keys are owned. Under `published_tool_calls_mutex`.
    provisional_cards: std.StringHashMapUnmanaged(ProvisionalCard) = .empty,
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
    /// The id of the message that took the reply's last text, which a restart names as the text
    /// it drops. Null before the reply's first text, and after a restart.
    reply_message_id: ?acp_types.MessageIdBuffer = null,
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
            var provisional = self.provisional_cards.iterator();
            while (provisional.next()) |entry| {
                self.alloc.free(entry.key_ptr.*);
                entry.value_ptr.free(self.alloc);
            }
            self.provisional_cards.deinit(self.alloc);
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
            var streams = tail.streams.iterator();
            while (streams.next()) |entry| {
                if (entry.value.pending_len == 0) continue;
                const sent = entry.value.finishWithBytes(self.alloc) catch |err| {
                    debug_trace.logf("acp", "held command output dropped at turn end call_id={s} err={s}", .{ tail.call_id, @errorName(err) });
                    continue;
                };
                defer sent.deinit(self.alloc);
                self.sendCommandOutputText(tail.call_id, entry.key, sent.text, sent.bytes) catch |err| {
                    debug_trace.logf("acp", "held command output not sent at turn end call_id={s} err={s}", .{ tail.call_id, @errorName(err) });
                };
            }
        }
        self.command_output_tails.deinit(self.alloc);
    }

    /// Whether `tool_call_id` has a card a member that lists `sh.fx/toolPresentation` knows: a
    /// published card or a provisional one.
    fn hasPresentedCard(self: *TurnUpdates, tool_call_id: []const u8) bool {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        if (self.provisional_cards.contains(tool_call_id)) return true;
        const entry = self.published_tool_calls.get(tool_call_id) orelse return false;
        return entry.state == .published;
    }

    /// Whether some member takes a card's presentation, so a message only it reads is worth building.
    pub fn anyTakesPresentation(self: *TurnUpdates) bool {
        const audience = self.sink.hold();
        defer audience.release();
        return audience.anyLists(.tool_presentation);
    }

    /// Sends `params` to each member that lists `sh.fx/toolCall` and `sh.fx/toolPresentation`.
    fn deliverPresented(self: *TurnUpdates, update_json: []const u8) !void {
        const params = try self.updateParams(update_json);
        defer self.alloc.free(params);
        const audience = self.sink.hold();
        defer audience.release();
        try audience.deliver(self.alloc, "session/update", .{ .tool_card = .{ .tool_call = true, .presentation = true } }, params, null);
    }

    /// What a provisional card last told its members: its activity, a static name, and its
    /// target, the provider's label and the tool the model invoked, owned.
    const ProvisionalCard = struct {
        activity: ?[]const u8,
        target: ?[]u8,
        provider_label: ?[]u8 = null,
        invoked_tool: ?[]u8 = null,

        fn free(self: ProvisionalCard, alloc: Allocator) void {
            if (self.target) |value| alloc.free(value);
            if (self.provider_label) |value| alloc.free(value);
            if (self.invoked_tool) |value| alloc.free(value);
        }

        /// Whether `presentation` tells its members what this card last told them.
        fn says(self: ProvisionalCard, presentation: acp_types.ToolPresentation) bool {
            return sameText(self.activity, presentation.activity) and sameText(self.target, presentation.target) and
                sameText(self.provider_label, presentation.provider_label) and sameText(self.invoked_tool, presentation.invoked_tool);
        }

        fn sameText(a: anytype, b: ?[]const u8) bool {
            const left: ?[]const u8 = a;
            if (left == null or b == null) return left == null and b == null;
            return std.mem.eql(u8, left.?, b.?);
        }
    };

    /// Whether `call_id` has a provisional card, which the call's own card replaces.
    pub fn hasProvisionalCard(self: *TurnUpdates, call_id: []const u8) bool {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        return self.provisional_cards.contains(call_id);
    }

    /// Announces a provisional card for a row whose call's arguments still stream, to each
    /// member that lists `sh.fx/toolPresentation`; a later announcement of the same row sends
    /// its activity and target only when one of them changed. Other members get nothing.
    /// `card.presentation` must be set, and its `activity` must be a static name.
    pub fn announceProvisionalCard(self: *TurnUpdates, arena: Allocator, card: Card) !void {
        const presentation = card.presentation.?;
        const first = blk: {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            if (self.provisional_cards.getPtr(card.call_id)) |known| {
                if (known.says(presentation)) return;
            }
            var told: ProvisionalCard = .{ .activity = presentation.activity, .target = null };
            errdefer told.free(self.alloc);
            if (presentation.target) |value| told.target = try self.alloc.dupe(u8, value);
            if (presentation.provider_label) |value| told.provider_label = try self.alloc.dupe(u8, value);
            if (presentation.invoked_tool) |value| told.invoked_tool = try self.alloc.dupe(u8, value);
            if (self.provisional_cards.getPtr(card.call_id)) |known| {
                known.free(self.alloc);
                known.* = told;
                break :blk false;
            }
            try self.provisional_cards.ensureUnusedCapacity(self.alloc, 1);
            const id = try self.alloc.dupe(u8, card.call_id);
            self.provisional_cards.putAssumeCapacity(id, told);
            break :blk true;
        };
        var update: std.Io.Writer.Allocating = .init(arena);
        defer update.deinit();
        if (first) {
            var meta = card.meta;
            meta.presentation = presentation;
            fx_messages.writeToolCall(&update.writer, card.call_id, card.name, card.title, card.kind, .pending, card.raw_input, meta) catch return error.OutOfMemory;
        } else {
            try acp_types.writeToolPresentationUpdate(&update.writer, card.call_id, .{
                .activity = presentation.activity,
                .target = presentation.target,
                .provider_label = presentation.provider_label,
                .invoked_tool = presentation.invoked_tool,
            });
        }
        try self.deliverPresented(update.writer.buffered());
    }

    /// Sends an edit's file change, as facts, to each member that lists `sh.fx/toolPresentation`:
    /// its path, the path fx's terminal shows for it when the host names one, its counts, its
    /// preview as fx's terminal shows it, and its review rows as Ctrl+O shows them, within `diff.max_review_bytes` of rows. Rows that would make one update pass
    /// `diff.max_review_wire_bytes` go on in later updates of their own, in `reviewRows`, and each
    /// part but the last says `reviewContinues`, so no frame passes the reader's limit. Only a row
    /// whose own update would pass that budget is left out, with every row after it; the first
    /// part's `reviewTruncated` and `reviewOmittedRows` count what the row limit and that row left
    /// out. Each part is a message of its own, so a member that joins between two parts gets the
    /// earlier ones from the turn's copy and the later ones live. A call without a card sends
    /// nothing. Display only: a change fx cannot read is traced and dropped.
    pub fn sendFileChange(self: *TurnUpdates, tool_call_id: []const u8, path: []const u8, display_path: ?[]const u8, old_text: ?[]const u8, new_text: []const u8) !void {
        if (!self.hasPresentedCard(tool_call_id)) return;
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const preview = diff_mod.buildBoundedPreview(arena, old_text orelse "", new_text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return debug_trace.logf("acp", "dropped a file change for ACP: call_id={s}: {s}", .{ tool_call_id, @errorName(err) }),
        };
        const review = diff_mod.captureReviewFacts(arena, old_text, new_text, diff_mod.max_review_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return debug_trace.logf("acp", "dropped a file change for ACP: call_id={s}: {s}", .{ tool_call_id, @errorName(err) }),
        };
        const room = self.partRoom(tool_call_id);
        const sent_rows = try sentReviewRows(review.rows, try laterReviewPartStartBytes(tool_call_id), room);
        const omitted = review.omitted_rows + (review.rows.len - sent_rows);

        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        const w = &out.writer;
        try writeToolCallMetaStart(w, tool_call_id);
        try w.writeAll("\"diff\":{");
        try acp_types.writeSystemTextField(w, "path", path);
        if (display_path) |shown| {
            try w.writeByte(',');
            try acp_types.writeSystemTextField(w, "displayPath", shown);
        }
        // No text before means the file did not exist: fx's terminal words a new empty file's
        // change as "empty file" and an unchanged file's as "no content changes".
        if (old_text == null) try w.writeAll(",\"created\":true");
        try w.print(",\"additions\":{d},\"deletions\":{d},\"truncated\":{s},\"preview\":[", .{ preview.additions, preview.deletions, if (preview.truncated) "true" else "false" });
        var wrote = false;
        for (preview.lines) |line| {
            const op = diffRowOp(line.op) orelse continue;
            if (wrote) try w.writeByte(',');
            wrote = true;
            try acp_types.writeDiffRow(w, op, line.old_line, line.new_line, line.text, null);
        }
        try w.writeAll("],\"review\":[");
        var row: std.Io.Writer.Allocating = .init(arena);
        var first_part = true;
        var part_rows: usize = 0;
        for (review.rows[0..sent_rows]) |fact| {
            const op = diffRowOp(fact.op) orelse continue;
            row.clearRetainingCapacity();
            try writeReviewRow(&row.writer, op, fact);
            const separator: usize = @intFromBool(part_rows > 0);
            // A later part that holds no row yet takes this one: `sentReviewRows` kept only rows it can hold.
            if (out.written().len + separator + row.written().len > room and (first_part or part_rows > 0)) {
                try endReviewPart(w, first_part, omitted, true);
                try self.deliverPresented(out.written());
                out.clearRetainingCapacity();
                try writeToolCallMetaStart(w, tool_call_id);
                try w.writeAll("\"reviewRows\":[");
                first_part = false;
                part_rows = 0;
            }
            if (part_rows > 0) try w.writeByte(',');
            try w.writeAll(row.written());
            part_rows += 1;
        }
        try endReviewPart(w, first_part, omitted, false);
        try self.deliverPresented(out.written());
    }

    /// Sends a running card's progress, as facts, to each member that lists
    /// `sh.fx/toolPresentation`. A call without a card sends nothing.
    fn sendProgressFacts(self: *TurnUpdates, tool_call_id: []const u8, progress: acp_types.ToolProgress) !void {
        if (!self.hasPresentedCard(tool_call_id)) return;
        var update: std.Io.Writer.Allocating = .init(self.alloc);
        defer update.deinit();
        try acp_types.writeToolProgressUpdate(&update.writer, tool_call_id, progress);
        try self.deliverPresented(update.writer.buffered());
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

    /// `_sh.fx/session/turn_progress`, for a client that lists
    /// `sh.fx/turnProgress` (`tests/tla/acp/AcpTurnEvents.tla` OptIn).
    pub fn sendTurnProgress(self: *TurnUpdates) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try fx_messages.writeTurnProgressParams(&out.writer, self.session_id, self.progress);
        const audience = self.sink.hold();
        defer audience.release();
        // A joiner gets the latest progress from the copy, whether or not a member lists it now.
        audience.keepProgress(out.written());
        if (self.progress_sent) |sent| if (std.mem.eql(u8, sent, out.written())) return;
        // Nothing is sent, and progress_sent is not updated, when no member lists the extension.
        if (!audience.anyLists(.turn_progress)) return;
        try audience.writeEach(self.alloc, sh_fx.method.session_turn_progress, .{ .extension = .turn_progress }, out.written(), null);
        const sent = try self.alloc.dupe(u8, out.written());
        if (self.progress_sent) |old| self.alloc.free(old);
        self.progress_sent = sent;
    }

    /// `_sh.fx/session/model_call`, for each audience member that lists `sh.fx/modelCalls`.
    pub fn sendModelCall(self: *TurnUpdates, call: types.ModelCallRecord) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try fx_messages.writeModelCallParams(self.alloc, &out.writer, self.session_id, call);
        const audience = self.sink.hold();
        defer audience.release();
        try audience.deliver(self.alloc, sh_fx.method.session_model_call, .{ .extension = .model_calls }, out.written(), null);
    }

    /// One compaction update to the audience, under one lock. A member that lists
    /// `session.compaction` takes the update. A member that does not takes `done_line`, which only
    /// a completed compaction has, and nothing otherwise.
    fn deliverCompactionUpdate(
        self: *TurnUpdates,
        number: usize,
        status: acp_types.CompactionStatus,
        error_text: ?[]const u8,
        done_line: ?[]const u8,
    ) !void {
        var id: [32]u8 = undefined;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeCompactionUpdate(&out.writer, try acp_types.writeCompactionId(&id, number), status, error_text);
        const with = try self.updateParams(out.written());
        defer self.alloc.free(with);
        const audience = self.sink.hold();
        defer audience.release();
        const without = if (done_line) |text| self.doneLineParams(audience, text) else null;
        defer if (without) |params| self.alloc.free(params);
        try audience.deliver(self.alloc, "session/update", .compaction, with, without);
    }

    /// The params of the done line for the members that do not list `session.compaction`. Null
    /// when the line cannot be built, which is logged. The caller holds the audience.
    fn doneLineParams(self: *TurnUpdates, audience: turn_sink.Held, text: []const u8) ?[]u8 {
        var fresh: acp_types.MessageIdBuffer = undefined;
        const message_id = self.fallbackMessageId(audience, &fresh, .compaction);
        return self.agentTextParams(message_id, text) catch |err| {
            debug_trace.logf("acp", "dropped a compaction's done line reason={s}", .{@errorName(err)});
            return null;
        };
    }

    /// The params of a `session/update` that carries `update_json`. The caller frees them.
    pub fn assistantMessageId(self: *TurnUpdates) []const u8 {
        return self.messageId(.assistant);
    }

    pub fn operationalMessageId(self: *TurnUpdates) []const u8 {
        return self.messageId(.operational);
    }

    /// The message id for a text that a member without `need` reads as a message. The operational
    /// id when some member lacks `need`, else a fresh id in `fresh`, which leaves the owner's id
    /// state unchanged. The caller holds the audience lock.
    fn fallbackMessageId(self: *TurnUpdates, audience: turn_sink.Held, fresh: *acp_types.MessageIdBuffer, need: turn_sink.Need) []const u8 {
        if (audience.lacks(need)) return self.operationalMessageId();
        return fx_messages.generateMessageId(fresh);
    }

    fn messageId(self: *TurnUpdates, kind: AgentMessageKind) []const u8 {
        if (self.message_kind != kind) {
            _ = fx_messages.generateMessageId(&self.message_id);
            self.message_kind = kind;
        }
        return &self.message_id;
    }

    /// Sends agent text to every member. `error.BrokenPipe` when it reached nobody, because
    /// every client closed its output: each caller traces the text it dropped (R3.8) and
    /// goes on.
    pub fn sendAgentText(self: *TurnUpdates, message_id: []const u8, text: []const u8) !void {
        const params = try self.agentTextParams(message_id, text);
        defer self.alloc.free(params);
        const audience = self.sink.hold();
        defer audience.release();
        try audience.deliver(self.alloc, "session/update", .none, params, null);
        if (audience.reachedNobody()) return error.BrokenPipe;
    }

    /// Sends a chunk of the model's reply. When taking out its escape sequences changed it, a
    /// member that lists `sh.fx/rawText` also gets the chunk's raw text, as the model sent it.
    pub fn sendReplyText(self: *TurnUpdates, message_id: []const u8, text: []const u8) !void {
        const stripped = try stripAnsiAlloc(self.alloc, text);
        defer if (stripped.ptr != text.ptr) self.alloc.free(stripped);
        if (std.mem.eql(u8, stripped, text)) return self.sendAgentText(message_id, text);
        var marked_update: std.Io.Writer.Allocating = .init(self.alloc);
        defer marked_update.deinit();
        try acp_types.writeRawTextChunk(&marked_update.writer, message_id, stripped, text);
        const marked = try self.updateParams(marked_update.writer.buffered());
        defer self.alloc.free(marked);
        const plain = try self.agentTextParams(message_id, text);
        defer self.alloc.free(plain);
        const audience = self.sink.hold();
        defer audience.release();
        try audience.deliver(self.alloc, "session/update", .{ .extension = .raw_text }, marked, plain);
        if (audience.reachedNobody()) return error.BrokenPipe;
    }

    /// Sends text that fx wrote, not the model: a member that lists `sh.fx/fxText` gets the chunk
    /// with its kind, every other member the plain chunk.
    pub fn sendFxText(self: *TurnUpdates, message_id: []const u8, text: []const u8, kind: sh_fx.FxTextKind) !void {
        const marked = try self.textParams(message_id, text, .{ .fx_text = .{ .kind = kind } });
        defer self.alloc.free(marked);
        const plain = try self.agentTextParams(message_id, text);
        defer self.alloc.free(plain);
        const audience = self.sink.hold();
        defer audience.release();
        try audience.deliver(self.alloc, "session/update", .{ .extension = .fx_text }, marked, plain);
        if (audience.reachedNobody()) return error.BrokenPipe;
    }

    /// The params of an agent text chunk, with ANSI stripped. The caller frees them.
    fn agentTextParams(self: *TurnUpdates, message_id: []const u8, text: []const u8) ![]u8 {
        return self.textParams(message_id, text, .plain);
    }

    /// How a text chunk is marked in its `_meta`.
    const TextMark = union(enum) {
        plain,
        /// A context notice's chunk, which carries `sh.fx/contextNotice`.
        context_notice,
        /// A context notice's chunk for a client that lists both marks: `sh.fx/contextNotice`, and
        /// `sh.fx/fxText` with its kind.
        context_fx_text: acp_types.FxTextMeta,
        /// Text fx wrote, which carries `sh.fx/fxText` with its kind.
        fx_text: acp_types.FxTextMeta,
    };

    /// The params of an agent text chunk, with ANSI stripped and marked by `mark`. The caller
    /// frees them.
    fn textParams(self: *TurnUpdates, message_id: []const u8, text: []const u8, mark: TextMark) ![]u8 {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) self.alloc.free(plain);
        var update: std.Io.Writer.Allocating = .init(self.alloc);
        defer update.deinit();
        switch (mark) {
            .plain => try acp_types.writeAgentMessageChunk(&update.writer, message_id, plain),
            .context_notice => try acp_types.writeContextNoticeChunk(&update.writer, message_id, plain),
            .fx_text => |meta| try acp_types.writeFxTextChunk(&update.writer, message_id, plain, meta),
            .context_fx_text => |meta| try acp_types.writeContextNoticeFxTextChunk(&update.writer, message_id, plain, meta),
        }
        return self.updateParams(update.writer.buffered());
    }

    /// The params of a notice the client shows outside the conversation (ACP v1),
    /// or null for text that is only whitespace, which sends nothing. The caller
    /// frees them.
    pub fn noticeParams(self: *TurnUpdates, severity: NoticeSeverity, text: []const u8) !?[]u8 {
        return self.markedNoticeParams(severity, text, null);
    }

    /// The params of a notice as `noticeParams` builds them, with `sh.fx/fxText` in its `_meta`
    /// when `meta` is set. The caller frees them.
    fn markedNoticeParams(self: *TurnUpdates, severity: NoticeSeverity, text: []const u8, meta: ?acp_types.FxTextMeta) !?[]u8 {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) self.alloc.free(plain);
        const title = noticeTitle(plain) orelse return null;
        var update: std.Io.Writer.Allocating = .init(self.alloc);
        defer update.deinit();
        if (meta) |fx_text| {
            try acp_types.writeFxTextNotice(&update.writer, @tagName(severity), title, fx_text);
        } else {
            try acp_types.writeNotice(&update.writer, @tagName(severity), title);
        }
        return try self.updateParams(update.writer.buffered());
    }

    pub fn sendModelRecoveryStatus(
        self: *TurnUpdates,
        status: route_recovery_status.RouteRecoveryStatus,
    ) !void {
        var update: std.Io.Writer.Allocating = .init(self.alloc);
        defer update.deinit();
        try fx_messages.writeModelRecoveryInfoUpdate(&update.writer, status);
        try self.deliverRecoveryStatus(update.writer.buffered());
    }

    /// Sends a model recovery status to the members that list it, and keeps it
    /// for a joiner that does.
    fn deliverRecoveryStatus(self: *TurnUpdates, update_json: []const u8) !void {
        const params = try self.updateParams(update_json);
        defer self.alloc.free(params);
        const audience = self.sink.hold();
        defer audience.release();
        try audience.deliver(self.alloc, "session/update", .{ .extension = .model_response_recovery }, params, null);
    }

    pub fn clearModelRecoveryStatus(self: *TurnUpdates) !void {
        var update: std.Io.Writer.Allocating = .init(self.alloc);
        defer update.deinit();
        try fx_messages.writeModelRecoveryInfoUpdate(&update.writer, null);
        try self.deliverRecoveryStatus(update.writer.buffered());
    }

    /// Starts compaction `number` of the turn and returns its operation.
    pub fn beginCompaction(self: *TurnUpdates, number: usize) compaction_activity.OperationId {
        const operation: compaction_activity.OperationId = @fromBackingInt(self.next_compaction_operation);
        self.next_compaction_operation += 1;
        self.compaction = .{
            .operation = operation,
            .number = number,
            .began_ms = io_mod.milliTimestamp(),
        };
        return operation;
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
        /// The card's `sh.fx/toolCall`, without its presentation.
        meta: acp_types.ToolCallMeta,
        /// What a client that lists `sh.fx/toolPresentation` takes in the card's `sh.fx/toolCall`,
        /// or null when fx knows none, as for a card that only a tool's run announces.
        presentation: ?acp_types.ToolPresentation = null,
    };

    /// Which of a card's versions a client takes: without `_meta`, with `sh.fx/toolCall`, or
    /// with `sh.fx/toolCall` and its presentation.
    const CardVersion = enum { plain, meta, presented };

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
        // A card with a presentation has a third version, with it, for a member that lists
        // `sh.fx/toolPresentation`; the other two stay as they were.
        const presented_meta: ?acp_types.ToolCallMeta = if (card.presentation) |presentation| meta: {
            var meta = card.meta;
            meta.presentation = presentation;
            break :meta meta;
        } else null;
        const owner_version: ?CardVersion = if (comptime connection.follow_supported) null else owner: {
            const audience = self.sink.hold();
            defer audience.release();
            if (audience.lacks(.{ .extension = .tool_call })) break :owner .plain;
            if (presented_meta != null and !audience.lacks(.{ .tool_card = .{ .tool_call = true, .presentation = true } })) break :owner .presented;
            break :owner .meta;
        };
        const with_params: ?[]u8 = if ((owner_version orelse .meta) == .meta)
            try self.pendingCardParams(arena, card.call_id, card.name, card.title, card.kind, card.raw_input, card.meta)
        else
            null;
        defer if (with_params) |params| self.alloc.free(params);
        const without_params: ?[]u8 = if ((owner_version orelse .plain) == .plain)
            try self.pendingCardParams(arena, card.call_id, card.name, card.title, card.kind, card.raw_input, null)
        else
            null;
        defer if (without_params) |params| self.alloc.free(params);
        const presented_params: ?[]u8 = if (presented_meta != null and (owner_version orelse .presented) == .presented)
            try self.pendingCardParams(arena, card.call_id, card.name, card.title, card.kind, card.raw_input, presented_meta)
        else
            null;
        defer if (presented_params) |params| self.alloc.free(params);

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
            if (owner_version != null) {
                const params = (with_params orelse without_params orelse presented_params).?;
                audience.deliver(self.alloc, "session/update", .none, params, null) catch |err| break :sent err;
            } else if (presented_params) |presented| {
                audience.deliver(self.alloc, "session/update", .{ .tool_card = .{ .tool_call = false, .presentation = false } }, without_params.?, null) catch |err| break :sent err;
                audience.deliver(self.alloc, "session/update", .{ .tool_card = .{ .tool_call = true, .presentation = false } }, with_params.?, null) catch |err| break :sent err;
                audience.deliver(self.alloc, "session/update", .{ .tool_card = .{ .tool_call = true, .presentation = true } }, presented, null) catch |err| break :sent err;
            } else {
                audience.deliver(self.alloc, "session/update", .{ .extension = .tool_call }, with_params.?, without_params.?) catch |err| break :sent err;
            }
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

    /// Sends a published card's new facts to each member that lists `sh.fx/toolPresentation`,
    /// such as the query a provider's search names once the provider sent it. A call without a
    /// card sends nothing.
    pub fn sendToolFacts(self: *TurnUpdates, tool_call_id: []const u8, presentation: acp_types.ToolPresentation) !void {
        if (!self.hasPresentedCard(tool_call_id)) return;
        var update: std.Io.Writer.Allocating = .init(self.alloc);
        defer update.deinit();
        try acp_types.writeToolPresentationUpdate(&update.writer, tool_call_id, presentation);
        try self.deliverPresented(update.written());
    }

    /// Gives a published card how its call ended, as facts, and the path fx resolved for it,
    /// for each member that lists `sh.fx/toolPresentation`. A result text that would make the
    /// update pass `diff.max_review_wire_bytes` goes on in later updates of their own, in
    /// `resultTextPart`, cut between characters, and each part but the last says
    /// `resultTextContinues`, as a file change's review does. A call without a card sends nothing.
    /// Sends a card's `preview` to each member that lists `sh.fx/toolPresentation`. A call
    /// without a card sends nothing.
    pub fn sendToolPreview(self: *TurnUpdates, tool_call_id: []const u8, preview: acp_types.ToolPreview) !void {
        if (!self.hasPresentedCard(tool_call_id)) return;
        var update: std.Io.Writer.Allocating = .init(self.alloc);
        defer update.deinit();
        try acp_types.writeToolPreviewUpdate(&update.writer, tool_call_id, preview);
        try self.deliverPresented(update.written());
    }

    pub fn sendToolOutcome(self: *TurnUpdates, tool_call_id: []const u8, outcome: acp_types.ToolOutcome, path: ?[]const u8) !void {
        if (!self.hasPresentedCard(tool_call_id)) return;
        const room = self.partRoom(tool_call_id);
        const text = outcome.result_text orelse "";
        var update: std.Io.Writer.Allocating = .init(self.alloc);
        defer update.deinit();
        var first = outcome;
        first.result_text = null;
        try acp_types.writeToolOutcomeUpdate(&update.writer, tool_call_id, first, path, true);
        const first_text = jsonPrefixWithin(text, room -| (update.written().len + result_text_key_bytes));
        update.clearRetainingCapacity();
        first.result_text = outcome.result_text;
        if (first_text < text.len) first.result_text = text[0..first_text];
        try acp_types.writeToolOutcomeUpdate(&update.writer, tool_call_id, first, path, first_text < text.len);
        try self.deliverPresented(update.written());
        var rest = text[first_text..];
        while (rest.len > 0) {
            update.clearRetainingCapacity();
            try writeResultTextPart(&update.writer, tool_call_id, "", true);
            const part = jsonPrefixWithin(rest, room -| update.written().len);
            if (part == 0) return debug_trace.logf("acp", "dropped a result text's end for ACP: call_id={s} bytes={d}", .{ tool_call_id, rest.len });
            update.clearRetainingCapacity();
            try writeResultTextPart(&update.writer, tool_call_id, rest[0..part], part < rest.len);
            try self.deliverPresented(update.written());
            rest = rest[part..];
        }
    }

    /// The bytes one part of a card's update may give its rows or its text: the wire budget less
    /// the room for the part's end, its session envelope and the JSON-RPC frame around it.
    fn partRoom(self: *const TurnUpdates, tool_call_id: []const u8) usize {
        return diff_mod.max_review_wire_bytes -| (4096 + tool_call_id.len + self.session_id.len);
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
    pub fn sendWebSearchProgress(self: *TurnUpdates, tool_call_id: []const u8, progress: types.WebSearchProgress) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try writeWebSearchProgressUpdate(self.alloc, &out.writer, tool_call_id, progress);
        try self.sendUpdate(out.writer.buffered());
        try self.sendProgressFacts(tool_call_id, switch (progress) {
            .query_started => |query| .{ .phase = "searching", .query = query },
            .results_received => |received| .{ .phase = "resultsReceived", .query = received.query, .results = received.result_count },
        });
    }
    pub fn sendWebFetchProgress(self: *TurnUpdates, tool_call_id: []const u8, progress: types.WebFetchProgress) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try writeWebFetchProgressUpdate(self.alloc, &out.writer, tool_call_id, progress);
        try self.sendUpdate(out.writer.buffered());
        try self.sendProgressFacts(tool_call_id, switch (progress) {
            .fetching => |url| .{ .phase = "fetching", .url = url },
            .converting => |url| .{ .phase = "converting", .url = url },
        });
    }
    /// Sends one chunk of a command's output as content, holding back a
    /// character the chunk cuts off. Runs on the command's worker thread.
    /// No status: a yielded `run` can print after its card completed, and a status would reopen it.
    pub fn sendCommandOutput(self: *TurnUpdates, call_id: []const u8, stream: command_output_content.Stream, chunk: []const u8) !void {
        const io = io_mod.getIo();
        self.command_output_mutex.lockUncancelable(io);
        defer self.command_output_mutex.unlock(io);
        const held = self.commandOutputTailIndex(call_id);
        if (held == null and std.unicode.utf8ValidateSlice(chunk)) return self.sendCommandOutputText(call_id, stream, chunk, chunk);
        const index = held orelse index: {
            const owned_id = try self.alloc.dupe(u8, call_id);
            errdefer self.alloc.free(owned_id);
            try self.command_output_tails.append(self.alloc, .{ .call_id = owned_id });
            break :index self.command_output_tails.items.len - 1;
        };
        const tail = &self.command_output_tails.items[index];
        const sent = try tail.streams.getPtr(stream).appendWithBytes(self.alloc, chunk);
        defer sent.deinit(self.alloc);
        if (!tail.held()) self.alloc.free(self.command_output_tails.swapRemove(index).call_id);
        if (sent.text.len > 0) try self.sendCommandOutputText(call_id, stream, sent.text, sent.bytes);
    }

    /// Sends one update of a command's output: `text`, with escape sequences taken out, to
    /// every member, and to each member that lists `sh.fx/toolPresentation` also the stream it
    /// came on and, when the text differs from `bytes`, the command's bytes it stands for in
    /// base64. Joined in order, a stream's bytes are the command's own. The bytes ride only on
    /// an update every member gets, so no member gets more output than the text carries.
    fn sendCommandOutputText(self: *TurnUpdates, tool_call_id: []const u8, stream: command_output_content.Stream, text: []const u8, bytes: []const u8) !void {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) self.alloc.free(plain);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeToolCallContentUpdate(&out.writer, tool_call_id, plain);
        if (!self.anyTakesPresentation()) return self.sendUpdate(out.writer.buffered());
        const raw_base64: ?[]u8 = if (std.mem.eql(u8, plain, bytes)) null else raw: {
            const encoded = try self.alloc.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
            break :raw @constCast(std.base64.standard.Encoder.encode(encoded, bytes));
        };
        defer if (raw_base64) |raw| self.alloc.free(raw);
        var presented: std.Io.Writer.Allocating = .init(self.alloc);
        defer presented.deinit();
        try acp_types.writeToolCallOutputUpdate(&presented.writer, tool_call_id, plain, @tagName(stream), raw_base64);
        const with = try self.updateParams(presented.writer.buffered());
        defer self.alloc.free(with);
        const without = try self.updateParams(out.writer.buffered());
        defer self.alloc.free(without);
        const audience = self.sink.hold();
        defer audience.release();
        try audience.deliver(self.alloc, "session/update", .{ .tool_card = .{ .tool_call = true, .presentation = true } }, with, without);
    }
    /// Tells each member that lists `sh.fx/toolPresentation` that a call's command output
    /// ended, where fx's terminal ends the call's output block: the call returned. A command that
    /// still runs then, as one its call left running past its wait, can send more output after
    /// it. A call without a card sends nothing.
    pub fn sendCommandOutputComplete(self: *TurnUpdates, tool_call_id: []const u8) !void {
        if (!self.hasPresentedCard(tool_call_id)) return;
        var update: std.Io.Writer.Allocating = .init(self.alloc);
        defer update.deinit();
        try acp_types.writeToolOutputCompleteUpdate(&update.writer, tool_call_id);
        try self.deliverPresented(update.writer.buffered());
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
        var streams = tail.streams.iterator();
        while (streams.next()) |entry| {
            if (entry.value.pending_len == 0) continue;
            const sent = try entry.value.finishWithBytes(self.alloc);
            defer sent.deinit(self.alloc);
            try self.sendCommandOutputText(call_id, entry.key, sent.text, sent.bytes);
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

/// The bytes `"resultText":""` adds to an outcome, beside its text.
const result_text_key_bytes = ",\"resultText\":\"\"".len;

/// A later part of a card's result text: `part`, and `resultTextContinues` when more follows.
fn writeResultTextPart(w: *std.Io.Writer, tool_call_id: []const u8, part: []const u8, continues: bool) !void {
    try writeToolCallMetaStart(w, tool_call_id);
    try w.writeAll("\"resultTextPart\":");
    try writeJsonStr(part, w);
    if (continues) try w.writeAll(",\"resultTextContinues\":true");
    try w.writeAll("}}}");
}

/// The length of the longest prefix of `text` that ends between two characters and that JSON
/// writes in at most `budget` bytes, inside its quotes.
fn jsonPrefixWithin(text: []const u8, budget: usize) usize {
    return jsonrpc.jsonStrPrefixWithin(text, budget);
}

// A result text goes in parts, each cut where its JSON reaches the part's room.
// writeJsonStr writes a byte that is not UTF-8 as the text \xNN, so the cut
// counts each byte as writeJsonStr writes it.
test "a result text's part is cut where writeJsonStr's text reaches the part's room" {
    const alloc = std.testing.allocator;
    const texts = [_][]const u8{ "plain text", "a\"b\\c\nd\x01e", "caf\xc3\xa9 \xe2\x9c\x93", "bad \xff byte", "lone \x80 byte", "cut \xe2\x9c", "\xed\xa0\x80 half" };
    for (texts) |text| {
        var whole: std.Io.Writer.Allocating = .init(alloc);
        defer whole.deinit();
        try writeJsonStr(text, &whole.writer);
        const body = whole.written()[1 .. whole.written().len - 1];
        for (0..body.len + 2) |budget| {
            const cut = jsonPrefixWithin(text, budget);
            var head: std.Io.Writer.Allocating = .init(alloc);
            defer head.deinit();
            try writeJsonStr(text[0..cut], &head.writer);
            var tail: std.Io.Writer.Allocating = .init(alloc);
            defer tail.deinit();
            try writeJsonStr(text[cut..], &tail.writer);
            // The part fits its room, and the two parts make the whole text's JSON.
            try std.testing.expect(head.written().len - 2 <= budget);
            const joined = try std.mem.concat(alloc, u8, &.{ head.written()[1 .. head.written().len - 1], tail.written()[1 .. tail.written().len - 1] });
            defer alloc.free(joined);
            try std.testing.expectEqualStrings(body, joined);
        }
    }
}

/// Writes the start of a `tool_call_update` for `tool_call_id` up to its `sh.fx/toolCall` fields.
fn writeToolCallMetaStart(w: *std.Io.Writer, tool_call_id: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"_meta\":{\"sh.fx/toolCall\":{");
}

/// The bytes a later part of `tool_call_id`'s file change holds before its first row.
fn laterReviewPartStartBytes(tool_call_id: []const u8) !usize {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try writeToolCallMetaStart(&counter.writer, tool_call_id);
    try counter.writer.writeAll("\"reviewRows\":[");
    return @intCast(counter.fullCount());
}

fn writeReviewRow(w: *std.Io.Writer, op: []const u8, fact: diff_mod.ReviewFact) !void {
    try acp_types.writeDiffRow(w, op, fact.old_line, fact.new_line, fact.text, if (fact.op == .elision) fact.elision_count else null);
}

/// How many of `rows` a file change sends: all of them, or the rows before the first one that no
/// part can hold, whose JSON after a later part's `start_bytes` passes `room`.
fn sentReviewRows(rows: []const diff_mod.ReviewFact, start_bytes: usize, room: usize) !usize {
    for (rows, 0..) |fact, index| {
        const op = diffRowOp(fact.op) orelse continue;
        var counter: std.Io.Writer.Discarding = .init(&.{});
        try writeReviewRow(&counter.writer, op, fact);
        if (start_bytes + counter.fullCount() > room) return index;
    }
    return rows.len;
}

/// Ends one part of a file change's update: its rows, on the first part the end of the file
/// change with what its review left out, and `reviewContinues` when a later part follows.
fn endReviewPart(w: *std.Io.Writer, first_part: bool, omitted: usize, continues: bool) !void {
    try w.writeByte(']');
    if (first_part) {
        if (omitted > 0) try w.print(",\"reviewTruncated\":true,\"reviewOmittedRows\":{d}", .{omitted});
        try w.writeByte('}');
    }
    if (continues) try w.writeAll(",\"reviewContinues\":true");
    try w.writeAll("}}}");
}

/// A diff row's `op` in `sh.fx/toolCall`'s `diff`, or null for a notice row, which no file change
/// sends: `additions` and `deletions` of 0 say what it says.
fn diffRowOp(op: diff_mod.PreviewOp) ?[]const u8 {
    return switch (op) {
        .context => "context",
        .addition => "add",
        .deletion => "remove",
        .elision => "elision",
        .notice => null,
    };
}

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

pub const NoticeSeverity = enum { info, warning };

pub const notice_space = " \t\r\n";

/// The title of the notice for `plain`, or null when it holds only
/// whitespace, such as the line break the runtime sends after a line. A
/// title stands alone, so the `[context]` tag, which is for the model, and
/// the whitespace around the text are left out (`tests/tla/acp/AcpNotices.tla`
/// OneNoticePerMessage).
pub fn noticeTitle(plain: []const u8) ?[]const u8 {
    const untagged = std.mem.cutPrefix(u8, plain, "[context]") orelse plain;
    const title = std.mem.trim(u8, untagged, notice_space);
    if (title.len > 0) return title;
    const whole = std.mem.trim(u8, plain, notice_space);
    return if (whole.len > 0) whole else null;
}

test "noticeTitle trims a notice and drops whitespace alone" {
    try std.testing.expectEqualStrings("MCP description for x", noticeTitle("[context] MCP description for x\n").?);
    try std.testing.expectEqualStrings("↻ Restarted the answer", noticeTitle("\n\n↻ Restarted the answer\n\n").?);
    try std.testing.expectEqualStrings("[context]", noticeTitle("[context]").?);
    try std.testing.expect(noticeTitle("\n") == null);
    try std.testing.expect(noticeTitle(" \t\r\n") == null);
    try std.testing.expect(noticeTitle("") == null);
}

const compaction_done_line_bytes: usize = 64;

/// The done line a completed compaction leaves for the clients that do not list
/// `session.compaction`: the terminal's words for the time from `began_ms` to `ended_ms`.
fn compactionDoneLine(buf: []u8, began_ms: i64, ended_ms: i64) ?[]const u8 {
    const seconds = @divTrunc(@max(ended_ms - began_ms, 0), std.time.ms_per_s);
    return activity_status.compactionDoneText(buf, seconds);
}

/// The compaction's summary or its saving started: `in_progress`, once.
pub fn compactionRunning(ctx: *TurnUpdates, operation: compaction_activity.OperationId, stage: compaction_activity.Stage) void {
    const live = if (ctx.compaction) |*value| value else return;
    if (live.operation != operation or live.started or stage == .preparation) return;
    live.started = true;
    ctx.deliverCompactionUpdate(live.number, .in_progress, null, null) catch |err|
        debug_trace.logf("acp", "compaction update failed status=in_progress err={s}", .{@errorName(err)});
}

/// The compaction's one end. One that ends before its summary or saving
/// started shows nothing, unless it failed (`tests/tla/acp/AcpTurnEvents.tla`
/// Complete).
pub fn compactionSettle(ctx: *TurnUpdates, operation: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
    const live = ctx.compaction orelse return;
    if (live.operation != operation) return;
    ctx.compaction = null;
    const status: acp_types.CompactionStatus = switch (feedback.outcome) {
        .succeeded => .completed,
        .failed => .failed,
        .cancelled, .no_op, .busy => .cancelled,
    };
    if (!live.started and status != .failed) return;
    var line_buf: [compaction_done_line_bytes]u8 = undefined;
    const done_line: ?[]const u8 = if (status == .completed)
        compactionDoneLine(&line_buf, live.began_ms, io_mod.milliTimestamp())
    else
        null;
    const error_text: ?[]const u8 = if (status == .failed) compactionFailureText(feedback) else null;
    ctx.deliverCompactionUpdate(live.number, status, error_text, done_line) catch |err|
        debug_trace.logf("acp", "compaction update failed status={s} err={s}", .{ @tagName(status), @errorName(err) });
}

test "the ACP done line uses the terminal's words, timed from the compaction's begin to its end" {
    var buf: [compaction_done_line_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("Context compacted (2m10s)", compactionDoneLine(&buf, 1_000, 131_000).?);
    try std.testing.expectEqualStrings("Context compacted (0s)", compactionDoneLine(&buf, 5_000, 4_000).?);
}

/// A failed compaction's error, in the words of fx's terminal without its
/// `/compact` advice, which an ACP client can't follow.
fn compactionFailureText(feedback: compaction_activity.Feedback) []const u8 {
    if (feedback.publication == .uncertain) return "Compaction could not confirm saved context. Reopen the session before retrying.";
    if (feedback.publication == .committed) return "Compaction saved context, but could not finish. Reopen the session before retrying.";
    if (feedback.err) |err| switch (err) {
        error.CompactionAuthenticationRejected => return "Compaction was not started. Check authentication.",
        error.ContextCapacityExceeded => return "Context is too large to compact. Choose a model with a larger context window.",
        else => {},
    };
    return if (feedback.stage == .preparation) "Compaction was not started." else "Compaction failed.";
}

pub fn pushText(ctx: *TurnUpdates, emission: agent_runtime.TextEmission) !void {
    switch (emission) {
        .assistant_started => ctx.message_kind = null,
        .assistant_source => |text| {
            const message_id = ctx.assistantMessageId();
            if (text.len > 0) ctx.reply_message_id = ctx.message_id;
            sendTextChunk(ctx, emission, message_id, text, null);
        },
        .assistant_rendered => {},
        // Local to the host: no client, joiner or not, gets the held text.
        .staged_source, .staged_dropped => {},
        .assistant_restarted => |text| deliverRestartNotice(ctx, text),
        // fx's own text about the turn is a notice for a client that shows
        // them (`tests/tla/acp/AcpNotices.tla` OperationalAsNotice).
        .operational => |text| {
            if (text.len == 0) return;
            const with = ctx.noticeParams(.info, text) catch |err| {
                debug_trace.logf("acp", "dropped {s} notice for ACP: bytes={d}: {s}", .{ @tagName(emission), text.len, @errorName(err) });
                return;
            };
            defer if (with) |params| ctx.alloc.free(params);
            deliverNotice(ctx, with, text, .operational, "operational notice");
        },
        // Why a turn failed and the reply fx saves stay in the conversation:
        // ACP v1 says an agent must not rely on a notice to report a fatal
        // error, and session/load replays what fx saved
        // (`tests/tla/acp/AcpNotices.tla` FailureReportIsMessage,
        // ConversationStaysMessages).
        .turn_failure => |text| sendTextChunk(ctx, emission, ctx.operationalMessageId(), text, .turn_failure),
        .saved_reply => |text| sendTextChunk(ctx, emission, ctx.operationalMessageId(), text, .saved_reply),
    }
}

/// Sends one text chunk: the model's reply when `kind` is null, else fx's own text of that kind.
/// Display only: a failed send (a closed client or no memory) drops this text, but must not end the
/// turn, which still answers session/prompt with its stop reason.
fn sendTextChunk(ctx: *TurnUpdates, emission: agent_runtime.TextEmission, message_id: []const u8, text: []const u8, kind: ?sh_fx.FxTextKind) void {
    if (text.len == 0) return;
    const sent = if (kind) |fx_kind| ctx.sendFxText(message_id, text, fx_kind) else ctx.sendReplyText(message_id, text);
    sent catch |err| {
        debug_trace.logf("acp", "dropped {s} text for ACP: bytes={d}: {s}", .{ @tagName(emission), text.len, @errorName(err) });
    };
}

/// Sends a reply's restart as `deliverNotice` does with `.operational`: a notice to each member that
/// shows notices, and agent text under the operational id to the others. A member that lists
/// `sh.fx/fxText` also gets the restart's kind and the id of the message whose text it drops, so it
/// can take that text away (`tests/tla/acp/AcpNotices.tla` OperationalAsNotice). Display only: a
/// failed send is traced and the turn goes on.
fn deliverRestartNotice(ctx: *TurnUpdates, text: []const u8) void {
    if (text.len == 0) return;
    const replaced = ctx.reply_message_id;
    ctx.reply_message_id = null;
    const meta: acp_types.FxTextMeta = .{
        .kind = .restart,
        .replaces_message_id = if (replaced) |*id| id else null,
    };
    const what = "assistant_restarted notice";
    const plain_notice = ctx.noticeParams(.info, text) catch |err| return dropRestart(what, text, err);
    defer if (plain_notice) |params| ctx.alloc.free(params);
    const marked_notice = ctx.markedNoticeParams(.info, text, meta) catch |err| return dropRestart(what, text, err);
    defer if (marked_notice) |params| ctx.alloc.free(params);
    // The id is taken for every member, so the reply after the restart starts a new message
    // (`tests/tla/acp/AcpNotices.tla` AssistantSplit).
    const operational_id = ctx.operationalMessageId();
    const audience = ctx.sink.hold();
    defer audience.release();
    if (plain_notice) |plain| {
        audience.deliver(ctx.alloc, "session/update", .{ .fx_text_notice = .{ .notices = true, .listed = false } }, plain, null) catch |err| return dropRestart(what, text, err);
        audience.deliver(ctx.alloc, "session/update", .{ .fx_text_notice = .{ .notices = true, .listed = true } }, marked_notice.?, null) catch |err| return dropRestart(what, text, err);
    }
    // Only a member that shows no notices reads the text, so it is built only when one does.
    if (audience.lacks(.notices)) {
        const plain_text = ctx.agentTextParams(operational_id, text) catch |err| return dropRestart(what, text, err);
        defer ctx.alloc.free(plain_text);
        const marked_text = ctx.textParams(operational_id, text, .{ .fx_text = meta }) catch |err| return dropRestart(what, text, err);
        defer ctx.alloc.free(marked_text);
        audience.deliver(ctx.alloc, "session/update", .{ .fx_text_notice = .{ .notices = false, .listed = false } }, plain_text, null) catch |err| return dropRestart(what, text, err);
        audience.deliver(ctx.alloc, "session/update", .{ .fx_text_notice = .{ .notices = false, .listed = true } }, marked_text, null) catch |err| return dropRestart(what, text, err);
    }
    // Every client closed its output, and its writer dropped this notice without an error.
    if (audience.reachedNobody()) dropRestart(what, text, error.BrokenPipe);
}

fn dropRestart(what: []const u8, text: []const u8, err: anyerror) void {
    debug_trace.logf("acp", "dropped {s} for ACP: bytes={d}: {s}", .{ what, text.len, @errorName(err) });
}

pub fn pushReasoningDelta(ctx: *TurnUpdates, delta: []const u8) !void {
    var update: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer update.deinit();
    try acp_types.writeAgentThoughtChunk(&update.writer, delta);
    try ctx.sendUpdate(update.written());
}

pub fn pushSystemNotice(ctx: *TurnUpdates, text: []const u8) !void {
    // No system notice says why a turn ended. The text of a turn that ends on
    // an error goes through pushTurnFailureNotice, and the one system notice
    // that comes with a turn's end, the provider length limit warning, sits
    // beside the reply and the max_output_tokens stop reason, so a client
    // that ignores it loses nothing (`tests/tla/acp/AcpNotices.tla`
    // NoTurnEndingNotice).
    const with = ctx.noticeParams(.warning, text) catch |err| {
        debug_trace.logf("acp", "dropped system notice for ACP: bytes={d}: {s}", .{ text.len, @errorName(err) });
        return;
    };
    defer if (with) |params| ctx.alloc.free(params);
    deliverNotice(ctx, with, text, .operational, "system notice");
}

/// How a notice reaches a member whose client doesn't show ACP notices.
pub const NoticeFallback = enum {
    /// As agent text under the operational message id. The id is taken for
    /// every member, so the reply after the notice starts a new message
    /// (`tests/tla/acp/AcpNotices.tla` AssistantSplit).
    operational,
    /// As agent text under `fallbackMessageId`'s id, which leaves the owner's
    /// message id as it was when every member shows notices.
    shared,
    /// Not at all: agent text outside a turn would show as a stray assistant
    /// message.
    none,
};

/// Sends a notice to the session's members: `with`, its ACP v1 params, to each
/// member whose client shows notices, and `text` as agent text to the others,
/// as `fallback` says. `with` is null for text that is only whitespace, which no
/// notice shows. Display only: a failed send (a closed client or no memory) is
/// traced and dropped, and the turn goes on, which still answers session/prompt
/// with its stop reason. `what` names the notice in the trace.
pub fn deliverNotice(ctx: *TurnUpdates, with: ?[]const u8, text: []const u8, fallback: NoticeFallback, what: []const u8) void {
    const operational_id: ?[]const u8 = if (fallback == .operational) ctx.operationalMessageId() else null;
    const audience = ctx.sink.hold();
    defer audience.release();
    var fresh: acp_types.MessageIdBuffer = undefined;
    // Only a member that shows no notices reads the text, so it is built only when one does.
    const message_id: ?[]const u8 = if (!audience.lacks(.notices)) null else switch (fallback) {
        .operational => operational_id,
        .shared => ctx.fallbackMessageId(audience, &fresh, .notices),
        .none => null,
    };
    const without: ?[]u8 = if (message_id) |id| ctx.agentTextParams(id, text) catch |err| {
        debug_trace.logf("acp", "dropped {s} message for ACP: bytes={d}: {s}", .{ what, text.len, @errorName(err) });
        return;
    } else null;
    defer if (without) |params| ctx.alloc.free(params);
    const sent = if (with) |notice|
        audience.deliver(ctx.alloc, "session/update", .notices, notice, without)
    else if (without) |message| message: {
        // No notice shows text that is only whitespace, so only the members
        // that read messages need it.
        if (!audience.lacks(.notices)) return;
        break :message audience.deliver(ctx.alloc, "session/update", .none, message, null);
    } else return;
    sent catch |err| {
        debug_trace.logf("acp", "dropped {s} for ACP: bytes={d}: {s}", .{ what, text.len, @errorName(err) });
        return;
    };
    // Every client closed its output, and its writer dropped this notice without an error.
    if (audience.reachedNobody()) {
        debug_trace.logf("acp", "dropped {s} for ACP: bytes={d}: {s}", .{ what, text.len, @errorName(error.BrokenPipe) });
    }
}

/// Sends a context notice as `deliverNotice` does with `.shared`. A member that shows notices takes
/// the notice, marked with `meta` in `sh.fx/fxText` when it lists that. A member that shows none takes
/// the text as agent text: marked with `sh.fx/contextNotice` when it lists that, so a client that
/// hides the marked text keeps the model's own text, and with `meta` beside it when it lists
/// `sh.fx/fxText`. A member that lists neither takes the text it took before. Display only: a failed
/// send is traced and the turn goes on.
pub fn deliverContextNotice(ctx: *TurnUpdates, text: []const u8, meta: acp_types.FxTextMeta) void {
    const audience = ctx.sink.hold();
    defer audience.release();
    var fresh: acp_types.MessageIdBuffer = undefined;
    const message_id: ?[]const u8 = if (!audience.lacks(.notices)) null else ctx.fallbackMessageId(audience, &fresh, .notices);
    const plain_notice = ctx.noticeParams(.info, text) catch |err| return dropContextNotice(text, err);
    defer if (plain_notice) |params| ctx.alloc.free(params);
    if (plain_notice) |plain| {
        const marked = (ctx.markedNoticeParams(.info, text, meta) catch |err| return dropContextNotice(text, err)).?;
        defer ctx.alloc.free(marked);
        audience.deliver(ctx.alloc, "session/update", .{ .fx_text_notice = .{ .notices = true, .listed = false } }, plain, null) catch |err| dropContextNotice(text, err);
        audience.deliver(ctx.alloc, "session/update", .{ .fx_text_notice = .{ .notices = true, .listed = true } }, marked, null) catch |err| dropContextNotice(text, err);
    }
    const id = message_id orelse return;
    const marks = [_]struct { listed: bool, fx_text: bool, mark: TurnUpdates.TextMark }{
        .{ .listed = true, .fx_text = true, .mark = .{ .context_fx_text = meta } },
        .{ .listed = true, .fx_text = false, .mark = .context_notice },
        .{ .listed = false, .fx_text = true, .mark = .{ .fx_text = meta } },
        .{ .listed = false, .fx_text = false, .mark = .plain },
    };
    for (marks) |version| {
        const params = ctx.textParams(id, text, version.mark) catch |err| return dropContextNotice(text, err);
        defer ctx.alloc.free(params);
        audience.deliver(ctx.alloc, "session/update", .{ .context_text = .{ .listed = version.listed, .fx_text = version.fx_text } }, params, null) catch |err| dropContextNotice(text, err);
    }
}

fn dropContextNotice(text: []const u8, err: anyerror) void {
    debug_trace.logf("acp", "dropped context notice for ACP: bytes={d}: {s}", .{ text.len, @errorName(err) });
}

/// The text that ends a turn on an error, such as a provider's error event or
/// a reply in the wrong language. The prompt then answers with a JSON-RPC
/// error, so this text is the only reason the turn ended, and ACP v1 says an
/// agent must not rely on a notice for that. It stays an agent message for
/// every client (`tests/tla/acp/AcpNotices.tla` NoTurnEndingNotice).
pub fn pushTurnFailureNotice(ctx: *TurnUpdates, text: []const u8) !void {
    // A failed send (a closed client or no memory) must not end the turn early: the prompt still answers with its error.
    ctx.sendAgentText(ctx.operationalMessageId(), text) catch |err| {
        debug_trace.logf("acp", "dropped turn failure text for ACP: bytes={d}: {s}", .{ text.len, @errorName(err) });
    };
}

/// The ACP v1 severity a hook's notice shows with: a warning for a failed or dropped hook answer, `info` otherwise.
fn hookNoticeSeverity(tone: agent_runtime.HookNoticeTone) []const u8 {
    return switch (tone) {
        .neutral => "info",
        .warning => "warning",
    };
}

/// The params of a hook's notice on `session_id` as an ACP v1 Session Notice,
/// with the tone as its severity. The caller frees them.
fn hookNoticeParams(alloc: Allocator, session_id: []const u8, tone: agent_runtime.HookNoticeTone, text: []const u8) ![]u8 {
    const plain = try stripAnsiAlloc(alloc, text);
    defer if (plain.ptr != text.ptr) alloc.free(plain);
    var notice: std.Io.Writer.Allocating = .init(alloc);
    defer notice.deinit();
    try acp_types.writeNotice(&notice.writer, hookNoticeSeverity(tone), plain);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try acp_types.writeSessionUpdate(&out.writer, session_id, notice.written());
    return try out.toOwnedSlice();
}

/// A hook's notice. A member whose client set `session.notices` gets an ACP v1
/// Session Notice with the tone as its severity; any other member gets the
/// notice as agent text, as before.
pub fn pushHookNotice(ctx: *TurnUpdates, tone: agent_runtime.HookNoticeTone, text: []const u8) !void {
    if (comptime host_target.is_wasm) return;
    const with = hookNoticeParams(ctx.alloc, ctx.session_id, tone, text) catch |err| {
        debug_trace.logf("hooks", "dropped hook notice for ACP: bytes={d}: {s}", .{ text.len, @errorName(err) });
        return;
    };
    defer ctx.alloc.free(with);
    deliverNotice(ctx, with, text, .operational, "hook notice");
}

/// Shows a settings or model change's hook notices on session `session_id`,
/// whose clients `sink` reaches. Such a change has no prompt turn, so the
/// notices reach its members' writers and not the turn's copy. A member whose client did not set `session.notices` gets
/// nothing: agent text outside a turn would show as a stray assistant message.
pub fn sendSettingsHookNotices(
    sink: turn_sink.Sink,
    session_id: []const u8,
    alloc: Allocator,
    notices: []const agent_runtime.HookNotice,
) void {
    if (comptime host_target.is_wasm) return;
    for (notices) |notice| {
        const params = hookNoticeParams(alloc, session_id, notice.tone, notice.text) catch |err| {
            debug_trace.logf("hooks", "dropped settings hook notice for ACP: bytes={d}: {s}", .{ notice.text.len, @errorName(err) });
            continue;
        };
        defer alloc.free(params);
        const audience = sink.hold();
        defer audience.release();
        if (audience.lacks(.notices)) {
            debug_trace.logf("hooks", "kept hook notice off ACP: a client has no notices: bytes={d}", .{notice.text.len});
        }
        audience.writeEach(alloc, "session/update", .notices, params, null) catch |err| {
            debug_trace.logf("hooks", "dropped settings hook notice for ACP: bytes={d}: {s}", .{ notice.text.len, @errorName(err) });
        };
    }
}

pub fn pushDiffBlock(ctx: *TurnUpdates, payload: agent_runtime.DiffEntryPayload) !void {
    // A diff is conversation content for every client, never a notice.
    const message_id = ctx.operationalMessageId();
    if (payload.preview.len == 0) return;
    // Display only: a failed send (a closed client or no memory) drops this text, but must not end the turn, which still answers session/prompt with its stop reason.
    ctx.sendFxText(message_id, payload.preview, .diff_preview) catch |err| {
        debug_trace.logf("acp", "dropped diff preview for ACP: bytes={d}: {s}", .{ payload.preview.len, @errorName(err) });
    };
}

pub fn pushHttpError(ctx: *TurnUpdates, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource) !void {
    var buf: [1024]u8 = undefined;
    const auth_failure = auth_runtime.FailureSnapshot.fromHttp(status, credential_source);
    const owned_message = if (auth_failure) |failure|
        try failure.renderText(ctx.alloc)
    else
        null;
    defer if (owned_message) |message| ctx.alloc.free(message);
    const msg = owned_message orelse if (detail.len > 0)
        std.mem.print(&buf, "HTTP {d}: {s}", .{ @backingInt(status), detail }) catch "HTTP error"
    else
        std.mem.print(&buf, "HTTP {d}", .{@backingInt(status)}) catch "HTTP error";
    // The failure that ends the turn stays an agent message even for a
    // client that shows notices: a failed turn returns only its stop reason,
    // and ACP v1 says an agent must not rely on a notice to report a fatal
    // error (`tests/tla/acp/AcpNotices.tla` FailureReportIsMessage).
    ctx.sendFxText(ctx.operationalMessageId(), msg, .http_failure) catch {};
}

test "a hook's tone is the ACP notice severity" {
    try std.testing.expectEqualStrings("info", hookNoticeSeverity(.neutral));
    try std.testing.expectEqualStrings("warning", hookNoticeSeverity(.warning));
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
