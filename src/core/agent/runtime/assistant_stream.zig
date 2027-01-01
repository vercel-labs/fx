const std = @import("std");
const builtin = @import("builtin");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const command_admission = @import("../../permissions/command_admission.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const types = @import("../../shared/types.zig");
const text_utils = @import("../../shared/text_utils.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const display_width = @import("../../shared/display_width.zig");
const token_estimate = @import("../../shared/token_estimate.zig");
const assistant_presentation = @import("../assistant_presentation.zig");
const io_mod = @import("../../shared/io.zig");
const file_mutation = @import("../../tooling/file_mutation.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const worker_runtime = @import("../worker_runtime.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../../builtins/tools.zig")
else
    struct {};

const runtime_deps = @import("deps.zig");
const runtime_telemetry = @import("telemetry.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const runtime_tool_presentation = @import("tool_presentation.zig");
const imitated_turn = @import("imitated_turn.zig");
const response_language = @import("response_language.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const WorkerEvent = worker_runtime.WorkerEvent;
const sanitizeAssistantText = text_utils.sanitizeAssistantText;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const SecondaryPublicationReport = runtime_tool_contracts.SecondaryPublicationReport;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;
const TablePayload = assistant_presentation.TablePayload;
const CodeBlockPayload = assistant_presentation.CodeBlockPayload;
const AssistantTailUpdate = assistant_presentation.AssistantTailUpdate;

const test_tools = [_]tool_dispatch.Tool{
    test_builtin_tools.read_file,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
    test_builtin_tools.shell,
    test_builtin_tools.ask_user_question,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };

pub const SemanticPresentationSink = struct {
    ctx: *anyopaque,
    /// Takes ownership of `table` only when it returns successfully.
    table: *const fn (ctx: *anyopaque, table: TablePayload) anyerror!void,
    /// Takes ownership of `block` only when it returns successfully.
    code_block: *const fn (ctx: *anyopaque, block: CodeBlockPayload) anyerror!void,
    thematic_rule: *const fn (ctx: *anyopaque) anyerror!void,
    /// Takes ownership of `update` only when it returns successfully. `alloc`
    /// is the allocator that made its buffers. Null when the sink shows no tail,
    /// so the stream builds no preview for it.
    assistant_tail: ?*const fn (ctx: *anyopaque, alloc: Allocator, update: AssistantTailUpdate) anyerror!void,
    /// Optional atomic delivery of committed rendered text together with its
    /// replacement provisional tail from the same chunk, so no frame renders
    /// between committing the text and installing its replacement tail.
    /// Takes ownership of `update` only when it returns successfully; `text` is
    /// borrowed for the duration of the call.
    text_and_tail: ?*const fn (ctx: *anyopaque, alloc: Allocator, text: []const u8, update: AssistantTailUpdate) anyerror!void = null,
    /// How provisional previews render the unfinished last line.
    open_line_preview: assistant_presentation.OpenLinePreview = .decided,
};

/// The tool calls a reply started, every tool alike, kept without allocation
/// so a reply cut off at its output limit can tell which calls it never
/// finished. Starts past `capacity` are counted, not kept.
pub const StreamedToolStarts = struct {
    pub const capacity = 64;
    const max_name_bytes = 64;
    const Start = struct {
        id_hash: u64,
        name_len: u8,
        name: [max_name_bytes]u8,
    };

    starts: [capacity]Start = undefined,
    kept: usize = 0,
    next_ordinal: u32 = 0,

    fn hash(id: []const u8) u64 {
        return std.hash.Wyhash.hash(0, id);
    }

    fn recordOrdinal(self: *StreamedToolStarts, id: []const u8, name: []const u8) u32 {
        const id_hash = hash(id);
        for (self.starts[0..self.kept], 0..) |start, idx| {
            if (start.id_hash == id_hash) return @intCast(idx);
        }
        const ordinal = self.next_ordinal;
        self.next_ordinal +|= 1;
        if (self.kept == capacity) return ordinal;
        const kept_name = text_utils.utf8PrefixByBytes(name, max_name_bytes);
        var start: Start = .{ .id_hash = id_hash, .name_len = @intCast(kept_name.len), .name = undefined };
        @memcpy(start.name[0..kept_name.len], kept_name);
        self.starts[self.kept] = start;
        self.kept += 1;
        return ordinal;
    }

    fn clear(self: *StreamedToolStarts) void {
        self.kept = 0;
        self.next_ordinal = 0;
    }

    const Unfinished = struct {
        count: usize = 0,
        /// Borrowed from the record until the next `clear`.
        first_tool: ?[]const u8 = null,
    };

    fn isCall(start: Start, call: ToolCall) bool {
        if (hash(call.id) == start.id_hash) return true;
        const provisional_id = call.provisional_id orelse return false;
        return hash(provisional_id) == start.id_hash;
    }

    /// The starts that none of `calls` finished, by id or by the id the
    /// stream first gave the call.
    pub fn unfinished(self: *const StreamedToolStarts, calls: []const ToolCall) Unfinished {
        var result: Unfinished = .{};
        starts: for (self.starts[0..self.kept]) |*start| {
            for (calls) |call| {
                if (isCall(start.*, call)) continue :starts;
            }
            result.count += 1;
            if (result.first_tool == null) result.first_tool = start.name[0..start.name_len];
        }
        return result;
    }

    /// Whether another call started after `call` did: the stream moved on,
    /// so `call` was whole before the reply was cut. The call that started
    /// last, and a call the record never saw start, may be the one the limit
    /// stopped.
    pub fn startedBefore(self: *const StreamedToolStarts, call: ToolCall) bool {
        for (self.starts[0..self.kept], 0..) |start, index| {
            if (isCall(start, call)) return index + 1 < self.kept;
        }
        return false;
    }
};

test "streamed tool starts tell which calls a cut reply never finished" {
    var starts: StreamedToolStarts = .{};
    _ = starts.recordOrdinal("read_a", "read_file");
    _ = starts.recordOrdinal("cut_1", "edit_file");
    _ = starts.recordOrdinal("cut_1", "edit_file");
    _ = starts.recordOrdinal("cut_2", "write_file");
    const finished = [_]ToolCall{
        .{ .id = "read_a", .name = "read_file", .arguments_json = "{}" },
        .{ .id = "fx_call_1", .name = "write_file", .arguments_json = "{}", .provisional_id = "cut_2" },
    };
    const unfinished = starts.unfinished(&finished);
    try std.testing.expectEqual(@as(usize, 1), unfinished.count);
    try std.testing.expectEqualStrings("edit_file", unfinished.first_tool.?);
    try std.testing.expectEqual(@as(usize, 3), starts.unfinished(&.{}).count);
    // Only a call another call started after is known to be whole.
    try std.testing.expect(starts.startedBefore(finished[0]));
    try std.testing.expect(!starts.startedBefore(finished[1]));
    try std.testing.expect(!starts.startedBefore(.{ .id = "never_started", .name = "read_file", .arguments_json = "{}" }));
    starts.clear();
    try std.testing.expectEqual(@as(usize, 0), starts.unfinished(&.{}).count);
}

pub const StreamChunkContext = struct {
    hooks: *const AgentRuntimeDeps,
    flush_assistant_stream_per_content_chunk: bool = false,
    semantic_presentation: ?SemanticPresentationSink = null,
    token_progress: ?*runtime_telemetry.TurnSummaryAccumulator = null,
    turn_id: u64,
    step_id: u64 = 0,
    alloc: Allocator = std.heap.c_allocator,
    saw_visible_text: bool = false,
    saw_tool_start: bool = false,
    /// A tool with no row of its own, such as a provider's code execution,
    /// started after text. That text stays buffered as it was; the next text
    /// starts a new paragraph after it (`streamAssistantChunk`).
    answer_after_tool_pending: bool = false,
    /// The text after such a tool has started, with line breaks only so far;
    /// the first text after them decides the paragraph break it still needs.
    paragraph_break_pending: bool = false,
    tool_starts: StreamedToolStarts = .{},
    saw_provider_tool_start: bool = false,
    /// A started tool may run at the provider and does more than read, so a
    /// failed attempt cannot run it again without checking.
    saw_unrepeatable_provider_tool_start: bool = false,
    /// Monotone per-attempt latch: true once any non-interruptible tool start or orphan delta arrives.
    saw_blocking_tool_start: bool = false,
    saw_visible_text_after_tool_start: bool = false,
    last_byte_was_newline: bool = false,
    trailing_newline_count: u8 = 0,
    /// Trailing line breaks ignoring horizontal whitespace (`' '`, `'\t'`,
    /// `'\r'`), capped at 2, so whitespace-only trailing lines still count as
    /// rendered blank rows when spacing a restart notice.
    trailing_blank_breaks: u8 = 0,
    first_model_output_at_ms: ?i64 = null,
    workspace_root: []const u8 = "",
    file_links: assistant_presentation.FileTargets = .{},
    markdown: assistant_presentation.MarkdownProcessor = .{},
    raw_text: std.ArrayList(u8) = .empty,
    /// Ends the reply where the model starts to write the next message itself.
    own_reply: imitated_turn.Filter = .{},
    interrupted_source: std.ArrayList(u8) = .empty,
    response_started: bool = false,
    published_phase: ?types.TurnPhase = null,
    published_blocks_steering: bool = false,
    published_held_block: ?types.HeldBlockProgress = null,
    held_block_sent_bytes: usize = 0,
    held_block_open_line_len: usize = 0,
    /// This attempt published Running, which keeps steering waiting for the
    /// step's tool calls until a Working ends it (`endToolsPhase`).
    holds_tools_phase: bool = false,
    initial_line_prefix: std.ArrayList(u8) = .empty,
    provisional_statuses: runtime_tool_presentation.ProvisionalToolStatuses = .{},
    response_language_expected: ?response_language.Script = null,
    response_language_accepted: bool = false,
    response_language_hold_until_completion: bool = false,
    response_language_next_probe_bytes: usize = 5,
    /// The tail last sent to the sink, to skip a send when nothing changed.
    sent_tail: std.ArrayList(assistant_presentation.Event) = .empty,
    /// Set when committed text or a block went out after the last tail. The
    /// consumer clears its tail on a commit, so an open tail equal to
    /// `sent_tail` must be sent again.
    committed_since_tail: bool = false,
    /// Tail previews this stream has rendered. A test reads it to see that a sink with no tail builds none.
    tail_previews_built: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},

    fn markModelOutput(self: *StreamChunkContext) void {
        if (self.first_model_output_at_ms == null) self.first_model_output_at_ms = io_mod.milliTimestamp();
    }

    fn recordTextOutput(self: *StreamChunkContext, text: []const u8) void {
        if (text.len > 0) self.committed_since_tail = true;
        if (text.len > 0 and self.saw_tool_start) {
            self.saw_visible_text_after_tool_start = true;
        }
        if (text.len > 0) {
            const non_ws = std.mem.trimEnd(u8, text, " \t\r\n");
            const blank_breaks = lineBreaksIn(text[non_ws.len..]);
            if (non_ws.len == 0) {
                self.trailing_blank_breaks = @intCast(@min(2, self.trailing_blank_breaks + blank_breaks));
            } else {
                self.trailing_blank_breaks = @intCast(@min(2, blank_breaks));
            }
        }
        // A `\r\n` counts as one line break, and line breaks alone, such as
        // a `\r` and a `\n` in chunks of their own, add to the ones before.
        const rest = std.mem.trimEnd(u8, text, "\r\n");
        const trailing = lineBreaksIn(text[rest.len..]);
        if (text.len > 0 and rest.len == 0) {
            if (trailing == 0) return;
            self.last_byte_was_newline = true;
            self.trailing_newline_count = @intCast(@min(2, self.trailing_newline_count + trailing));
            return;
        }
        if (trailing == 0) {
            self.last_byte_was_newline = false;
            self.trailing_newline_count = 0;
            return;
        }
        self.last_byte_was_newline = true;
        self.trailing_newline_count = @intCast(@min(trailing, 2));
    }

    fn recordSemanticBoundary(self: *StreamChunkContext) void {
        self.committed_since_tail = true;
        if (self.saw_tool_start) {
            self.saw_visible_text_after_tool_start = true;
        }
        self.last_byte_was_newline = true;
        self.trailing_newline_count = 1;
        self.trailing_blank_breaks = 1;
    }

    pub fn deinit(self: *StreamChunkContext) void {
        self.clearHeldLanguageMirror();
        self.file_links.deinit(self.alloc);
        self.markdown.deinit(self.alloc);
        self.raw_text.deinit(self.alloc);
        self.interrupted_source.deinit(self.alloc);
        self.initial_line_prefix.deinit(self.alloc);
        self.provisional_statuses.deinit(self.alloc);
        deinitEventList(self.alloc, &self.sent_tail);
    }

    fn clearHeldLanguageMirror(self: *const StreamChunkContext) void {
        if (self.hooks.clear_held_language_text) |clear| clear(self.hooks.ctx);
    }

    pub fn start_response(self: *StreamChunkContext) !void {
        if (self.response_started) return;
        try self.hooks.push_text(self.hooks.ctx, .assistant_started);
        self.response_started = true;
    }

    /// The turn now holds the text a cut-off attempt wrote, before steering
    /// that joined, so a later cancel or failure of the step does not add
    /// that text to the turn again.
    pub fn forgetInterruptedSource(self: *StreamChunkContext) void {
        self.interrupted_source.clearRetainingCapacity();
    }

    /// The text the request's attempts wrote joined the turn, as steering
    /// that joins a request waiting to be sent again does
    /// (`orchestrator.zig` `StepCancel.waitForResend`), so the stream holds
    /// none of it: the next attempt neither restarts that text nor saves it
    /// again.
    pub fn forgetAttemptText(self: *StreamChunkContext) void {
        self.raw_text.clearRetainingCapacity();
        self.interrupted_source.clearRetainingCapacity();
    }

    /// Discards a repetitive or oversized attempt without swapping partial text
    /// into `interrupted_source` or printing a restart banner. When accepted
    /// text was already emitted, signals an empty restart and fresh start so
    /// hosts drop any streamed preview before the next attempt or terminal end.
    pub noinline fn discardRepetitiveAttempt(self: *StreamChunkContext) !void {
        const had_accepted = self.accepted_source().len > 0;
        self.forgetAttemptText();
        try self.beginRecoveryAttempt();
        if (had_accepted) {
            try self.hooks.push_text(self.hooks.ctx, .{ .assistant_restarted = "" });
            try self.hooks.push_text(self.hooks.ctx, .assistant_started);
        }
    }

    pub fn beginRecoveryAttempt(self: *StreamChunkContext) !void {
        self.own_reply = .{};
        if (self.response_language_staging()) {
            self.drop_staged_response_language_candidate();
        }
        if (self.raw_text.items.len > 0) {
            self.markdown.discardHeldBlock();
            try flushAssistantStream(self);
            const restarted_notice = "\n\n↻ Restarted the answer\n\n";
            const leading_newlines: usize = @min(self.trailing_blank_breaks, 2);
            try self.hooks.push_text(self.hooks.ctx, .{
                .assistant_restarted = restarted_notice[leading_newlines..],
            });
            debug_trace.logf("agent", "restarting response preview_bytes={d} superseded_preview_bytes={d}", .{
                self.raw_text.items.len,
                self.interrupted_source.items.len,
            });
            std.mem.swap(std.ArrayList(u8), &self.raw_text, &self.interrupted_source);
            self.raw_text.clearRetainingCapacity();
        }
        self.markdown.deinit(self.alloc);
        self.markdown = .{};
        self.file_links.deinit(self.alloc);
        self.initial_line_prefix.clearRetainingCapacity();
        self.clearHeldLanguageMirror();
        self.saw_visible_text = false;
        self.response_started = false;
        self.last_byte_was_newline = false;
        self.trailing_newline_count = 0;
        self.trailing_blank_breaks = 0;
        self.response_language_accepted = false;
        self.response_language_next_probe_bytes = 5;
        self.saw_tool_start = false;
        self.answer_after_tool_pending = false;
        self.paragraph_break_pending = false;
        self.tool_starts.clear();
        for (self.provisional_statuses.tracked.items) |*status| status.prior = true;
        self.saw_provider_tool_start = false;
        self.saw_unrepeatable_provider_tool_start = false;
        self.saw_blocking_tool_start = false;
        self.saw_visible_text_after_tool_start = false;
        self.first_model_output_at_ms = null;
        self.published_phase = null;
        self.published_blocks_steering = false;
        publishHeldBlockProgress(self, null);
        try sendAssistantTail(self);
    }

    pub fn accepted_source(self: *const StreamChunkContext) []const u8 {
        return if (self.response_language_staging()) "" else self.raw_text.items;
    }

    pub fn accepted_source_or(self: *const StreamChunkContext, fallback: []const u8) []const u8 {
        if (self.response_language_staging()) return "";
        return if (self.raw_text.items.len > 0) self.raw_text.items else fallback;
    }

    pub fn interruption_source_or(self: *const StreamChunkContext, fallback: []const u8) []const u8 {
        if (!self.response_language_staging()) {
            if (self.raw_text.items.len > 0) return self.raw_text.items;
            return if (fallback.len > 0) fallback else self.interrupted_source.items;
        }
        const candidate = if (self.raw_text.items.len > 0) self.raw_text.items else fallback;
        if (candidate.len == 0) return self.interrupted_source.items;
        const actual = response_language.evidence(candidate).script orelse return candidate;
        return if (actual == self.response_language_expected.?) candidate else self.interrupted_source.items;
    }

    pub fn accept_staged_response_language(self: *StreamChunkContext) !void {
        if (!self.response_language_staging()) return;
        self.response_language_accepted = true;
        self.clearHeldLanguageMirror();
        try publishAssistantChunkResolved(self, self.raw_text.items);
    }

    /// Decides held response-language text when a stream is cancelled, using
    /// the same rule as stream completion and `interruption_source_or`:
    /// accepted or undecidable text (e.g. an English reply or a fenced code
    /// block with no prose evidence) commits once before the cancel notice;
    /// rejected wrong-language text is dropped without ever appearing on screen.
    pub fn resolveHeldResponseLanguageOnCancel(self: *StreamChunkContext) !void {
        if (!self.response_language_staging()) return;
        if (self.raw_text.items.len == 0) return;
        const actual = response_language.evidence(self.raw_text.items).script;
        if (actual != null and actual.? != self.response_language_expected.?) {
            self.drop_staged_response_language_candidate();
            return;
        }
        try self.hooks.push_event(self.hooks.ctx, .{ .assistant_presentation = .cancelled_held_begin });
        defer self.hooks.push_event(self.hooks.ctx, .{ .assistant_presentation = .cancelled_held_end }) catch {};
        try self.accept_staged_response_language();
        try flushAssistantStream(self);
        try finishAssistantTail(self);
    }

    pub fn drop_staged_response_language_candidate(self: *StreamChunkContext) void {
        if (!self.response_language_staging()) return;
        if (self.raw_text.items.len > 0) {
            debug_trace.logf(
                "agent",
                "dropping rejected response language candidate kind=staged_response size={d} reason=language_mismatch",
                .{self.raw_text.items.len},
            );
        }
        self.raw_text.clearRetainingCapacity();
        self.clearHeldLanguageMirror();
        self.file_links.deinit(self.alloc);
        self.initial_line_prefix.clearRetainingCapacity();
        self.saw_visible_text = false;
        self.answer_after_tool_pending = false;
        self.paragraph_break_pending = false;
        self.last_byte_was_newline = false;
        self.trailing_newline_count = 0;
        self.trailing_blank_breaks = 0;
        self.response_language_next_probe_bytes = 5;
    }

    /// The reply's language check has not decided yet. This holds before
    /// any text arrives too; see `holdsTextForLanguageCheck`.
    fn response_language_staging(self: *const StreamChunkContext) bool {
        return self.response_language_expected != null and
            !self.response_language_accepted;
    }

    /// Text of the reply is held for the language check and has not shown yet.
    pub fn holdsTextForLanguageCheck(self: *const StreamChunkContext) bool {
        return self.response_language_staging() and self.raw_text.items.len > 0;
    }

    /// Restores durable partial source before a restarted turn sends anything.
    /// The next attempt retains it as interruption evidence and starts fresh.
    /// Surfaces that already show the preview do not emit it again here.
    pub fn restoreRecoverySource(
        self: *StreamChunkContext,
        source: []const u8,
        already_presented: bool,
    ) !void {
        if (source.len == 0) return;
        if (already_presented) {
            try self.raw_text.appendSlice(self.alloc, source);
            self.response_language_accepted = true;
            self.recordTextOutput(source);
            return;
        }
        try streamAssistantChunk(self, source);
        try flushAssistantStream(self);
    }
};

pub fn onStreamContentChunk(ctx: *anyopaque, chunk: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    if (chunk.len == 0) return stream_ctx.own_reply.partEnded();
    stream_ctx.markModelOutput();
    publishTurnPhase(stream_ctx, .generating);
    if (stream_ctx.token_progress) |progress| {
        pushTokenProgressUpdate(stream_ctx, progress.consumeContent(chunk)) catch |err| {
            debug_trace.logf("agent", "token progress publication failed source=content err={t}", .{err});
        };
    }
    stream_ctx.own_reply.push(chunk, OwnTextSink{ .stream_ctx = stream_ctx });
    if (stream_ctx.flush_assistant_stream_per_content_chunk) {
        flushAssistantStream(stream_ctx) catch {};
    }
}

/// Streams the text still held as a possible imitated message: the reply
/// ended, so the text is the model's own.
pub fn finishStreamContent(stream_ctx: *StreamChunkContext) void {
    stream_ctx.own_reply.finish(OwnTextSink{ .stream_ctx = stream_ctx });
}

/// Shows the line the text left open before a tool call's row.
pub fn onStreamToolEvent(stream_ctx: *StreamChunkContext) void {
    stream_ctx.own_reply.toolStarted(OwnTextSink{ .stream_ctx = stream_ctx });
}

const OwnTextSink = struct {
    stream_ctx: *StreamChunkContext,

    pub fn write(self: OwnTextSink, text: []const u8) void {
        // A chunk that cannot be shown is dropped; the finished reply still has it.
        streamAssistantChunk(self.stream_ctx, text) catch {};
    }
};

pub fn onStreamReasoningChunk(ctx: *anyopaque, chunk: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.markModelOutput();
    publishTurnPhase(stream_ctx, .thinking);
    if (stream_ctx.token_progress) |progress| {
        pushTokenProgressUpdate(stream_ctx, progress.consumeReasoning(chunk)) catch |err| {
            debug_trace.logf("agent", "token progress publication failed source=reasoning err={t}", .{err});
        };
    }
    if (stream_ctx.hooks.push_reasoning_delta) |push| {
        push(stream_ctx.hooks.ctx, chunk) catch |err| {
            debug_trace.logf("agent", "reasoning publication failed err={t}", .{err});
        };
    }
}

/// The provider began a reasoning block, which may never stream text: the
/// model thinks, and this is the request's first output. It adds no
/// reasoning text, so nothing reaches the thought chunks or the token count.
pub fn onStreamReasoningStart(ctx: *anyopaque) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.markModelOutput();
    publishTurnPhase(stream_ctx, .thinking);
}

fn publishHeldBlockProgress(stream_ctx: *StreamChunkContext, next: ?types.HeldBlockProgress) void {
    if (next == null) {
        if (stream_ctx.published_held_block == null and stream_ctx.held_block_sent_bytes == 0 and stream_ctx.held_block_open_line_len == 0) return;
        const boxed = worker_runtime.box(std.heap.c_allocator, types.HeldBlockUpdate{}) catch |err| {
            debug_trace.logf("agent", "held block progress allocation failed err={t}", .{err});
            return;
        };
        stream_ctx.hooks.push_event(stream_ctx.hooks.ctx, .{ .turn_held_block_update = boxed }) catch |err| {
            debug_trace.logf("agent", "held block progress publication failed err={t}", .{err});
            return;
        };
        stream_ctx.published_held_block = null;
        stream_ctx.held_block_sent_bytes = 0;
        stream_ctx.held_block_open_line_len = 0;
        return;
    }
    const processor = &stream_ctx.markdown;
    var raw = processor.heldBlockRaw(stream_ctx.alloc) catch |err| {
        debug_trace.logf("agent", "held block snapshot failed err={t}", .{err});
        return;
    };
    defer if (raw) |*r| r.deinit(stream_ctx.alloc);
    const progress_changed = !std.meta.eql(stream_ctx.published_held_block, next);
    const kind_changed = if (stream_ctx.published_held_block) |prev| prev.kind != next.?.kind else true;
    const committed_body = if (raw) |r| r.committed else "";
    const reset = kind_changed or committed_body.len < stream_ctx.held_block_sent_bytes;
    const delta_start = if (reset) 0 else stream_ctx.held_block_sent_bytes;
    const committed_delta = committed_body[delta_start..];
    const open_line = if (raw) |r| r.open_line else "";
    const open_changed = open_line.len != stream_ctx.held_block_open_line_len or open_line.len > 0;
    if (!progress_changed and !reset and committed_delta.len == 0 and !open_changed) return;
    const update = worker_runtime.dupeHeldBlockUpdate(std.heap.c_allocator, .{
        .progress = next,
        .reset = reset,
        .language = if (reset and raw != null) raw.?.language else "",
        .committed_delta = committed_delta,
        .open_line = open_line,
    }) catch |err| {
        debug_trace.logf("agent", "held block progress allocation failed err={t}", .{err});
        return;
    };
    const boxed = worker_runtime.box(std.heap.c_allocator, update) catch |err| {
        worker_runtime.freeHeldBlockUpdate(std.heap.c_allocator, update);
        debug_trace.logf("agent", "held block progress box allocation failed err={t}", .{err});
        return;
    };
    stream_ctx.hooks.push_event(stream_ctx.hooks.ctx, .{ .turn_held_block_update = boxed }) catch |err| {
        debug_trace.logf("agent", "held block progress publication failed err={t}", .{err});
        return;
    };
    stream_ctx.published_held_block = next;
    stream_ctx.held_block_sent_bytes = committed_body.len;
    stream_ctx.held_block_open_line_len = open_line.len;
}

fn syncHeldBlockProgress(stream_ctx: *StreamChunkContext) void {
    if (stream_ctx.response_language_staging()) return;
    publishHeldBlockProgress(stream_ctx, stream_ctx.markdown.heldBlockProgress());
}

fn streamToolStartIsInterruptible(
    registry: tool_dispatch.Registry,
    tool_name: []const u8,
    provider_executed: ?bool,
) bool {
    if (tool_name.len == 0 or provider_executed == false) return false;
    if (provider_executed == null and !runtime_tool_presentation.isProviderSearchAlias(tool_name)) return false;
    return runtime_tool_presentation.providerToolOnlyReads(registry, tool_name);
}

/// Latches `saw_blocking_tool_start` fail-closed without mutating `saw_tool_start` or ordinals.
pub fn noteStreamToolStartForSteering(
    stream_ctx: *StreamChunkContext,
    tool_name: []const u8,
    provider_executed: ?bool,
) bool {
    if (!streamToolStartIsInterruptible(stream_ctx.hooks.tool_registry, tool_name, provider_executed)) {
        stream_ctx.saw_blocking_tool_start = true;
    }
    return stream_ctx.saw_blocking_tool_start;
}

pub fn publishTurnPhase(stream_ctx: *StreamChunkContext, phase: types.TurnPhase) void {
    const blocks_steering = phase == .running and stream_ctx.saw_blocking_tool_start;
    if (stream_ctx.published_phase == phase and stream_ctx.published_blocks_steering == blocks_steering) return;
    stream_ctx.hooks.push_event(stream_ctx.hooks.ctx, .{ .turn_phase_update = .{
        .turn_id = stream_ctx.turn_id,
        .step_id = stream_ctx.step_id,
        .phase = phase,
        .blocks_steering = blocks_steering,
    } }) catch |err| {
        debug_trace.logf("agent", "turn phase publication failed phase={s} err={t}", .{ @tagName(phase), err });
        return;
    };
    stream_ctx.published_phase = phase;
    stream_ctx.published_blocks_steering = blocks_steering;
    switch (phase) {
        .running => if (blocks_steering) {
            stream_ctx.holds_tools_phase = true;
        },
        .working => stream_ctx.holds_tools_phase = false,
        .thinking, .generating => {},
    }
}

/// Ends the tools phase this attempt's Running began, once none of its tool
/// calls runs here: the attempt failed, or its reply ended with no call for
/// fx to run, as when the provider ran its tool. A steer then cuts the turn
/// short again, as in a reply with no tool call (worker_runtime.zig
/// `applyToolBoundaryPhaseLocked`, libfx_steering.zig `noteToolsPhaseEnded`).
pub fn endToolsPhase(stream_ctx: *StreamChunkContext) void {
    if (stream_ctx.holds_tools_phase) publishTurnPhase(stream_ctx, .working);
}

pub fn onStreamToolInputChunk(ctx: *anyopaque, chunk: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    if (!stream_ctx.saw_tool_start) stream_ctx.saw_blocking_tool_start = true;
    publishTurnPhase(stream_ctx, .running);
    if (stream_ctx.token_progress) |progress| {
        pushTokenProgressUpdate(stream_ctx, progress.consumeToolInput(chunk)) catch |err| {
            debug_trace.logf("agent", "token progress publication failed source=tool_input err={t}", .{err});
        };
    }
}

/// A streamed tool call's arguments so far, by its id: a subagent call's row
/// names its subagent as soon as they hold the name.
pub fn onStreamToolInputProgress(ctx: *anyopaque, tool_id: []const u8, arguments: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.provisional_statuses.observeArguments(
        stream_ctx.hooks,
        stream_ctx.alloc,
        stream_ctx.turn_id,
        tool_id,
        arguments,
    ) catch |err| {
        debug_trace.logf("ui_activity", "streamed tool row not named call_id={s} err={t}", .{ tool_id, err });
    };
}

pub fn pushTokenProgressUpdate(stream_ctx: *StreamChunkContext, update: runtime_telemetry.TokenProgressUpdate) !void {
    switch (update) {
        .unchanged => {},
        .changed => {
            const progress = stream_ctx.token_progress orelse return;
            try stream_ctx.hooks.push_event(stream_ctx.hooks.ctx, .{ .turn_token_update = progress.tokenProgress() });
        },
        .invalid => debug_trace.logf("agent", "token progress observation ignored reason=invalid_sequence", .{}),
    }
}

/// Text after a tool starts a new answer. A provider-run tool sends no start
/// of its own before the reply ends, so this is the only place a host learns
/// of it.
fn startAnswerAfterTool(stream_ctx: *StreamChunkContext) void {
    if (!stream_ctx.saw_visible_text) return;
    stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .answer_break) catch |err| {
        debug_trace.logf("agent", "dropped the answer break after a tool start: {t}", .{err});
    };
}

/// Commit the text before a tool row, whether the stream announced the
/// tool's input or delivered a complete search result directly.
pub fn beforeToolRow(stream_ctx: *StreamChunkContext, first_tool_in_step: bool) void {
    stream_ctx.markModelOutput();
    // Pre-tool prose is complete once a tool starts, so resolve any held
    // response-language check now. Accepted prose commits ahead of the tool
    // row in chronological order (matching resume and starting a fresh group);
    // mismatched prose stays unshown and is discarded at step completion.
    if (stream_ctx.response_language_staging() and stream_ctx.raw_text.items.len > 0) {
        const decision = response_language.decide(.{
            .expected = stream_ctx.response_language_expected,
            .candidate = response_language.evidence(stream_ctx.raw_text.items),
            .has_tool_calls = true,
        });
        switch (decision) {
            .accept, .undecidable => stream_ctx.accept_staged_response_language() catch {},
            .accept_without_prose, .retry_once, .fail_without_commit => {},
        }
    }
    flushAssistantStream(stream_ctx) catch {};
    if (stream_ctx.saw_visible_text and !stream_ctx.last_byte_was_newline) {
        stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = "\n" }) catch {};
        stream_ctx.recordTextOutput("\n");
    }
    // Flushing text that arrived before the step's first tool is pre-tool text,
    // not text written after a tool started.
    if (first_tool_in_step) stream_ctx.saw_visible_text_after_tool_start = false;
    startAnswerAfterTool(stream_ctx);
    if (first_tool_in_step and
        stream_ctx.saw_visible_text and
        stream_ctx.turn_id != 0 and
        stream_ctx.step_id != 0)
    {
        stream_ctx.provisional_statuses.presentation_group_id = .{
            .turn_id = stream_ctx.turn_id,
            .anchor_step_id = stream_ctx.step_id,
        };
    }
    publishTurnPhase(stream_ctx, .running);
}

pub fn onStreamToolStart(ctx: *anyopaque, tool_id: []const u8, tool_name: []const u8, label_value: ?[]const u8, arguments_json: ?[]const u8) void {
    onStreamToolStartWithProvenance(ctx, tool_id, tool_name, label_value, arguments_json, null);
}

pub fn onStreamToolStartWithProvenance(ctx: *anyopaque, tool_id: []const u8, tool_name: []const u8, label_value: ?[]const u8, arguments_json: ?[]const u8, provider_executed: ?bool) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    const first_tool_in_step = !stream_ctx.saw_tool_start;
    _ = noteStreamToolStartForSteering(stream_ctx, tool_name, provider_executed);
    const ordinal = recordStreamToolStartOrdinal(ctx, tool_id, tool_name);
    const preflight = runtime_tool_presentation.ProvisionalToolStatuses.preflight(
        stream_ctx.hooks.tool_registry,
        tool_name,
        stream_ctx.hooks.pending_tool_headers,
    ) orelse {
        if (stream_ctx.raw_text.items.len > 0) stream_ctx.answer_after_tool_pending = true;
        publishTurnPhase(stream_ctx, .running);
        return;
    };
    beforeToolRow(stream_ctx, first_tool_in_step);
    // Published last: the flush above can push the response's trailing
    // newline, and any text landing after the notice reopens the response
    // row. Each call carries its reserved step ordinal so known calls after an
    // unknown tool still show immediately while preserving final model order.
    if (preflight.emit_provisional) {
        const step_order: ?types.ToolStepOrder = if (stream_ctx.step_id != 0)
            .{ .step_id = stream_ctx.step_id, .ordinal = ordinal }
        else
            null;
        stream_ctx.provisional_statuses.publishWithOrder(
            stream_ctx.hooks,
            stream_ctx.alloc,
            stream_ctx.turn_id,
            tool_id,
            tool_name,
            preflight.activity_kind,
            preflight.action_label,
            label_value,
            arguments_json,
            step_order,
            stream_ctx.saw_blocking_tool_start,
        ) catch |err| {
            debug_trace.logf("agent", "dropped provisional tool status publish: {t}", .{err});
        };
    }
}

pub fn recordStreamToolStart(ctx: *anyopaque, tool_id: []const u8, tool_name: []const u8) void {
    _ = recordStreamToolStartOrdinal(ctx, tool_id, tool_name);
}

pub fn noteProviderToolStart(stream_ctx: *StreamChunkContext, tool_name: []const u8) void {
    stream_ctx.saw_tool_start = true;
    stream_ctx.saw_provider_tool_start = true;
    if (!runtime_tool_presentation.providerToolOnlyReads(stream_ctx.hooks.tool_registry, tool_name)) {
        stream_ctx.saw_unrepeatable_provider_tool_start = true;
    }
}

fn recordStreamToolStartOrdinal(ctx: *anyopaque, tool_id: []const u8, tool_name: []const u8) u32 {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.saw_tool_start = true;
    const ordinal = stream_ctx.tool_starts.recordOrdinal(tool_id, tool_name);
    if (runtime_tool_presentation.streamStartMayHaveExecutedAtProvider(
        stream_ctx.hooks.tool_registry,
        tool_name,
    )) {
        noteProviderToolStart(stream_ctx, tool_name);
    }
    return ordinal;
}

/// How many line breaks a run of `\r` and `\n` bytes holds, with `\r\n` as one.
fn lineBreaksIn(run: []const u8) usize {
    return std.mem.count(u8, run, "\n");
}

/// The line breaks the text after a tool with no row needs before it, so it
/// sits one blank line from the text before the tool, as if the model wrote
/// the break: none when that text or this chunk already brings them.
fn paragraphBreakAfterTool(text_before: []const u8, chunk: []const u8) []const u8 {
    const before = std.mem.trimEnd(u8, text_before, "\r\n");
    if (std.mem.trim(u8, before, &std.ascii.whitespace).len == 0) return "";
    const after = std.mem.trimStart(u8, chunk, "\r\n");
    const have = lineBreaksIn(text_before[before.len..]) + lineBreaksIn(chunk[0 .. chunk.len - after.len]);
    return "\n\n"[@min(2, have)..];
}

fn streamAssistantChunk(stream_ctx: *StreamChunkContext, chunk: []const u8) !void {
    if (chunk.len == 0) return;
    if (stream_ctx.answer_after_tool_pending) {
        stream_ctx.answer_after_tool_pending = false;
        try flushAssistantStream(stream_ctx);
        startAnswerAfterTool(stream_ctx);
        stream_ctx.paragraph_break_pending = true;
    }
    // Line breaks alone count for the text after them, so the break waits,
    // with no flush between them and that text: a `\r\n` split over two
    // chunks stays one line break.
    if (stream_ctx.paragraph_break_pending and std.mem.trimStart(u8, chunk, "\r\n").len > 0) {
        stream_ctx.paragraph_break_pending = false;
        // The break goes into the reply's own text, so every host shows it
        // and the saved reply keeps it.
        try streamAssistantChunk(stream_ctx, paragraphBreakAfterTool(stream_ctx.raw_text.items, chunk));
    }
    const alloc = stream_ctx.alloc;
    try stream_ctx.raw_text.appendSlice(alloc, chunk);
    if (stream_ctx.hooks.render_assistant_text) {
        const raw = stream_ctx.raw_text.items;
        assistant_presentation.prepareFileLinks(&stream_ctx.file_links, alloc, stream_ctx.workspace_root, raw, raw.len - chunk.len);
        stream_ctx.markdown.file_links = &stream_ctx.file_links;
    }
    if (stream_ctx.response_language_staging()) {
        if (!stream_ctx.response_language_hold_until_completion and
            stream_ctx.raw_text.items.len >= stream_ctx.response_language_next_probe_bytes)
        {
            const prefix = text_utils.utf8PrefixByBytes(
                stream_ctx.raw_text.items,
                response_language.probe_limit_bytes,
            );
            if (response_language.evidence(prefix).script == stream_ctx.response_language_expected) {
                try stream_ctx.accept_staged_response_language();
                return;
            } else if (stream_ctx.raw_text.items.len >= response_language.probe_limit_bytes) {
                stream_ctx.response_language_next_probe_bytes = std.math.maxInt(usize);
            } else {
                stream_ctx.response_language_next_probe_bytes = @min(
                    response_language.probe_limit_bytes,
                    @max(stream_ctx.raw_text.items.len +| 1, stream_ctx.raw_text.items.len *| 2),
                );
            }
        }
        // Text that may still be rejected is never drawn on screen
        // (`tests/tla/assistant_stream/StagedPreview.tla` UnacceptedNeverShown),
        // but raw held bytes are mirrored so the exit-flush owner can decide
        // and print accepted/undecidable content if process exit interrupts streaming.
        if (stream_ctx.hooks.note_held_language_chunk) |note| {
            note(stream_ctx.hooks.ctx, stream_ctx.response_language_expected, chunk);
        }
        return;
    }
    try publishAssistantChunkResolved(stream_ctx, chunk);
}

/// Publishes one chunk whole, for every sink: the screen that paces text
/// splits it into words itself.
fn publishAssistantChunkResolved(stream_ctx: *StreamChunkContext, chunk: []const u8) !void {
    if (chunk.len == 0) return;
    const alloc = stream_ctx.alloc;
    try stream_ctx.start_response();
    try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_source = chunk });
    if (!stream_ctx.hooks.render_assistant_text) {
        if (std.mem.trim(u8, chunk, " \t\r\n").len > 0) stream_ctx.saw_visible_text = true;
        stream_ctx.recordTextOutput(chunk);
        return;
    }

    var start: usize = 0;
    var initial_prefix_to_emit: ?[]const u8 = null;
    var clear_initial_line_prefix = false;
    defer if (clear_initial_line_prefix) stream_ctx.initial_line_prefix.clearRetainingCapacity();
    if (!stream_ctx.saw_visible_text) {
        while (start < chunk.len and isTrimmedAssistantPrefixByte(chunk[start])) : (start += 1) {
            switch (chunk[start]) {
                ' ', '\t' => try stream_ctx.initial_line_prefix.append(alloc, chunk[start]),
                '\n' => stream_ctx.initial_line_prefix.clearRetainingCapacity(),
                else => {},
            }
        }
        if (start == chunk.len) return;
        if (hasResponseLeadingIndentedCodePrefix(stream_ctx.initial_line_prefix.items)) {
            initial_prefix_to_emit = stream_ctx.initial_line_prefix.items;
        }
        stream_ctx.saw_visible_text = true;
        clear_initial_line_prefix = true;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    var completion = assistant_presentation.TableCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticTable,
    };
    var code_completion = assistant_presentation.CodeBlockCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticCodeBlock,
    };
    var thematic_rule_completion = assistant_presentation.ThematicRuleCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticThematicRule,
    };
    const table_completion: ?*const assistant_presentation.TableCompletion = if (stream_ctx.semantic_presentation != null)
        &completion
    else
        null;
    const semantic_code_completion: ?*const assistant_presentation.CodeBlockCompletion = if (stream_ctx.semantic_presentation != null)
        &code_completion
    else
        null;
    const semantic_thematic_rule_completion: ?*const assistant_presentation.ThematicRuleCompletion = if (stream_ctx.semantic_presentation != null)
        &thematic_rule_completion
    else
        null;
    const EmitState = struct {
        stream_ctx: *StreamChunkContext,
        out: *std.ArrayList(u8),
        initial_prefix_to_emit: ?[]const u8,
        table_completion: ?*const assistant_presentation.TableCompletion,
        semantic_code_completion: ?*const assistant_presentation.CodeBlockCompletion,
        semantic_thematic_rule_completion: ?*const assistant_presentation.ThematicRuleCompletion,

        fn emitSlice(self: *@This(), alloc_arg: Allocator, slice: []const u8, _: usize, _: bool) !void {
            if (self.initial_prefix_to_emit) |prefix| {
                self.initial_prefix_to_emit = null;
                try self.stream_ctx.markdown.pushWithCompletions(alloc_arg, prefix, self.out, .{
                    .table = self.table_completion,
                    .code = self.semantic_code_completion,
                    .thematic_rule = self.semantic_thematic_rule_completion,
                });
            }
            try self.stream_ctx.markdown.pushWithCompletions(alloc_arg, slice, self.out, .{
                .table = self.table_completion,
                .code = self.semantic_code_completion,
                .thematic_rule = self.semantic_thematic_rule_completion,
            });
            try emitCommittedTextAndTail(self.stream_ctx, self.out);
        }
    };
    var emit_state = EmitState{
        .stream_ctx = stream_ctx,
        .out = &out,
        .initial_prefix_to_emit = initial_prefix_to_emit,
        .table_completion = table_completion,
        .semantic_code_completion = semantic_code_completion,
        .semantic_thematic_rule_completion = semantic_thematic_rule_completion,
    };
    try emit_state.emitSlice(alloc, chunk[start..], chunk.len, true);
}

/// Whether the consumer already shows `tail`. A commit since the last send
/// cleared the consumer's tail, so a non-empty tail is not shown then.
fn tailAlreadyShown(stream_ctx: *const StreamChunkContext, tail: []const assistant_presentation.Event) bool {
    if (stream_ctx.committed_since_tail and tail.len > 0) return false;
    return eventSlicesEqual(tail, stream_ctx.sent_tail.items);
}

fn eventSlicesEqual(a: []const assistant_presentation.Event, b: []const assistant_presentation.Event) bool {
    if (a.len != b.len) return false;
    for (a, b) |lhs, rhs| {
        if (!eventsEqual(lhs, rhs)) return false;
    }
    return true;
}

fn eventsEqual(a: assistant_presentation.Event, b: assistant_presentation.Event) bool {
    const Tag = std.meta.Tag(assistant_presentation.Event);
    if (@as(Tag, a) != @as(Tag, b)) return false;
    return switch (a) {
        .text => |t| std.mem.eql(u8, t, b.text),
        .attempt_restart => |t| std.mem.eql(u8, t, b.attempt_restart),
        .thematic_rule, .attempt_start, .operational_text_shown, .cancelled_held_begin, .cancelled_held_end => true,
        .code_block => |cb| std.mem.eql(u8, cb.language, b.code_block.language) and
            std.mem.eql(u8, cb.code, b.code_block.code) and
            cb.last_line_has_lf == b.code_block.last_line_has_lf,
        .table => |t| blk: {
            if (t.column_count != b.table.column_count) break :blk false;
            if (!std.mem.eql(assistant_presentation.TableColumnAlign, t.alignments, b.table.alignments)) break :blk false;
            if (t.rows.len != b.table.rows.len) break :blk false;
            for (t.rows, b.table.rows) |r1, r2| {
                if (r1.cells.len != r2.cells.len) break :blk false;
                for (r1.cells, r2.cells) |c1, c2| {
                    if (!std.mem.eql(u8, c1, c2)) break :blk false;
                }
            }
            break :blk true;
        },
        .assistant_tail => |tail| eventSlicesEqual(tail.events, b.assistant_tail.events),
        .staged_assistant_tail => |staged| staged.mode == b.staged_assistant_tail.mode and
            std.mem.eql(u8, staged.committed_text, b.staged_assistant_tail.committed_text) and
            eventSlicesEqual(staged.events, b.staged_assistant_tail.events),
    };
}

/// Delivers one chunk's newly committed text and replacement provisional tail.
/// When a sink accepts atomic `text_and_tail` delivery and a non-empty tail
/// remains after the committed text, both travel as one presentation step so no
/// frame can render with the provisional tail erased in between
/// (`tests/tla/assistant_stream/StreamTail.tla` `RevealNeverShrinks`).
fn emitCommittedTextAndTail(stream_ctx: *StreamChunkContext, out: *std.ArrayList(u8)) !void {
    if (comptime assistant_presentation.builds_previews) {
        if (out.items.len > 0) {
            if (stream_ctx.semantic_presentation) |sink| {
                if (sink.text_and_tail != null) {
                    const alloc = stream_ctx.alloc;
                    var tail: std.ArrayList(assistant_presentation.Event) = .empty;
                    defer deinitEventList(alloc, &tail);
                    if (comptime builtin.is_test) stream_ctx.tail_previews_built += 1;
                    _ = try stream_ctx.markdown.renderProvisionalWithPolicy(alloc, &tail, sink.open_line_preview);
                    if (tail.items.len > 0) {
                        try deliverCommittedTextWithAssistantTail(
                            sink,
                            stream_ctx,
                            out.items,
                            .{ .events = try tail.toOwnedSlice(alloc) },
                        );
                        out.clearRetainingCapacity();
                        syncHeldBlockProgress(stream_ctx);
                        return;
                    }
                    try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
                    stream_ctx.recordTextOutput(out.items);
                    out.clearRetainingCapacity();
                    if (sink.assistant_tail != null and !tailAlreadyShown(stream_ctx, tail.items)) {
                        try deliverAssistantTail(sink, stream_ctx, .{ .events = try tail.toOwnedSlice(alloc) });
                    }
                    syncHeldBlockProgress(stream_ctx);
                    return;
                }
            }
        }
    }
    if (out.items.len > 0) {
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
        stream_ctx.recordTextOutput(out.items);
        out.clearRetainingCapacity();
    }
    try sendAssistantTail(stream_ctx);
    syncHeldBlockProgress(stream_ctx);
}

pub fn flushAssistantStream(stream_ctx: *StreamChunkContext) !void {
    if (stream_ctx.response_language_staging()) return;
    if (!stream_ctx.hooks.render_assistant_text) return;
    const alloc = stream_ctx.alloc;
    stream_ctx.initial_line_prefix.clearRetainingCapacity();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    var completion = assistant_presentation.TableCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticTable,
    };
    var code_completion = assistant_presentation.CodeBlockCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticCodeBlock,
    };
    var thematic_rule_completion = assistant_presentation.ThematicRuleCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticThematicRule,
    };
    const table_completion: ?*const assistant_presentation.TableCompletion = if (stream_ctx.semantic_presentation != null)
        &completion
    else
        null;
    const semantic_code_completion: ?*const assistant_presentation.CodeBlockCompletion = if (stream_ctx.semantic_presentation != null)
        &code_completion
    else
        null;
    const semantic_thematic_rule_completion: ?*const assistant_presentation.ThematicRuleCompletion = if (stream_ctx.semantic_presentation != null)
        &thematic_rule_completion
    else
        null;
    try stream_ctx.markdown.flushWithCompletions(alloc, &out, .{
        .table = table_completion,
        .code = semantic_code_completion,
        .thematic_rule = semantic_thematic_rule_completion,
    });
    publishHeldBlockProgress(stream_ctx, null);
    if (out.items.len > 0) {
        const text = if (stream_ctx.trailing_newline_count >= 2 and beginsFootnoteProjection(out.items))
            out.items[1..]
        else
            out.items;
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = text });
        stream_ctx.recordTextOutput(text);
    }
    try sendAssistantTail(stream_ctx);
}

/// Ends the tail of this stream. The empty tail replaces the last one sent.
pub fn finishAssistantTail(stream_ctx: *StreamChunkContext) !void {
    if (comptime !assistant_presentation.builds_previews) return;
    const sink = stream_ctx.semantic_presentation orelse return;
    if (sink.assistant_tail == null) return;
    const empty = try stream_ctx.alloc.alloc(assistant_presentation.Event, 0);
    try deliverAssistantTail(sink, stream_ctx, .{ .events = empty });
}

/// Sends the rendered tail when it differs from the one sent last. A sink
/// with no tail consumer gets no preview built.
fn sendAssistantTail(stream_ctx: *StreamChunkContext) !void {
    if (comptime !assistant_presentation.builds_previews) return;
    const sink = stream_ctx.semantic_presentation orelse return;
    if (sink.assistant_tail == null) return;
    const alloc = stream_ctx.alloc;
    var tail: std.ArrayList(assistant_presentation.Event) = .empty;
    defer deinitEventList(alloc, &tail);
    if (comptime builtin.is_test) stream_ctx.tail_previews_built += 1;
    _ = try stream_ctx.markdown.renderProvisionalWithPolicy(alloc, &tail, sink.open_line_preview);
    if (tailAlreadyShown(stream_ctx, tail.items)) return;
    try deliverAssistantTail(sink, stream_ctx, .{ .events = try tail.toOwnedSlice(alloc) });
}

/// Hands `text` and `update` to the sink as one atomic step and keeps a copy of
/// the open tail events to compare the next tail with. A failed send keeps the
/// last tail sent and frees `update` so the sink never retains it.
fn deliverCommittedTextWithAssistantTail(
    sink: SemanticPresentationSink,
    stream_ctx: *StreamChunkContext,
    text: []const u8,
    update: AssistantTailUpdate,
) !void {
    const alloc = stream_ctx.alloc;
    errdefer update.deinit(alloc);
    var sent: std.ArrayList(assistant_presentation.Event) = .empty;
    errdefer deinitEventList(alloc, &sent);
    try appendClonedEvents(alloc, &sent, update.events);
    try sink.text_and_tail.?(sink.ctx, alloc, text, update);
    deinitEventList(alloc, &stream_ctx.sent_tail);
    stream_ctx.sent_tail = sent;
    stream_ctx.recordTextOutput(text);
    stream_ctx.committed_since_tail = false;
}

/// Hands `update` to the sink and keeps a copy of its open tail events to
/// compare the next tail with. A failed send keeps the last tail sent, and
/// frees `update` so the sink never retains it.
fn deliverAssistantTail(
    sink: SemanticPresentationSink,
    stream_ctx: *StreamChunkContext,
    update: AssistantTailUpdate,
) !void {
    const alloc = stream_ctx.alloc;
    errdefer update.deinit(alloc);
    var sent: std.ArrayList(assistant_presentation.Event) = .empty;
    errdefer deinitEventList(alloc, &sent);
    try appendClonedEvents(alloc, &sent, update.events);
    try sink.assistant_tail.?(sink.ctx, alloc, update);
    deinitEventList(alloc, &stream_ctx.sent_tail);
    stream_ctx.sent_tail = sent;
    stream_ctx.committed_since_tail = false;
}

fn appendClonedEvents(
    alloc: Allocator,
    list: *std.ArrayList(assistant_presentation.Event),
    source: []const assistant_presentation.Event,
) !void {
    for (source) |event| {
        var cloned = try event.clone(alloc);
        errdefer cloned.deinit(alloc);
        try list.append(alloc, cloned);
    }
}

fn deinitEventList(alloc: Allocator, list: *std.ArrayList(assistant_presentation.Event)) void {
    for (list.items) |*event| event.deinit(alloc);
    list.deinit(alloc);
}

fn beginsFootnoteProjection(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "\n\x1b[2m[");
}

fn deliverSemanticTable(raw: *anyopaque, table: TablePayload, out: *std.ArrayList(u8)) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(raw));

    if (out.items.len > 0) {
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
        stream_ctx.recordTextOutput(out.items);
        out.clearRetainingCapacity();
    }

    const sink = stream_ctx.semantic_presentation orelse return error.MissingTableSink;
    try sink.table(sink.ctx, table);
    publishHeldBlockProgress(stream_ctx, null);
    stream_ctx.recordSemanticBoundary();
}

fn deliverSemanticCodeBlock(raw: *anyopaque, block: CodeBlockPayload, out: *std.ArrayList(u8)) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(raw));

    if (out.items.len > 0) {
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
        stream_ctx.recordTextOutput(out.items);
        out.clearRetainingCapacity();
    }

    const sink = stream_ctx.semantic_presentation orelse return error.MissingCodeBlockSink;
    try sink.code_block(sink.ctx, block);
    publishHeldBlockProgress(stream_ctx, null);
    stream_ctx.recordSemanticBoundary();
}

fn deliverSemanticThematicRule(raw: *anyopaque, out: *std.ArrayList(u8)) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(raw));

    if (out.items.len > 0) {
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
        stream_ctx.recordTextOutput(out.items);
        out.clearRetainingCapacity();
    }

    const sink = stream_ctx.semantic_presentation orelse return error.MissingThematicRuleSink;
    try sink.thematic_rule(sink.ctx);
    stream_ctx.recordSemanticBoundary();
}

pub fn emitProviderLengthNotice(hooks: *const AgentRuntimeDeps, disposition: types.ProviderCompletionDisposition) !void {
    if (disposition != .length_limited) return;
    try hooks.pushWarningNotice("The response hit the provider's length limit and may be incomplete.");
}

/// Shows a cut reply's text, then `blocker`, which says why the turn stopped,
/// and returns the turn's final text: `earlier`, the parts of an answer that
/// earlier cut replies wrote and that were already shown, then the reply's
/// text, then `blocker`. When the text streamed, `blocker` starts on the
/// next line: a newline at the text's end or a notice after it already
/// ended the line, so no blank line comes before `blocker`.
pub fn finishLengthLimitedToolCallCompletion(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    completion: types.ModelCompletion,
    stream_ctx: *StreamChunkContext,
    earlier: []const u8,
    blocker: []const u8,
) ![]const u8 {
    const streamed_content_len = stream_ctx.raw_text.items.len;
    const has_content = completion.content != null and completion.content.?.len > 0;
    const normalized = if (has_content) try normalizeAssistantTextForDisplay(arena, completion.content.?) else "";
    const whole = if (earlier.len == 0)
        normalized
    else
        try normalizeAssistantTextForDisplay(arena, try std.mem.concat(arena, u8, &.{ earlier, completion.content orelse "" }));
    const rendered = if (whole.len > 0)
        try arena.print("{s}\n\n{s}", .{ whole, blocker })
    else
        blocker;

    if (!has_content or streamed_content_len == 0) {
        if (has_content) {
            try hooks.push_text(hooks.ctx, .{ .assistant_source = completion.content.? });
            // This text skips `MarkdownProcessor`, so it takes the step that
            // makes each streamed line terminal-safe (`handleModelLine`).
            try hooks.push_text(hooks.ctx, .{ .assistant_rendered = try text_utils.dupeTerminalSafeText(arena, normalized) });
            try hooks.push_text(hooks.ctx, .{ .saved_reply = "\n\n" });
        }
        try hooks.push_text(hooks.ctx, .{ .saved_reply = blocker });
        try hooks.push_text(hooks.ctx, .{ .saved_reply = "\n" });
    } else {
        if (stream_ctx.saw_visible_text and !stream_ctx.last_byte_was_newline) {
            try hooks.push_text(hooks.ctx, .{ .saved_reply = "\n" });
            stream_ctx.last_byte_was_newline = true;
        }
        try hooks.push_text(hooks.ctx, .{ .saved_reply = blocker });
        try hooks.push_text(hooks.ctx, .{ .saved_reply = "\n" });
    }
    return rendered;
}

/// Returns the reply as plain text: Markdown emphasis and code span marks are
/// removed, but only where they pair up. Text inside a code span and stars or
/// backticks that pair with nothing stay, so `17 2 * * 1-5` or `a * b` keeps
/// its stars. The caller owns the result.
pub fn normalizeAssistantTextForDisplay(alloc: Allocator, raw_text: []const u8) Allocator.Error![]u8 {
    var base = sanitizeAssistantText(raw_text);
    while (base.len > 0 and isTrimmedAssistantPrefixByte(base[0])) base = base[1..];

    // One bit per byte marks what pairs remove. A reply with no marks, or one
    // too long for 32-bit positions, is copied as it is.
    var removed: std.bit_set.Dynamic = .{};
    defer removed.deinit(alloc);
    if (base.len <= std.math.maxInt(u32) and std.mem.findAny(u8, base, "*`") != null) {
        removed = try .initEmpty(alloc, base.len);
        var openers: EmphasisOpeners = .{};
        defer openers.runs.deinit(alloc);
        // Marks pair within a paragraph, so bold can span a single line break.
        var paragraph_start: usize = 0;
        var line_start: usize = 0;
        var lines = std.mem.splitScalar(u8, base, '\n');
        while (lines.next()) |line| : (line_start += line.len + 1) {
            if (std.mem.trim(u8, line, " \t\r").len != 0) continue;
            try markMarkdownPairs(alloc, base, paragraph_start, line_start, &removed, &openers);
            paragraph_start = @min(base.len, line_start + line.len + 1);
        }
        try markMarkdownPairs(alloc, base, paragraph_start, base.len, &removed, &openers);
    }

    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, base.len);
    errdefer out.deinit();
    var kept_from: usize = 0;
    if (removed.bit_length > 0) {
        var bits = removed.iterator(.{});
        while (bits.next()) |at| {
            if (at > kept_from) try writeAllOrOom(&out.writer, base[kept_from..at]);
            kept_from = at + 1;
        }
    }
    try writeAllOrOom(&out.writer, base[kept_from..]);

    // Trim inside the writer, so the one owned slice is the result: no slice
    // borrows the writer's buffer across toOwnedSlice, and no second
    // allocation can fail after the writer gave its buffer away.
    out.shrinkRetainingCapacity(std.mem.trimEnd(u8, out.written(), " \t\r\n").len);
    return out.toOwnedSlice();
}

fn writeAllOrOom(writer: *std.Io.Writer, bytes: []const u8) Allocator.Error!void {
    writer.writeAll(bytes) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
}

/// The longest backtick run that can open a code span; longer runs stay text.
const max_code_span_backticks = 255;

/// Marks in `removed` the backtick runs that open and close a code span in
/// `text[from..to]`, one paragraph, and the star runs that open and close
/// emphasis outside them. `openers` is scratch space, reset on return.
fn markMarkdownPairs(
    alloc: Allocator,
    text: []const u8,
    from: usize,
    to: usize,
    removed: *std.bit_set.Dynamic,
    openers: *EmphasisOpeners,
) Allocator.Error!void {
    defer openers.reset();
    var runs: BacktickRuns = .{};
    var segment_start = from;
    var i = from;
    while (std.mem.findScalarPos(u8, text[0..to], i, '`')) |at| {
        const run = runLength(text[0..to], at, '`');
        const close = if (run > max_code_span_backticks) null else runs.closer(text[0..to], at, run);
        if (close) |close_at| {
            try markEmphasisPairs(alloc, text, segment_start, at, removed, openers);
            removed.setRangeValue(.{ .start = at, .end = at + run }, true);
            removed.setRangeValue(.{ .start = close_at, .end = close_at + run }, true);
            i = close_at + run;
            segment_start = i;
        } else i = at + run;
    }
    try markEmphasisPairs(alloc, text, segment_start, to, removed, openers);
}

fn runLength(text: []const u8, at: usize, byte: u8) usize {
    var end = at;
    while (end < text.len and text[end] == byte) end += 1;
    return end - at;
}

/// Finds closing backtick runs as cmark does: every scan records the furthest
/// start of each run length it passes, and once a scan reaches the end, a run
/// with no later run of its length is known to be unclosed without scanning
/// again. So the whole paragraph is scanned about once.
const BacktickRuns = struct {
    /// One past the furthest start of a run of each length seen; 0 for none.
    last_start: [max_code_span_backticks + 1]usize = @splat(0),
    scanned_to_end: bool = false,

    fn closer(self: *BacktickRuns, text: []const u8, open_at: usize, len: usize) ?usize {
        if (self.scanned_to_end and self.last_start[len] <= open_at + 1) return null;
        var i = open_at + len;
        while (std.mem.findScalarPos(u8, text, i, '`')) |at| {
            const run = runLength(text, at, '`');
            if (run <= max_code_span_backticks) self.last_start[run] = @max(self.last_start[run], at + 1);
            if (run == len) return at;
            i = at + run;
        }
        self.scanned_to_end = true;
        return null;
    }
};

/// A star run that may still open or close. Positions fit in 32 bits because
/// longer replies skip pairing.
const EmphasisRun = struct {
    at: u32,
    /// Stars not yet used by a pair.
    len: u32,
    /// The run's length before any pairing, modulo 3, for the rule of 3.
    original_mod3: u8,
    /// The run can also close.
    both: bool,
};

/// Open star runs of one paragraph, plus cmark's openers_bottom: for each kind
/// of closer, the stack depth below which a search already found no partner,
/// so no search walks the same openers twice.
const EmphasisOpeners = struct {
    runs: std.ArrayList(EmphasisRun) = .empty,
    bottom: [3][2]usize = @splat(@splat(0)),

    fn reset(self: *EmphasisOpeners) void {
        self.runs.clearRetainingCapacity();
        self.bottom = @splat(@splat(0));
    }

    fn truncate(self: *EmphasisOpeners, len: usize) void {
        self.runs.shrinkRetainingCapacity(len);
        for (&self.bottom) |*row| {
            for (row) |*depth| depth.* = @min(depth.*, len);
        }
    }

    /// The nearest opener that `closer` may pair with. CommonMark's rule of 3:
    /// when either run can both open and close, their original lengths may not
    /// add up to a multiple of 3 unless both are multiples of 3.
    fn match(self: *EmphasisOpeners, closer: EmphasisRun) ?usize {
        const floor = &self.bottom[closer.original_mod3][@intFromBool(closer.both)];
        var index = self.runs.items.len;
        while (index > floor.*) {
            index -= 1;
            const opener = self.runs.items[index];
            const forbidden = (opener.both or closer.both) and
                (opener.original_mod3 + closer.original_mod3) % 3 == 0 and
                !(opener.original_mod3 == 0 and closer.original_mod3 == 0);
            if (!forbidden) return index;
        }
        floor.* = self.runs.items.len;
        return null;
    }
};

/// Pairs star runs in `text[from..to]` by CommonMark's flanking rules: a run
/// opens when text follows it and closes when text comes before it. A closer
/// uses as many stars as the nearest opener has, so `**a***b*` pairs fully,
/// and skips an opener that the rule of 3 forbids. A run with spaces on both
/// sides, or one with no partner, is literal text. `openers` carries open runs
/// across code spans, so `**`x`**` pairs.
fn markEmphasisPairs(
    alloc: Allocator,
    text: []const u8,
    from: usize,
    to: usize,
    removed: *std.bit_set.Dynamic,
    openers: *EmphasisOpeners,
) Allocator.Error!void {
    var i = from;
    while (std.mem.findScalarPos(u8, text[0..to], i, '*')) |at| {
        const len = runLength(text[0..to], at, '*');
        const before: u8 = if (at == 0) ' ' else text[at - 1];
        const after: u8 = if (at + len >= text.len) ' ' else text[at + len];
        const opens = !isMarkdownSpace(after) and (!isMarkdownPunct(after) or isMarkdownSpace(before) or isMarkdownPunct(before));
        const closes = !isMarkdownSpace(before) and (!isMarkdownPunct(before) or isMarkdownSpace(after) or isMarkdownPunct(after));
        var rest: EmphasisRun = .{ .at = @intCast(at), .len = @intCast(len), .original_mod3 = @intCast(len % 3), .both = opens and closes };
        if (closes) {
            while (rest.len > 0) {
                const index = openers.match(rest) orelse break;
                // Openers between the pair can no longer close anything.
                openers.truncate(index + 1);
                const top = &openers.runs.items[index];
                const used = @min(top.len, rest.len);
                removed.setRangeValue(.{ .start = top.at + top.len - used, .end = top.at + top.len }, true);
                removed.setRangeValue(.{ .start = rest.at, .end = rest.at + used }, true);
                top.len -= used;
                if (top.len == 0) openers.truncate(index);
                rest.at += used;
                rest.len -= used;
            }
        }
        if (rest.len > 0 and opens) try openers.runs.append(alloc, rest);
        i = at + len;
    }
}

fn isMarkdownSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn isMarkdownPunct(byte: u8) bool {
    return byte > ' ' and byte < 0x7f and !std.ascii.isAlphanumeric(byte);
}

pub fn textForCompletedPresentation(raw_text: []const u8, normalized_text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, raw_text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            return raw_text;
        }
    }
    return normalized_text;
}

fn hasNonWhitespaceByte(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (!std.ascii.isWhitespace(byte)) return true;
    }
    return false;
}

/// Returns whether `raw_text` contains any non-whitespace ASCII byte after
/// completed-presentation normalization (`textForCompletedPresentation`).
pub fn hasVisibleCompletedPresentation(alloc: Allocator, raw_text: []const u8) Allocator.Error!bool {
    if (!hasNonWhitespaceByte(raw_text)) return false;
    const normalized = try normalizeAssistantTextForDisplay(alloc, raw_text);
    defer alloc.free(normalized);
    return hasNonWhitespaceByte(textForCompletedPresentation(raw_text, normalized));
}

test "hasVisibleCompletedPresentation rejects strings that normalize to whitespace" {
    const alloc = std.testing.allocator;
    try std.testing.expect(!try hasVisibleCompletedPresentation(alloc, ""));
    try std.testing.expect(!try hasVisibleCompletedPresentation(alloc, " \t\n"));
    try std.testing.expect(!try hasVisibleCompletedPresentation(alloc, "\x0b\x0c"));
    try std.testing.expect(!try hasVisibleCompletedPresentation(alloc, "` `"));
    try std.testing.expect(!try hasVisibleCompletedPresentation(alloc, "`` ``"));
    try std.testing.expect(!try hasVisibleCompletedPresentation(alloc, "I'm fx\n` `"));
    try std.testing.expect(try hasVisibleCompletedPresentation(alloc, "```   ```"));
    try std.testing.expect(try hasVisibleCompletedPresentation(alloc, "Hello"));
}

/// Appends `segment` to `out`, keeping the first segment verbatim and joining
/// later segments with a single blank line after trimming `\r`/`\n` at the seam.
/// Leaves `out` unchanged if allocation fails.
pub fn appendParagraphSegment(alloc: Allocator, out: *std.ArrayList(u8), segment: []const u8) Allocator.Error!void {
    if (out.items.len == 0) {
        try out.appendSlice(alloc, segment);
        return;
    }
    const trimmed_segment = std.mem.trimStart(u8, segment, "\r\n");
    if (trimmed_segment.len == 0) return;
    const trimmed_len = std.mem.trimEnd(u8, out.items, "\r\n").len;
    const sep: []const u8 = if (trimmed_len > 0) "\n\n" else "";
    try out.ensureTotalCapacity(alloc, trimmed_len + sep.len + trimmed_segment.len);
    out.shrinkRetainingCapacity(trimmed_len);
    out.appendSliceAssumeCapacity(sep);
    out.appendSliceAssumeCapacity(trimmed_segment);
}

test "appendParagraphSegment joins completed segments with a single blank line" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    // First segment is appended verbatim, preserving surrounding line breaks.
    try appendParagraphSegment(alloc, &out, "\nFirst.\r\n\r\n");
    try std.testing.expectEqualStrings("\nFirst.\r\n\r\n", out.items);

    // Fenced-block trailing CRLF and leading LF collapse to one blank line.
    out.clearRetainingCapacity();
    try appendParagraphSegment(alloc, &out, "```\na\n```\r\n\r\n");
    try appendParagraphSegment(alloc, &out, "\n\nNext.");
    try std.testing.expectEqualStrings("```\na\n```\n\nNext.", out.items);

    // Three-segment join.
    out.clearRetainingCapacity();
    try appendParagraphSegment(alloc, &out, "One");
    try appendParagraphSegment(alloc, &out, "Two");
    try appendParagraphSegment(alloc, &out, "Three");
    try std.testing.expectEqualStrings("One\n\nTwo\n\nThree", out.items);

    // A buffer holding only line breaks does not gain a leading blank line.
    out.clearRetainingCapacity();
    try appendParagraphSegment(alloc, &out, "\r\n");
    try appendParagraphSegment(alloc, &out, "\nOnly");
    try std.testing.expectEqualStrings("Only", out.items);

    // Appending only line breaks leaves a non-empty buffer unchanged.
    out.clearRetainingCapacity();
    try appendParagraphSegment(alloc, &out, "Hello");
    try appendParagraphSegment(alloc, &out, "\r\n");
    try std.testing.expectEqualStrings("Hello", out.items);
}

test "completed presentation preserves fenced code while ordinary text stays normalized" {
    const fenced = "```\nconst hook = await resumeHook(token, { cleanup: true } as CleanupSignal);\n```";
    const tilde_fenced = "~~~zig\nconst hook = await resumeHook(token, { cleanup: true } as CleanupSignal);\n~~~";

    try std.testing.expectEqualStrings(
        fenced,
        textForCompletedPresentation(fenced, "const hook = await resumeHook(token, { cleanup: true } as CleanupSignal);"),
    );
    try std.testing.expectEqualStrings(
        tilde_fenced,
        textForCompletedPresentation(tilde_fenced, "const hook = await resumeHook(token, { cleanup: true } as CleanupSignal);"),
    );
    try std.testing.expectEqualStrings(
        "Hello",
        textForCompletedPresentation(" **Hello** ", "Hello"),
    );
}

test "a cut reply that streamed no text shows the escapes it holds as text, as streamed text does" {
    // A reply cut at its output limit that streamed nothing goes to the screen
    // here and not through `MarkdownProcessor`, so an escape the model wrote,
    // an OSC 8 link, or a C1 control would reach the terminal (RULES.md S8).
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    const hooks = capture.hooks();
    const content = "Plain **bold** `code` \x1b[38;5;196mred\x1b[49m, \x1b[2J, \x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\ and \xc2\x9b31m end";
    var stream_ctx = StreamChunkContext{ .hooks = &hooks, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    const saved = try finishLengthLimitedToolCallCompletion(&hooks, arena_state.allocator(), .{ .content = content }, &stream_ctx, "", "The reply hit its limit.");

    // The forms `MarkdownProcessor.handleModelLine` writes for streamed text.
    try std.testing.expectEqualStrings(
        "Plain bold code \\x1b[38;5;196mred\\x1b[49m, \\x1b[2J, \\x1b]8;;https://example.com\\x1b\\link\\x1b]8;;\\x1b\\ and \\u{009b}31m end",
        capture.text_spans.items[0],
    );
    for (capture.text_spans.items) |span| {
        try std.testing.expect(std.mem.findScalar(u8, span, 0x1b) == null);
        try std.testing.expect(std.mem.find(u8, span, "\xc2\x9b") == null);
    }
    // The turn keeps the model's own text for its next request.
    try std.testing.expect(std.mem.startsWith(u8, saved, "Plain bold code \x1b[38;5;196mred"));
}

fn isTrimmedAssistantPrefixByte(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn hasResponseLeadingIndentedCodePrefix(prefix: []const u8) bool {
    return prefix.len > 0 and (prefix[0] == '\t' or (prefix.len >= 4 and std.mem.eql(u8, prefix[0..4], "    ")));
}

const NoticeCapture = struct {
    notices: std.ArrayList([]u8) = .empty,

    fn deinit(self: *@This(), alloc: Allocator) void {
        for (self.notices.items) |notice| alloc.free(notice);
        self.notices.deinit(alloc);
    }

    fn hooks(self: *@This()) AgentRuntimeDeps {
        return .{
            .ctx = self,
            .tool_registry = test_tool_registry,
            .append_runtime_context = appendRuntimeContext,
            .request_tool_permission = requestPermission,
            .describe_tool_action = describeAction,
            .describe_tool_action_completed = describeAction,
            .describe_tool_action_denied = describeDenied,
            .permission_target_for_call = permissionTarget,
            .execute_tool_call = execute,
            .publish_committed_file_handoff = publishCommittedFileHandoff,
            .propagate_history_turn = propagateHistory,
            .propagate_grant = propagateGrant,
            .push_event = pushEvent,
            .push_text = pushText,
            .push_system_notice = systemNotice,
            .push_command_output_complete = commandOutputComplete,
            .push_http_error = httpError,
            .format_tool_execution_error = formatError,
        };
    }

    fn appendRuntimeContext(_: *anyopaque, _: Allocator, _: []const u8, _: *std.ArrayList(ChatMessage)) !void {}

    fn requestPermission(_: *anyopaque, _: Allocator, _: ToolCall, _: permission_auto_classifier.ReviewTurnContext, _: PermissionMode, _: []const PermissionGrant, _: ?runtime_tool_contracts.LiveToolAuthority, _: ?runtime_tool_contracts.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        return .{
            .decision = .once,
            .execution_authority = .ordinary,
        };
    }

    fn describeAction(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, call.name);
    }

    fn describeDenied(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        return arena.print("{s} {s}", .{ label, call.name });
    }

    fn permissionTarget(_: *anyopaque, arena: Allocator, _: ToolCall, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, "");
    }

    fn execute(
        _: *anyopaque,
        _: runtime_tool_contracts.ToolExecutionRequest,
    ) !ToolExecutionResult {
        return .{ .model_output = "" };
    }

    fn publishCommittedFileHandoff(
        _: *anyopaque,
        _: file_mutation.CommittedFileHandoff,
    ) SecondaryPublicationReport {
        return .{ .diff = .skipped, .tracker = .skipped };
    }

    fn propagateHistory(_: *anyopaque, _: HistoryTurn) !void {}
    fn propagateGrant(_: *anyopaque, _: []const u8, _: []const u8, _: u64) !void {}
    fn pushEvent(_: *anyopaque, _: WorkerEvent) !void {}
    fn pushText(_: *anyopaque, _: runtime_deps.TextEmission) !void {}

    fn systemNotice(raw: *anyopaque, text: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try self.notices.append(std.testing.allocator, try std.testing.allocator.dupe(u8, text));
    }

    fn commandOutputComplete(_: *anyopaque, _: ?types.ToolLifecycleId) !void {}
    fn httpError(_: *anyopaque, _: std.http.Status, _: []const u8, _: ?types.CredentialSource) !void {}

    fn formatError(_: *anyopaque, arena: Allocator, _: []const u8, err: anyerror) ![]const u8 {
        return arena.print("{s}", .{@errorName(err)});
    }
};

const StreamCapture = struct {
    lifecycle_events: std.ArrayList(types.ToolLifecycleEvent) = .empty,
    source_spans: std.ArrayList([]u8) = .empty,
    text_spans: std.ArrayList([]u8) = .empty,
    tables: std.ArrayList(TablePayload) = .empty,
    code_blocks: std.ArrayList(assistant_presentation.CodeBlockPayload) = .empty,
    thematic_rule_count: usize = 0,
    token_progress_updates: std.ArrayList(types.TurnTokenProgress) = .empty,
    phase_updates: std.ArrayList(types.TurnPhase) = .empty,
    trace: std.ArrayList(StreamTraceEntry) = .empty,
    presentation_order: std.ArrayList(PresentationEntry) = .empty,
    capture_alloc: Allocator = std.testing.allocator,
    event_error: ?anyerror = null,
    source_error: ?anyerror = null,
    text_error: ?anyerror = null,
    lifecycle_error: ?anyerror = null,
    event_calls: usize = 0,
    source_calls: usize = 0,
    text_calls: usize = 0,
    lifecycle_calls: usize = 0,

    fn deinit(self: *@This(), alloc: Allocator) void {
        self.lifecycle_events.deinit(alloc);
        for (self.source_spans.items) |text| alloc.free(text);
        self.source_spans.deinit(alloc);
        for (self.text_spans.items) |text| alloc.free(text);
        self.text_spans.deinit(alloc);
        for (self.tables.items) |*table| table.deinit(alloc);
        self.tables.deinit(alloc);
        for (self.code_blocks.items) |*block| block.deinit(alloc);
        self.code_blocks.deinit(alloc);
        self.token_progress_updates.deinit(alloc);
        self.phase_updates.deinit(alloc);
        self.trace.deinit(alloc);
        self.presentation_order.deinit(alloc);
    }

    fn hooks(self: *@This()) AgentRuntimeDeps {
        return .{
            .ctx = self,
            .tool_registry = test_tool_registry,
            .append_runtime_context = noopAppendRuntimeContext,
            .request_tool_permission = noopRequestPermission,
            .describe_tool_action = noopDescribeAction,
            .describe_tool_action_completed = noopDescribeAction,
            .describe_tool_action_denied = noopDescribeDenied,
            .permission_target_for_call = noopPermissionTarget,
            .execute_tool_call = noopExecute,
            .publish_committed_file_handoff = noopPublishCommittedFileHandoff,
            .propagate_history_turn = noopPropagateHistory,
            .propagate_grant = noopPropagateGrant,
            .push_event = captureEvent,
            .push_text = captureText,
            .push_tool_lifecycle = captureToolLifecycle,
            .pending_tool_headers = true,
            .push_system_notice = noopSystemNotice,
            .push_command_output_complete = noopCommandOutputComplete,
            .push_http_error = noopHttpError,
            .format_tool_execution_error = noopFormatError,
        };
    }

    fn captureAssistantTail(_: *anyopaque, alloc: Allocator, update: AssistantTailUpdate) !void {
        update.deinit(alloc);
    }

    fn semanticPresentationSink(self: *@This()) SemanticPresentationSink {
        return .{
            .ctx = self,
            .table = captureTable,
            .code_block = captureCodeBlock,
            .thematic_rule = captureThematicRule,
            .assistant_tail = captureAssistantTail,
        };
    }

    fn noopAppendRuntimeContext(_: *anyopaque, _: Allocator, _: []const u8, _: *std.ArrayList(ChatMessage)) !void {}
    fn noopRequestPermission(_: *anyopaque, _: Allocator, _: ToolCall, _: permission_auto_classifier.ReviewTurnContext, _: PermissionMode, _: []const PermissionGrant, _: ?runtime_tool_contracts.LiveToolAuthority, _: ?runtime_tool_contracts.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        return .{ .decision = .once, .execution_authority = .ordinary };
    }
    fn noopDescribeAction(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, call.name);
    }
    fn noopDescribeDenied(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        return arena.print("{s} {s}", .{ label, call.name });
    }
    fn noopPermissionTarget(_: *anyopaque, arena: Allocator, _: ToolCall, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, "");
    }
    fn noopExecute(_: *anyopaque, _: runtime_tool_contracts.ToolExecutionRequest) !ToolExecutionResult {
        return .{ .model_output = "" };
    }
    fn noopPublishCommittedFileHandoff(_: *anyopaque, _: file_mutation.CommittedFileHandoff) SecondaryPublicationReport {
        return .{ .diff = .skipped, .tracker = .skipped };
    }
    fn noopPropagateHistory(_: *anyopaque, _: HistoryTurn) !void {}
    fn noopPropagateGrant(_: *anyopaque, _: []const u8, _: []const u8, _: u64) !void {}
    fn noopSystemNotice(_: *anyopaque, _: []const u8) !void {}
    fn noopCommandOutputComplete(_: *anyopaque, _: ?types.ToolLifecycleId) !void {}
    fn noopHttpError(_: *anyopaque, _: std.http.Status, _: []const u8, _: ?types.CredentialSource) !void {}
    fn noopFormatError(_: *anyopaque, arena: Allocator, _: []const u8, err: anyerror) ![]const u8 {
        return arena.print("{s}", .{@errorName(err)});
    }

    fn captureToolLifecycle(raw: *anyopaque, event: types.ToolLifecycleEvent) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        self.lifecycle_calls += 1;
        if (self.lifecycle_error) |err| return err;
        try self.lifecycle_events.append(self.capture_alloc, event);
        const index = self.lifecycle_events.items.len - 1;
        switch (event) {
            .provisional => try self.trace.append(self.capture_alloc, .{ .provisional = index }),
            .progress => try self.trace.append(self.capture_alloc, .{ .progress = index }),
            else => {},
        }
    }

    fn captureEvent(raw: *anyopaque, event: WorkerEvent) !void {
        defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        self.event_calls += 1;
        if (self.event_error) |err| return err;
        const progress = switch (event) {
            .turn_token_update => |update| update,
            .turn_phase_update => |update| {
                try self.phase_updates.append(self.capture_alloc, update.phase);
                try self.trace.append(self.capture_alloc, .{ .turn_phase = update.phase });
                return;
            },
            else => return,
        };
        try self.token_progress_updates.append(self.capture_alloc, progress);
    }

    fn captureText(raw: *anyopaque, emission: runtime_deps.TextEmission) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        switch (emission) {
            .assistant_started, .answer_break => return,
            .assistant_source => |text| {
                self.source_calls += 1;
                if (self.source_error) |err| return err;
                try self.source_spans.ensureUnusedCapacity(self.capture_alloc, 1);
                const owned = try self.capture_alloc.dupe(u8, text);
                self.source_spans.appendAssumeCapacity(owned);
                return;
            },
            .assistant_rendered, .assistant_restarted, .operational, .turn_failure, .saved_reply => {},
        }

        self.text_calls += 1;
        if (self.text_error) |err| return err;

        const text = switch (emission) {
            .assistant_started, .answer_break => unreachable,
            .assistant_source => unreachable,
            .assistant_rendered => |text| text,
            .assistant_restarted => |text| text,
            .operational, .turn_failure, .saved_reply => |text| text,
        };

        try self.text_spans.ensureUnusedCapacity(self.capture_alloc, 1);
        try self.presentation_order.ensureUnusedCapacity(self.capture_alloc, 1);
        try self.trace.ensureUnusedCapacity(self.capture_alloc, 1);
        const owned = try self.capture_alloc.dupe(u8, text);
        self.text_spans.appendAssumeCapacity(owned);
        self.presentation_order.appendAssumeCapacity(.text);
        self.trace.appendAssumeCapacity(.{ .text = self.text_spans.items.len - 1 });
    }

    fn captureTable(raw: *anyopaque, table: TablePayload) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        try self.tables.ensureUnusedCapacity(self.capture_alloc, 1);
        try self.presentation_order.ensureUnusedCapacity(self.capture_alloc, 1);
        self.tables.appendAssumeCapacity(table);
        self.presentation_order.appendAssumeCapacity(.table);
    }

    fn captureCodeBlock(raw: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        try self.code_blocks.ensureUnusedCapacity(self.capture_alloc, 1);
        try self.presentation_order.ensureUnusedCapacity(self.capture_alloc, 1);
        self.code_blocks.appendAssumeCapacity(block);
        self.presentation_order.appendAssumeCapacity(.code_block);
    }

    fn captureThematicRule(raw: *anyopaque) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        try self.presentation_order.append(self.capture_alloc, .thematic_rule);
        self.thematic_rule_count += 1;
    }
};

test "provider callbacks publish each activity phase transition once" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .turn_id = 7,
        .step_id = 11,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    onStreamReasoningChunk(&stream_ctx, "reasoning");
    onStreamReasoningChunk(&stream_ctx, " continues");
    onStreamContentChunk(&stream_ctx, "response");
    onStreamContentChunk(&stream_ctx, " continues\n");
    onStreamToolStart(&stream_ctx, "command_1", "shell", null, null);

    try std.testing.expectEqualSlices(
        types.TurnPhase,
        &.{ .thinking, .generating, .running },
        capture.phase_updates.items,
    );
}

test "a reasoning start says Thinking once and is the first output, with no thought chunk, byte, or token count" {
    const alloc = std.testing.allocator;
    const Thoughts = struct {
        var count: usize = 0;
        fn push(_: *anyopaque, _: []const u8) anyerror!void {
            count += 1;
        }
    };
    Thoughts.count = 0;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    hook_set.push_reasoning_delta = Thoughts.push;
    var accumulator = runtime_telemetry.TurnSummaryAccumulator.init(0, "request payload");
    accumulator.prepareTokenRequest();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .token_progress = &accumulator,
        .turn_id = 7,
        .step_id = 11,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    // A step says Working as it begins; a start with no text says Thinking.
    publishTurnPhase(&stream_ctx, .working);
    onStreamReasoningStart(&stream_ctx);
    try std.testing.expect(stream_ctx.first_model_output_at_ms != null);
    onStreamReasoningStart(&stream_ctx);
    onStreamReasoningChunk(&stream_ctx, "reasoning");
    onStreamContentChunk(&stream_ctx, "answer\n");

    try std.testing.expectEqualSlices(types.TurnPhase, &.{ .working, .thinking, .generating }, capture.phase_updates.items);
    try std.testing.expectEqual(@as(usize, 1), Thoughts.count);

    // The same stream with no start counts the same tokens, in the same updates.
    var plain_capture = StreamCapture{};
    defer plain_capture.deinit(alloc);
    var plain_hooks = plain_capture.hooks();
    var plain_accumulator = runtime_telemetry.TurnSummaryAccumulator.init(0, "request payload");
    plain_accumulator.prepareTokenRequest();
    var plain_ctx = StreamChunkContext{
        .hooks = &plain_hooks,
        .token_progress = &plain_accumulator,
        .turn_id = 7,
        .step_id = 11,
        .alloc = alloc,
    };
    defer plain_ctx.deinit();
    onStreamReasoningChunk(&plain_ctx, "reasoning");
    onStreamContentChunk(&plain_ctx, "answer\n");
    try std.testing.expectEqualSlices(types.TurnTokenProgress, plain_capture.token_progress_updates.items, capture.token_progress_updates.items);
}

const PresentationEntry = enum { text, table, code_block, thematic_rule };

const StreamTraceEntry = union(enum) {
    text: usize,
    provisional: usize,
    progress: usize,
    turn_phase: types.TurnPhase,
};

fn assert_frozen_ansi_span_fixture() !void {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var local_link_ids: u32 = 1;
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = null,
        .turn_id = 1,
        .alloc = alloc,
        .markdown = .{ .link_ids = &local_link_ids },
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "**bo");
    try streamAssistantChunk(&stream_ctx, "ld** and *it");
    try streamAssistantChunk(&stream_ctx, "alic*\n");
    try streamAssistantChunk(&stream_ctx, "[docs](https://example.com)\n");
    try streamAssistantChunk(&stream_ctx, "https://example.com/docs,\n");

    var oversized_url: [3000]u8 = undefined;
    @memset(&oversized_url, 'a');
    var oversized_line_buf: [3072]u8 = undefined;
    const oversized_line = try std.mem.print(
        &oversized_line_buf,
        "literal [x]({s})\n",
        .{oversized_url[0..]},
    );
    try streamAssistantChunk(&stream_ctx, oversized_line);

    try streamAssistantChunk(&stream_ctx, "```zig\n");
    try streamAssistantChunk(&stream_ctx, "const x = **literal**;\n");
    try streamAssistantChunk(&stream_ctx, "```\n");

    try streamAssistantChunk(&stream_ctx, "| Name | Age |\n");
    try streamAssistantChunk(&stream_ctx, "|------|-----|\n");
    try streamAssistantChunk(&stream_ctx, "| Ana  | 30  |\n");
    try flushAssistantStream(&stream_ctx);

    try streamAssistantChunk(&stream_ctx, "tail **open");
    try flushAssistantStream(&stream_ctx);

    const expected_spans = [_][]const u8{
        "\x1b[1mbold\x1b[22m and \x1b[3mitalic\x1b[23m\n",
        "\x1b]8;id=fx-1;https://example.com\x1b\\\x1b[4m\x1b[38;5;75mdocs\x1b[39m\x1b[24m\x1b]8;;\x1b\\\n",
        "\x1b]8;id=fx-2;https://example.com/docs\x1b\\\x1b[4m\x1b[38;5;75mhttps://example.com/docs\x1b[39m\x1b[24m\x1b]8;;\x1b\\,\n",
        oversized_line,
        "\x1b[2m\xe2\x94\x82 \x1b[22mconst x = **literal**;\n",
        "\x1b[1mName\x1b[22m \xe2\x94\x82 \x1b[1mAge\x1b[22m\n" ++
            "\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\xbc\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\n" ++
            "Ana  \xe2\x94\x82 30 \n",
        "tail **open",
    };

    try std.testing.expectEqual(expected_spans.len, capture.text_spans.items.len);
    for (expected_spans, capture.text_spans.items) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[3], "\x1b]8;") == null);
}

test "streamed tool starts emit pending lifecycle for identified tools and ignore unknown or missing ids" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    onStreamToolStart(&stream_ctx, "", "read_file", "src/main.zig", null);

    try std.testing.expect(stream_ctx.first_model_output_at_ms != null);
    try std.testing.expectEqual(@as(usize, 0), capture.lifecycle_events.items.len);

    onStreamToolStart(&stream_ctx, "write_1", "write_file", "file1.txt", null);
    onStreamToolStart(&stream_ctx, "edit_1", "edit_file", "file2.txt", null);
    onStreamToolStart(&stream_ctx, "read_1", "read_file", "src/main.zig", null);

    try std.testing.expectEqual(@as(usize, 6), capture.lifecycle_events.items.len);
    try std.testing.expectEqualStrings("write_1", capture.lifecycle_events.items[0].provisional.id.call_id);
    try std.testing.expectEqualStrings("write_file", capture.lifecycle_events.items[0].provisional.tool_name.?);
    try std.testing.expectEqualStrings("edit_1", capture.lifecycle_events.items[2].provisional.id.call_id);
    try std.testing.expectEqualStrings("edit_file", capture.lifecycle_events.items[2].provisional.tool_name.?);
    try std.testing.expectEqualStrings("read_1", capture.lifecycle_events.items[4].provisional.id.call_id);
    try std.testing.expectEqualStrings("read_file", capture.lifecycle_events.items[4].provisional.tool_name.?);
    try std.testing.expectEqualStrings("read_1", capture.lifecycle_events.items[5].progress.id.call_id);

    // An unknown tool emits no provisional row, while a later known tool in
    // the same step still emits immediately with its reserved step ordinal.
    stream_ctx.step_id = 3;
    onStreamToolStart(&stream_ctx, "ask_1", "request_user_input", null, null);
    try std.testing.expectEqual(@as(usize, 6), capture.lifecycle_events.items.len);
    onStreamToolStart(&stream_ctx, "shell_after_unknown", "shell", null, "{\"action\":\"run\",\"command\":\"printf ok\"}");
    try std.testing.expectEqual(@as(usize, 8), capture.lifecycle_events.items.len);
    try std.testing.expectEqualStrings("shell_after_unknown", capture.lifecycle_events.items[6].provisional.id.call_id);
    const order = capture.lifecycle_events.items[6].provisional.step_order orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u64, 3), order.step_id);
    // ask_1 reserved ordinal 4, so shell_after_unknown gets ordinal 5 (strictly after ask_1).
    try std.testing.expect(order.ordinal > 4);
}

test "streamed unknown tool start preserves the buffered stream boundary" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "buffered text");
    onStreamToolStart(&stream_ctx, "unknown_1", "unknown_tool", null, null);

    try std.testing.expect(stream_ctx.first_model_output_at_ms == null);
    try std.testing.expectEqualStrings("buffered text", stream_ctx.raw_text.items);
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try std.testing.expectEqual(@as(usize, 0), capture.lifecycle_events.items.len);
}

test "streamed presentation preserves fragmented byte spans and raw capture" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, " \t");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    try streamAssistantChunk(&stream_ctx, "\n");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    try streamAssistantChunk(&stream_ctx, "first");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    try streamAssistantChunk(&stream_ctx, " line\n");
    try streamAssistantChunk(&stream_ctx, "second");
    try streamAssistantChunk(&stream_ctx, " line\n");

    try std.testing.expectEqualStrings(" \t\nfirst line\nsecond line\n", stream_ctx.raw_text.items);
    const expected_source_spans = [_][]const u8{ " \t", "\n", "first", " line\n", "second", " line\n" };
    try std.testing.expectEqual(expected_source_spans.len, capture.source_spans.items.len);
    for (expected_source_spans, capture.source_spans.items) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
    try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
    try std.testing.expectEqualStrings("first line\n", capture.text_spans.items[0]);
    try std.testing.expectEqualStrings("second line\n", capture.text_spans.items[1]);
}

test "source-only consumers preserve bytes without Markdown work across restart" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    hook_set.render_assistant_text = false;
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();
    const source = " \t\n# Heading\n[link](https://example.com)\n```zig\nconst n =";
    try streamAssistantChunk(&stream_ctx, source);
    try flushAssistantStream(&stream_ctx);
    try std.testing.expectEqualStrings(source, stream_ctx.accepted_source());
    try std.testing.expectEqualStrings(source, capture.source_spans.items[0]);
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try std.testing.expectEqual(@as(usize, 0), capture.code_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 0), stream_ctx.markdown.line_buf.capacity);
    try stream_ctx.beginRecoveryAttempt();
    try streamAssistantChunk(&stream_ctx, "Replacement.");
    try flushAssistantStream(&stream_ctx);
    try std.testing.expectEqualStrings("Replacement.", stream_ctx.accepted_source());
    try std.testing.expectEqualStrings(source, stream_ctx.interrupted_source.items);
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[0], "Restarted the answer") != null);
}

test "recovery starts a fresh response while retaining interrupted evidence" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "software");
    try stream_ctx.beginRecoveryAttempt();
    try std.testing.expectEqualStrings("", stream_ctx.accepted_source());
    try std.testing.expectEqualStrings("software", stream_ctx.interruption_source_or(""));
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[capture.text_spans.items.len - 1], "Restarted the answer") != null);
    try streamAssistantChunk(&stream_ctx, "2. A complete replacement.");
    try flushAssistantStream(&stream_ctx);
    try std.testing.expectEqualStrings("2. A complete replacement.", stream_ctx.accepted_source());
    try std.testing.expectEqualStrings("2. A complete replacement.", capture.source_spans.items[1]);

    try stream_ctx.beginRecoveryAttempt();
    try stream_ctx.beginRecoveryAttempt();
    try std.testing.expectEqualStrings("2. A complete replacement.", stream_ctx.interruption_source_or(""));
    try streamAssistantChunk(&stream_ctx, "2. A complete replacement.");
    try std.testing.expectEqualStrings("2. A complete replacement.", stream_ctx.accepted_source());
}

test "restart notice keeps one blank row before and after regardless of partial trailing newlines" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        name: []const u8,
        partial: []const u8,
        expected_notice: []const u8,
        expected_rendered: []const u8,
        expected_raw: []const u8,
    }{
        .{
            .name = "no trailing newline",
            .partial = "partial",
            .expected_notice = "\n\n↻ Restarted the answer\n\n",
            .expected_rendered = "partial\n\n↻ Restarted the answer\n\nReplacement.",
            .expected_raw = "partial\n\n↻ Restarted the answer\n\nReplacement.",
        },
        .{
            .name = "one trailing newline",
            .partial = "partial\n",
            .expected_notice = "\n↻ Restarted the answer\n\n",
            .expected_rendered = "partial\n\n↻ Restarted the answer\n\nReplacement.",
            .expected_raw = "partial\n\n↻ Restarted the answer\n\nReplacement.",
        },
        .{
            .name = "two trailing newlines",
            .partial = "partial\n\n",
            .expected_notice = "↻ Restarted the answer\n\n",
            .expected_rendered = "partial\n\n↻ Restarted the answer\n\nReplacement.",
            .expected_raw = "partial\n\n↻ Restarted the answer\n\nReplacement.",
        },
        .{
            .name = "multiline ending with no newline",
            .partial = "line 1\npartial",
            .expected_notice = "\n\n↻ Restarted the answer\n\n",
            .expected_rendered = "line 1\npartial\n\n↻ Restarted the answer\n\nReplacement.",
            .expected_raw = "line 1\npartial\n\n↻ Restarted the answer\n\nReplacement.",
        },
        .{
            .name = "multiline ending with one newline",
            .partial = "line 1\npartial\n",
            .expected_notice = "\n↻ Restarted the answer\n\n",
            .expected_rendered = "line 1\npartial\n\n↻ Restarted the answer\n\nReplacement.",
            .expected_raw = "line 1\npartial\n\n↻ Restarted the answer\n\nReplacement.",
        },
        .{
            .name = "multiline ending with two newlines",
            .partial = "line 1\npartial\n\n",
            .expected_notice = "↻ Restarted the answer\n\n",
            .expected_rendered = "line 1\npartial\n\n↻ Restarted the answer\n\nReplacement.",
            .expected_raw = "line 1\npartial\n\n↻ Restarted the answer\n\nReplacement.",
        },
    };

    for (cases) |case| {
        // Rendered path (TUI and `fx ask` terminal).
        {
            errdefer std.debug.print("failed rendered case: {s}\n", .{case.name});
            var capture = StreamCapture{};
            defer capture.deinit(alloc);
            var hook_set = capture.hooks();
            var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
            defer stream_ctx.deinit();

            try streamAssistantChunk(&stream_ctx, case.partial);
            try stream_ctx.beginRecoveryAttempt();
            try std.testing.expectEqualStrings(case.expected_notice, capture.text_spans.items[capture.text_spans.items.len - 1]);
            try streamAssistantChunk(&stream_ctx, "Replacement.");
            try flushAssistantStream(&stream_ctx);

            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(alloc);
            for (capture.text_spans.items) |span| try joined.appendSlice(alloc, span);
            try std.testing.expectEqualStrings(case.expected_rendered, joined.items);
        }

        // Source-only path (piped `fx ask` text output).
        {
            errdefer std.debug.print("failed raw case: {s}\n", .{case.name});
            var capture = StreamCapture{};
            defer capture.deinit(alloc);
            var hook_set = capture.hooks();
            hook_set.render_assistant_text = false;
            var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
            defer stream_ctx.deinit();

            try streamAssistantChunk(&stream_ctx, case.partial);
            try stream_ctx.beginRecoveryAttempt();
            try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
            try std.testing.expectEqualStrings(case.expected_notice, capture.text_spans.items[0]);
            try streamAssistantChunk(&stream_ctx, "Replacement.");
            try flushAssistantStream(&stream_ctx);

            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(alloc);
            try joined.appendSlice(alloc, capture.source_spans.items[0]);
            try joined.appendSlice(alloc, capture.text_spans.items[0]);
            try joined.appendSlice(alloc, capture.source_spans.items[1]);
            try std.testing.expectEqualStrings(case.expected_raw, joined.items);
        }

        // Checkpoint resume where the surface already showed the partial preview.
        {
            errdefer std.debug.print("failed restored case: {s}\n", .{case.name});
            var capture = StreamCapture{};
            defer capture.deinit(alloc);
            var hook_set = capture.hooks();
            var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
            defer stream_ctx.deinit();

            try stream_ctx.restoreRecoverySource(case.partial, true);
            try stream_ctx.beginRecoveryAttempt();
            try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
            try std.testing.expectEqualStrings(case.expected_notice, capture.text_spans.items[0]);
        }
    }
}

test "interruption source retains accepted preview until a valid replacement" {
    const alloc = std.testing.allocator;
    const prior = "The accepted English preview.";
    const replacement = "The valid English replacement.";
    const rejected = "我会先检查锁文件和依赖清单。";
    const cases = [_]struct {
        prior: []const u8,
        candidate: []const u8,
        interruption: []const u8,
        accepted: []const u8,
    }{
        .{ .prior = prior, .candidate = rejected, .interruption = prior, .accepted = "" },
        .{ .prior = "", .candidate = rejected, .interruption = "", .accepted = "" },
        .{ .prior = prior, .candidate = "", .interruption = prior, .accepted = "" },
        .{ .prior = prior, .candidate = replacement, .interruption = replacement, .accepted = replacement },
    };

    for (cases) |case| {
        var capture = StreamCapture{};
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        hook_set.render_assistant_text = false;
        var stream_ctx = StreamChunkContext{
            .hooks = &hook_set,
            .turn_id = 1,
            .alloc = alloc,
            .response_language_expected = .latin,
        };
        defer stream_ctx.deinit();
        try stream_ctx.restoreRecoverySource(case.prior, true);
        try stream_ctx.beginRecoveryAttempt();
        try streamAssistantChunk(&stream_ctx, case.candidate);

        try std.testing.expectEqualStrings(case.interruption, stream_ctx.interruption_source_or(""));
        try std.testing.expectEqualStrings(case.accepted, stream_ctx.accepted_source());
        try std.testing.expectEqual(@as(usize, if (case.accepted.len == 0) 0 else 1), capture.source_spans.items.len);
    }
}

test "checkpoint recovery restarts Markdown without replaying an unfinished code fence" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    const partial = "Before code.\n```zig\nconst value =";
    try stream_ctx.restoreRecoverySource(partial, true);
    try std.testing.expectEqual(@as(usize, 0), capture.source_spans.items.len);
    try stream_ctx.beginRecoveryAttempt();
    const replacement = "```zig\nconst value = 2;\n```\nAfter code.\n";
    try streamAssistantChunk(&stream_ctx, replacement);
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings(replacement, stream_ctx.accepted_source());
    try std.testing.expectEqualStrings(partial, stream_ctx.interrupted_source.items);
    try std.testing.expectEqual(@as(usize, 1), capture.source_spans.items.len);
    try std.testing.expectEqualStrings(replacement, capture.source_spans.items[0]);
    try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
    try std.testing.expectEqualStrings("const value = 2;\n", capture.code_blocks.items[0].code);
    try std.testing.expectEqualStrings("After code.\n", capture.text_spans.items[capture.text_spans.items.len - 1]);
}

test "streamed hard breaks preserve raw source and EOF backslashes" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "hard\\");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    try streamAssistantChunk(&stream_ctx, "\n");
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expectEqualStrings("hard\n", capture.text_spans.items[0]);

    try streamAssistantChunk(&stream_ctx, "eof\\");
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings("hard\\\neof\\", stream_ctx.raw_text.items);
    try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
    try std.testing.expectEqualStrings("eof\\", capture.text_spans.items[1]);
}

test "streamed heading waits for its newline and keeps heading styles" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "# Workspace overview");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    try streamAssistantChunk(&stream_ctx, "\n");
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expectEqualStrings(
        "\x1b[1m\x1b[4mWorkspace overview\x1b[24m\x1b[22m\n",
        capture.text_spans.items[0],
    );
}

test "streamed markdown image retains raw source and publishes its rendered label" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "![architecture");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try streamAssistantChunk(&stream_ctx, "](https://example.com/diagram.png)\n");

    try std.testing.expectEqualStrings(
        "![architecture](https://example.com/diagram.png)\n",
        stream_ctx.raw_text.items,
    );
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[0], "▧ architecture") != null);
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[0], "![architecture]") == null);
}

test "streamed angle autolinks retain raw source and publish rendered labels" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "see <https://example.com/");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try streamAssistantChunk(&stream_ctx, "docs> and <dev@example.com>\n");

    try std.testing.expectEqualStrings(
        "see <https://example.com/docs> and <dev@example.com>\n",
        stream_ctx.raw_text.items,
    );
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[0], "\x1b]8;") != null);
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[0], "https://example.com/docs") != null);
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[0], "mailto:dev@example.com") != null);
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[0], "<https://example.com/docs>") == null);
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[0], "<dev@example.com>") == null);
}

test "streamed setext heading waits for its underline and flushes before a tool" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "Streamed");
    try streamAssistantChunk(&stream_ctx, " title\n");
    try streamAssistantChunk(&stream_ctx, "--");
    try streamAssistantChunk(&stream_ctx, "-");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    onStreamToolStart(&stream_ctx, "read_1", "read_file", null, null);

    try std.testing.expectEqualStrings("Streamed title\n---", stream_ctx.raw_text.items);
    try std.testing.expectEqual(@as(usize, 0), capture.thematic_rule_count);
    try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
    try std.testing.expectEqualStrings("\x1b[1mStreamed title\x1b[22m", capture.text_spans.items[0]);
    try std.testing.expectEqualStrings("\n", capture.text_spans.items[1]);
    try std.testing.expect(stream_ctx.last_byte_was_newline);
    try std.testing.expectEqualSlices(
        PresentationEntry,
        &.{ .text, .text },
        capture.presentation_order.items,
    );
}

test "streamed definition list retains source and clears before a tool" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "Sta");
    try streamAssistantChunk(&stream_ctx, "tus\n: **Run");
    try streamAssistantChunk(&stream_ctx, "ning**\n");
    onStreamToolStart(&stream_ctx, "read_1", "read_file", null, null);
    try streamAssistantChunk(&stream_ctx, ": stale\n");
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings(
        "Status\n: **Running**\n: stale\n",
        stream_ctx.raw_text.items,
    );
    try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
    try std.testing.expectEqualStrings(
        "Status\n\x1b[2m  \x1b[22m\x1b[1mRunning\x1b[22m\n",
        capture.text_spans.items[0],
    );
    try std.testing.expectEqualStrings(": stale\n", capture.text_spans.items[1]);
}

test "streamed presentation preserves ANSI OSC 8 code fence and table spans" {
    try assert_frozen_ansi_span_fixture();
}

test "streamed footnotes retain raw source and flush before a tool" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "The deployment is stable[^status].\n");
    try streamAssistantChunk(
        &stream_ctx,
        "| Component | State |\n" ++
            "| --- | --- |\n" ++
            "| api | [^status] |\n",
    );
    try streamAssistantChunk(&stream_ctx, "[^status]: OBSERVER_FOOTNOTE_PROJECTION\n");
    onStreamToolStart(&stream_ctx, "read_1", "read_file", null, null);

    try std.testing.expectEqualStrings(
        "The deployment is stable[^status].\n" ++
            "| Component | State |\n" ++
            "| --- | --- |\n" ++
            "| api | [^status] |\n" ++
            "[^status]: OBSERVER_FOOTNOTE_PROJECTION\n",
        stream_ctx.raw_text.items,
    );
    try std.testing.expectEqualSlices(
        PresentationEntry,
        &.{ .text, .table, .text },
        capture.presentation_order.items,
    );
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[0], "\x1b[2m[1]\x1b[22m") != null);
    try std.testing.expectEqualStrings(
        "\n\x1b[2m[1] \x1b[22mOBSERVER_FOOTNOTE_PROJECTION\n",
        capture.text_spans.items[1],
    );
    try std.testing.expectEqual(@as(usize, 2), capture.lifecycle_events.items.len);
}

test "streamed footnotes keep one separator after a blank source line" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "The deployment is stable[^status].\n\n");
    try streamAssistantChunk(&stream_ctx, "[^status]: Deployment notes are deferred.\n");
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
    try std.testing.expectEqualStrings(
        "The deployment is stable\x1b[2m[1]\x1b[22m.\n\n",
        capture.text_spans.items[0],
    );
    try std.testing.expectEqualStrings(
        "\x1b[2m[1] \x1b[22mDeployment notes are deferred.\n",
        capture.text_spans.items[1],
    );
}

test "streamed tool start flushes presentation before separator and lifecycle" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        id: []const u8,
        name: []const u8,
        emits_lifecycle: bool,
    }{
        .{ .id = "read_1", .name = "read_file", .emits_lifecycle = true },
        .{ .id = "command_1", .name = "run_command", .emits_lifecycle = true },
        .{ .id = "write_1", .name = "write_file", .emits_lifecycle = true },
        .{ .id = "edit_1", .name = "edit_file", .emits_lifecycle = true },
        .{ .id = "ask_1", .name = "ask_user_question", .emits_lifecycle = true },
    };

    for (cases) |case| {
        var capture = StreamCapture{};
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
        defer stream_ctx.deinit();

        try streamAssistantChunk(&stream_ctx, "partial");
        onStreamToolStart(&stream_ctx, case.id, case.name, null, null);

        try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
        try std.testing.expectEqualStrings("partial", capture.text_spans.items[0]);
        try std.testing.expectEqualStrings("\n", capture.text_spans.items[1]);

        if (case.emits_lifecycle) {
            try std.testing.expectEqual(@as(usize, 2), capture.lifecycle_events.items.len);
            try std.testing.expectEqualStrings(case.id, capture.lifecycle_events.items[0].provisional.id.call_id);
            try std.testing.expectEqualStrings(case.name, capture.lifecycle_events.items[0].provisional.tool_name.?);
            try std.testing.expectEqualStrings(case.id, capture.lifecycle_events.items[1].progress.id.call_id);
            try std.testing.expectEqual(@as(usize, 5), capture.trace.items.len);
            try std.testing.expectEqual(StreamTraceEntry{ .text = 0 }, capture.trace.items[0]);
            try std.testing.expectEqual(StreamTraceEntry{ .text = 1 }, capture.trace.items[1]);
            try std.testing.expectEqual(types.TurnPhase.running, capture.trace.items[2].turn_phase);
            try std.testing.expectEqual(StreamTraceEntry{ .provisional = 0 }, capture.trace.items[3]);
            try std.testing.expectEqual(StreamTraceEntry{ .progress = 1 }, capture.trace.items[4]);
        } else {
            try std.testing.expectEqual(@as(usize, 0), capture.lifecycle_events.items.len);
            // The working phase lands after the separator: text arriving after
            // it would hand the activity row back to the response.
            try std.testing.expectEqual(@as(usize, 3), capture.trace.items.len);
            try std.testing.expectEqual(StreamTraceEntry{ .text = 0 }, capture.trace.items[0]);
            try std.testing.expectEqual(StreamTraceEntry{ .text = 1 }, capture.trace.items[1]);
            try std.testing.expectEqual(types.TurnPhase.running, capture.trace.items[2].turn_phase);
        }
    }

    var newline_capture = StreamCapture{};
    defer newline_capture.deinit(alloc);
    var newline_hook_set = newline_capture.hooks();
    var newline_stream_ctx = StreamChunkContext{ .hooks = &newline_hook_set, .turn_id = 1, .alloc = alloc };
    defer newline_stream_ctx.deinit();

    try streamAssistantChunk(&newline_stream_ctx, "complete line\n");
    onStreamToolStart(&newline_stream_ctx, "read_newline", "read_file", null, null);

    try std.testing.expectEqual(@as(usize, 1), newline_capture.text_spans.items.len);
    try std.testing.expectEqualStrings("complete line\n", newline_capture.text_spans.items[0]);
    try std.testing.expectEqual(@as(usize, 2), newline_capture.lifecycle_events.items.len);
    try std.testing.expectEqual(@as(usize, 4), newline_capture.trace.items.len);
    try std.testing.expectEqual(StreamTraceEntry{ .text = 0 }, newline_capture.trace.items[0]);
    try std.testing.expectEqual(types.TurnPhase.running, newline_capture.trace.items[1].turn_phase);
    try std.testing.expectEqual(StreamTraceEntry{ .provisional = 0 }, newline_capture.trace.items[2]);
    try std.testing.expectEqual(StreamTraceEntry{ .progress = 1 }, newline_capture.trace.items[3]);
}

test "assistant prose before the first tool starts a new presentation group" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .turn_id = 7,
        .step_id = 12,
        .alloc = alloc,
        .provisional_statuses = .{
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 },
        },
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "new batch");
    onStreamToolStart(&stream_ctx, "read_1", "read_file", null, null);

    try std.testing.expectEqual(
        types.ToolPresentationGroupId{ .turn_id = 7, .anchor_step_id = 12 },
        capture.lifecycle_events.items[0].provisional.presentation_group_id.?,
    );
    try std.testing.expect(!stream_ctx.saw_visible_text_after_tool_start);
}

test "assistant prose between streamed sibling tools keeps their presentation group" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .turn_id = 7,
        .step_id = 11,
        .alloc = alloc,
        .provisional_statuses = .{
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 },
        },
    };
    defer stream_ctx.deinit();

    onStreamToolStart(&stream_ctx, "read_1", "read_file", null, null);
    try streamAssistantChunk(&stream_ctx, "provider bridge");
    onStreamToolStart(&stream_ctx, "read_2", "read_file", null, null);

    const expected = types.ToolPresentationGroupId{
        .turn_id = 7,
        .anchor_step_id = 11,
    };
    try std.testing.expectEqual(
        expected,
        capture.lifecycle_events.items[0].provisional.presentation_group_id.?,
    );
    try std.testing.expectEqual(
        expected,
        capture.lifecycle_events.items[2].provisional.presentation_group_id.?,
    );
    try std.testing.expect(stream_ctx.saw_visible_text_after_tool_start);
}

test "semantic output after a streamed tool closes its presentation group" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .turn_id = 7,
        .alloc = alloc,
        .saw_tool_start = true,
    };
    defer stream_ctx.deinit();

    stream_ctx.recordSemanticBoundary();

    try std.testing.expect(stream_ctx.saw_visible_text_after_tool_start);
}

test "semantic table flushes before a tool without visible text or extra separator" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(
        &stream_ctx,
        "| Name | Count |\n" ++
            "|------|------:|\n" ++
            "| api | 7 |\n",
    );
    onStreamToolStart(&stream_ctx, "read_1", "read_file", null, null);

    try std.testing.expectEqual(@as(usize, 1), capture.tables.items.len);
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try std.testing.expect(stream_ctx.last_byte_was_newline);
}

test "null semantic presentation sink retains rendered table text" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = null,
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(
        &stream_ctx,
        "| Name | Count |\n" ++
            "|------|------:|\n" ++
            "| api  | 7     |\n",
    );
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqual(@as(usize, 0), capture.tables.items.len);
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[0], "Name") != null);
}

test "semantic thematic rule flushes at EOF before a tool after a blank separator" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "Before rule.\n\n---");
    onStreamToolStart(&stream_ctx, "read_1", "read_file", null, null);

    try std.testing.expectEqualStrings("Before rule.\n\n---", stream_ctx.raw_text.items);
    try std.testing.expectEqual(@as(usize, 1), capture.thematic_rule_count);
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expectEqualStrings("Before rule.\n\n", capture.text_spans.items[0]);
    try std.testing.expect(stream_ctx.last_byte_was_newline);
    try std.testing.expectEqualSlices(
        PresentationEntry,
        &.{ .text, .thematic_rule },
        capture.presentation_order.items,
    );
}

test "semantic table preserves surrounding streamed text order" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(
        &stream_ctx,
        "Before table.\n" ++
            "| Name | Count |\n" ++
            "|------|------:|\n" ++
            "| api | 7 |\n" ++
            "After table.\n",
    );
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings("Before table.\n", capture.text_spans.items[0]);
    try std.testing.expectEqualStrings("After table.\n", capture.text_spans.items[1]);
    try std.testing.expectEqualSlices(
        PresentationEntry,
        &.{ .text, .table, .text },
        capture.presentation_order.items,
    );
}

test "semantic code block preserves surrounding streamed text order" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(
        &stream_ctx,
        "Before code.\n" ++
            "```zig\n" ++
            "  const value = **1**;\n" ++
            "```\n" ++
            "After code.\n",
    );
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
    try std.testing.expectEqualStrings("zig", capture.code_blocks.items[0].language);
    try std.testing.expectEqualStrings("  const value = **1**;\n", capture.code_blocks.items[0].code);
    try std.testing.expectEqualStrings("Before code.\n", capture.text_spans.items[0]);
    try std.testing.expectEqualStrings("After code.\n", capture.text_spans.items[1]);
    try std.testing.expectEqualSlices(
        PresentationEntry,
        &.{ .text, .code_block, .text },
        capture.presentation_order.items,
    );
}

test "streamed response-leading indented code retains fragmented prefix and payload order" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "  ");
    try streamAssistantChunk(&stream_ctx, "  const ready = true;\n");
    try streamAssistantChunk(&stream_ctx, "After code.\n");
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings("    const ready = true;\nAfter code.\n", stream_ctx.raw_text.items);
    try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
    try std.testing.expectEqualStrings("", capture.code_blocks.items[0].language);
    try std.testing.expectEqualStrings("const ready = true;\n", capture.code_blocks.items[0].code);
    try std.testing.expectEqualStrings("After code.\n", capture.text_spans.items[0]);
    try std.testing.expectEqualSlices(
        PresentationEntry,
        &.{ .code_block, .text },
        capture.presentation_order.items,
    );
}

test "streamed response-leading tab code retains its remaining indentation" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "\t  const tabbed = true;\n");
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings("\t  const tabbed = true;\n", stream_ctx.raw_text.items);
    try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
    try std.testing.expectEqualStrings("  const tabbed = true;\n", capture.code_blocks.items[0].code);
}

test "streamed leading blank retains the following indented code opener" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "\n    const blank_prefixed = true;\nAfter code.\n");
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings("\n    const blank_prefixed = true;\nAfter code.\n", stream_ctx.raw_text.items);
    try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
    try std.testing.expectEqualStrings("const blank_prefixed = true;\n", capture.code_blocks.items[0].code);
    try std.testing.expectEqualStrings("After code.\n", capture.text_spans.items[0]);
}

test "streamed response-leading indented code retains its prefix with the production allocator" {
    const alloc = std.heap.c_allocator;
    var capture = StreamCapture{ .capture_alloc = alloc };
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "    const production_allocator = true;\nAfter code.\n");
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
    try std.testing.expectEqualStrings("const production_allocator = true;\n", capture.code_blocks.items[0].code);
    try std.testing.expectEqualStrings("After code.\n", capture.text_spans.items[0]);
}

test "streamed prefix without a code opener is discarded before a tool boundary" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "   ");
    onStreamToolStart(&stream_ctx, "read_1", "read_file", "src/main.zig", null);
    try streamAssistantChunk(&stream_ctx, "after tool\n");

    try std.testing.expectEqualStrings("   after tool\n", stream_ctx.raw_text.items);
    try std.testing.expectEqual(@as(usize, 0), capture.code_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expectEqualStrings("after tool\n", capture.text_spans.items[0]);
}

test "semantic tilde code block preserves split streamed text order" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "Before code.\n~~");
    try streamAssistantChunk(
        &stream_ctx,
        "~zig\n" ++
            "  const value = **1**;\n" ++
            "```\n" ++
            "~~~\n" ++
            "After code.\n",
    );
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings(
        "Before code.\n~~~zig\n  const value = **1**;\n```\n~~~\nAfter code.\n",
        stream_ctx.raw_text.items,
    );
    try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
    try std.testing.expectEqualStrings("zig", capture.code_blocks.items[0].language);
    try std.testing.expectEqualStrings("  const value = **1**;\n```\n", capture.code_blocks.items[0].code);
    try std.testing.expectEqualStrings("Before code.\n", capture.text_spans.items[0]);
    try std.testing.expectEqualStrings("After code.\n", capture.text_spans.items[1]);
    try std.testing.expectEqualSlices(
        PresentationEntry,
        &.{ .text, .code_block, .text },
        capture.presentation_order.items,
    );
}

test "stream callbacks publish absolute raw output token progress" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var accumulator = runtime_telemetry.TurnSummaryAccumulator.init(0, "request payload");
    accumulator.prepareTokenRequest();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .token_progress = &accumulator,
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try pushTokenProgressUpdate(&stream_ctx, .changed);
    onStreamReasoningChunk(&stream_ctx, "thinking ");
    onStreamContentChunk(&stream_ctx, "visible");
    onStreamContentChunk(&stream_ctx, " later\n");

    var expected_output = token_estimate.StreamingEstimator{};
    expected_output.consume("thinking ");
    expected_output.consume("visible");
    expected_output.consume(" later\n");
    try std.testing.expect(capture.token_progress_updates.items.len >= 4);
    const latest = capture.token_progress_updates.items[capture.token_progress_updates.items.len - 1];
    try std.testing.expectEqual(expected_output.estimate(), latest.output_tokens);
    try std.testing.expect(!latest.input_exact);
    try std.testing.expect(!latest.output_exact);
}

test "streamed presentation suppresses callback-time failures" {
    const alloc = testing_allocator.no_resize;

    {
        var capture = StreamCapture{};
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        var stream_ctx = StreamChunkContext{
            .hooks = &hook_set,
            .turn_id = 1,
            .alloc = failing.allocator(),
        };
        defer stream_ctx.deinit();

        onStreamContentChunk(&stream_ctx, "visible\n");

        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expect(stream_ctx.first_model_output_at_ms != null);
        try std.testing.expectEqual(@as(usize, 0), stream_ctx.raw_text.items.len);
        try std.testing.expectEqual(@as(usize, 0), capture.text_calls);
    }

    {
        var capture = StreamCapture{};
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
        var stream_ctx = StreamChunkContext{
            .hooks = &hook_set,
            .turn_id = 1,
            .alloc = failing.allocator(),
        };
        defer stream_ctx.deinit();

        onStreamContentChunk(&stream_ctx, "visible\n");

        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqualStrings("visible\n", stream_ctx.raw_text.items);
        try std.testing.expectEqual(@as(usize, 0), capture.text_calls);
    }

    {
        var capture = StreamCapture{ .source_error = error.TestSourcePublicationFailure };
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
        defer stream_ctx.deinit();

        onStreamContentChunk(&stream_ctx, "visible\n");

        try std.testing.expectEqualStrings("visible\n", stream_ctx.raw_text.items);
        try std.testing.expectEqual(@as(usize, 1), capture.source_calls);
        try std.testing.expectEqual(@as(usize, 1), capture.event_calls);
        try std.testing.expectEqual(@as(usize, 0), capture.text_calls);
    }

    {
        var capture = StreamCapture{ .event_error = error.TestOutputTokenPublicationFailure };
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
        defer stream_ctx.deinit();

        onStreamContentChunk(&stream_ctx, "visible\n");

        try std.testing.expectEqualStrings("visible\n", stream_ctx.raw_text.items);
        try std.testing.expectEqual(@as(usize, 1), capture.event_calls);
        try std.testing.expectEqual(@as(usize, 1), capture.text_calls);
    }

    {
        var capture = StreamCapture{ .text_error = error.TestTextPublicationFailure };
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
        defer stream_ctx.deinit();

        onStreamContentChunk(&stream_ctx, "visible\n");

        try std.testing.expectEqualStrings("visible\n", stream_ctx.raw_text.items);
        try std.testing.expectEqual(@as(usize, 1), capture.event_calls);
        try std.testing.expectEqual(@as(usize, 1), capture.text_calls);
    }

    {
        var capture = StreamCapture{ .lifecycle_error = error.TestLifecyclePublicationFailure };
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
        defer stream_ctx.deinit();

        onStreamToolStart(&stream_ctx, "read_1", "read_file", null, null);

        try std.testing.expectEqual(@as(usize, 1), capture.lifecycle_calls);
        try std.testing.expectEqual(@as(usize, 0), capture.lifecycle_events.items.len);
        try std.testing.expect(stream_ctx.provisional_statuses.visibleId(.{
            .id = "read_1",
            .name = "read_file",
            .arguments_json = "{}",
        }) == null);
    }
}

test "flushAssistantStream does not publish rendered token updates" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{ .event_error = error.TestOutputTokenPublicationFailure };
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "pending");

    try flushAssistantStream(&stream_ctx);
    try std.testing.expectEqual(@as(usize, 0), capture.event_calls);
    try std.testing.expectEqual(@as(usize, 1), capture.text_calls);
}

fn checkStreamPresentationAllocationFailures(alloc: Allocator) !void {
    var capture = StreamCapture{ .capture_alloc = alloc };
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "**rendered**\n");
    try streamAssistantChunk(&stream_ctx, "buffered **flush**");
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings(
        "**rendered**\nbuffered **flush**",
        stream_ctx.raw_text.items,
    );
    try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
}

fn checkSemanticTableCaptureAllocationFailures(alloc: Allocator) !void {
    var capture = StreamCapture{ .capture_alloc = alloc };
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(
        &stream_ctx,
        "| Name | Count |\n" ++
            "|------|------:|\n" ++
            "| api  | 7     |\n",
    );
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqual(@as(usize, 1), capture.tables.items.len);
}

fn checkSemanticCodeBlockCaptureAllocationFailures(alloc: Allocator) !void {
    var capture = StreamCapture{ .capture_alloc = alloc };
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(
        &stream_ctx,
        "    const value = 1;\n" ++
            "after code\n",
    );

    try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
}

test "streamed presentation cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkStreamPresentationAllocationFailures,
        .{},
    );
}

test "semantic table capture cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkSemanticTableCaptureAllocationFailures,
        .{},
    );
}

test "semantic code block capture cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkSemanticCodeBlockCaptureAllocationFailures,
        .{},
    );
}

test "normalizeAssistantTextForDisplay removes leading blanks markdown emphasis backticks and trailing whitespace" {
    const alloc = std.testing.allocator;
    const normalized = try normalizeAssistantTextForDisplay(alloc, "\n\n\t **`Hello`** *world*  \n");
    defer alloc.free(normalized);

    try std.testing.expectEqualStrings("Hello world", normalized);
}

test "normalizeAssistantTextForDisplay keeps stars and backticks that are not Markdown pairs" {
    const alloc = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "The nightly import runs at 17 2 * * 1-5.", "The nightly import runs at 17 2 * * 1-5." },
        .{ "Use `17 2 * * 1-5` for weekdays.", "Use 17 2 * * 1-5 for weekdays." },
        .{ "a * b * c", "a * b * c" },
        .{ "Match *.ts and *.js files.", "Match *.ts and *.js files." },
        .{ "Run `ls *.md` then **stop**.", "Run ls *.md then stop." },
        .{ "One ` stays", "One ` stays" },
        .{ "**Note:** keep `a*b*c` as is", "Note: keep a*b*c as is" },
        .{ "Hello *", "Hello *" },
        .{ "**Step 1:\nDo it**", "Step 1:\nDo it" },
        .{ "**a***b*", "ab" },
        .{ "*a**b***", "ab" },
        .{ "**a*b***", "ab" },
        .{ "Use ``` to fence; `a``b` and ``c`d``", "Use ``` to fence; a``b and c`d" },
        .{ "*one*\n\n*two*", "one\n\ntwo" },
        .{ "**open\n\nclose**", "**open\n\nclose**" },
    }) |case| {
        const normalized = try normalizeAssistantTextForDisplay(alloc, case[0]);
        defer alloc.free(normalized);
        try std.testing.expectEqualStrings(case[1], normalized);
    }
}

test "normalizeAssistantTextForDisplay pairs closers that the rule of 3 sends past many openers" {
    // Each `b**c` may not pair with a `*a` opener, so without cmark's
    // openers_bottom every second one would walk all openers again.
    const alloc = std.testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    const n = 40_000;
    for (0..n) |_| {
        try input.appendSlice(alloc, "*a ");
        try expected.appendSlice(alloc, "*a ");
    }
    for (0..n) |_| {
        try input.appendSlice(alloc, "b**c ");
        try expected.appendSlice(alloc, "bc ");
    }
    const normalized = try normalizeAssistantTextForDisplay(alloc, input.items);
    defer alloc.free(normalized);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, expected.items, " "), normalized);
}

test "normalizeAssistantTextForDisplay pairs deeply nested runs" {
    const alloc = std.testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..40) |n| {
        try input.print(alloc, "*w{d} ", .{n});
        try expected.print(alloc, "w{d} ", .{n});
    }
    for (0..40) |n| {
        try input.print(alloc, "v{d}* ", .{n});
        try expected.print(alloc, "v{d} ", .{n});
    }
    const normalized = try normalizeAssistantTextForDisplay(alloc, input.items);
    defer alloc.free(normalized);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, expected.items, " "), normalized);
}

test "normalizeAssistantTextForDisplay pairs every run in a long paragraph and keeps unclosed backticks" {
    const alloc = std.testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..1000) |_| {
        try input.appendSlice(alloc, "*x* ");
        try expected.appendSlice(alloc, "x ");
    }
    // Unclosed runs of many lengths: each stays text.
    for (1..40) |len| {
        for (0..len) |_| try input.append(alloc, '`');
        try input.append(alloc, 'y');
        for (0..len) |_| try expected.append(alloc, '`');
        try expected.append(alloc, 'y');
    }
    const normalized = try normalizeAssistantTextForDisplay(alloc, input.items);
    defer alloc.free(normalized);
    try std.testing.expectEqualStrings(expected.items, normalized);
}

test "normalizeAssistantTextForDisplay returns OutOfMemory on allocation failure" {
    const Sweep = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const normalized = normalizeAssistantTextForDisplay(alloc, "\n\n\t **`Hello`** *world*  \n") catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
            defer alloc.free(normalized);
            try std.testing.expectEqualStrings("Hello world", normalized);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});
}

test "normalizeAssistantTextForDisplay keeps its text when the writer's buffer moves and trailing space is left after stripped markdown" {
    // no_resize makes toOwnedSlice move the buffer, so text read from the old
    // buffer after the move would be freed memory.
    for ([_][2][]const u8{
        .{ "Hello *x*  ", "Hello x" },
        .{ "123456789012345 **y** \t", "123456789012345 y" },
        .{ "a `b` **c** \t", "a b c" },
    }) |case| {
        const normalized = try normalizeAssistantTextForDisplay(testing_allocator.no_resize, case[0]);
        defer testing_allocator.no_resize.free(normalized);
        try std.testing.expectEqualStrings(case[1], normalized);
    }
}

test "normalizeAssistantTextForDisplay frees everything when an allocation fails after trailing space is left" {
    const Sweep = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const normalized = normalizeAssistantTextForDisplay(alloc, "Hello *x*  ") catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
            defer alloc.free(normalized);
            try std.testing.expectEqualStrings("Hello x", normalized);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});
}

test {
    _ = @import("tool_presentation.zig");
}

test "emitProviderLengthNotice emits exact length notice" {
    const alloc = std.testing.allocator;
    var capture = NoticeCapture{};
    defer capture.deinit(alloc);
    const hooks = capture.hooks();

    try emitProviderLengthNotice(&hooks, .length_limited);

    try std.testing.expectEqual(@as(usize, 1), capture.notices.items.len);
    try std.testing.expectEqualStrings("The response hit the provider's length limit and may be incomplete.", capture.notices.items[0]);
}

test "emitProviderLengthNotice ignores non-length finish reasons" {
    const alloc = std.testing.allocator;
    var capture = NoticeCapture{};
    defer capture.deinit(alloc);
    const hooks = capture.hooks();

    try emitProviderLengthNotice(&hooks, .completed);

    try std.testing.expectEqual(@as(usize, 0), capture.notices.items.len);
}

fn collectWordPieces(alloc: Allocator, text: []const u8) !std.ArrayList([]const u8) {
    var pieces: std.ArrayList([]const u8) = .empty;
    errdefer pieces.deinit(alloc);
    var pos: usize = 0;
    while (pos < text.len) {
        const end = display_width.nextWordPieceEnd(text, pos);
        try std.testing.expect(end > pos);
        try pieces.append(alloc, text[pos..end]);
        pos = end;
    }
    return pieces;
}

fn expectPieceSlices(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |exp, act| {
        try std.testing.expectEqualStrings(exp, act);
    }
}

test "nextWordPieceEnd splits ASCII, spaces, newlines, CJK, emoji, and keeps cut UTF-8 whole" {
    const alloc = std.testing.allocator;

    {
        var pieces = try collectWordPieces(alloc, "hello world foo");
        defer pieces.deinit(alloc);
        try expectPieceSlices(&.{ "hello ", "world ", "foo" }, pieces.items);
    }
    {
        var pieces = try collectWordPieces(alloc, "  a   b  ");
        defer pieces.deinit(alloc);
        try expectPieceSlices(&.{ "  ", "a   ", "b  " }, pieces.items);
    }
    {
        var pieces = try collectWordPieces(alloc, "one\n\ntwo\r\nDone.");
        defer pieces.deinit(alloc);
        try expectPieceSlices(&.{ "one\n\n", "two\r\n", "Done." }, pieces.items);
    }
    {
        var pieces = try collectWordPieces(alloc, "hi你好 world");
        defer pieces.deinit(alloc);
        try expectPieceSlices(&.{ "hi", "你", "好 ", "world" }, pieces.items);
    }
    {
        var pieces = try collectWordPieces(alloc, "hi 😀🎉!");
        defer pieces.deinit(alloc);
        try expectPieceSlices(&.{ "hi ", "😀", "🎉", "!" }, pieces.items);
    }
    {
        var pieces = try collectWordPieces(alloc, "你\xe4\xb8");
        defer pieces.deinit(alloc);
        try expectPieceSlices(&.{ "你", "\xe4\xb8" }, pieces.items);
    }
    {
        var pieces = try collectWordPieces(alloc, "abc\xe4\xb8");
        defer pieces.deinit(alloc);
        try expectPieceSlices(&.{"abc\xe4\xb8"}, pieces.items);
    }
}

test "a stream with no presentation sink, as fx ask and ACP have, writes each chunk once and whole" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = null,
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    const chunks = [_][]const u8{
        "one two three four five six seven eight nine ten\n",
        "eleven twelve thirteen fourteen fifteen\n",
        "sixteen seventeen eighteen nineteen twenty\n",
    };
    for (chunks) |chunk| try streamAssistantChunk(&stream_ctx, chunk);

    try std.testing.expectEqual(chunks.len, capture.text_spans.items.len);
    for (chunks, capture.text_spans.items) |chunk, span| try std.testing.expectEqualStrings(chunk, span);
}

test "a chunk sends one tail to a sink that shows tails, not one per word" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var tail_calls: usize = 0;
    const TailSink = struct {
        fn push(raw: *anyopaque, a: Allocator, update: AssistantTailUpdate) anyerror!void {
            const count: *usize = @ptrCast(@alignCast(raw));
            defer update.deinit(a);
            count.* += 1;
        }
    };
    var hook_set = capture.hooks();
    var sink = capture.semanticPresentationSink();
    sink.ctx = &tail_calls;
    sink.assistant_tail = TailSink.push;

    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = sink,
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    // Each chunk ends with a blank: an open line's last word waits for one.
    try streamAssistantChunk(&stream_ctx, "one two three ");
    try std.testing.expectEqual(@as(usize, 1), tail_calls);
}

const StagedTailCapture = struct {
    alloc: Allocator,
    calls: usize = 0,
    last_events: usize = 0,
    max_call_bytes: usize = 0,
    staged_prefix: std.ArrayList(u8) = .empty,
    last_text: std.ArrayList(u8) = .empty,

    fn deinit(self: *StagedTailCapture) void {
        self.staged_prefix.deinit(self.alloc);
        self.last_text.deinit(self.alloc);
    }

    fn push(raw: *anyopaque, a: Allocator, update: AssistantTailUpdate) anyerror!void {
        const self: *StagedTailCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        var call_bytes: usize = 0;
        self.staged_prefix.clearRetainingCapacity();
        self.last_events = update.events.len + @intFromBool(self.staged_prefix.items.len > 0);
        self.last_text.clearRetainingCapacity();
        try self.last_text.appendSlice(self.alloc, self.staged_prefix.items);
        for (update.events) |event| switch (event) {
            .text => |text| {
                call_bytes += text.len;
                try self.last_text.appendSlice(self.alloc, text);
            },
            else => {},
        };
        if (call_bytes > self.max_call_bytes) self.max_call_bytes = call_bytes;
        // Freed only on success: on an error the update stays the stream's.
        update.deinit(a);
    }

    fn nopTable(_: *anyopaque, table: TablePayload) anyerror!void {
        var owned = table;
        owned.deinit(std.testing.allocator);
    }

    fn nopCodeBlock(_: *anyopaque, block: assistant_presentation.CodeBlockPayload) anyerror!void {
        var owned = block;
        owned.deinit(std.testing.allocator);
    }

    fn nopRule(_: *anyopaque) anyerror!void {}
};

test "staged language gate withholds tails and commits until accepted" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var tail_cap = StagedTailCapture{ .alloc = alloc };
    defer tail_cap.deinit();
    var hook_set = capture.hooks();

    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = .{
            .ctx = &tail_cap,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .turn_id = 1,
        .alloc = alloc,
        .response_language_expected = .latin,
    };
    defer stream_ctx.deinit();

    // Below 5-byte probe threshold: stays held with zero provisional tail and zero committed spans.
    try streamAssistantChunk(&stream_ctx, "  hi ");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.calls);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.last_text.items.len);
}

test "assistant stream probe accepts a Latin reply whose probe cut falls inside a character" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var tail_cap = StagedTailCapture{ .alloc = alloc };
    defer tail_cap.deinit();
    var hook_set = capture.hooks();

    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = .{
            .ctx = &tail_cap,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .turn_id = 1,
        .alloc = alloc,
        .response_language_expected = .latin,
    };
    defer stream_ctx.deinit();

    // 4094 Latin bytes, then a 3-byte dash that ends at byte 4096: the probe limit falls inside the dash.
    var reply: [4097]u8 = undefined;
    @memset(reply[0..4094], 'a');
    @memcpy(reply[4094..], "—");
    try streamAssistantChunk(&stream_ctx, &reply);
    try std.testing.expect(stream_ctx.response_language_accepted);
}

test "accepting staged language gate commits identical output and replaces provisional tail" {
    const alloc = std.testing.allocator;
    // Each chunk ends with a blank: an open line's last word waits for one.
    const chunks = [_][]const u8{ "\n  **bold", " word**\n", "next " };

    var baseline_cap = StreamCapture{};
    defer baseline_cap.deinit(alloc);
    var baseline_tail = StagedTailCapture{ .alloc = alloc };
    defer baseline_tail.deinit();
    var baseline_hooks = baseline_cap.hooks();
    var baseline_ctx = StreamChunkContext{
        .hooks = &baseline_hooks,
        .semantic_presentation = .{
            .ctx = &baseline_tail,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .turn_id = 1,
        .alloc = alloc,
    };
    defer baseline_ctx.deinit();
    for (chunks) |chunk| try streamAssistantChunk(&baseline_ctx, chunk);

    var staged_cap = StreamCapture{};
    defer staged_cap.deinit(alloc);
    var staged_tail = StagedTailCapture{ .alloc = alloc };
    defer staged_tail.deinit();
    var staged_hooks = staged_cap.hooks();
    var staged_ctx = StreamChunkContext{
        .hooks = &staged_hooks,
        .semantic_presentation = .{
            .ctx = &staged_tail,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .turn_id = 1,
        .alloc = alloc,
        .response_language_expected = .latin,
        .response_language_hold_until_completion = true,
    };
    defer staged_ctx.deinit();
    for (chunks) |chunk| try streamAssistantChunk(&staged_ctx, chunk);
    try std.testing.expectEqual(@as(usize, 0), staged_cap.text_spans.items.len);
    const tail_calls_before_accept = staged_tail.calls;

    try staged_ctx.accept_staged_response_language();

    var baseline_joined: std.ArrayList(u8) = .empty;
    defer baseline_joined.deinit(alloc);
    for (baseline_cap.text_spans.items) |span| try baseline_joined.appendSlice(alloc, span);

    var staged_joined: std.ArrayList(u8) = .empty;
    defer staged_joined.deinit(alloc);
    for (staged_cap.text_spans.items) |span| try staged_joined.appendSlice(alloc, span);

    try std.testing.expectEqualStrings(baseline_joined.items, staged_joined.items);
    try std.testing.expectEqual(tail_calls_before_accept + 1, staged_tail.calls);
    try std.testing.expectEqualStrings(baseline_tail.last_text.items, staged_tail.last_text.items);
}

test "dropping held language candidate leaves screen untouched and commits nothing" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var tail_cap = StagedTailCapture{ .alloc = alloc };
    defer tail_cap.deinit();
    var hook_set = capture.hooks();

    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = .{
            .ctx = &tail_cap,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .turn_id = 1,
        .alloc = alloc,
        .response_language_expected = .latin,
        .response_language_hold_until_completion = true,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "alpha beta");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.calls);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.last_events);

    stream_ctx.drop_staged_response_language_candidate();
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.calls);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.last_events);
}

test "response_language_hold_until_completion withholds all chunks until accept" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var tail_cap = StagedTailCapture{ .alloc = alloc };
    defer tail_cap.deinit();
    var hook_set = capture.hooks();

    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = .{
            .ctx = &tail_cap,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .turn_id = 1,
        .alloc = alloc,
        .response_language_expected = .latin,
        .response_language_hold_until_completion = true,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "alpha beta\ngamma ");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.calls);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.last_text.items.len);
}

test "English-gated first chunk accepted immediately emits one tail for the whole chunk" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var tail_cap = StagedTailCapture{ .alloc = alloc };
    defer tail_cap.deinit();
    var hook_set = capture.hooks();

    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = .{
            .ctx = &tail_cap,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .turn_id = 1,
        .alloc = alloc,
        .response_language_expected = .latin,
    };
    defer stream_ctx.deinit();

    // Each chunk ends with a blank: an open line's last word waits for one.
    try streamAssistantChunk(
        &stream_ctx,
        "one two three four five six seven eight nine ten eleven twelve ",
    );
    try std.testing.expect(stream_ctx.response_language_accepted);
    try std.testing.expectEqual(@as(usize, 1), tail_cap.calls);
    try std.testing.expectEqualStrings(
        "one two three four five six seven eight nine ten eleven twelve",
        tail_cap.last_text.items,
    );
}

test "held language gate accumulates past 4 KiB without drawing and accept publishes the full reply" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var tail_cap = StagedTailCapture{ .alloc = alloc };
    defer tail_cap.deinit();
    var hook_set = capture.hooks();

    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = .{
            .ctx = &tail_cap,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .turn_id = 1,
        .alloc = alloc,
        .response_language_expected = .latin,
        .response_language_hold_until_completion = true,
    };
    defer stream_ctx.deinit();

    var all_input: std.ArrayList(u8) = .empty;
    defer all_input.deinit(alloc);
    var line_buf: [50]u8 = undefined;

    for (1..86) |number| {
        const line = std.mem.print(&line_buf, "l{d:0>3} word word word word word word word word end!\n", .{number}) catch unreachable;
        try std.testing.expectEqual(@as(usize, 50), line.len);
        try streamAssistantChunk(&stream_ctx, line);
        try all_input.appendSlice(alloc, line);
        try std.testing.expectEqual(@as(usize, 0), tail_cap.calls);
    }
    try std.testing.expect(all_input.items.len > 4096);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.last_text.items.len);

    const extra_tail = "tail1 tail2 tail3 tail4 tail5 ";
    try streamAssistantChunk(&stream_ctx, extra_tail);
    try all_input.appendSlice(alloc, extra_tail);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.calls);
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    try stream_ctx.accept_staged_response_language();
    try std.testing.expectEqual(@as(usize, 1), tail_cap.calls);
    try flushAssistantStream(&stream_ctx);

    var baseline_cap = StreamCapture{};
    defer baseline_cap.deinit(alloc);
    var baseline_tail = StagedTailCapture{ .alloc = alloc };
    defer baseline_tail.deinit();
    var baseline_hooks = baseline_cap.hooks();
    var baseline_ctx = StreamChunkContext{
        .hooks = &baseline_hooks,
        .semantic_presentation = .{
            .ctx = &baseline_tail,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .turn_id = 1,
        .alloc = alloc,
    };
    defer baseline_ctx.deinit();
    try streamAssistantChunk(&baseline_ctx, all_input.items);
    try flushAssistantStream(&baseline_ctx);

    var staged_joined: std.ArrayList(u8) = .empty;
    defer staged_joined.deinit(alloc);
    for (capture.text_spans.items) |span| try staged_joined.appendSlice(alloc, span);

    var baseline_joined: std.ArrayList(u8) = .empty;
    defer baseline_joined.deinit(alloc);
    for (baseline_cap.text_spans.items) |span| try baseline_joined.appendSlice(alloc, span);

    try std.testing.expectEqualStrings(baseline_joined.items, staged_joined.items);
    try std.testing.expect(std.mem.find(u8, staged_joined.items, "l001 ") != null);
    try std.testing.expect(std.mem.find(u8, staged_joined.items, "l085 ") != null);
}

test "a sink that shows tails gets one tail per chunk, however many words it holds" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var tail_cap = StagedTailCapture{ .alloc = alloc };
    defer tail_cap.deinit();
    var hook_set = capture.hooks();

    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = .{
            .ctx = &tail_cap,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    // Each chunk ends with a blank: an open line's last word waits for one.
    try streamAssistantChunk(&stream_ctx, "one two three four ");
    try std.testing.expectEqual(@as(usize, 1), tail_cap.calls);
    try std.testing.expectEqualStrings("one two three four", tail_cap.last_text.items);
}

test "held language gate does not advance link_id_counter before accept" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var tail_cap = StagedTailCapture{ .alloc = alloc };
    defer tail_cap.deinit();
    var hook_set = capture.hooks();
    var link_ids: u32 = 1;

    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = .{
            .ctx = &tail_cap,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .markdown = .{ .link_ids = &link_ids },
        .turn_id = 1,
        .alloc = alloc,
        .response_language_expected = .latin,
        .response_language_hold_until_completion = true,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "Open `http://localhost:3210/test.`\n");
    try std.testing.expectEqual(@as(u32, 1), link_ids);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.calls);

    try stream_ctx.accept_staged_response_language();
    try flushAssistantStream(&stream_ctx);
    try std.testing.expectEqual(@as(u32, 2), link_ids);

    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    for (capture.text_spans.items) |span| try committed.appendSlice(alloc, span);
    try std.testing.expect(std.mem.find(u8, committed.items, "id=fx-1;") != null);
    try std.testing.expect(std.mem.find(u8, committed.items, "id=fx-2;") == null);
}

test "sendAssistantTail skips duplicate non-empty provisional tail by value" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var tail_cap = StagedTailCapture{ .alloc = alloc };
    defer tail_cap.deinit();
    var hook_set = capture.hooks();

    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = .{
            .ctx = &tail_cap,
            .table = StagedTailCapture.nopTable,
            .code_block = StagedTailCapture.nopCodeBlock,
            .thematic_rule = StagedTailCapture.nopRule,
            .assistant_tail = StagedTailCapture.push,
        },
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    // A closed bold and a blank make the open line's words whole, so it shows.
    try streamAssistantChunk(&stream_ctx, "**hello** ");
    try std.testing.expectEqual(@as(usize, 1), tail_cap.calls);
    try std.testing.expect(stream_ctx.sent_tail.items.len > 0);

    try sendAssistantTail(&stream_ctx);
    try std.testing.expectEqual(@as(usize, 1), tail_cap.calls);

    try streamAssistantChunk(&stream_ctx, "world ");
    try std.testing.expectEqual(@as(usize, 2), tail_cap.calls);
}

test "a recovery attempt and a dropped language candidate clear the break that waits after a tool with no row" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    const hooks = capture.hooks();
    for ([_]bool{ true, false }) |recovery| {
        errdefer std.debug.print("failed case: {s}\n", .{if (recovery) "recovery attempt" else "dropped language candidate"});
        var stream_ctx = StreamChunkContext{ .hooks = &hooks, .turn_id = 1, .alloc = alloc };
        defer stream_ctx.deinit();
        if (!recovery) {
            stream_ctx.response_language_expected = .latin;
            stream_ctx.response_language_hold_until_completion = true;
            try streamAssistantChunk(&stream_ctx, "alpha");
        }
        stream_ctx.answer_after_tool_pending = true;
        stream_ctx.paragraph_break_pending = true;

        if (recovery) try stream_ctx.beginRecoveryAttempt() else stream_ctx.drop_staged_response_language_candidate();

        try std.testing.expect(!stream_ctx.answer_after_tool_pending);
        try std.testing.expect(!stream_ctx.paragraph_break_pending);
    }
}

test "recordTextOutput counts a CRLF as one line break, also when it comes in pieces" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    const hooks = capture.hooks();
    const Case = struct { name: []const u8, chunks: []const []const u8, count: u8, ended: bool };
    const cases = [_]Case{
        .{ .name = "a CRLF blank line", .chunks = &.{"text\r\n\r\n"}, .count = 2, .ended = true },
        .{ .name = "two CRLF chunks", .chunks = &.{ "text", "\r\n", "\r\n" }, .count = 2, .ended = true },
        .{ .name = "a line break, then a lone CR", .chunks = &.{ "text\n", "\r" }, .count = 1, .ended = true },
        .{ .name = "a CR, then a line break", .chunks = &.{ "text\r", "\n" }, .count = 1, .ended = true },
        .{ .name = "text after line breaks", .chunks = &.{ "text\r\n", "more" }, .count = 0, .ended = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var stream_ctx = StreamChunkContext{ .hooks = &hooks, .turn_id = 1, .alloc = alloc };
        defer stream_ctx.deinit();
        for (case.chunks) |chunk| stream_ctx.recordTextOutput(chunk);
        try std.testing.expectEqual(case.count, stream_ctx.trailing_newline_count);
        try std.testing.expectEqual(case.ended, stream_ctx.last_byte_was_newline);
    }
}

test "restart notice: whitespace-only trailing line keeps one blank row on raw and restored paths" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        name: []const u8,
        chunks: []const []const u8,
        expected_notice: []const u8,
    }{
        .{
            .name = "whitespace-only line with newline",
            .chunks = &.{"P040 line text\n   \n"},
            .expected_notice = "↻ Restarted the answer\n\n",
        },
        .{
            .name = "split whitespace-only line with newline",
            .chunks = &.{ "P040 line text\n", "   ", "\n" },
            .expected_notice = "↻ Restarted the answer\n\n",
        },
        .{
            .name = "trailing space after newline without final newline",
            .chunks = &.{"P040 line text\n "},
            .expected_notice = "\n↻ Restarted the answer\n\n",
        },
        .{
            .name = "trailing space on non-blank line without newline",
            .chunks = &.{"P040 line text "},
            .expected_notice = "\n\n↻ Restarted the answer\n\n",
        },
        .{
            .name = "3 trailing newlines",
            .chunks = &.{"P040 line text\n\n\n"},
            .expected_notice = "↻ Restarted the answer\n\n",
        },
    };

    for (cases) |case| {
        // Source-only path (piped `fx ask` text output).
        {
            errdefer std.debug.print("failed raw N2 case: {s}\n", .{case.name});
            var capture = StreamCapture{};
            defer capture.deinit(alloc);
            var hook_set = capture.hooks();
            hook_set.render_assistant_text = false;
            var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
            defer stream_ctx.deinit();

            for (case.chunks) |chunk| try streamAssistantChunk(&stream_ctx, chunk);
            try stream_ctx.beginRecoveryAttempt();
            try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
            try std.testing.expectEqualStrings(case.expected_notice, capture.text_spans.items[0]);
        }

        // Restored checkpoint path.
        {
            errdefer std.debug.print("failed restored N2 case: {s}\n", .{case.name});
            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(alloc);
            for (case.chunks) |chunk| try joined.appendSlice(alloc, chunk);

            var capture = StreamCapture{};
            defer capture.deinit(alloc);
            var hook_set = capture.hooks();
            var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
            defer stream_ctx.deinit();

            try stream_ctx.restoreRecoverySource(joined.items, true);
            try stream_ctx.beginRecoveryAttempt();
            try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
            try std.testing.expectEqualStrings(case.expected_notice, capture.text_spans.items[0]);
        }
    }
}

test "eventsEqual distinguishes open and closed code block lines" {
    for ([_][]const u8{ "a\n", "\n" }) |code| {
        const open: assistant_presentation.Event = .{ .code_block = .{
            .language = @constCast("python"),
            .code = @constCast(code),
            .last_line_has_lf = false,
        } };
        const closed: assistant_presentation.Event = .{ .code_block = .{
            .language = @constCast("python"),
            .code = @constCast(code),
            .last_line_has_lf = true,
        } };
        try std.testing.expect(!eventsEqual(open, closed));
        try std.testing.expect(eventsEqual(closed, closed));
    }
}

test "streaming a code block publishes held block progress, keeps tail clear, and discards undrawn block on recovery restart" {
    const alloc = std.testing.allocator;
    // 1. Normal code block stream: held progress advances then clears on close.
    {
        var capture = StreamCapture{};
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        var stream_ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = capture.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer stream_ctx.deinit();

        try streamAssistantChunk(&stream_ctx, "Intro.\n```zig\n");
        try std.testing.expectEqual(@as(usize, 0), capture.code_blocks.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, .{ .kind = .code, .lines = 0 }), stream_ctx.published_held_block);

        try streamAssistantChunk(&stream_ctx, "const x = 1;\nconst y = 2;\n");
        try std.testing.expectEqual(@as(usize, 0), capture.code_blocks.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, .{ .kind = .code, .lines = 2 }), stream_ctx.published_held_block);

        try streamAssistantChunk(&stream_ctx, "```\n");
        try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, null), stream_ctx.published_held_block);
    }

    // 2. Recovery restart mid-code-block discards the undrawn held block without emitting it.
    {
        var capture = StreamCapture{};
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        var stream_ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = capture.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer stream_ctx.deinit();

        try streamAssistantChunk(&stream_ctx, "Intro.\n```zig\nconst abandoned = 1;\n");
        try std.testing.expectEqual(@as(usize, 0), capture.code_blocks.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, .{ .kind = .code, .lines = 1 }), stream_ctx.published_held_block);

        try stream_ctx.beginRecoveryAttempt();
        try std.testing.expectEqual(@as(usize, 0), capture.code_blocks.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, null), stream_ctx.published_held_block);

        try streamAssistantChunk(&stream_ctx, "```zig\nconst fresh = 2;\n```\n");
        try flushAssistantStream(&stream_ctx);
        try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
        try std.testing.expectEqualStrings("const fresh = 2;\n", capture.code_blocks.items[0].code);
    }

    // 3. Table immediately before a tool call: beforeToolRow flushes the held table and clears progress.
    {
        var capture = StreamCapture{};
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        var stream_ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = capture.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer stream_ctx.deinit();

        try streamAssistantChunk(&stream_ctx, "| k | v |\n|---|---|\n| a | 1 |\n");
        try std.testing.expectEqual(@as(usize, 0), capture.tables.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, .{ .kind = .table, .lines = 3 }), stream_ctx.published_held_block);

        beforeToolRow(&stream_ctx, true);
        try std.testing.expectEqual(@as(usize, 1), capture.tables.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, null), stream_ctx.published_held_block);
    }
}

test "streamToolStartIsInterruptible predicate matrix and monotone steering latch" {
    const alloc = std.testing.allocator;
    const tools = test_tools ++ .{test_builtin_tools.web_search};
    const registry = tool_dispatch.Registry{ .tools = &tools };

    const Case = struct { name: []const u8, pe: ?bool, expected: bool };
    const cases = [_]Case{
        .{ .name = "", .pe = true, .expected = false },
        .{ .name = "", .pe = null, .expected = false },
        .{ .name = "", .pe = false, .expected = false },
        .{ .name = "exa_search", .pe = true, .expected = true },
        .{ .name = "exa_search", .pe = null, .expected = true },
        .{ .name = "exa_search", .pe = false, .expected = false },
        .{ .name = "perplexity_search", .pe = true, .expected = true },
        .{ .name = "perplexity_search", .pe = null, .expected = true },
        .{ .name = "perplexity_search", .pe = false, .expected = false },
        .{ .name = "parallel_search", .pe = true, .expected = true },
        .{ .name = "parallel_search", .pe = null, .expected = true },
        .{ .name = "parallel_search", .pe = false, .expected = false },
        .{ .name = "web_search", .pe = true, .expected = true },
        .{ .name = "web_search", .pe = null, .expected = false },
        .{ .name = "web_search", .pe = false, .expected = false },
        .{ .name = "code_execution", .pe = true, .expected = false },
        .{ .name = "code_execution", .pe = null, .expected = false },
        .{ .name = "code_execution", .pe = false, .expected = false },
        .{ .name = "write_file", .pe = true, .expected = false },
        .{ .name = "write_file", .pe = null, .expected = false },
        .{ .name = "read_file", .pe = null, .expected = false },
        .{ .name = "shell", .pe = true, .expected = false },
        .{ .name = "unknown_tool", .pe = true, .expected = false },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.expected, streamToolStartIsInterruptible(registry, c.name, c.pe));
    }

    const Recorder = struct {
        inner: StreamCapture = .{},
        phases: std.ArrayList(types.TurnPhaseUpdate) = .empty,
        provisional_blocks: std.ArrayList(bool) = .empty,

        fn deinit(self: *@This(), a: Allocator) void {
            self.inner.deinit(a);
            self.phases.deinit(a);
            self.provisional_blocks.deinit(a);
        }

        fn pushEvent(raw: *anyopaque, event: WorkerEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .turn_phase_update) try self.phases.append(std.testing.allocator, event.turn_phase_update);
            worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        }

        fn pushLifecycle(raw: *anyopaque, event: types.ToolLifecycleEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .provisional) try self.provisional_blocks.append(std.testing.allocator, event.provisional.blocks_steering);
        }

        fn makeHooks(self: *@This(), reg: tool_dispatch.Registry) AgentRuntimeDeps {
            var h = self.inner.hooks();
            h.ctx = self;
            h.tool_registry = reg;
            h.push_event = pushEvent;
            h.push_tool_lifecycle = pushLifecycle;
            return h;
        }
    };

    // Mixed step: web_search(true) -> progress delta -> write_file -> recovery reset.
    {
        var rec: Recorder = .{};
        defer rec.deinit(alloc);
        var h = rec.makeHooks(registry);
        var ctx = StreamChunkContext{ .hooks = &h, .turn_id = 1, .step_id = 2, .alloc = alloc };
        defer ctx.deinit();

        onStreamToolStartWithProvenance(&ctx, "ws_1", "web_search", null, null, true);
        try std.testing.expect(!ctx.saw_blocking_tool_start);
        try std.testing.expect(!ctx.holds_tools_phase);
        try std.testing.expectEqual(@as(usize, 1), rec.phases.items.len);
        try std.testing.expectEqual(types.TurnPhase.running, rec.phases.items[0].phase);
        try std.testing.expect(!rec.phases.items[0].blocks_steering);
        try std.testing.expectEqualSlices(bool, &.{false}, rec.provisional_blocks.items);

        // Delta and argument progress keep non-blocking steering intact.
        onStreamToolInputChunk(&ctx, "{\"query\":\"zig\"}");
        onStreamToolInputProgress(&ctx, "ws_1", "{\"query\":\"zig\"}");
        try std.testing.expect(!ctx.saw_blocking_tool_start);
        try std.testing.expectEqual(@as(usize, 1), rec.phases.items.len);
        try std.testing.expectEqualSlices(bool, &.{ false, false }, rec.provisional_blocks.items);

        // Local tool in the same step re-emits (.running, true) and latches holds_tools_phase.
        onStreamToolStartWithProvenance(&ctx, "wf_1", "write_file", null, null, false);
        try std.testing.expect(ctx.saw_blocking_tool_start);
        try std.testing.expect(ctx.holds_tools_phase);
        try std.testing.expectEqual(@as(usize, 2), rec.phases.items.len);
        try std.testing.expect(rec.phases.items[1].blocks_steering);
        try std.testing.expect(rec.provisional_blocks.items[rec.provisional_blocks.items.len - 1]);

        // Recovery resets latch and dedup state.
        try ctx.beginRecoveryAttempt();
        try std.testing.expect(!ctx.saw_blocking_tool_start);
        try std.testing.expect(!ctx.published_blocks_steering);
        onStreamToolStartWithProvenance(&ctx, "ex_1", "exa_search", null, null, null);
        try std.testing.expectEqual(@as(usize, 3), rec.phases.items.len);
        try std.testing.expect(!rec.phases.items[2].blocks_steering);
    }

    // Empty name latches without flipping saw_tool_start.
    {
        var rec: Recorder = .{};
        defer rec.deinit(alloc);
        var h = rec.makeHooks(registry);
        var ctx = StreamChunkContext{ .hooks = &h, .turn_id = 1, .step_id = 1, .alloc = alloc };
        defer ctx.deinit();

        try std.testing.expect(noteStreamToolStartForSteering(&ctx, "", true));
        try std.testing.expect(ctx.saw_blocking_tool_start);
        try std.testing.expect(!ctx.saw_tool_start);
    }

    // Orphan tool-input delta without a prior start latches blocking.
    {
        var rec: Recorder = .{};
        defer rec.deinit(alloc);
        var h = rec.makeHooks(registry);
        var ctx = StreamChunkContext{ .hooks = &h, .turn_id = 1, .step_id = 1, .alloc = alloc };
        defer ctx.deinit();

        onStreamToolInputChunk(&ctx, "{\"partial\":");
        try std.testing.expect(ctx.saw_blocking_tool_start);
        try std.testing.expectEqual(@as(usize, 1), rec.phases.items.len);
        try std.testing.expect(rec.phases.items[0].blocks_steering);
    }
}

test "streaming repetition breaker: discardRepetitiveAttempt clears text and emits empty restart when accepted" {
    const alloc = std.testing.allocator;
    const Log = struct {
        restarts: usize = 0,
        starts: usize = 0,
        non_empty_restart: bool = false,
        fn pushText(raw: *anyopaque, emission: runtime_deps.TextEmission) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (emission) {
                .assistant_restarted => |t| {
                    self.restarts += 1;
                    if (t.len > 0) self.non_empty_restart = true;
                },
                .assistant_started => self.starts += 1,
                else => {},
            }
        }
        fn pushEvent(_: *anyopaque, _: WorkerEvent) !void {}
    };
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var log = Log{};
    hook_set.ctx = @ptrCast(&log);
    hook_set.push_text = Log.pushText;
    hook_set.push_event = Log.pushEvent;
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    // Empty discard emits no restart or start.
    try stream_ctx.discardRepetitiveAttempt();
    try std.testing.expectEqual(@as(usize, 0), log.restarts);
    try std.testing.expectEqual(@as(usize, 0), log.starts);

    // Accepted text + stale interrupted_source are both cleared; emits empty restart + start.
    try stream_ctx.interrupted_source.appendSlice(alloc, "STALE_PRIOR");
    try streamAssistantChunk(&stream_ctx, "REPEATING_DRAFT");
    const starts_before = log.starts;
    try stream_ctx.discardRepetitiveAttempt();
    try std.testing.expectEqualStrings("", stream_ctx.raw_text.items);
    try std.testing.expectEqualStrings("", stream_ctx.interrupted_source.items);
    try std.testing.expectEqual(@as(usize, 1), log.restarts);
    try std.testing.expect(!log.non_empty_restart);
    try std.testing.expectEqual(starts_before + 1, log.starts);

    // noteProviderToolStart gates unrepeatable tools (including empty name) but allows exa_search.
    noteProviderToolStart(&stream_ctx, "exa_search");
    try std.testing.expect(stream_ctx.saw_provider_tool_start);
    try std.testing.expect(!stream_ctx.saw_unrepeatable_provider_tool_start);
    noteProviderToolStart(&stream_ctx, "");
    try std.testing.expect(stream_ctx.saw_unrepeatable_provider_tool_start);
    try stream_ctx.discardRepetitiveAttempt();
    noteProviderToolStart(&stream_ctx, "code_execution");
    try std.testing.expect(stream_ctx.saw_unrepeatable_provider_tool_start);
}

const HeldBlockTestHarness = struct {
    inner: StreamCapture = .{},
    updates: std.ArrayList(types.HeldBlockUpdate) = .empty,
    kind: ?types.HeldBlockProgress.Kind = null,
    language: std.ArrayList(u8) = .empty,
    committed: std.ArrayList(u8) = .empty,
    open_line: std.ArrayList(u8) = .empty,

    fn deinit(self: *@This(), alloc: Allocator) void {
        self.inner.deinit(alloc);
        for (self.updates.items) |u| worker_runtime.freeHeldBlockUpdate(alloc, u);
        self.updates.deinit(alloc);
        self.language.deinit(alloc);
        self.committed.deinit(alloc);
        self.open_line.deinit(alloc);
    }

    fn clearMirror(self: *@This()) void {
        self.kind = null;
        self.language.clearRetainingCapacity();
        self.committed.clearRetainingCapacity();
        self.open_line.clearRetainingCapacity();
    }

    fn apply(self: *@This(), alloc: Allocator, update: types.HeldBlockUpdate) !void {
        const progress = update.progress orelse {
            self.clearMirror();
            return;
        };
        if (update.reset or self.kind != progress.kind) {
            self.clearMirror();
            self.kind = progress.kind;
            if (update.language.len > 0) try self.language.appendSlice(alloc, update.language);
        }
        if (update.committed_delta.len > 0) try self.committed.appendSlice(alloc, update.committed_delta);
        self.open_line.clearRetainingCapacity();
        if (update.open_line.len > 0) try self.open_line.appendSlice(alloc, update.open_line);
    }

    fn pushEvent(raw: *anyopaque, event: WorkerEvent) !void {
        defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (event == .turn_held_block_update) {
            const duped = try worker_runtime.dupeHeldBlockUpdate(std.testing.allocator, event.turn_held_block_update.*);
            errdefer worker_runtime.freeHeldBlockUpdate(std.testing.allocator, duped);
            try self.updates.append(std.testing.allocator, duped);
            try self.apply(std.testing.allocator, duped);
        }
    }

    fn pushText(raw: *anyopaque, emission: runtime_deps.TextEmission) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try StreamCapture.captureText(&self.inner, emission);
    }

    fn pushLifecycle(raw: *anyopaque, event: types.ToolLifecycleEvent) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try StreamCapture.captureToolLifecycle(&self.inner, event);
    }

    fn hooks(self: *@This()) AgentRuntimeDeps {
        var h = self.inner.hooks();
        h.ctx = self;
        h.push_event = pushEvent;
        h.push_text = pushText;
        h.push_tool_lifecycle = pushLifecycle;
        return h;
    }

    fn expectMatchesRaw(self: *const @This(), alloc: Allocator, stream_ctx: *const StreamChunkContext) !void {
        var raw = try stream_ctx.markdown.heldBlockRaw(alloc);
        defer if (raw) |*r| r.deinit(alloc);
        if (raw) |r| {
            try std.testing.expectEqual(@as(?types.HeldBlockProgress.Kind, r.kind), self.kind);
            try std.testing.expectEqualStrings(r.language, self.language.items);
            try std.testing.expectEqualStrings(r.committed, self.committed.items);
            try std.testing.expectEqualStrings(r.open_line, self.open_line.items);
        } else {
            try std.testing.expectEqual(@as(?types.HeldBlockProgress.Kind, null), self.kind);
            try std.testing.expectEqualStrings("", self.language.items);
            try std.testing.expectEqualStrings("", self.committed.items);
            try std.testing.expectEqualStrings("", self.open_line.items);
        }
    }

    fn countNullUpdates(self: *const @This()) usize {
        var n: usize = 0;
        for (self.updates.items) |u| {
            if (u.progress == null) n += 1;
        }
        return n;
    }
};

test "held block progress resets when a block closes and another opens in the same chunk" {
    const alloc = std.testing.allocator;

    // 1. Longer second fenced code block in the same chunk that closes the first.
    {
        var h = HeldBlockTestHarness{};
        defer h.deinit(alloc);
        var hook_set = h.hooks();
        var ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = h.inner.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer ctx.deinit();

        try streamAssistantChunk(&ctx, "Intro.\n\n```python\nFIRST_AAA\n");
        try h.expectMatchesRaw(alloc, &ctx);
        try std.testing.expectEqual(@as(usize, 1), h.updates.items.len);

        try streamAssistantChunk(&ctx, "```\n\nMiddle.\n\n```rust\nSECOND_1111_2222_3333\nSECOND_LINE_TWO\n");
        try std.testing.expectEqual(@as(usize, 1), h.inner.code_blocks.items.len);
        try std.testing.expectEqual(@as(usize, 3), h.updates.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, null), h.updates.items[1].progress);
        try std.testing.expect(h.updates.items[2].reset);
        try std.testing.expectEqualStrings("rust", h.language.items);
        try std.testing.expectEqualStrings("SECOND_1111_2222_3333\nSECOND_LINE_TWO\n", h.committed.items);
        try h.expectMatchesRaw(alloc, &ctx);
    }

    // 2. Equal-length, equal-line-count second code block.
    {
        var h = HeldBlockTestHarness{};
        defer h.deinit(alloc);
        var hook_set = h.hooks();
        var ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = h.inner.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer ctx.deinit();

        try streamAssistantChunk(&ctx, "Start.\n\n```python\nALPHA1234\n");
        try streamAssistantChunk(&ctx, "```\n\nMid.\n\n```go\nOMEGA9876\n");
        try std.testing.expectEqual(@as(usize, 1), h.inner.code_blocks.items.len);
        try std.testing.expectEqualStrings("go", h.language.items);
        try std.testing.expectEqualStrings("OMEGA9876\n", h.committed.items);
        try h.expectMatchesRaw(alloc, &ctx);
    }

    // 3. Shorter second code block still emits a null clear before the new block.
    {
        var h = HeldBlockTestHarness{};
        defer h.deinit(alloc);
        var hook_set = h.hooks();
        var ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = h.inner.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer ctx.deinit();

        try streamAssistantChunk(&ctx, "```python\nLONG_FIRST_LINE_123456\nSECOND\n");
        try streamAssistantChunk(&ctx, "```\n\n```sh\nok\n");
        try std.testing.expectEqual(@as(usize, 3), h.updates.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, null), h.updates.items[1].progress);
        try std.testing.expect(h.updates.items[2].reset);
        try std.testing.expectEqualStrings("sh", h.language.items);
        try std.testing.expectEqualStrings("ok\n", h.committed.items);
        try h.expectMatchesRaw(alloc, &ctx);
    }

    // 4. Longer second table in the same chunk that closes the first.
    {
        var h = HeldBlockTestHarness{};
        defer h.deinit(alloc);
        var hook_set = h.hooks();
        var ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = h.inner.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer ctx.deinit();

        try streamAssistantChunk(&ctx, "Before.\n\n| K | V |\n|---|---|\n| a | 1 |\n");
        try h.expectMatchesRaw(alloc, &ctx);

        try streamAssistantChunk(&ctx, "\nBetween.\n\n| NameCol | ValueCol |\n|---------|----------|\n| zebra | 999 |\n| yak | 888 |\n");
        try std.testing.expectEqual(@as(usize, 1), h.inner.tables.items.len);
        try std.testing.expectEqual(@as(usize, 3), h.updates.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, null), h.updates.items[1].progress);
        try std.testing.expect(h.updates.items[2].reset);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress.Kind, .table), h.kind);
        try std.testing.expect(std.mem.indexOf(u8, h.committed.items, "NameCol") != null);
        try std.testing.expect(std.mem.indexOf(u8, h.committed.items, "| K |") == null);
        try h.expectMatchesRaw(alloc, &ctx);
    }

    // 5. code -> complete table -> code inside a single chunk.
    {
        var h = HeldBlockTestHarness{};
        defer h.deinit(alloc);
        var hook_set = h.hooks();
        var ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = h.inner.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer ctx.deinit();

        try streamAssistantChunk(&ctx, "```python\nFIRST_AAA\n");
        try streamAssistantChunk(&ctx, "```\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n```zig\nconst answer = 42;\n");
        try std.testing.expectEqual(@as(usize, 1), h.inner.code_blocks.items.len);
        try std.testing.expectEqual(@as(usize, 1), h.inner.tables.items.len);
        try std.testing.expectEqual(@as(usize, 1), h.countNullUpdates());
        try std.testing.expectEqualStrings("zig", h.language.items);
        try std.testing.expectEqualStrings("const answer = 42;\n", h.committed.items);
        try h.expectMatchesRaw(alloc, &ctx);
    }

    // 6. Empty fence opened right after closing a non-empty block.
    {
        var h = HeldBlockTestHarness{};
        defer h.deinit(alloc);
        var hook_set = h.hooks();
        var ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = h.inner.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer ctx.deinit();

        try streamAssistantChunk(&ctx, "```python\nFIRST_AAA\n");
        try streamAssistantChunk(&ctx, "```\n\n```rust\n");
        try std.testing.expectEqual(@as(usize, 1), h.inner.code_blocks.items.len);
        try std.testing.expectEqualStrings("rust", h.language.items);
        try std.testing.expectEqualStrings("", h.committed.items);
        try std.testing.expectEqualStrings("", h.open_line.items);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, .{ .kind = .code, .lines = 0 }), ctx.published_held_block);
        try h.expectMatchesRaw(alloc, &ctx);
    }

    // 7. Close-only chunk emits exactly one null update (no duplicate at chunk end or flush).
    {
        var h = HeldBlockTestHarness{};
        defer h.deinit(alloc);
        var hook_set = h.hooks();
        var ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = h.inner.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer ctx.deinit();

        try streamAssistantChunk(&ctx, "```python\nFIRST_AAA\n");
        try streamAssistantChunk(&ctx, "```\nAfter.\n");
        try flushAssistantStream(&ctx);
        try std.testing.expectEqual(@as(usize, 1), h.countNullUpdates());
        try std.testing.expectEqual(@as(?types.HeldBlockProgress.Kind, null), h.kind);
        try h.expectMatchesRaw(alloc, &ctx);
    }

    // 8. Code block and table opened and closed within the same chunk emit no held-block updates.
    {
        var h = HeldBlockTestHarness{};
        defer h.deinit(alloc);
        var hook_set = h.hooks();
        var ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = h.inner.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer ctx.deinit();

        try streamAssistantChunk(&ctx, "```python\nONE\n```\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\nDone.\n");
        try flushAssistantStream(&ctx);
        try std.testing.expectEqual(@as(usize, 1), h.inner.code_blocks.items.len);
        try std.testing.expectEqual(@as(usize, 1), h.inner.tables.items.len);
        try std.testing.expectEqual(@as(usize, 0), h.updates.items.len);
        try h.expectMatchesRaw(alloc, &ctx);
    }
}

test "held block updates fuzz: arbitrary chunk splits match heldBlockRaw across 64 seeds" {
    const alloc = std.testing.allocator;
    const langs = [_][]const u8{ "", "python", "rust", "go", "zig", "sh", "ts" };
    const code_lines = [_][]const u8{
        "ALPHA1234",
        "OMEGA9876",
        "BETA56789",
        "x = 1",
        "const value = compute(a, b, c);",
        "fmt.Println(\"ok\")",
        "SHORT",
    };
    const cell_vals = [_][]const u8{ "a", "1", "zebra", "999", "yak", "888", "K", "V", "alpha", "omega" };

    var seed: u64 = 0;
    while (seed < 64) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(0x5eed_0000_0000_0001 +% seed);
        const rng = prng.random();

        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(alloc);
        const segments = rng.intRangeAtMost(usize, 6, 18);
        var seg: usize = 0;
        while (seg < segments) : (seg += 1) {
            switch (rng.uintLessThan(u8, 6)) {
                0 => {
                    try doc.appendSlice(alloc, "Prose line.\n");
                    if (rng.boolean()) try doc.appendSlice(alloc, "\n");
                },
                1, 2 => {
                    const fence = if (rng.boolean()) "```" else "~~~";
                    const lang = langs[rng.uintLessThan(usize, langs.len)];
                    try doc.appendSlice(alloc, fence);
                    try doc.appendSlice(alloc, lang);
                    try doc.append(alloc, '\n');
                    const lines = rng.intRangeAtMost(usize, 0, 5);
                    for (0..lines) |_| {
                        try doc.appendSlice(alloc, code_lines[rng.uintLessThan(usize, code_lines.len)]);
                        try doc.append(alloc, '\n');
                    }
                    const leave_open = (seg + 1 == segments) and rng.boolean();
                    if (!leave_open) {
                        try doc.appendSlice(alloc, fence);
                        try doc.append(alloc, '\n');
                        if (rng.boolean()) try doc.append(alloc, '\n');
                    } else if (rng.boolean()) {
                        try doc.appendSlice(alloc, code_lines[rng.uintLessThan(usize, code_lines.len)]);
                    }
                },
                3 => {
                    const rows = rng.intRangeAtMost(usize, 1, 4);
                    try doc.appendSlice(alloc, "| ");
                    try doc.appendSlice(alloc, cell_vals[rng.uintLessThan(usize, cell_vals.len)]);
                    try doc.appendSlice(alloc, " | ");
                    try doc.appendSlice(alloc, cell_vals[rng.uintLessThan(usize, cell_vals.len)]);
                    try doc.appendSlice(alloc, " |\n|---|---|\n");
                    for (0..rows) |_| {
                        try doc.appendSlice(alloc, "| ");
                        try doc.appendSlice(alloc, cell_vals[rng.uintLessThan(usize, cell_vals.len)]);
                        try doc.appendSlice(alloc, " | ");
                        try doc.appendSlice(alloc, cell_vals[rng.uintLessThan(usize, cell_vals.len)]);
                        try doc.appendSlice(alloc, " |\n");
                    }
                    const leave_open = (seg + 1 == segments) and rng.boolean();
                    if (!leave_open) try doc.append(alloc, '\n');
                },
                4 => {
                    try doc.appendSlice(alloc, "    indented_a();\n");
                    if (rng.boolean()) try doc.appendSlice(alloc, "    indented_b();\n");
                    try doc.appendSlice(alloc, "\nAfter indent.\n\n");
                },
                else => {
                    try doc.appendSlice(alloc, "| lonely | header |\nNot a table.\n---\n\n");
                },
            }
        }

        var h = HeldBlockTestHarness{};
        defer h.deinit(alloc);
        var hook_set = h.hooks();
        var ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = h.inner.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer ctx.deinit();

        var offset: usize = 0;
        var step: usize = 0;
        while (offset < doc.items.len) : (step += 1) {
            const max_len: usize = switch (rng.uintLessThan(u8, 4)) {
                0 => 3,
                1 => 16,
                2 => 64,
                else => 192,
            };
            const remaining = doc.items.len - offset;
            const take = @min(remaining, rng.intRangeAtMost(usize, 1, max_len));
            const chunk = doc.items[offset .. offset + take];
            offset += take;
            try streamAssistantChunk(&ctx, chunk);

            var raw = try ctx.markdown.heldBlockRaw(alloc);
            defer if (raw) |*r| r.deinit(alloc);
            const matches = if (raw) |r|
                h.kind == r.kind and
                    std.mem.eql(u8, h.language.items, r.language) and
                    std.mem.eql(u8, h.committed.items, r.committed) and
                    std.mem.eql(u8, h.open_line.items, r.open_line)
            else
                h.kind == null and h.language.items.len == 0 and h.committed.items.len == 0 and h.open_line.items.len == 0;
            if (!matches) {
                std.debug.print(
                    "held-block fuzz mismatch seed={d} step={d} offset={d}/{d} mirror_kind={any} mirror_lang={s} mirror_committed={s} mirror_open={s}\n",
                    .{ seed, step, offset, doc.items.len, h.kind, h.language.items, h.committed.items, h.open_line.items },
                );
                return error.TestUnexpectedResult;
            }
        }

        try flushAssistantStream(&ctx);
        try h.expectMatchesRaw(alloc, &ctx);

        var prev_was_null = false;
        for (h.updates.items) |u| {
            const is_null = u.progress == null;
            if (is_null and prev_was_null) {
                std.debug.print("held-block fuzz duplicate null seed={d}\n", .{seed});
                return error.TestUnexpectedResult;
            }
            prev_was_null = is_null;
        }
    }
}
