const std = @import("std");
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
const test_builtin_tools = if (@import("builtin").is_test)
    @import("../../../builtins/tools.zig")
else
    struct {};

const runtime_deps = @import("deps.zig");
const runtime_telemetry = @import("telemetry.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const runtime_tool_presentation = @import("tool_presentation.zig");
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
const DiffEntryPayload = runtime_tool_contracts.DiffEntryPayload;
const SecondaryPublicationReport = runtime_tool_contracts.SecondaryPublicationReport;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;
const TablePayload = assistant_presentation.TablePayload;
const CodeBlockPayload = assistant_presentation.CodeBlockPayload;
const staged_tail_preview_cap_bytes: usize = 4096;
const staged_tail_preview_stride_chunks: usize = 16;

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
    /// Takes ownership of `events` only when it returns successfully. `alloc`
    /// is the allocator that made them. Null when the sink shows no tail, so
    /// the stream builds no preview for it.
    assistant_tail: ?*const fn (ctx: *anyopaque, alloc: Allocator, events: []assistant_presentation.Event) anyerror!void,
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

    fn hash(id: []const u8) u64 {
        return std.hash.Wyhash.hash(0, id);
    }

    pub fn record(self: *StreamedToolStarts, id: []const u8, name: []const u8) void {
        const id_hash = hash(id);
        for (self.starts[0..self.kept]) |start| {
            if (start.id_hash == id_hash) return;
        }
        if (self.kept == capacity) return;
        const kept_name = text_utils.utf8PrefixByBytes(name, max_name_bytes);
        var start: Start = .{ .id_hash = id_hash, .name_len = @intCast(kept_name.len), .name = undefined };
        @memcpy(start.name[0..kept_name.len], kept_name);
        self.starts[self.kept] = start;
        self.kept += 1;
    }

    pub fn clear(self: *StreamedToolStarts) void {
        self.kept = 0;
    }

    pub const Unfinished = struct {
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
    starts.record("read_a", "read_file");
    starts.record("cut_1", "edit_file");
    starts.record("cut_1", "edit_file");
    starts.record("cut_2", "write_file");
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
    saw_visible_text_after_tool_start: bool = false,
    last_byte_was_newline: bool = false,
    trailing_newline_count: u8 = 0,
    first_model_output_at_ms: ?i64 = null,
    markdown: assistant_presentation.MarkdownProcessor = .{},
    raw_text: std.ArrayList(u8) = .empty,
    /// Every streamed byte counts as progress for the stall detector: text,
    /// reasoning, and tool-input chunks alike. A turn composing one large
    /// tool call must not read as zero progress.
    streamed_output_bytes: usize = 0,
    interrupted_source: std.ArrayList(u8) = .empty,
    response_started: bool = false,
    published_phase: ?types.TurnPhase = null,
    initial_line_prefix: std.ArrayList(u8) = .empty,
    provisional_statuses: runtime_tool_presentation.ProvisionalToolStatuses = .{},
    response_language_expected: ?response_language.Script = null,
    response_language_accepted: bool = false,
    response_language_hold_until_completion: bool = false,
    response_language_next_probe_bytes: usize = 5,
    staged_markdown: assistant_presentation.MarkdownProcessor = .{},
    staged_link_id: u32 = 1,
    staged_out: std.ArrayList(u8) = .empty,
    staged_saw_visible_text: bool = false,
    staged_initial_line_prefix: std.ArrayList(u8) = .empty,
    staged_shown_bytes: usize = 0,
    staged_chunks_since_preview: usize = 0,
    staged_preview_cap_traced: bool = false,
    /// The tail last sent to the sink, to skip a send when nothing changed.
    sent_tail: std.ArrayList(assistant_presentation.Event) = .empty,
    /// Set when committed text or a block went out after the last tail. The
    /// consumer clears its tail on a commit, so an open tail equal to
    /// `sent_tail` must be sent again.
    committed_since_tail: bool = false,
    /// Tail previews this stream has rendered. A test reads it to see that a sink with no tail builds none.
    tail_previews_built: usize = 0,

    fn markModelOutput(self: *StreamChunkContext) void {
        if (self.first_model_output_at_ms == null) self.first_model_output_at_ms = io_mod.milliTimestamp();
    }

    fn recordTextOutput(self: *StreamChunkContext, text: []const u8) void {
        if (text.len > 0) self.committed_since_tail = true;
        if (text.len > 0 and self.saw_tool_start) {
            self.saw_visible_text_after_tool_start = true;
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
    }

    pub fn deinit(self: *StreamChunkContext) void {
        self.markdown.deinit(self.alloc);
        self.raw_text.deinit(self.alloc);
        self.interrupted_source.deinit(self.alloc);
        self.initial_line_prefix.deinit(self.alloc);
        self.provisional_statuses.deinit(self.alloc);
        self.resetStagedPresentation();
        deinitEventList(self.alloc, &self.sent_tail);
    }

    fn resetStagedPresentation(self: *StreamChunkContext) void {
        self.staged_markdown.deinit(self.alloc);
        self.staged_markdown = .{};
        self.staged_link_id = self.markdown.link_ids.*;
        self.staged_out.deinit(self.alloc);
        self.staged_out = .empty;
        self.staged_initial_line_prefix.deinit(self.alloc);
        self.staged_initial_line_prefix = .empty;
        self.staged_saw_visible_text = false;
        self.staged_shown_bytes = 0;
        self.staged_chunks_since_preview = 0;
        self.staged_preview_cap_traced = false;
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

    pub fn beginRecoveryAttempt(self: *StreamChunkContext) !void {
        if (self.response_language_staging()) {
            self.drop_staged_response_language_candidate();
        }
        if (self.raw_text.items.len > 0) {
            try flushAssistantStream(self);
            try self.hooks.push_text(self.hooks.ctx, .{
                .assistant_restarted = "\n\n↻ Restarted the answer\n\n",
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
        self.initial_line_prefix.clearRetainingCapacity();
        self.resetStagedPresentation();
        self.saw_visible_text = false;
        self.response_started = false;
        self.last_byte_was_newline = false;
        self.trailing_newline_count = 0;
        self.response_language_accepted = false;
        self.response_language_next_probe_bytes = 5;
        self.saw_tool_start = false;
        self.answer_after_tool_pending = false;
        self.paragraph_break_pending = false;
        self.tool_starts.clear();
        self.saw_provider_tool_start = false;
        self.saw_unrepeatable_provider_tool_start = false;
        self.saw_visible_text_after_tool_start = false;
        self.first_model_output_at_ms = null;
        self.streamed_output_bytes = 0;
        self.published_phase = null;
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
        defer self.resetStagedPresentation();
        try publishAssistantChunkResolved(self, self.raw_text.items);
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
        self.initial_line_prefix.clearRetainingCapacity();
        self.saw_visible_text = false;
        self.answer_after_tool_pending = false;
        self.paragraph_break_pending = false;
        self.last_byte_was_newline = false;
        self.trailing_newline_count = 0;
        self.response_language_next_probe_bytes = 5;
        self.resetStagedPresentation();
        finishAssistantTail(self) catch |err| {
            debug_trace.logf(
                "agent",
                "staged assistant tail dropped kind=staged_tail size=1 reason=clear_failed err={s}",
                .{@errorName(err)},
            );
        };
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
            return;
        }
        try streamAssistantChunk(self, source);
        try flushAssistantStream(self);
    }
};

pub fn onStreamContentChunk(ctx: *anyopaque, chunk: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.markModelOutput();
    stream_ctx.streamed_output_bytes += chunk.len;
    // The tail names a block that it holds back, and the next tail it sends says Generating again.
    const writes_reply = if (stream_ctx.published_phase) |phase| phase.writesReply() else false;
    if (!writes_reply) publishTurnPhase(stream_ctx, .generating);
    if (stream_ctx.token_progress) |progress| {
        pushTokenProgressUpdate(stream_ctx, progress.consumeContent(chunk)) catch |err| {
            debug_trace.logf("agent", "token progress publication failed source=content err={s}", .{@errorName(err)});
        };
    }
    streamAssistantChunk(stream_ctx, chunk) catch {};
    if (stream_ctx.flush_assistant_stream_per_content_chunk) {
        flushAssistantStream(stream_ctx) catch {};
    }
}

pub fn onStreamReasoningChunk(ctx: *anyopaque, chunk: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.markModelOutput();
    stream_ctx.streamed_output_bytes += chunk.len;
    publishTurnPhase(stream_ctx, .thinking);
    if (stream_ctx.token_progress) |progress| {
        pushTokenProgressUpdate(stream_ctx, progress.consumeReasoning(chunk)) catch |err| {
            debug_trace.logf("agent", "token progress publication failed source=reasoning err={s}", .{@errorName(err)});
        };
    }
    if (stream_ctx.hooks.push_reasoning_delta) |push| {
        push(stream_ctx.hooks.ctx, chunk) catch |err| {
            debug_trace.logf("agent", "reasoning publication failed err={s}", .{@errorName(err)});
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

pub fn publishTurnPhase(stream_ctx: *StreamChunkContext, phase: types.TurnPhase) void {
    if (stream_ctx.published_phase == phase) return;
    stream_ctx.hooks.push_event(stream_ctx.hooks.ctx, .{ .turn_phase_update = .{
        .turn_id = stream_ctx.turn_id,
        .step_id = stream_ctx.step_id,
        .phase = phase,
    } }) catch |err| {
        debug_trace.logf("agent", "turn phase publication failed phase={s} err={s}", .{ @tagName(phase), @errorName(err) });
        return;
    };
    stream_ctx.published_phase = phase;
}

pub fn onStreamToolInputChunk(ctx: *anyopaque, chunk: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.streamed_output_bytes += chunk.len;
    publishTurnPhase(stream_ctx, .running);
    if (stream_ctx.token_progress) |progress| {
        pushTokenProgressUpdate(stream_ctx, progress.consumeToolInput(chunk)) catch |err| {
            debug_trace.logf("agent", "token progress publication failed source=tool_input err={s}", .{@errorName(err)});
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
        debug_trace.logf("ui_activity", "streamed tool row not named call_id={s} err={s}", .{ tool_id, @errorName(err) });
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
        debug_trace.logf("agent", "dropped the answer break after a tool start: {s}", .{@errorName(err)});
    };
}

pub fn onStreamToolStart(ctx: *anyopaque, tool_id: []const u8, tool_name: []const u8, label_value: ?[]const u8, arguments_json: ?[]const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    const first_tool_in_step = !stream_ctx.saw_tool_start;
    recordStreamToolStart(ctx, tool_id, tool_name);
    const preflight = runtime_tool_presentation.ProvisionalToolStatuses.preflight(stream_ctx.hooks.tool_registry, tool_name) orelse {
        if (stream_ctx.raw_text.items.len > 0) stream_ctx.answer_after_tool_pending = true;
        publishTurnPhase(stream_ctx, .running);
        return;
    };
    stream_ctx.markModelOutput();
    flushAssistantStream(stream_ctx) catch {};
    if (stream_ctx.saw_visible_text and !stream_ctx.last_byte_was_newline) {
        stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = "\n" }) catch {};
        stream_ctx.recordTextOutput("\n");
    }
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
    switch (preflight) {
        // Published last: the flush above can push the response's trailing
        // newline, and any text landing after the notice reopens the response
        // row.
        .ineligible => {},
        .eligible => |metadata| stream_ctx.provisional_statuses.publish(
            stream_ctx.hooks,
            stream_ctx.alloc,
            stream_ctx.turn_id,
            tool_id,
            tool_name,
            metadata.activity_kind,
            metadata.action_label,
            label_value,
            arguments_json,
        ) catch {},
    }
}

pub fn recordStreamToolStart(ctx: *anyopaque, tool_id: []const u8, tool_name: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.saw_tool_start = true;
    stream_ctx.tool_starts.record(tool_id, tool_name);
    if (runtime_tool_presentation.streamStartMayHaveExecutedAtProvider(
        stream_ctx.hooks.tool_registry,
        tool_name,
    )) {
        stream_ctx.saw_provider_tool_start = true;
        if (!runtime_tool_presentation.providerToolOnlyReads(stream_ctx.hooks.tool_registry, tool_name)) {
            stream_ctx.saw_unrepeatable_provider_tool_start = true;
        }
    }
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
        try pushStagedAssistantTail(stream_ctx, chunk);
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
            if (self.out.items.len > 0) {
                try self.stream_ctx.hooks.push_text(self.stream_ctx.hooks.ctx, .{ .assistant_rendered = self.out.items });
                self.stream_ctx.recordTextOutput(self.out.items);
                self.out.clearRetainingCapacity();
            }
            try sendAssistantTail(self.stream_ctx);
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

fn pushStagedAssistantTail(stream_ctx: *StreamChunkContext, chunk: []const u8) !void {
    if (comptime !assistant_presentation.builds_previews) return;
    if (!stream_ctx.hooks.render_assistant_text) return;
    const sink = stream_ctx.semantic_presentation orelse return;
    if (sink.assistant_tail == null) return;

    const alloc = stream_ctx.alloc;
    if (!stream_ctx.staged_saw_visible_text) {
        stream_ctx.staged_link_id = stream_ctx.markdown.link_ids.*;
    }
    stream_ctx.staged_markdown.link_ids = &stream_ctx.staged_link_id;
    var start: usize = 0;
    var clear_staged_initial_prefix = false;
    defer if (clear_staged_initial_prefix) stream_ctx.staged_initial_line_prefix.clearRetainingCapacity();
    if (!stream_ctx.staged_saw_visible_text) {
        while (start < chunk.len and isTrimmedAssistantPrefixByte(chunk[start])) : (start += 1) {
            switch (chunk[start]) {
                ' ', '\t' => try stream_ctx.staged_initial_line_prefix.append(alloc, chunk[start]),
                '\n' => stream_ctx.staged_initial_line_prefix.clearRetainingCapacity(),
                else => {},
            }
        }
        if (start == chunk.len) return;
        if (hasResponseLeadingIndentedCodePrefix(stream_ctx.staged_initial_line_prefix.items)) {
            try stream_ctx.staged_markdown.pushWithCompletions(
                alloc,
                stream_ctx.staged_initial_line_prefix.items,
                &stream_ctx.staged_out,
                .{},
            );
        }
        stream_ctx.staged_saw_visible_text = true;
        clear_staged_initial_prefix = true;
    }

    try stream_ctx.staged_markdown.pushWithCompletions(alloc, chunk[start..], &stream_ctx.staged_out, .{});
    // Past the cap, a preview goes out only every few chunks, so a long held
    // reply does not copy its whole text for each chunk.
    if (stream_ctx.staged_out.items.len >= staged_tail_preview_cap_bytes) {
        if (!stream_ctx.staged_preview_cap_traced) {
            stream_ctx.staged_preview_cap_traced = true;
            debug_trace.logf(
                "agent",
                "staged tail preview throttled staged_bytes={d} cap_bytes={d} stride_chunks={d}",
                .{ stream_ctx.staged_out.items.len, staged_tail_preview_cap_bytes, staged_tail_preview_stride_chunks },
            );
        }
        stream_ctx.staged_chunks_since_preview += 1;
        if (stream_ctx.staged_chunks_since_preview < staged_tail_preview_stride_chunks) return;
    }
    stream_ctx.staged_chunks_since_preview = 0;
    try deliverStagedTailSnapshot(sink, stream_ctx);
    stream_ctx.staged_shown_bytes = stream_ctx.raw_text.items.len;
}

fn deliverStagedTailSnapshot(
    sink: SemanticPresentationSink,
    stream_ctx: *StreamChunkContext,
) !void {
    const alloc = stream_ctx.alloc;
    var tail: std.ArrayList(assistant_presentation.Event) = .empty;
    defer deinitEventList(alloc, &tail);

    if (stream_ctx.staged_out.items.len > 0) {
        const text = try alloc.dupe(u8, stream_ctx.staged_out.items);
        errdefer alloc.free(text);
        try tail.append(alloc, .{ .text = text });
    }
    stream_ctx.tail_previews_built += 1;
    _ = try stream_ctx.staged_markdown.renderProvisional(alloc, &tail);
    holdOpenBlock(stream_ctx, &tail);
    if (tailAlreadyShown(stream_ctx, tail.items)) return;
    try deliverAssistantTail(sink, stream_ctx, try tail.toOwnedSlice(alloc));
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
        .thematic_rule, .attempt_start, .operational_text_shown => true,
        .code_block => |cb| std.mem.eql(u8, cb.language, b.code_block.language) and
            std.mem.eql(u8, cb.code, b.code_block.code),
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
    };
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
    try deliverAssistantTail(sink, stream_ctx, empty);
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
    stream_ctx.tail_previews_built += 1;
    _ = try stream_ctx.markdown.renderProvisional(alloc, &tail);
    holdOpenBlock(stream_ctx, &tail);
    if (tailAlreadyShown(stream_ctx, tail.items)) return;
    try deliverAssistantTail(sink, stream_ctx, try tail.toOwnedSlice(alloc));
}

/// A code block or a table shows only once the model has written all of it.
/// The tail ends before the first block it holds, and the turn's word names
/// that block until it commits. A tail never reaches the scrollback, so a
/// held block taller than the window would lose its top rows while it streams.
fn holdOpenBlock(stream_ctx: *StreamChunkContext, tail: *std.ArrayList(assistant_presentation.Event)) void {
    const held_phase = cutBeforeFirstBlock(stream_ctx.alloc, tail);
    if (held_phase) |phase| return publishTurnPhase(stream_ctx, phase);
    const published = stream_ctx.published_phase orelse return;
    if (published == .writing_code_block or published == .writing_table) publishTurnPhase(stream_ctx, .generating);
}

/// Removes the first code block or table in `tail` and every event after it,
/// and returns the phase that names the removed block.
fn cutBeforeFirstBlock(alloc: Allocator, tail: *std.ArrayList(assistant_presentation.Event)) ?types.TurnPhase {
    for (tail.items, 0..) |event, index| {
        const phase: types.TurnPhase = switch (event) {
            .code_block => .writing_code_block,
            .table => .writing_table,
            else => continue,
        };
        for (tail.items[index..]) |*held| held.deinit(alloc);
        tail.shrinkRetainingCapacity(index);
        return phase;
    }
    return null;
}

/// Hands `events` to the sink and keeps a copy to compare the next tail with.
/// A failed send keeps the last tail sent, and the sink never gets the events.
fn deliverAssistantTail(
    sink: SemanticPresentationSink,
    stream_ctx: *StreamChunkContext,
    events: []assistant_presentation.Event,
) !void {
    const alloc = stream_ctx.alloc;
    errdefer assistant_presentation.freeEventSlice(alloc, events);
    var sent: std.ArrayList(assistant_presentation.Event) = .empty;
    errdefer deinitEventList(alloc, &sent);
    try appendClonedEvents(alloc, &sent, events);
    try sink.assistant_tail.?(sink.ctx, alloc, events);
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

pub fn normalizeAssistantTextForDisplay(alloc: Allocator, raw_text: []const u8) Allocator.Error![]u8 {
    const base = sanitizeAssistantText(raw_text);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var saw_visible_text = false;
    var pending_stars: u8 = 0;

    for (base) |byte| {
        if (!saw_visible_text and isTrimmedAssistantPrefixByte(byte)) {
            continue;
        }
        saw_visible_text = true;

        if (byte == '*') {
            if (pending_stars < std.math.maxInt(u8)) {
                pending_stars += 1;
            }
            continue;
        }
        pending_stars = 0;

        if (byte == '`') continue;
        out.writer.writeByte(byte) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
    }

    // Trim inside the writer, so the one owned slice is the result: no slice
    // borrows the writer's buffer across toOwnedSlice, and no second
    // allocation can fail after the writer gave its buffer away.
    out.shrinkRetainingCapacity(std.mem.trimEnd(u8, out.written(), " \t\r\n").len);
    return out.toOwnedSlice();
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
    // an OSC 8 link, or a C1 control would reach the terminal (RULES.md R4.6).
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
            .push_diff_block = pushDiff,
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
    fn pushDiff(_: *anyopaque, _: DiffEntryPayload) !void {}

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
            .push_diff_block = noopPushDiff,
            .push_system_notice = noopSystemNotice,
            .push_command_output_complete = noopCommandOutputComplete,
            .push_http_error = noopHttpError,
            .format_tool_execution_error = noopFormatError,
        };
    }

    fn captureAssistantTail(_: *anyopaque, alloc: Allocator, events: []assistant_presentation.Event) !void {
        assistant_presentation.freeEventSlice(alloc, events);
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
    fn noopPushDiff(_: *anyopaque, _: DiffEntryPayload) !void {}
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

    // The provider's admission says Working; a start with no text says Thinking.
    publishTurnPhase(&stream_ctx, .working);
    onStreamReasoningStart(&stream_ctx);
    try std.testing.expect(stream_ctx.first_model_output_at_ms != null);
    onStreamReasoningStart(&stream_ctx);
    onStreamReasoningChunk(&stream_ctx, "reasoning");
    onStreamContentChunk(&stream_ctx, "answer\n");

    try std.testing.expectEqualSlices(types.TurnPhase, &.{ .working, .thinking, .generating }, capture.phase_updates.items);
    try std.testing.expectEqual(@as(usize, 1), Thoughts.count);
    try std.testing.expectEqual(@as(usize, "reasoning".len + "answer\n".len), stream_ctx.streamed_output_bytes);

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

test "streamed tool starts emit lifecycle only for identified read-only tools" {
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

    onStreamToolStart(&stream_ctx, "write_1", "write_file", "file1.txt", null);
    onStreamToolStart(&stream_ctx, "edit_1", "edit_file", "file2.txt", null);
    onStreamToolStart(&stream_ctx, "ask_1", "request_user_input", null, null);
    onStreamToolStart(&stream_ctx, "", "read_file", "src/main.zig", null);

    try std.testing.expect(stream_ctx.first_model_output_at_ms != null);
    try std.testing.expectEqual(@as(usize, 0), capture.lifecycle_events.items.len);

    onStreamToolStart(&stream_ctx, "read_1", "read_file", "src/main.zig", null);

    try std.testing.expectEqual(@as(usize, 2), capture.lifecycle_events.items.len);
    try std.testing.expectEqualStrings(
        "read_1",
        capture.lifecycle_events.items[0].provisional.id.call_id,
    );
    try std.testing.expectEqualStrings(
        "read_file",
        capture.lifecycle_events.items[0].provisional.tool_name.?,
    );
    try std.testing.expectEqualStrings(
        "read_1",
        capture.lifecycle_events.items[1].progress.id.call_id,
    );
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
        .{ .id = "command_1", .name = "run_command", .emits_lifecycle = false },
        .{ .id = "write_1", .name = "write_file", .emits_lifecycle = false },
        .{ .id = "edit_1", .name = "edit_file", .emits_lifecycle = false },
        .{ .id = "ask_1", .name = "ask_user_question", .emits_lifecycle = false },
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

test "FXC-2434: normalizeAssistantTextForDisplay returns OutOfMemory on allocation failure" {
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

test "FXC-2470: normalizeAssistantTextForDisplay keeps its text when the writer's buffer moves and trailing space is left after stripped markdown" {
    // no_resize makes toOwnedSlice move the buffer, so text read from the old
    // buffer after the move would be freed memory.
    for ([_][2][]const u8{
        .{ "Hello *", "Hello" },
        .{ "123456789012345 *", "123456789012345" },
        .{ "a `b` ** \t", "a b" },
    }) |case| {
        const normalized = try normalizeAssistantTextForDisplay(testing_allocator.no_resize, case[0]);
        defer testing_allocator.no_resize.free(normalized);
        try std.testing.expectEqualStrings(case[1], normalized);
    }
}

test "FXC-2470: normalizeAssistantTextForDisplay frees everything when an allocation fails after trailing space is left" {
    const Sweep = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const normalized = normalizeAssistantTextForDisplay(alloc, "Hello *") catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
            defer alloc.free(normalized);
            try std.testing.expectEqualStrings("Hello", normalized);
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
        fn push(raw: *anyopaque, a: Allocator, events: []assistant_presentation.Event) anyerror!void {
            const count: *usize = @ptrCast(@alignCast(raw));
            defer assistant_presentation.freeEventSlice(a, events);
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

    // Each chunk ends with a blank: an open line's last word waits for one (FXC-2779).
    try streamAssistantChunk(&stream_ctx, "one two three ");
    try std.testing.expectEqual(@as(usize, 1), tail_calls);
}

/// Keeps what a sink that shows tails gets: each block that commits, and the
/// kinds of events in the last tail.
const HeldBlockSink = struct {
    code_blocks: usize = 0,
    tables: usize = 0,
    tails: usize = 0,
    last_tail_blocks: usize = 0,
    last_tail_texts: usize = 0,

    fn sink(self: *HeldBlockSink) SemanticPresentationSink {
        return .{
            .ctx = self,
            .table = table,
            .code_block = codeBlock,
            .thematic_rule = rule,
            .assistant_tail = tail,
        };
    }

    fn tail(raw: *anyopaque, a: Allocator, events: []assistant_presentation.Event) anyerror!void {
        const self: *HeldBlockSink = @ptrCast(@alignCast(raw));
        defer assistant_presentation.freeEventSlice(a, events);
        self.tails += 1;
        self.last_tail_blocks = 0;
        self.last_tail_texts = 0;
        for (events) |event| switch (event) {
            .code_block, .table => self.last_tail_blocks += 1,
            .text => self.last_tail_texts += 1,
            else => {},
        };
    }

    fn table(raw: *anyopaque, payload_value: TablePayload) anyerror!void {
        const self: *HeldBlockSink = @ptrCast(@alignCast(raw));
        var owned = payload_value;
        owned.deinit(std.testing.allocator);
        self.tables += 1;
    }

    fn codeBlock(raw: *anyopaque, block: assistant_presentation.CodeBlockPayload) anyerror!void {
        const self: *HeldBlockSink = @ptrCast(@alignCast(raw));
        var owned = block;
        owned.deinit(std.testing.allocator);
        self.code_blocks += 1;
    }

    fn rule(_: *anyopaque) anyerror!void {}
};

test "a code block shows only once it is complete, and the turn says Writing code block until then" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var held = HeldBlockSink{};
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = held.sink(),
        .turn_id = 1,
        .step_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    onStreamContentChunk(&stream_ctx, "Here is the code:\n\n");
    onStreamContentChunk(&stream_ctx, "```zig\nconst a = 1;\n");
    try std.testing.expectEqual(@as(usize, 0), held.last_tail_blocks);
    onStreamContentChunk(&stream_ctx, "const b = 2;\n");
    try std.testing.expectEqual(@as(usize, 0), held.last_tail_blocks);
    try std.testing.expectEqual(@as(usize, 0), held.code_blocks);
    onStreamContentChunk(&stream_ctx, "```\n\nThat is all. ");
    try std.testing.expectEqual(@as(usize, 1), held.code_blocks);
    try std.testing.expectEqual(@as(usize, 1), held.last_tail_texts);

    try std.testing.expectEqualSlices(
        types.TurnPhase,
        &.{ .generating, .writing_code_block, .generating },
        capture.phase_updates.items,
    );
}

test "a table shows only once it is complete, and the turn says Writing table until then" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var held = HeldBlockSink{};
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = held.sink(),
        .turn_id = 1,
        .step_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    onStreamContentChunk(&stream_ctx, "The results:\n\n");
    onStreamContentChunk(&stream_ctx, "| Name | Size |\n");
    try std.testing.expectEqual(@as(usize, 0), held.last_tail_blocks);
    onStreamContentChunk(&stream_ctx, "|---|---|\n| one | 1 |\n| tw");
    try std.testing.expectEqual(@as(usize, 0), held.last_tail_blocks);
    try std.testing.expectEqual(@as(usize, 0), held.tables);
    onStreamContentChunk(&stream_ctx, "o | 2 |\n\nDone. ");
    try std.testing.expectEqual(@as(usize, 1), held.tables);
    try std.testing.expectEqual(@as(usize, 1), held.last_tail_texts);

    try std.testing.expectEqualSlices(
        types.TurnPhase,
        &.{ .generating, .writing_table, .generating },
        capture.phase_updates.items,
    );
}

test "a reply with no sink for tails keeps one Generating word through its code block" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .step_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    onStreamContentChunk(&stream_ctx, "Code:\n```\nx\n");
    onStreamContentChunk(&stream_ctx, "```\nEnd\n");

    try std.testing.expectEqualSlices(types.TurnPhase, &.{.generating}, capture.phase_updates.items);
}

test "cutBeforeFirstBlock keeps the text before the first block and frees the rest" {
    const alloc = std.testing.allocator;
    var tail: std.ArrayList(assistant_presentation.Event) = .empty;
    defer deinitEventList(alloc, &tail);
    try tail.append(alloc, .{ .text = try alloc.dupe(u8, "before") });
    try tail.append(alloc, .{ .code_block = .{ .language = try alloc.dupe(u8, "zig"), .code = try alloc.dupe(u8, "x") } });
    try tail.append(alloc, .{ .text = try alloc.dupe(u8, "after") });

    try std.testing.expectEqual(@as(?types.TurnPhase, .writing_code_block), cutBeforeFirstBlock(alloc, &tail));
    try std.testing.expectEqual(@as(usize, 1), tail.items.len);
    try std.testing.expectEqualStrings("before", tail.items[0].text);
    try std.testing.expectEqual(@as(?types.TurnPhase, null), cutBeforeFirstBlock(alloc, &tail));
}

const StagedTailCapture = struct {
    alloc: Allocator,
    calls: usize = 0,
    last_events: usize = 0,
    last_text: std.ArrayList(u8) = .empty,

    fn deinit(self: *StagedTailCapture) void {
        self.last_text.deinit(self.alloc);
    }

    fn push(raw: *anyopaque, a: Allocator, events: []assistant_presentation.Event) anyerror!void {
        const self: *StagedTailCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.last_events = events.len;
        self.last_text.clearRetainingCapacity();
        for (events) |event| switch (event) {
            .text => |text| try self.last_text.appendSlice(self.alloc, text),
            else => {},
        };
        // Freed only on success: on an error the events stay the stream's.
        assistant_presentation.freeEventSlice(a, events);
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

test "staged language gate streams provisional tails without committing before accept" {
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

    // Below 5-byte probe threshold: stays staged and emits provisional tail without .assistant_rendered.
    // Each chunk ends with a blank: an open line's last word waits for one (FXC-2779).
    try streamAssistantChunk(&stream_ctx, "  hi ");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try std.testing.expectEqual(@as(usize, 1), tail_cap.calls);
    try std.testing.expectEqualStrings("hi", tail_cap.last_text.items);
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
    // Each chunk ends with a blank: an open line's last word waits for one (FXC-2779).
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

test "dropping staged language candidate emits empty tail and no committed text" {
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
    try std.testing.expect(tail_cap.calls > 0);
    try std.testing.expect(tail_cap.last_events > 0);

    const calls_before_drop = tail_cap.calls;
    stream_ctx.drop_staged_response_language_candidate();
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try std.testing.expectEqual(calls_before_drop + 1, tail_cap.calls);
    try std.testing.expectEqual(@as(usize, 0), tail_cap.last_events);
}

test "response_language_hold_until_completion streams one provisional tail per chunk" {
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

    // Each chunk ends with a blank: an open line's last word waits for one (FXC-2779).
    try streamAssistantChunk(&stream_ctx, "alpha beta\ngamma ");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try std.testing.expectEqual(@as(usize, 1), tail_cap.calls);
    try std.testing.expectEqualStrings("alpha beta\ngamma", tail_cap.last_text.items);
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

    // Each chunk ends with a blank: an open line's last word waits for one (FXC-2779).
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

test "staged language gate throttles previews past byte cap by chunks, traces once, and accept publishes the held text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "staged-throttle-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "agent");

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

    // 50-byte line; 81 lines = 4050 bytes (< staged_tail_preview_cap_bytes).
    const line = "word word word word word word word word word word\n";
    var all_input: std.ArrayList(u8) = .empty;
    defer all_input.deinit(alloc);

    for (0..81) |_| {
        try streamAssistantChunk(&stream_ctx, line);
        try all_input.appendSlice(alloc, line);
    }
    try std.testing.expectEqual(@as(usize, 81), tail_cap.calls);
    try std.testing.expect(!stream_ctx.staged_preview_cap_traced);

    // Line 82 pushes staged_out to 4100 >= 4096 and starts throttling.
    try streamAssistantChunk(&stream_ctx, line);
    try all_input.appendSlice(alloc, line);
    try std.testing.expect(stream_ctx.staged_preview_cap_traced);
    try std.testing.expectEqual(@as(usize, 81), tail_cap.calls);

    // The 16th chunk past the cap sends the next preview.
    for (0..staged_tail_preview_stride_chunks - 1) |_| {
        try streamAssistantChunk(&stream_ctx, line);
        try all_input.appendSlice(alloc, line);
    }
    try std.testing.expectEqual(@as(usize, 82), tail_cap.calls);

    // A chunk after that waits for the stride, and stays unshown until accept.
    const unshown_tail = "tail1 tail2 tail3 tail4 tail5 ";
    try streamAssistantChunk(&stream_ctx, unshown_tail);
    try all_input.appendSlice(alloc, unshown_tail);
    try std.testing.expectEqual(@as(usize, 82), tail_cap.calls);
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    // Trace fired exactly once across all throttled chunks.
    var trace_file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer trace_file.close(std.testing.io);
    const trace_bytes = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace_bytes);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace_bytes, "staged tail preview throttled"));

    // Accept publishes the held text as one chunk, with one tail.
    const calls_before_accept = tail_cap.calls;
    try stream_ctx.accept_staged_response_language();
    try std.testing.expectEqual(calls_before_accept + 1, tail_cap.calls);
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

    // Each chunk ends with a blank: an open line's last word waits for one (FXC-2779).
    try streamAssistantChunk(&stream_ctx, "one two three four ");
    try std.testing.expectEqual(@as(usize, 1), tail_cap.calls);
    try std.testing.expectEqualStrings("one two three four", tail_cap.last_text.items);
}

test "staged language preview does not advance link_id_counter before accept" {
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
    try std.testing.expect(std.mem.find(u8, tail_cap.last_text.items, "id=fx-1;") != null);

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

    // A closed bold and a blank make the open line's words whole, so it shows (FXC-2779).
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
