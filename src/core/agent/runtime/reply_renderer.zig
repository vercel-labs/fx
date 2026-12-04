//! Renders a reply's source text for a front end that draws it: the markdown
//! as text, its tables, code blocks and rules as blocks, and the open tail,
//! paced word by word. The engine's stream renders with it when its host draws
//! the reply itself (`render_assistant_text`: fx ask on a terminal, and the TUI).
//! It keeps only the render state and has no pointer back to its caller: each
//! call takes the `Output` that the rendered pieces go to, so any reader of a
//! reply's source can render it the same way (S14c-3).
const std = @import("std");
const display_width = @import("../../shared/display_width.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const assistant_presentation = @import("../assistant_presentation.zig");

const Allocator = std.mem.Allocator;
const TablePayload = assistant_presentation.TablePayload;
const CodeBlockPayload = assistant_presentation.CodeBlockPayload;

/// Whether this build renders tail previews at all.
pub const builds_previews = assistant_presentation.builds_previews;
pub const max_word_steps_per_chunk: usize = 32;
pub const max_paced_tail_bytes: usize = 8 * 1024;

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
    /// True when the sink's consumer paces revealed text word by word.
    paced_steps: bool = false,
};

/// Where a render's pieces go.
pub const Output = struct {
    ctx: *anyopaque,
    /// Committed rendered text, in order.
    text: *const fn (ctx: *anyopaque, text: []const u8) anyerror!void,
    /// A table, code block or rule went out to `semantic`.
    block: *const fn (ctx: *anyopaque) void,
    /// The blocks and the tail; null draws everything as text.
    semantic: ?SemanticPresentationSink,
};

pub const SplitMode = enum {
    split_words,
    one_shot,
};

pub const ReplyRenderer = struct {
    markdown: assistant_presentation.MarkdownProcessor = .{},
    /// The spaces and tabs before the reply's first visible byte, kept while
    /// they may start an indented code block.
    initial_line_prefix: std.ArrayList(u8) = .empty,
    saw_visible_text: bool = false,
    last_byte_was_newline: bool = false,
    trailing_newline_count: u8 = 0,
    paced_tail_fallback_traced: bool = false,
    /// The tail last sent to the sink, to skip a send when nothing changed.
    sent_tail: std.ArrayList(assistant_presentation.Event) = .empty,
    /// Set when committed text or a block went out after the last tail. The
    /// consumer clears its tail on a commit, so an open tail equal to
    /// `sent_tail` must be sent again.
    committed_since_tail: bool = false,
    /// Tail previews this renderer has built. A test reads it to see that a sink with no tail builds none.
    tail_previews_built: usize = 0,

    pub fn deinit(self: *ReplyRenderer, alloc: Allocator) void {
        self.markdown.deinit(alloc);
        self.initial_line_prefix.deinit(alloc);
        deinitEventList(alloc, &self.sent_tail);
    }

    /// Starts a new attempt at the reply: nothing of the last one stays open.
    pub fn restart(self: *ReplyRenderer, alloc: Allocator) void {
        self.markdown.deinit(alloc);
        self.markdown = .{};
        self.initial_line_prefix.clearRetainingCapacity();
        self.saw_visible_text = false;
        self.last_byte_was_newline = false;
        self.trailing_newline_count = 0;
        self.paced_tail_fallback_traced = false;
    }

    /// Forgets where the reply's lines stand, for text that never showed.
    pub fn forgetLines(self: *ReplyRenderer) void {
        self.initial_line_prefix.clearRetainingCapacity();
        self.saw_visible_text = false;
        self.last_byte_was_newline = false;
        self.trailing_newline_count = 0;
    }

    /// Records text that went out to the output, outside this renderer's own sends.
    pub fn recordText(self: *ReplyRenderer, text: []const u8) void {
        if (text.len > 0) self.committed_since_tail = true;
        var trailing: usize = 0;
        while (trailing < text.len and text[text.len - trailing - 1] == '\n') : (trailing += 1) {}
        if (trailing == 0) {
            self.last_byte_was_newline = false;
            self.trailing_newline_count = 0;
            return;
        }

        self.last_byte_was_newline = true;
        const bounded: u8 = @intCast(@min(trailing, @as(usize, 2)));
        self.trailing_newline_count = if (trailing == text.len)
            @min(2, self.trailing_newline_count + bounded)
        else
            bounded;
    }

    fn recordBlock(self: *ReplyRenderer) void {
        self.committed_since_tail = true;
        self.last_byte_was_newline = true;
        self.trailing_newline_count = 1;
    }

    fn emitText(self: *ReplyRenderer, output: Output, text: []const u8) !void {
        try output.text(output.ctx, text);
        self.recordText(text);
    }

    /// Renders one chunk of the reply's source.
    pub fn push(self: *ReplyRenderer, alloc: Allocator, output: Output, chunk: []const u8, split_mode: SplitMode) !void {
        var start: usize = 0;
        var initial_prefix_to_emit: ?[]const u8 = null;
        var clear_initial_line_prefix = false;
        defer if (clear_initial_line_prefix) self.initial_line_prefix.clearRetainingCapacity();
        if (!self.saw_visible_text) {
            while (start < chunk.len and isTrimmedPrefixByte(chunk[start])) : (start += 1) {
                switch (chunk[start]) {
                    ' ', '\t' => try self.initial_line_prefix.append(alloc, chunk[start]),
                    '\n' => self.initial_line_prefix.clearRetainingCapacity(),
                    else => {},
                }
            }
            if (start == chunk.len) return;
            if (hasLeadingIndentedCodePrefix(self.initial_line_prefix.items)) {
                initial_prefix_to_emit = self.initial_line_prefix.items;
            }
            self.saw_visible_text = true;
            clear_initial_line_prefix = true;
        }

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var pass = Pass{ .renderer = self, .alloc = alloc, .output = output };
        const completions = pass.completions();
        const paces_steps = if (output.semantic) |sink|
            sink.assistant_tail != null and sink.paced_steps
        else
            false;
        const EmitState = struct {
            pass: *Pass,
            out: *std.ArrayList(u8),
            initial_prefix_to_emit: ?[]const u8,
            completions: assistant_presentation.MarkdownCompletions,

            fn emitSlice(state: *@This(), alloc_arg: Allocator, slice: []const u8, _: usize, _: bool) !void {
                const renderer = state.pass.renderer;
                if (state.initial_prefix_to_emit) |prefix| {
                    state.initial_prefix_to_emit = null;
                    try renderer.markdown.pushWithCompletions(alloc_arg, prefix, state.out, state.completions);
                }
                try renderer.markdown.pushWithCompletions(alloc_arg, slice, state.out, state.completions);
                if (state.out.items.len > 0) {
                    try renderer.emitText(state.pass.output, state.out.items);
                    state.out.clearRetainingCapacity();
                }
                try renderer.sendTail(alloc_arg, state.pass.output);
            }
        };
        var emit_state = EmitState{
            .pass = &pass,
            .out = &out,
            .initial_prefix_to_emit = initial_prefix_to_emit,
            .completions = completions.view(),
        };
        try self.pushPaced(
            alloc,
            &self.markdown,
            chunk,
            start,
            paces_steps,
            !paces_steps or split_mode == .one_shot,
            &emit_state,
            EmitState.emitSlice,
        );
    }

    /// Feeds `chunk[start..]` to `emit_fn` in word steps, or in one step when
    /// `force_one_shot` is set or the open tail is too large to pace.
    pub fn pushPaced(
        self: *ReplyRenderer,
        alloc: Allocator,
        md: anytype,
        chunk: []const u8,
        start: usize,
        paces_steps: bool,
        force_one_shot: bool,
        emit_ctx: anytype,
        comptime emit_fn: anytype,
    ) !void {
        const open_tail_bytes = md.openTailByteCount();
        if (paces_steps and !force_one_shot and open_tail_bytes >= max_paced_tail_bytes) {
            self.traceLargeOpenTailFallback(open_tail_bytes);
        }
        if (force_one_shot or open_tail_bytes >= max_paced_tail_bytes) {
            try emit_fn(emit_ctx, alloc, chunk[start..], chunk.len, true);
            return;
        }

        const total_pieces = countWordPieces(chunk, start);
        var step_index: usize = 0;
        var pos = start;
        while (pos < chunk.len) : (step_index += 1) {
            const current_open_bytes = md.openTailByteCount();
            if (step_index > 0 and current_open_bytes >= max_paced_tail_bytes) {
                self.traceLargeOpenTailFallback(current_open_bytes);
                try emit_fn(emit_ctx, alloc, chunk[pos..], chunk.len, true);
                break;
            }
            const piece_end = nextGroupedPieceEnd(chunk, pos, step_index, total_pieces, max_word_steps_per_chunk);
            try emit_fn(emit_ctx, alloc, chunk[pos..piece_end], piece_end, false);
            pos = piece_end;
        }
    }

    fn traceLargeOpenTailFallback(self: *ReplyRenderer, open_bytes: usize) void {
        if (self.paced_tail_fallback_traced) return;
        self.paced_tail_fallback_traced = true;
        debug_trace.logf(
            "agent",
            "paced tail split skipped kind=open_tail size={d} cap_bytes={d} reason=tail_bytes_limit",
            .{ open_bytes, max_paced_tail_bytes },
        );
    }

    /// Sends what the markdown still holds, then the tail.
    pub fn flush(self: *ReplyRenderer, alloc: Allocator, output: Output) !void {
        self.initial_line_prefix.clearRetainingCapacity();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var pass = Pass{ .renderer = self, .alloc = alloc, .output = output };
        const completions = pass.completions();
        try self.markdown.flushWithCompletions(alloc, &out, completions.view());
        if (out.items.len > 0) {
            const text = if (self.trailing_newline_count >= 2 and beginsFootnoteProjection(out.items))
                out.items[1..]
            else
                out.items;
            try self.emitText(output, text);
        }
        try self.sendTail(alloc, output);
    }

    /// Ends the tail of this reply. The empty tail replaces the last one sent.
    pub fn finishTail(self: *ReplyRenderer, alloc: Allocator, output: Output) !void {
        if (comptime !assistant_presentation.builds_previews) return;
        const sink = output.semantic orelse return;
        if (sink.assistant_tail == null) return;
        const empty = try alloc.alloc(assistant_presentation.Event, 0);
        try self.deliverTail(alloc, sink, empty);
    }

    /// Sends the rendered tail when it differs from the one sent last. A sink
    /// with no tail consumer gets no preview built.
    pub fn sendTail(self: *ReplyRenderer, alloc: Allocator, output: Output) !void {
        if (comptime !assistant_presentation.builds_previews) return;
        const sink = output.semantic orelse return;
        if (sink.assistant_tail == null) return;
        var tail: std.ArrayList(assistant_presentation.Event) = .empty;
        defer deinitEventList(alloc, &tail);
        self.tail_previews_built += 1;
        _ = try self.markdown.renderProvisional(alloc, &tail);
        if (self.tailAlreadyShown(tail.items)) return;
        try self.deliverTail(alloc, sink, try tail.toOwnedSlice(alloc));
    }

    /// Whether the consumer already shows `tail`. A commit since the last send
    /// cleared the consumer's tail, so a non-empty tail is not shown then.
    pub fn tailAlreadyShown(self: *const ReplyRenderer, tail: []const assistant_presentation.Event) bool {
        if (self.committed_since_tail and tail.len > 0) return false;
        return eventSlicesEqual(tail, self.sent_tail.items);
    }

    /// Hands `events` to the sink and keeps a copy to compare the next tail with.
    /// A failed send keeps the last tail sent, and the sink never gets the events.
    pub fn deliverTail(
        self: *ReplyRenderer,
        alloc: Allocator,
        sink: SemanticPresentationSink,
        events: []assistant_presentation.Event,
    ) !void {
        errdefer assistant_presentation.freeEventSlice(alloc, events);
        var sent: std.ArrayList(assistant_presentation.Event) = .empty;
        errdefer deinitEventList(alloc, &sent);
        try appendClonedEvents(alloc, &sent, events);
        try sink.assistant_tail.?(sink.ctx, alloc, events);
        deinitEventList(alloc, &self.sent_tail);
        self.sent_tail = sent;
        self.committed_since_tail = false;
    }
};

pub const staged_tail_preview_cap_bytes: usize = 4096;
pub const staged_tail_preview_stride_words: usize = 16;

/// The preview of a reply that the response-language check holds back: the
/// held text rendered as the open tail only, so nothing commits until the
/// check accepts it. Its links are numbered from where the reply's renderer
/// stands, without taking those numbers from it.
pub const StagedPreview = struct {
    markdown: assistant_presentation.MarkdownProcessor = .{},
    link_id: u32 = 1,
    out: std.ArrayList(u8) = .empty,
    saw_visible_text: bool = false,
    initial_line_prefix: std.ArrayList(u8) = .empty,
    /// How many bytes of the held text the preview has shown.
    shown_bytes: usize = 0,
    words_since_preview: usize = 0,
    cap_traced: bool = false,

    pub fn deinit(self: *StagedPreview, alloc: Allocator) void {
        self.markdown.deinit(alloc);
        self.out.deinit(alloc);
        self.initial_line_prefix.deinit(alloc);
    }

    /// Starts the preview over, numbering links from where `renderer` stands.
    pub fn reset(self: *StagedPreview, alloc: Allocator, renderer: *const ReplyRenderer) void {
        self.deinit(alloc);
        self.* = .{ .link_id = renderer.markdown.link_ids.* };
    }

    /// Previews `chunk`, the last chunk of the held text, which is
    /// `held_bytes` long with it. The tail goes to `sink` through `renderer`,
    /// which keeps the tail last sent.
    pub fn push(
        self: *StagedPreview,
        renderer: *ReplyRenderer,
        alloc: Allocator,
        sink: SemanticPresentationSink,
        chunk: []const u8,
        held_bytes: usize,
    ) !void {
        if (!self.saw_visible_text) {
            self.link_id = renderer.markdown.link_ids.*;
        }
        self.markdown.link_ids = &self.link_id;
        var start: usize = 0;
        var clear_initial_prefix = false;
        defer if (clear_initial_prefix) self.initial_line_prefix.clearRetainingCapacity();
        if (!self.saw_visible_text) {
            while (start < chunk.len and isTrimmedPrefixByte(chunk[start])) : (start += 1) {
                switch (chunk[start]) {
                    ' ', '\t' => try self.initial_line_prefix.append(alloc, chunk[start]),
                    '\n' => self.initial_line_prefix.clearRetainingCapacity(),
                    else => {},
                }
            }
            if (start == chunk.len) return;
            if (hasLeadingIndentedCodePrefix(self.initial_line_prefix.items)) {
                try self.markdown.pushWithCompletions(alloc, self.initial_line_prefix.items, &self.out, .{});
            }
            self.saw_visible_text = true;
            clear_initial_prefix = true;
        }

        const EmitState = struct {
            preview: *StagedPreview,
            renderer: *ReplyRenderer,
            sink: SemanticPresentationSink,
            chunk_start: usize,
            held_bytes: usize,

            fn emitSlice(state: *@This(), alloc_arg: Allocator, slice: []const u8, piece_end: usize, force_deliver: bool) !void {
                const preview = state.preview;
                try preview.markdown.pushWithCompletions(alloc_arg, slice, &preview.out, .{});
                if (force_deliver or preview.out.items.len < staged_tail_preview_cap_bytes) {
                    try preview.deliverSnapshot(state.renderer, alloc_arg, state.sink);
                    preview.shown_bytes = if (force_deliver) state.held_bytes else state.chunk_start + piece_end;
                    preview.words_since_preview = 0;
                    return;
                }
                if (!preview.cap_traced) {
                    preview.cap_traced = true;
                    debug_trace.logf(
                        "agent",
                        "staged tail preview throttled staged_bytes={d} cap_bytes={d} stride_words={d}",
                        .{ preview.out.items.len, staged_tail_preview_cap_bytes, staged_tail_preview_stride_words },
                    );
                }
                preview.words_since_preview += 1;
                if (preview.words_since_preview >= staged_tail_preview_stride_words) {
                    preview.words_since_preview = 0;
                    try preview.deliverSnapshot(state.renderer, alloc_arg, state.sink);
                    preview.shown_bytes = state.chunk_start + piece_end;
                }
            }
        };
        var emit_state = EmitState{
            .preview = self,
            .renderer = renderer,
            .sink = sink,
            .chunk_start = held_bytes - chunk.len,
            .held_bytes = held_bytes,
        };
        try renderer.pushPaced(alloc, &self.markdown, chunk, start, sink.paced_steps, !sink.paced_steps, &emit_state, EmitState.emitSlice);
    }

    fn deliverSnapshot(self: *StagedPreview, renderer: *ReplyRenderer, alloc: Allocator, sink: SemanticPresentationSink) !void {
        var tail: std.ArrayList(assistant_presentation.Event) = .empty;
        defer deinitEventList(alloc, &tail);
        if (self.out.items.len > 0) {
            const text = try alloc.dupe(u8, self.out.items);
            errdefer alloc.free(text);
            try tail.append(alloc, .{ .text = text });
        }
        renderer.tail_previews_built += 1;
        _ = try self.markdown.renderProvisional(alloc, &tail);
        if (renderer.tailAlreadyShown(tail.items)) return;
        try renderer.deliverTail(alloc, sink, try tail.toOwnedSlice(alloc));
    }
};

/// One render call's completions: they send the blocks the markdown finishes.
const Pass = struct {
    renderer: *ReplyRenderer,
    alloc: Allocator,
    output: Output,

    const Set = struct {
        table: assistant_presentation.TableCompletion,
        code: assistant_presentation.CodeBlockCompletion,
        thematic_rule: assistant_presentation.ThematicRuleCompletion,
        semantic: bool,

        fn view(self: *const Set) assistant_presentation.MarkdownCompletions {
            return .{
                .table = if (self.semantic) &self.table else null,
                .code = if (self.semantic) &self.code else null,
                .thematic_rule = if (self.semantic) &self.thematic_rule else null,
            };
        }
    };

    fn completions(self: *Pass) Set {
        return .{
            .table = .{ .ctx = self, .deliver = deliverTable },
            .code = .{ .ctx = self, .deliver = deliverCodeBlock },
            .thematic_rule = .{ .ctx = self, .deliver = deliverThematicRule },
            .semantic = self.output.semantic != null,
        };
    }

    /// Sends the text before a block, so the block lands after it.
    fn sendPending(self: *Pass, out: *std.ArrayList(u8)) !void {
        if (out.items.len == 0) return;
        try self.renderer.emitText(self.output, out.items);
        out.clearRetainingCapacity();
    }

    fn sentBlock(self: *Pass) void {
        self.renderer.recordBlock();
        self.output.block(self.output.ctx);
    }

    fn deliverTable(raw: *anyopaque, table: TablePayload, out: *std.ArrayList(u8)) !void {
        const self: *Pass = @ptrCast(@alignCast(raw));
        try self.sendPending(out);
        var compatibility: std.ArrayList(u8) = .empty;
        defer compatibility.deinit(self.alloc);
        try assistant_presentation.renderTablePayload(self.alloc, table, &compatibility);
        const sink = self.output.semantic orelse return error.MissingTableSink;
        try sink.table(sink.ctx, table);
        self.sentBlock();
    }

    fn deliverCodeBlock(raw: *anyopaque, block: CodeBlockPayload, out: *std.ArrayList(u8)) !void {
        const self: *Pass = @ptrCast(@alignCast(raw));
        try self.sendPending(out);
        var compatibility: std.ArrayList(u8) = .empty;
        defer compatibility.deinit(self.alloc);
        try assistant_presentation.renderCodeBlockPayload(self.alloc, block, &compatibility);
        const sink = self.output.semantic orelse return error.MissingCodeBlockSink;
        try sink.code_block(sink.ctx, block);
        self.sentBlock();
    }

    fn deliverThematicRule(raw: *anyopaque, out: *std.ArrayList(u8)) !void {
        const self: *Pass = @ptrCast(@alignCast(raw));
        try self.sendPending(out);
        var compatibility: std.ArrayList(u8) = .empty;
        defer compatibility.deinit(self.alloc);
        try assistant_presentation.writeHorizontalRule(self.alloc, &compatibility);
        const sink = self.output.semantic orelse return error.MissingThematicRuleSink;
        try sink.thematic_rule(sink.ctx);
        self.sentBlock();
    }
};

pub fn isTrimmedPrefixByte(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

pub fn hasLeadingIndentedCodePrefix(prefix: []const u8) bool {
    return prefix.len > 0 and (prefix[0] == '\t' or (prefix.len >= 4 and std.mem.eql(u8, prefix[0..4], "    ")));
}

fn countWordPieces(text: []const u8, start: usize) usize {
    var count: usize = 0;
    var pos = start;
    while (pos < text.len) {
        pos = display_width.nextWordPieceEnd(text, pos, false);
        count += 1;
    }
    return count;
}

fn nextGroupedPieceEnd(
    text: []const u8,
    pos: usize,
    step_index: usize,
    total_pieces: usize,
    max_steps: usize,
) usize {
    if (total_pieces <= max_steps) return display_width.nextWordPieceEnd(text, pos, false);
    const base = total_pieces / max_steps;
    const rem = total_pieces % max_steps;
    const group_count = base + @intFromBool(step_index < rem);
    var end = pos;
    var taken: usize = 0;
    while (taken < group_count and end < text.len) : (taken += 1) {
        end = display_width.nextWordPieceEnd(text, end, false);
    }
    return end;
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
        .assistant_tail => |events| eventSlicesEqual(events, b.assistant_tail),
    };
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

pub fn deinitEventList(alloc: Allocator, list: *std.ArrayList(assistant_presentation.Event)) void {
    for (list.items) |*event| event.deinit(alloc);
    list.deinit(alloc);
}

fn beginsFootnoteProjection(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "\n\x1b[2m[");
}
