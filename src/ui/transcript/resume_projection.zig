const std = @import("std");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
const diff = @import("../../core/output/diff.zig");
const types = @import("../../core/shared/types.zig");
const command_output_content = @import("../../core/tooling/command_output_content.zig");
const command_output_runtime = @import("command_output_runtime.zig");
const source_preparation = @import("source_preparation.zig");
const transcript_runtime = @import("runtime.zig");
const transcript_store = @import("store.zig");
const replaceable_line = @import("replaceable_line.zig");
const question_resolution = @import("../render_engine/question_resolution.zig");

const Allocator = std.mem.Allocator;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;

/// Owned, detached presentation state for one resume. All effectful artifact,
/// background, and policy decisions are resolved before values enter here.
pub const ResumeProjection = struct {
    runtime: TranscriptRuntime,
    alloc: Allocator,
    created_at_ms: i64,
    publication_source: ?transcript_runtime.TranscriptPreparationSource = null,
    pending_diffs: std.ArrayList(diff.DiffEntry) = .empty,
    next_diff_id: u32,
    finalized: bool = false,
    consumed: bool = false,

    pub fn init(
        alloc: Allocator,
        source: *TranscriptRuntime,
        created_at_ms: i64,
        next_diff_id: u32,
    ) !ResumeProjection {
        return .{
            .runtime = try transcript_store.cloneDetachedPresentationState(source, alloc),
            .alloc = alloc,
            .created_at_ms = created_at_ms,
            .next_diff_id = next_diff_id,
        };
    }

    /// Start a detached projection with the source runtime's presentation
    /// policy but none of its conversation content.
    pub fn initEmpty(
        alloc: Allocator,
        source: *TranscriptRuntime,
        created_at_ms: i64,
        next_diff_id: u32,
    ) !ResumeProjection {
        var projection = try init(alloc, source, created_at_ms, next_diff_id);
        projection.runtime.clearTranscript(alloc);
        // A detached projection is on no terminal, so it owes no rows; its
        // install sets the fact for the screen it lands on
        // (`TranscriptRuntime.flow_unwritten`).
        projection.runtime.flow_unwritten = false;
        projection.runtime.notebook.next_entry_id = 1;
        return projection;
    }

    pub fn deinit(self: *ResumeProjection) void {
        if (!self.consumed) self.runtime.deinit(self.alloc);
        if (self.publication_source) |*source| source.deinit(self.alloc);
        for (self.pending_diffs.items) |*entry| entry.deinit(std.heap.c_allocator);
        self.pending_diffs.deinit(std.heap.c_allocator);
        self.* = undefined;
    }

    fn appendEntry(self: *ResumeProjection, entry: transcript_runtime.TranscriptEntry) !u32 {
        const entry_id = entry.id();
        try transcript_store.appendBuiltEntry(&self.runtime, self.alloc, entry);
        self.runtime.notebook.next_entry_id +%= 1;
        replaceable_line.end(&self.runtime.notebook);
        return entry_id;
    }

    pub fn setCreatedAtMs(self: *ResumeProjection, created_at_ms: i64) void {
        if (created_at_ms > 0) self.created_at_ms = created_at_ms;
    }

    pub fn appendNotice(self: *ResumeProjection, notice: types.SemanticNotice) !u32 {
        const owned = try types.dupeSemanticNotice(self.alloc, notice);
        errdefer types.freeSemanticNotice(self.alloc, owned);
        return self.appendEntry(.{ .semantic_notice = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .topic = owned.topic,
            .tone = owned.tone,
            .body = owned.body,
            .visibility = owned.visibility,
            .detail = owned.detail,
            .detail_visibility = owned.detail_visibility,
        } });
    }

    pub fn appendUserTurn(self: *ResumeProjection, turn: types.UserTurn) !u32 {
        const owned = try types.dupeUserTurn(self.alloc, turn);
        errdefer {
            types.freeUserTurn(self.alloc, owned);
        }
        return self.appendEntry(.{ .user_turn = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .turn = owned,
        } });
    }

    pub fn appendRawClassified(
        self: *ResumeProjection,
        text: []const u8,
        class: transcript_runtime.RawEntryClass,
    ) !u32 {
        if (text.len == 0) return 0;
        const owned = try self.alloc.dupe(u8, text);
        return self.appendRawOwned(owned, class);
    }

    /// Takes ownership of `owned` and frees it if appending fails.
    fn appendRawOwned(
        self: *ResumeProjection,
        owned: []u8,
        class: transcript_runtime.RawEntryClass,
    ) !u32 {
        errdefer self.alloc.free(owned);
        return self.appendEntry(.{ .raw_bytes = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .bytes = owned,
            .class = class,
        } });
    }

    pub fn appendToolStatus(
        self: *ResumeProjection,
        kind: types.ToolOutcomeKind,
        summary: []const u8,
    ) !u32 {
        const line = try transcript_runtime.formatHistoricalToolStatusLine(
            self.alloc,
            kind,
            summary,
        );
        return self.appendRawOwned(line, .tool_status);
    }

    pub fn appendAssistantText(self: *ResumeProjection, text: []const u8) !void {
        if (text.len == 0) return;
        if (try transcript_store.appendTailReplyText(&self.runtime, self.alloc, text) != null) return;
        var segments: transcript_runtime.AssistantTurnSegments = .{};
        errdefer segments.deinit(self.alloc);
        try segments.text.appendSlice(self.alloc, text);
        _ = try self.appendEntry(.{ .assistant_turn = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .segments = segments,
        } });
    }

    pub fn appendAssistantTable(
        self: *ResumeProjection,
        table: assistant_presentation.TablePayload,
    ) !void {
        _ = try self.appendEntry(.{ .assistant_table = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .table = table,
        } });
    }

    pub fn appendAssistantCodeBlock(
        self: *ResumeProjection,
        block: assistant_presentation.CodeBlockPayload,
    ) !void {
        _ = try self.appendEntry(.{ .assistant_code_block = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .block = block,
        } });
    }

    /// Copies `answers`; the caller keeps its own.
    pub fn appendQuestionAnswers(self: *ResumeProjection, answers: []const types.QuestionAnswer) !u32 {
        const owned = try question_resolution.dupeAnswers(self.alloc, answers);
        errdefer question_resolution.freeAnswers(self.alloc, owned);
        return self.appendEntry(.{ .question_answers = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .answers = owned,
        } });
    }

    pub fn appendAssistantThematicRule(self: *ResumeProjection) !void {
        _ = try self.appendEntry(.{ .assistant_thematic_rule = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
        } });
    }

    pub fn appendTurnSummary(self: *ResumeProjection, summary: types.TurnSummary) !void {
        _ = try self.runtime.appendTurnSummaryEntry(self.alloc, summary);
    }

    pub fn appendCommandOutput(
        self: *ResumeProjection,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_output_content.Stream,
        text: []const u8,
    ) !void {
        var metrics: types.Metrics = .{};
        _ = try command_output_runtime.writeCommandOutputChunkDetached(
            &self.runtime,
            self.alloc,
            &metrics,
            self.runtime.retainedTranscriptStyles(),
            lifecycle_id,
            stream,
            text,
            true,
            self.created_at_ms,
        );
    }

    pub fn finishCommandOutput(
        self: *ResumeProjection,
        lifecycle_id: ?types.ToolLifecycleId,
    ) !void {
        try command_output_runtime.flushCommandOutputSummaryDetached(
            &self.runtime,
            self.alloc,
            self.runtime.retainedTranscriptStyles(),
            lifecycle_id,
            self.created_at_ms,
        );
    }

    pub fn attachHistoricalToolDetail(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
        result: types.PersistedToolResult,
    ) !void {
        try self.runtime.attachHistoricalToolDetail(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
        );
    }

    pub fn attachSubagentReportDetail(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
        update_source: types.UpdateSource,
    ) !void {
        try self.runtime.attachSubagentReportDetail(self.alloc, entry_id, call, result, update_source);
    }

    pub fn setHistoricalToolCommandMetadata(
        self: *ResumeProjection,
        entry_id: u32,
        display: []const u8,
        action_label: []const u8,
    ) !void {
        try self.runtime.setToolCommandMetadataForEntry(
            self.alloc,
            entry_id,
            display,
            action_label,
        );
    }

    pub fn attachHistoricalToolDetailWithLifecycle(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
        result: types.PersistedToolResult,
        lifecycle_id: types.ToolLifecycleId,
    ) !void {
        try self.runtime.attachHistoricalToolDetailWithLifecycle(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
            lifecycle_id,
        );
    }

    pub fn attachHistoricalToolDetailAfterCommandOutput(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
        result: types.PersistedToolResult,
    ) !void {
        try self.runtime.attachHistoricalToolDetailAfterCommandOutputDetached(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
        );
    }

    pub fn attachHistoricalBridgeCall(
        self: *ResumeProjection,
        entry_id: u32,
        tool: []const u8,
        outcome: types.ToolOutcomeKind,
    ) !void {
        try self.runtime.attachHistoricalBridgeCall(self.alloc, entry_id, tool, outcome);
    }

    pub fn attachHistoricalMcpToolName(self: *ResumeProjection, entry_id: u32, name: types.McpToolName) !void {
        try self.runtime.attachHistoricalMcpToolName(self.alloc, entry_id, name);
    }

    pub fn attachHistoricalToolCallWithoutResult(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
    ) !void {
        try self.runtime.attachHistoricalToolCallWithoutResult(
            self.alloc,
            entry_id,
            call,
        );
    }

    pub fn attachHistoricalCommandOutput(
        self: *ResumeProjection,
        entry_id: u32,
    ) void {
        self.runtime.attachHistoricalCommandOutput(self.alloc, entry_id);
    }

    pub fn attachHistoricalCancelledCommandDetail(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        command_artifact_handle: ?[]const u8,
        replayed_output: bool,
    ) !void {
        try self.runtime.attachHistoricalCancelledCommandDetail(
            self.alloc,
            entry_id,
            call,
            command_artifact_handle,
            replayed_output,
        );
    }

    pub fn attachHistoricalCancelledCallDetail(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
    ) !void {
        try self.runtime.attachHistoricalCancelledCallDetail(self.alloc, entry_id, call, activity_kind);
    }

    pub fn appendDiff(self: *ResumeProjection, payload: diff.DiffEntryPayload) !void {
        const c_alloc = std.heap.c_allocator;
        var owns_payload = true;
        errdefer if (owns_payload) diff.freeDiffEntryPayload(c_alloc, payload);

        const id = self.next_diff_id;
        const wrapped = try diff.wrapWithMarkers(c_alloc, id, payload.preview);
        defer c_alloc.free(wrapped);
        _ = try self.appendRawClassified(wrapped, .diff_block);
        try self.pending_diffs.append(c_alloc, .{ .id = id, .full = payload.full, .deferred = payload.deferred });
        c_alloc.free(payload.preview);
        owns_payload = false;
        self.next_diff_id += 1;
    }

    pub fn finalize(self: *ResumeProjection) !void {
        return self.finalizeForPresentation(false);
    }

    /// A live projection may end at a valid command-output prefix. Keep that
    /// block open so later output and its terminal event can continue it.
    pub fn finalizeLivePresentation(self: *ResumeProjection) !void {
        return self.finalizeForPresentation(true);
    }

    fn finalizeForPresentation(
        self: *ResumeProjection,
        allow_open_command_block: bool,
    ) !void {
        return self.finalizeInner(allow_open_command_block) catch |err| switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => err,
        };
    }

    fn finalizeInner(
        self: *ResumeProjection,
        allow_open_command_block: bool,
    ) !void {
        std.debug.assert(!self.finalized);
        std.debug.assert(!self.consumed);
        std.debug.assert(
            allow_open_command_block or
                self.runtime.notebook.command_output_display.open_command_block == null,
        );

        _ = try command_output_runtime.syncCommandOutputBlockEntries(
            &self.runtime,
            self.alloc,
        );
        const retention_changed = try self.runtime.pruneOrphanedCommandStateAndReport(self.alloc);
        // The installed transcript's first frames paint from this source, so
        // the history is prepared once, from the entries it is cached under
        // (`TranscriptRuntime.adoptInstalledFlowSource`).
        var source = try source_preparation.prepareTranscriptSource(
            &self.runtime,
            self.alloc,
            null,
        );
        source.ensureLineIndex(self.alloc) catch |err| {
            source.deinit(self.alloc);
            return err;
        };
        // From here `deinit` frees it with the projection.
        self.publication_source = source;

        if (!retention_changed) {
            self.runtime.notebook.transcript.clearRetainingCapacity();
            // The clear removed the line, so the line ends with it.
            replaceable_line.end(&self.runtime.notebook);
            _ = try transcript_store.appendCappedWithinCapacity(
                &self.runtime.notebook.transcript,
                self.alloc,
                self.publication_source.?.bytes,
                self.runtime.notebook.max_transcript_bytes,
                &self.runtime.notebook.replaceable_last_line,
                &self.runtime.notebook.replaceable_start,
            );
            self.runtime.notebook.last_rendered_cols = self.runtime.layout.cols;
            self.runtime.notebook.transcript_cache_origin_untrimmed =
                self.runtime.notebook.transcript.items.len == self.publication_source.?.bytes.len;
        }
        self.runtime.recomputeCursorFromTranscript();
        self.finalized = true;
    }

    pub fn install(self: *ResumeProjection, target: *TranscriptRuntime) void {
        std.debug.assert(self.finalized);
        std.debug.assert(!self.consumed);

        target.discardFullTranscriptForScreenChange();
        transcript_store.swapNotebookLists(target, &self.runtime);
        std.mem.swap(
            @TypeOf(target.notebook.folded_command_blocks),
            &target.notebook.folded_command_blocks,
            &self.runtime.notebook.folded_command_blocks,
        );
        std.mem.swap(@TypeOf(target.notebook.transcript), &target.notebook.transcript, &self.runtime.notebook.transcript);
        target.notebook.next_entry_id = self.runtime.notebook.next_entry_id;
        target.notebook.last_rendered_cols = self.runtime.notebook.last_rendered_cols;
        target.notebook.transcript_cache_origin_untrimmed =
            self.runtime.notebook.transcript_cache_origin_untrimmed;
        target.notebook.command_output_display = self.runtime.notebook.command_output_display;
        target.command_output_render = self.runtime.command_output_render;
        target.notebook.replaceable_last_line = self.runtime.notebook.replaceable_last_line;
        target.replaceable_row = self.runtime.replaceable_row;
        target.notebook.replaceable_start = self.runtime.notebook.replaceable_start;
        const installed = self.publication_source.?;
        self.publication_source = null;
        target.recomputeCursorFromTranscript();
        target.reconcileDetachedInstallSource(installed.bytes);
        target.markTranscriptDirty();
        target.adoptInstalledFlowSource(self.alloc, installed);

        self.consumed = true;
        self.runtime.deinit(self.alloc);
    }

    /// Transfers a replayed older cycle into a standalone runtime for Ctrl+O,
    /// which pages over its entries: no main-screen source is prepared, so a
    /// large cycle costs its replay only. The caller owns the returned runtime
    /// and must deinitialize it with the same allocator.
    pub fn intoArchivedRuntime(self: *ResumeProjection) !TranscriptRuntime {
        std.debug.assert(!self.finalized);
        std.debug.assert(!self.consumed);
        _ = try command_output_runtime.syncCommandOutputBlockEntries(&self.runtime, self.alloc);
        self.finalized = true;
        self.consumed = true;
        return self.runtime;
    }

    /// Transfers a finalized detached projection into a standalone transcript
    /// runtime. The caller owns the returned runtime and must deinitialize it
    /// with the same allocator.
    pub fn intoRuntime(self: *ResumeProjection) TranscriptRuntime {
        std.debug.assert(self.finalized);
        std.debug.assert(!self.consumed);
        const installed = self.publication_source.?;
        self.publication_source = null;
        self.runtime.reconcileDetachedInstallSource(installed.bytes);
        self.runtime.markTranscriptDirty();
        self.runtime.adoptInstalledFlowSource(self.alloc, installed);

        self.consumed = true;
        return self.runtime;
    }

    /// Transfers the full-diff sidecars that belong to the detached
    /// presentation. The caller owns the returned entries and must deinitialize
    /// each entry and the list with `std.heap.c_allocator`.
    pub fn takePendingDiffs(
        self: *ResumeProjection,
    ) std.ArrayList(diff.DiffEntry) {
        std.debug.assert(self.finalized);
        std.debug.assert(!self.consumed);
        const pending = self.pending_diffs;
        self.pending_diffs = .empty;
        return pending;
    }
};

test "resume projection finalizes the complete flow and keeps every entry" {
    const alloc = std.testing.allocator;
    var source: TranscriptRuntime = .{};
    source.layout = .{
        .rows = 40,
        .cols = 80,
        .content_bottom = 36,
        .divider_top_row = 37,
        .input_row = 38,
        .divider_bottom_row = 39,
        .hint_row = 40,
    };
    defer source.deinit(alloc);

    var projection = try ResumeProjection.init(alloc, &source, 42, 1);
    defer projection.deinit();
    _ = try projection.appendNotice(.{
        .topic = "session",
        .tone = .neutral,
        .body = "resumed: fixture",
    });
    for (0..12) |index| {
        var text: [64]u8 = undefined;
        const line = try std.mem.print(&text, "historical marker {d}\n", .{index});
        _ = try projection.appendRawClassified(line, .unknown_raw);
    }
    try projection.finalize();

    try std.testing.expect(std.mem.find(u8, projection.publication_source.?.bytes, "historical marker 0") != null);
    try std.testing.expect(std.mem.find(u8, projection.publication_source.?.bytes, "historical marker 11") != null);
    // The resumed cycle is held whole: the notice and the twelve lines.
    try std.testing.expectEqual(@as(usize, 13), projection.runtime.notebook.entries.items.len);
}

test "resume projection hands Ctrl+O an older cycle whole, without a screen source" {
    const alloc = std.testing.allocator;
    var source: TranscriptRuntime = .{};
    source.layout = .{
        .rows = 40,
        .cols = 80,
        .content_bottom = 36,
        .divider_top_row = 37,
        .input_row = 38,
        .divider_bottom_row = 39,
        .hint_row = 40,
    };
    defer source.deinit(alloc);

    var projection = try ResumeProjection.initEmpty(alloc, &source, 42, 1);
    defer projection.deinit();
    for (0..12) |index| {
        var text: [64]u8 = undefined;
        const line = try std.mem.print(&text, "historical marker {d}\n", .{index});
        _ = try projection.appendRawClassified(line, .unknown_raw);
    }
    var archived = try projection.intoArchivedRuntime();
    defer archived.deinit(alloc);
    // Every entry of the cycle, and nothing rendered for a screen that never
    // shows it.
    try std.testing.expectEqual(@as(usize, 12), archived.notebook.entries.items.len);
    try std.testing.expect(projection.publication_source == null);
    try std.testing.expectEqual(@as(usize, 0), archived.notebook.transcript.items.len);
    try std.testing.expect(!archived.flow_unwritten);
}

test "empty resume projection keeps layout without source conversation" {
    const alloc = std.testing.allocator;
    var source: TranscriptRuntime = .{};
    source.layout = .{
        .rows = 24,
        .cols = 72,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    };
    defer source.deinit(alloc);
    _ = try source.appendRawTranscriptEntry(alloc, "main-only marker\n");

    var projection = try ResumeProjection.initEmpty(alloc, &source, 42, 1);
    defer projection.deinit();
    try std.testing.expectEqual(source.layout.cols, projection.runtime.layout.cols);
    try std.testing.expectEqual(@as(usize, 0), projection.runtime.notebook.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), projection.runtime.notebook.transcript.items.len);

    _ = try projection.appendRawClassified("child-only marker\n", .unknown_raw);
    try projection.finalize();
    try std.testing.expect(std.mem.find(u8, projection.publication_source.?.bytes, "main-only marker") == null);
    try std.testing.expect(std.mem.find(u8, projection.publication_source.?.bytes, "child-only marker") != null);
    try std.testing.expectEqual(@as(usize, 1), source.notebook.entries.items.len);
}

test "resume projection installs the source its entries prepare, and owes every row" {
    const alloc = std.testing.allocator;
    var source: TranscriptRuntime = .{};
    source.layout = .{
        .rows = 40,
        .cols = 80,
        .content_bottom = 36,
        .divider_top_row = 37,
        .input_row = 38,
        .divider_bottom_row = 39,
        .hint_row = 40,
    };
    defer source.deinit(alloc);

    var target: TranscriptRuntime = .{};
    target.layout = source.layout;
    defer target.deinit(alloc);

    var projection = try ResumeProjection.init(alloc, &source, 42, 1);
    defer projection.deinit();
    for (0..12) |index| {
        var text: [64]u8 = undefined;
        const line = try std.mem.print(&text, "publication marker {d}\n", .{index});
        _ = try projection.appendRawClassified(line, .unknown_raw);
    }
    try projection.finalize();
    projection.install(&target);

    try std.testing.expect(target.flow_unwritten);
    var installed = try target.cachedTranscriptSource(alloc);
    defer installed.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, installed.bytes, "publication marker 0") != null);
    try std.testing.expect(std.mem.find(u8, installed.bytes, "publication marker 11") != null);
    try std.testing.expectEqual(@as(usize, 12), target.notebook.entries.items.len);
    var prepared = try target.prepareTranscriptSource(alloc, null);
    defer prepared.deinit(alloc);
    try std.testing.expectEqualStrings(installed.bytes, prepared.bytes);
}

test "resume projection transfers a complete standalone runtime" {
    const alloc = std.testing.allocator;
    var source: TranscriptRuntime = .{};
    source.layout = .{
        .rows = 24,
        .cols = 72,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    };
    defer source.deinit(alloc);

    var projection = try ResumeProjection.initEmpty(alloc, &source, 42, 1);
    defer projection.deinit();
    try projection.appendAssistantText("standalone child\n");
    try projection.finalize();

    var runtime = projection.intoRuntime();
    defer runtime.deinit(alloc);
    try std.testing.expectEqual(source.layout.cols, runtime.layout.cols);
    try std.testing.expect(runtime.flow_unwritten);
    var installed = try runtime.cachedTranscriptSource(alloc);
    defer installed.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, installed.bytes, "standalone child") != null);
}

test "resume projection transfers standalone full diff sidecars" {
    const alloc = std.testing.allocator;
    const c_alloc = std.heap.c_allocator;
    var source: TranscriptRuntime = .{};
    source.layout.cols = 72;
    defer source.deinit(alloc);

    var projection = try ResumeProjection.initEmpty(alloc, &source, 42, 7);
    defer projection.deinit();
    const payload = try struct {
        fn make(a: Allocator) !diff.DiffEntryPayload {
            const preview = try a.dupe(u8, "preview\n");
            errdefer a.free(preview);
            const full_content = try a.dupe(u8, "complete diff\n");
            errdefer a.free(full_content);
            const call_id = try a.dupe(u8, "diff-call");
            return .{
                .preview = preview,
                .full = .{
                    .content = full_content,
                    .lifecycle_id = .{
                        .turn_id = 3,
                        .call_id = call_id,
                    },
                },
            };
        }
    }.make(c_alloc);
    var owns_payload = true;
    errdefer if (owns_payload) diff.freeDiffEntryPayload(c_alloc, payload);
    try projection.appendDiff(payload);
    owns_payload = false;
    try projection.finalize();

    var pending = projection.takePendingDiffs();
    defer {
        for (pending.items) |*entry| entry.deinit(c_alloc);
        pending.deinit(c_alloc);
    }
    var runtime = projection.intoRuntime();
    defer runtime.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), pending.items.len);
    try std.testing.expectEqual(@as(u32, 7), pending.items[0].id);
    try std.testing.expectEqualStrings(
        "complete diff\n",
        pending.items[0].full.?.content,
    );
    // Compact view hides standalone diff blocks (UI-4.5), while the notebook retains the marker for Ctrl+O.
    var installed = try runtime.cachedTranscriptSource(alloc);
    defer installed.deinit(alloc);
    try std.testing.expectEqualStrings("", installed.bytes);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.entries.items[0].raw_bytes.bytes, diff.diff_block_start_prefix) != null);
}

test "resume projection uses its explicit timestamp for command output" {
    const alloc = std.testing.allocator;
    var source: TranscriptRuntime = .{};
    source.layout.cols = 80;
    defer source.deinit(alloc);

    var projection = try ResumeProjection.init(alloc, &source, 42, 1);
    defer projection.deinit();
    try projection.appendCommandOutput(null, .stdout, "one\ntwo\n");
    try projection.finishCommandOutput(null);

    var command_entries: usize = 0;
    for (projection.runtime.notebook.entries.items) |entry| {
        if (entry != .raw_bytes or entry.raw_bytes.class != .command_output) continue;
        try std.testing.expectEqual(@as(i64, 42), entry.raw_bytes.created_at_ms);
        command_entries += 1;
    }
    try std.testing.expect(command_entries > 0);
}

test "resume projection preserves turn timestamps and usage rows" {
    const alloc = std.testing.allocator;
    var source: TranscriptRuntime = .{};
    source.layout.cols = 80;
    defer source.deinit(alloc);

    var projection = try ResumeProjection.initEmpty(alloc, &source, 42, 1);
    defer projection.deinit();
    projection.setCreatedAtMs(100);
    _ = try projection.appendUserTurn(.{ .text = @constCast("prompt") });
    projection.setCreatedAtMs(250);
    try projection.appendAssistantText("response");
    const summary = types.TurnSummary{
        .started_at_ms = 100,
        .completed_at_ms = 250,
        .turn_duration_ms = 150,
        .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
    };
    try projection.appendTurnSummary(summary);

    try std.testing.expectEqual(@as(i64, 100), projection.runtime.notebook.entries.items[0].createdAtMs());
    try std.testing.expectEqual(@as(i64, 250), projection.runtime.notebook.entries.items[1].createdAtMs());
    try std.testing.expectEqual(@as(i64, 250), projection.runtime.notebook.entries.items[2].createdAtMs());
    try std.testing.expectEqual(
        transcript_runtime.RawEntryClass.turn_summary,
        projection.runtime.notebook.entries.items[2].raw_bytes.class,
    );
}

test "resume projection stores the turn recap on the turn summary entry" {
    const alloc = std.testing.allocator;
    var source: TranscriptRuntime = .{};
    source.layout.cols = 120;
    defer source.deinit(alloc);

    var projection = try ResumeProjection.initEmpty(alloc, &source, 42, 1);
    defer projection.deinit();
    _ = try projection.appendUserTurn(.{ .text = @constCast("prompt") });
    const entry_id = try projection.appendToolStatus(.completed, "Read a.txt");
    try projection.attachHistoricalToolDetail(entry_id, .{
        .id = "read-a",
        .name = "read_file",
        .arguments_json = "{\"path\":\"a.txt\"}",
    }, .read, .{
        .tool_call_id = @constCast("read-a"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("contents\n"),
        .output_bytes = 9,
        .stored_output_bytes = 9,
        .created_at_ms = 42,
    });
    try projection.appendAssistantText("response");
    try projection.appendTurnSummary(.{ .turn_duration_ms = 1200 });

    const summary_entry = projection.runtime.notebook.entries.items[projection.runtime.notebook.entries.items.len - 1].raw_bytes;
    try std.testing.expectEqual(transcript_runtime.RawEntryClass.turn_summary, summary_entry.class);
    try std.testing.expectEqualStrings("Explored 1 file · ", summary_entry.turn_recap.text);

    var prepared = try source_preparation.prepareTranscriptSource(&projection.runtime, alloc, null);
    defer prepared.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, prepared.bytes, "Explored 1 file") != null);
}

test "live resume projection preserves an incomplete command block" {
    const alloc = std.testing.allocator;
    var source: TranscriptRuntime = .{};
    source.layout.cols = 80;
    defer source.deinit(alloc);

    const lifecycle_id = types.ToolLifecycleId{
        .turn_id = 7,
        .call_id = "streaming-command",
    };
    var projection = try ResumeProjection.initEmpty(alloc, &source, 42, 1);
    defer projection.deinit();
    try projection.appendCommandOutput(
        lifecycle_id,
        .stdout,
        "partial output\n",
    );
    try projection.finalizeLivePresentation();
    try std.testing.expect(
        projection.runtime.notebook.command_output_display.open_command_block != null,
    );
    try std.testing.expect(
        std.mem.find(u8, projection.publication_source.?.bytes, "partial output") == null,
    );
    try std.testing.expectEqualStrings(
        "partial output",
        projection.runtime.notebook.command_output_blocks.items[0].lines.items[0].text,
    );

    var runtime = projection.intoRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    _ = try command_output_runtime.writeCommandOutputChunkDetached(
        &runtime,
        alloc,
        &metrics,
        runtime.retainedTranscriptStyles(),
        lifecycle_id,
        .stdout,
        "completed output\n",
        true,
        43,
    );
    try command_output_runtime.flushCommandOutputSummaryDetached(
        &runtime,
        alloc,
        runtime.retainedTranscriptStyles(),
        lifecycle_id,
        44,
    );
    try std.testing.expect(
        runtime.notebook.command_output_display.open_command_block == null,
    );
}

fn checkResumeProjectionAllocationFailures(alloc: Allocator) !void {
    var source: TranscriptRuntime = .{};
    source.layout = .{
        .rows = 24,
        .cols = 64,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    };
    defer source.deinit(std.testing.allocator);

    var projection = try ResumeProjection.init(alloc, &source, 42, 1);
    defer projection.deinit();
    _ = try projection.appendNotice(.{
        .topic = "session",
        .tone = .neutral,
        .body = "resumed: allocation fixture",
    });
    _ = try projection.appendUserTurn(.{ .text = @constCast("hello") });
    try projection.appendAssistantText("answer\n");
    try projection.finalize();
}

test "resume projection releases every failed detached build" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkResumeProjectionAllocationFailures,
        .{},
    );
}

fn checkLiveResumeProjectionAllocationFailures(alloc: Allocator) !void {
    var source: TranscriptRuntime = .{};
    source.layout.cols = 80;
    defer source.deinit(std.testing.allocator);

    var projection = try ResumeProjection.initEmpty(alloc, &source, 42, 1);
    defer projection.deinit();
    try projection.appendCommandOutput(
        .{ .turn_id = 9, .call_id = "allocation-command" },
        .stdout,
        "partial output\n",
    );
    try projection.finalizeLivePresentation();
}

test "live resume projection releases every failed detached build" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkLiveResumeProjectionAllocationFailures,
        .{},
    );
}

test "a resumed reply's text that fails an allocation leaves the reply and the dirty floor as they were" {
    // The projection notes the reply as changed only after the append that
    // can fail.
    const derived = @import("derived/derived.zig");
    const alloc = testing_allocator.no_resize;
    var source: TranscriptRuntime = .{};
    source.layout.cols = 80;
    defer source.deinit(alloc);
    var failing = std.testing.FailingAllocator.init(alloc, .{});
    var projection = try ResumeProjection.initEmpty(failing.allocator(), &source, 42, 1);
    defer projection.deinit();
    try projection.appendAssistantText("one");
    const segments = &projection.runtime.notebook.entries.items[0].assistant_turn.segments;
    segments.text.shrinkAndFree(failing.allocator(), segments.text.items.len);
    projection.runtime.notebook.derived.settle();

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, projection.appendAssistantText(" two"));
    try std.testing.expectEqualStrings("one", segments.text.items);
    try std.testing.expectEqual(derived.clean, projection.runtime.notebook.derived.floor());
}

fn checkRawResumeProjectionAllocationFailures(alloc: Allocator) !void {
    var source: TranscriptRuntime = .{};
    source.layout.cols = 80;
    defer source.deinit(std.testing.allocator);

    var projection = try ResumeProjection.initEmpty(alloc, &source, 42, 1);
    defer projection.deinit();
    _ = try projection.appendRawClassified("", .unknown_raw);
    _ = try projection.appendRawClassified("resumed raw line\n", .unknown_raw);
    _ = try projection.appendToolStatus(.completed, "ran check");
}

test "resume projection releases appendRawClassified and appendToolStatus cleanly on allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkRawResumeProjectionAllocationFailures,
        .{},
    );
}

test "resume projection appendRawClassified and appendToolStatus survive randomized allocation failures" {
    var prng = std.Random.DefaultPrng.init(0x5eed_1602);
    const rand = prng.random();
    const classes = [_]transcript_runtime.RawEntryClass{ .unknown_raw, .welcome, .subagent_status, .diff_block };
    const kinds = [_]types.ToolOutcomeKind{ .completed, .failed, .cancelled };
    var source: TranscriptRuntime = .{};
    source.layout.cols = 80;
    defer source.deinit(std.testing.allocator);

    for (0..64) |_| {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
        var projection = try ResumeProjection.initEmpty(failing.allocator(), &source, 42, 1);
        defer projection.deinit();
        const steps = rand.uintLessThan(usize, 6) + 1;
        for (0..steps) |step| {
            var buf: [64]u8 = undefined;
            const len = rand.uintLessThan(usize, buf.len);
            @memset(buf[0..len], 'a' + @as(u8, @intCast(step % 26)));
            // Fail either the duplicate/format allocation or the notebook append.
            const offset = rand.uintLessThan(usize, 3);
            failing.fail_index = failing.alloc_index + offset;
            const before_len = projection.runtime.notebook.entries.items.len;
            const result = if (rand.boolean())
                projection.appendRawClassified(buf[0..len], classes[rand.uintLessThan(usize, classes.len)])
            else
                projection.appendToolStatus(kinds[rand.uintLessThan(usize, kinds.len)], buf[0..len]);
            failing.fail_index = std.math.maxInt(usize);
            if (result) |_| {
                if (before_len > projection.runtime.notebook.entries.items.len) return error.TestUnexpectedResult;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(before_len, projection.runtime.notebook.entries.items.len);
            }
        }
    }
}
