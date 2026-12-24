const std = @import("std");
const testing_allocator = @import("../shared/testing_allocator.zig");
const Allocator = std.mem.Allocator;

const display_width = @import("../shared/display_width.zig");
const link_rows = @import("../shared/link_rows.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const shared_theme = @import("../shared/theme.zig");
const ansi = @import("presentation/ansi.zig");
const tu = @import("presentation/text_util.zig");
const bp = @import("presentation/block_parse.zig");
const payload = @import("presentation/payload.zig");
const inline_render = @import("presentation/inline_render.zig");
pub const builds_previews = inline_render.builds_previews;
pub const bareUrlEnd = inline_render.bareUrlEnd;
const block_render = @import("presentation/block_render.zig");

/// Prevents OSC 8 hyperlinks from coalescing across wrapped terminal rows.
var link_id_counter: u32 = 1;

pub const setInlineCodeTheme = ansi.setInlineCodeTheme;
pub const applyTheme = ansi.applyTheme;
pub const writeHorizontalRule = ansi.writeHorizontalRule;

pub const TableColumnAlign = payload.TableColumnAlign;
pub const TableRow = payload.TableRow;
pub const TablePayload = payload.TablePayload;
pub const table_cell_line_break = payload.table_cell_line_break;
pub const CodeBlockPayload = payload.CodeBlockPayload;
pub const TableCompletion = payload.TableCompletion;
pub const CodeBlockCompletion = payload.CodeBlockCompletion;
pub const ThematicRuleCompletion = payload.ThematicRuleCompletion;
pub const MarkdownCompletions = payload.MarkdownCompletions;

/// Allocator-owned assistant output queued for root or child presentation.
pub const Event = union(enum) {
    text: []u8,
    table: TablePayload,
    code_block: CodeBlockPayload,
    thematic_rule,
    /// An answer attempt starts. It waits for earlier text to show, so the
    /// host knows where the attempt's output begins.
    attempt_start,
    /// The text before it is a line fx wrote between steps, such as the
    /// empty-reply nudge, not the model's. It waits for that text to show,
    /// so the host can mark the entry that holds it.
    operational_text_shown,
    /// Held response-language prose was accepted at user cancel and is being
    /// flushed before the pinned "Cancelling…" / "Cancelled" line.
    cancelled_held_begin,
    /// Ends a `cancelled_held_begin` release.
    cancelled_held_end,
    /// The attempt broke off and the answer starts over. The host replaces
    /// what it showed of the attempt when it still can, and otherwise shows
    /// this line after it.
    attempt_restart: []u8,
    /// The unfinished tail of the answer, shown until the text it follows is
    /// committed. It replaces the tail sent before it.
    assistant_tail: AssistantTail,
    /// Boxed incremental staged language-check tail, keeping `WorkerEvent` within
    /// its 64-byte budget (`worker_runtime.zig`).
    staged_assistant_tail: *StagedAssistantTail,

    pub fn clone(self: Event, alloc: Allocator) Allocator.Error!Event {
        return switch (self) {
            .text => |text| .{ .text = try alloc.dupe(u8, text) },
            .table => |table| .{ .table = try table.clone(alloc) },
            .code_block => |block| .{ .code_block = try block.clone(alloc) },
            .thematic_rule => .thematic_rule,
            .attempt_start => .attempt_start,
            .operational_text_shown => .operational_text_shown,
            .cancelled_held_begin => .cancelled_held_begin,
            .cancelled_held_end => .cancelled_held_end,
            .attempt_restart => |text| .{ .attempt_restart = try alloc.dupe(u8, text) },
            .assistant_tail => |tail| .{ .assistant_tail = .{
                .events = try cloneEventSlice(alloc, tail.events),
                .queued_ns = tail.queued_ns,
            } },
            .staged_assistant_tail => |staged| blk: {
                const boxed = try alloc.create(StagedAssistantTail);
                errdefer alloc.destroy(boxed);
                const events = try cloneEventSlice(alloc, staged.events);
                errdefer freeEventSlice(alloc, events);
                const committed_text: []u8 = if (staged.committed_text.len > 0)
                    try alloc.dupe(u8, staged.committed_text)
                else
                    &.{};
                errdefer if (committed_text.len > 0) alloc.free(committed_text);
                const delta: []u8 = if (staged.prefix_delta.len > 0)
                    try alloc.dupe(u8, staged.prefix_delta)
                else
                    &.{};
                boxed.* = .{
                    .mode = staged.mode,
                    .queued_ns = staged.queued_ns,
                    .committed_text = committed_text,
                    .prefix_delta = delta,
                    .events = events,
                };
                break :blk .{ .staged_assistant_tail = boxed };
            },
        };
    }

    pub fn requiresTextDrain(self: Event) bool {
        return switch (self) {
            .text, .attempt_restart, .assistant_tail, .staged_assistant_tail, .cancelled_held_begin, .cancelled_held_end => false,
            .table, .code_block, .thematic_rule, .attempt_start, .operational_text_shown => true,
        };
    }

    pub fn retainedByteCount(self: Event) usize {
        return switch (self) {
            .text => |text| text.len,
            .table => |table| blk: {
                var total: usize = table.alignments.len;
                for (table.rows) |row| {
                    total +|= row.cells.len * @sizeOf([]u8);
                    for (row.cells) |cell| total +|= cell.len;
                }
                break :blk total;
            },
            .code_block => |block| block.language.len +| block.code.len,
            .thematic_rule, .attempt_start, .operational_text_shown, .cancelled_held_begin, .cancelled_held_end => 1,
            .attempt_restart => |text| text.len,
            .assistant_tail => |tail| blk: {
                var total: usize = 0;
                for (tail.events) |event| total +|= event.retainedByteCount();
                break :blk total;
            },
            .staged_assistant_tail => |staged| blk: {
                var total: usize = @sizeOf(StagedAssistantTail) + staged.committed_text.len + staged.prefix_delta.len;
                for (staged.events) |event| total +|= event.retainedByteCount();
                break :blk total;
            },
        };
    }

    pub fn deinit(self: *Event, alloc: Allocator) void {
        switch (self.*) {
            .text => |text| alloc.free(text),
            .table => |*table| table.deinit(alloc),
            .code_block => |*block| block.deinit(alloc),
            .thematic_rule, .attempt_start, .operational_text_shown, .cancelled_held_begin, .cancelled_held_end => {},
            .attempt_restart => |text| alloc.free(text),
            .assistant_tail => |tail| freeEventSlice(alloc, tail.events),
            .staged_assistant_tail => |staged| {
                if (staged.committed_text.len > 0) alloc.free(staged.committed_text);
                if (staged.prefix_delta.len > 0) alloc.free(staged.prefix_delta);
                freeEventSlice(alloc, staged.events);
                alloc.destroy(staged);
            },
        }
        self.* = undefined;
    }
};

pub const AssistantTailMode = enum {
    /// Replaces the entire assistant tail and clears any staged prefix.
    replace,
    /// Starts a fresh staged prefix with `prefix_delta` and sets `events` as the open tail.
    staged_start,
    /// Appends `prefix_delta` to the active staged prefix and replaces only the open tail.
    staged_extend,
};

pub const AssistantTailUpdate = struct {
    mode: AssistantTailMode = .replace,
    /// Owned by the caller on error and by the sink on success.
    prefix_delta: []u8 = &.{},
    /// Owned by the caller on error and by the sink on success.
    events: []Event,

    pub fn deinit(self: AssistantTailUpdate, alloc: Allocator) void {
        if (self.prefix_delta.len > 0) alloc.free(self.prefix_delta);
        freeEventSlice(alloc, self.events);
    }
};

pub const StagedAssistantTail = struct {
    mode: AssistantTailMode,
    queued_ns: i128,
    committed_text: []u8 = &.{},
    prefix_delta: []u8 = &.{},
    events: []Event,
};

const AssistantTail = struct {
    events: []Event,
    /// When fx's worker queued the tail for the screen. The TUI's reveal
    /// counts its window from here, so a screen that falls behind catches up
    /// (`tests/tla/assistant_stream/StreamTail.tla` `BoundedStall`).
    queued_ns: i128,
};

fn cloneEventSlice(alloc: Allocator, source: []const Event) Allocator.Error![]Event {
    const out = try alloc.alloc(Event, source.len);
    var cloned: usize = 0;
    errdefer {
        for (out[0..cloned]) |*event| event.deinit(alloc);
        alloc.free(out);
    }
    while (cloned < source.len) : (cloned += 1) {
        out[cloned] = try source[cloned].clone(alloc);
    }
    return out;
}

/// The word pieces `events` show, as the TUI reveal counts them: each word of
/// text with the blanks after it, and each table, code block, or rule as one.
pub fn wordCount(events: []const Event) usize {
    var count: usize = 0;
    for (events) |event| count += eventWordCount(event);
    return count;
}

fn eventWordCount(event: Event) usize {
    return switch (event) {
        .text, .attempt_restart => |text| textWordCount(text),
        .table, .code_block, .thematic_rule => 1,
        .attempt_start, .operational_text_shown, .cancelled_held_begin, .cancelled_held_end, .assistant_tail, .staged_assistant_tail => 0,
    };
}

fn textWordCount(text: []const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) : (count += 1) pos = display_width.nextWordPieceEndIgnoringAnsi(text, pos);
    return count;
}

/// The first `words` pieces of `events`, as `wordCount` counts them, for a
/// reveal that shows part of a tail. A cut text keeps each escape sequence
/// whole and closes the styles and the link it leaves open. The caller owns
/// the result (`freeEventSlice`).
fn cutToWords(alloc: Allocator, events: []const Event, words: usize) Allocator.Error![]Event {
    var out: std.ArrayList(Event) = .empty;
    errdefer {
        for (out.items) |*event| event.deinit(alloc);
        out.deinit(alloc);
    }
    var left = words;
    for (events) |event| {
        // Room first, so the list always takes what was just built.
        try out.ensureUnusedCapacity(alloc, 1);
        const event_words = eventWordCount(event);
        if (event_words <= left) {
            out.appendAssumeCapacity(try event.clone(alloc));
            left -= event_words;
            continue;
        }
        if (left > 0) switch (event) {
            .text => |text| out.appendAssumeCapacity(.{ .text = try cutText(alloc, text, left) }),
            .attempt_restart => |text| out.appendAssumeCapacity(.{ .attempt_restart = try cutText(alloc, text, left) }),
            else => {},
        };
        break;
    }
    return out.toOwnedSlice(alloc);
}

const sgr_reset = "\x1b[0m";

/// The first `words` pieces of `text`. Its links keep the rule of every
/// writer (`link_rows`): it leaves out a close that closes nothing and an
/// opener after its last cell, and closes the link still open at its end.
fn cutText(alloc: Allocator, text: []const u8, words: usize) Allocator.Error![]u8 {
    var end: usize = 0;
    for (0..words) |_| end = display_width.nextWordPieceEndIgnoringAnsi(text, end);
    const kept = text[0..end];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var held: ?[]const u8 = null;
    try link_rows.appendRowText(alloc, &out, kept, &held);
    if (held != null) try out.appendSlice(alloc, link_rows.link_close);
    if (stylesOpenAtEnd(kept)) try out.appendSlice(alloc, sgr_reset);
    return out.toOwnedSlice(alloc);
}

/// Whether `bytes` ends inside a style. Any SGR other than a plain reset
/// counts as one, since closing one more is harmless.
fn stylesOpenAtEnd(bytes: []const u8) bool {
    var open = false;
    var index: usize = 0;
    while (index < bytes.len) {
        if (bytes[index] != 0x1b) {
            index += 1;
            continue;
        }
        const end = display_width.ansiSequenceEnd(bytes, index);
        if (end <= index) {
            index += 1;
            continue;
        }
        const sequence = bytes[index..end];
        if (std.mem.startsWith(u8, sequence, "\x1b[") and sequence[sequence.len - 1] == 'm') {
            open = !(std.mem.eql(u8, sequence, "\x1b[0m") or std.mem.eql(u8, sequence, "\x1b[m"));
        }
        index = end;
    }
    return open;
}

fn checkTailCutAllocationFailures(alloc: Allocator) !void {
    const events = [_]Event{
        .{ .text = @constCast("one \x1b[1mtwo\x1b[22m ") },
        .thematic_rule,
        .{ .text = @constCast("\x1b]8;;https://example.com\x1b\\three four\x1b]8;;\x1b\\ five") },
    };
    const cut = try cutToWords(alloc, &events, 4);
    defer freeEventSlice(alloc, cut);
    try std.testing.expectEqual(@as(usize, 3), cut.len);
}

test "a tail cut frees what it built when an allocation fails" {
    // A clone or cut that its list fails to take is freed too.
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkTailCutAllocationFailures, .{});
}

test "a tail cut keeps whole word pieces and closes the style and link it leaves open" {
    const alloc = std.testing.allocator;
    var bold_text = "plain \x1b[1mbold words\x1b[0m end".*;
    var link_text = "see \x1b]8;;https://example.com\x1b\\the link\x1b]8;;\x1b\\ now".*;
    const events = [_]Event{ .{ .text = &bold_text }, .thematic_rule, .{ .text = &link_text } };
    try std.testing.expectEqual(@as(usize, 4 + 1 + 4), wordCount(&events));

    const bold_cut = try cutToWords(alloc, &events, 2);
    defer freeEventSlice(alloc, bold_cut);
    try std.testing.expectEqual(@as(usize, 1), bold_cut.len);
    try std.testing.expectEqualStrings("plain \x1b[1mbold \x1b[0m", bold_cut[0].text);

    const link_cut = try cutToWords(alloc, &events, 4 + 1 + 2);
    defer freeEventSlice(alloc, link_cut);
    try std.testing.expectEqual(@as(usize, 3), link_cut.len);
    try std.testing.expect(link_cut[1] == .thematic_rule);
    try std.testing.expectEqualStrings("see \x1b]8;;https://example.com\x1b\\the \x1b]8;;\x1b\\", link_cut[2].text);

    const whole = try cutToWords(alloc, &events, wordCount(&events));
    defer freeEventSlice(alloc, whole);
    try std.testing.expectEqualStrings(&link_text, whole[2].text);
}

// The cut reads its links by `link_rows`, the one rule of every writer (R1.8).
test "a tail cut leaves out a link close that closes nothing and an opener after its last cell" {
    const alloc = std.testing.allocator;
    var lone_close = ("one " ++ link_rows.link_close ++ "two three").*;
    // A wide character ends the piece before it, so the cut ends right
    // after the opener.
    var trailing_opener = ("one" ++ link_rows.test_link_a ++ "\u{65e5} more").*;
    const cases = [_]struct { text: []u8, words: usize, want: []const u8 }{
        .{ .text = &lone_close, .words = 2, .want = "one two " },
        .{ .text = &trailing_opener, .words = 1, .want = "one" },
    };
    for (cases) |case| {
        const events = [_]Event{.{ .text = case.text }};
        const cut = try cutToWords(alloc, &events, case.words);
        defer freeEventSlice(alloc, cut);
        try std.testing.expectEqualStrings(case.want, cut[0].text);
    }
}

test "a tail cut closes a link that a malformed OSC 8 leaves open" {
    const alloc = std.testing.allocator;
    // `ESC]8;bad` has no second `;`, so the terminal reads it as no link and
    // keeps the link before it open.
    var text = (link_rows.test_link_a ++ "one \x1b]8;bad\x1b\\two three").*;
    const events = [_]Event{.{ .text = &text }};
    const cut = try cutToWords(alloc, &events, 2);
    defer freeEventSlice(alloc, cut);
    try std.testing.expectEqualStrings(link_rows.test_link_a ++ "one \x1b]8;bad\x1b\\two " ++ link_rows.link_close, cut[0].text);
}

test "a tail cut writes no close for an OSC 8 opener with no terminator" {
    // An escape with no terminator runs to the end of the text, so only a
    // cut of the whole text keeps one: the terminal reads it as no link.
    const alloc = std.testing.allocator;
    const text = "see \x1b]8;;https://example.com the";
    const cut = try cutText(alloc, text, textWordCount(text));
    defer alloc.free(cut);
    try std.testing.expectEqualStrings(text, cut);
}

/// Frees every event in `events` and the slice itself.
pub fn freeEventSlice(alloc: Allocator, events: []Event) void {
    for (events) |*event| event.deinit(alloc);
    alloc.free(events);
}

pub const renderCodeBlockPayload = block_render.renderCodeBlockPayload;
pub const renderTablePayload = block_render.renderTablePayload;
pub const writeTableHeaderCell = block_render.writeTableHeaderCell;

pub fn parseTablePayload(alloc: Allocator, buf: []const u8) !payload.TablePayload {
    return block_render.parseTablePayload(alloc, buf, &link_id_counter);
}

test "assistant presentation event clone owns nested payloads" {
    const alloc = std.testing.allocator;

    var text_source = [_]u8{ 'o', 'k' };
    var text = try (Event{ .text = &text_source }).clone(alloc);
    defer text.deinit(alloc);
    text_source[0] = 'x';
    try std.testing.expectEqualStrings("ok", text.text);

    var block_source = [_]u8{ 'z', 'i', 'g' };
    var block = try (Event{ .code_block = .{
        .language = @constCast("zig"),
        .code = &block_source,
    } }).clone(alloc);
    defer block.deinit(alloc);
    block_source[0] = 'b';
    try std.testing.expectEqualStrings("zig", block.code_block.language);
    try std.testing.expectEqualStrings("zig", block.code_block.code);
    try std.testing.expect(block.code_block.last_line_has_lf);

    var open_block = try (CodeBlockPayload{
        .language = @constCast("zig"),
        .code = &block_source,
        .last_line_has_lf = false,
    }).clone(alloc);
    defer open_block.deinit(alloc);
    try std.testing.expect(!open_block.last_line_has_lf);

    var table = try parseTablePayload(alloc, "| Name |\n|---|\n| api |\n");
    defer table.deinit(alloc);
    const source_cell = table.rows[1].cells[0].ptr;
    var table_event = try (Event{ .table = table }).clone(alloc);
    defer table_event.deinit(alloc);
    try std.testing.expectEqualStrings("api", table_event.table.rows[1].cells[0]);
    try std.testing.expect(table_event.table.rows[1].cells[0].ptr != source_cell);
    try std.testing.expect(!(Event{ .text = @constCast("text") }).requiresTextDrain());
    try std.testing.expect((Event{ .table = table }).requiresTextDrain());
    try std.testing.expect(@as(Event, .thematic_rule).requiresTextDrain());
    try std.testing.expectEqual(@as(usize, 1), @as(Event, .thematic_rule).retainedByteCount());
}

const isPipeLine = bp.isPipeLine;
const max_link_url_bytes = ansi.max_link_url_bytes;
const horizontal_rule_width = ansi.horizontal_rule_width;
const dim_open = ansi.dim_open;
const dim_close = ansi.dim_close;
const table_horiz = ansi.table_horiz;

const Footnote = struct {
    label: []u8,
    number: ?usize = null,
    body: std.ArrayList(u8) = .empty,
    has_definition: bool = false,

    fn deinit(self: *Footnote, alloc: Allocator) void {
        alloc.free(self.label);
        self.body.deinit(alloc);
    }
};

const ActiveFootnote = struct {
    index: usize,
    append_body: bool,
};

/// An ordered list item whose number was padded to right-align its marker.
/// Source lines indented to `content_column` belong to the item and move
/// right by `shift`, the padding of this item and the items it is nested in.
const OpenOrderedItem = struct {
    content_column: usize,
    shift: usize,
};

pub const FileTargets = @import("../file_links/file_links.zig").Targets;
pub const prepareFileLinks = inline_render.prepareFileLinks;

pub const MarkdownProcessor = struct {
    file_links: ?*const FileTargets = null,
    line_buf: std.ArrayList(u8) = .empty,
    /// Incremental O(1)-per-byte lookahead state for `line_buf`.
    open_line_lookahead: bp.PendingLineLookahead = .empty,
    /// The current line with its control sequences written as visible text.
    safe_line: std.ArrayList(u8) = .empty,
    pending_top_level_line: std.ArrayList(u8) = .empty,
    pipe_buf: std.ArrayList(u8) = .empty,
    code_buf: std.ArrayList(u8) = .empty,
    code_language: std.ArrayList(u8) = .empty,
    in_code_block: bool = false,
    /// Set for fenced blocks; null while inside an indented code block.
    code_fence: ?bp.CodeFence = null,
    code_last_line_has_lf: bool = false,
    in_pipe_block: bool = false,
    pipe_last_line_has_lf: bool = false,
    active_blockquote: ?bp.BlockquotePrefix = null,
    lazy_blockquote_credit_bytes: usize = ansi.max_lazy_blockquote_credit_bytes,
    active_definition: bool = false,
    footnotes: std.ArrayList(Footnote) = .empty,
    active_footnote: ?ActiveFootnote = null,
    /// Preview clone only: how the open line renders. Committed text stays committed.
    open_line_mode: inline_render.Mode = .committed,
    /// Preview clone only: the footnote whose last body line is still open.
    open_body_note: ?usize = null,
    /// Preview clone only: the line index of a header row the preview completes while it is open.
    open_pipe_row: ?usize = null,
    /// Preview clone only: set when an open-end rule changes the open line.
    open_end_fired: bool = false,
    /// Where new OSC 8 link ids come from. A preview points it at its own counter, so the shared counter never moves.
    link_ids: *u32 = &link_id_counter,
    next_footnote_number: usize = 0,
    previous_line_was_blank: bool = true,
    /// Innermost last; each entry's shift already includes its parents'.
    open_ordered_items: std.ArrayList(OpenOrderedItem) = .empty,

    pub fn deinit(self: *MarkdownProcessor, alloc: Allocator) void {
        self.line_buf.deinit(alloc);
        self.safe_line.deinit(alloc);
        self.pending_top_level_line.deinit(alloc);
        self.pipe_buf.deinit(alloc);
        self.code_buf.deinit(alloc);
        self.code_language.deinit(alloc);
        self.deinitFootnotes(alloc);
        self.open_ordered_items.deinit(alloc);
    }

    pub fn reset(self: *MarkdownProcessor, alloc: Allocator) void {
        self.line_buf.clearAndFree(alloc);
        self.open_line_lookahead = .empty;
        self.safe_line.clearAndFree(alloc);
        self.pending_top_level_line.clearAndFree(alloc);
        self.pipe_buf.clearAndFree(alloc);
        self.code_buf.clearAndFree(alloc);
        self.code_language.clearAndFree(alloc);
        self.deinitFootnotes(alloc);
        self.open_ordered_items.clearAndFree(alloc);
        self.in_code_block = false;
        self.code_fence = null;
        self.code_last_line_has_lf = false;
        self.in_pipe_block = false;
        self.pipe_last_line_has_lf = false;
        self.active_blockquote = null;
        self.lazy_blockquote_credit_bytes = ansi.max_lazy_blockquote_credit_bytes;
        self.active_definition = false;
        self.active_footnote = null;
        self.next_footnote_number = 0;
        self.previous_line_was_blank = true;
    }

    /// A deep copy of the held state, so flushing the copy never touches this processor.
    fn cloneForPreview(self: *const MarkdownProcessor, alloc: Allocator, link_ids: *u32) !MarkdownProcessor {
        var copy = MarkdownProcessor{
            .link_ids = link_ids,
            .file_links = self.file_links,
            .open_line_lookahead = self.open_line_lookahead,
            .in_code_block = self.in_code_block,
            .code_fence = self.code_fence,
            .code_last_line_has_lf = self.code_last_line_has_lf,
            .in_pipe_block = self.in_pipe_block,
            .pipe_last_line_has_lf = self.pipe_last_line_has_lf,
            .active_blockquote = self.active_blockquote,
            .lazy_blockquote_credit_bytes = self.lazy_blockquote_credit_bytes,
            .active_definition = self.active_definition,
            .active_footnote = self.active_footnote,
            .next_footnote_number = self.next_footnote_number,
            .previous_line_was_blank = self.previous_line_was_blank,
        };
        errdefer copy.deinit(alloc);
        try copy.line_buf.appendSlice(alloc, self.line_buf.items);
        try copy.pending_top_level_line.appendSlice(alloc, self.pending_top_level_line.items);
        try copy.pipe_buf.appendSlice(alloc, self.pipe_buf.items);
        try copy.code_buf.appendSlice(alloc, self.code_buf.items);
        try copy.code_language.appendSlice(alloc, self.code_language.items);
        try copy.open_ordered_items.appendSlice(alloc, self.open_ordered_items.items);
        for (self.footnotes.items) |note| {
            const label = try alloc.dupe(u8, note.label);
            copy.footnotes.append(alloc, .{
                .label = label,
                .number = note.number,
                .has_definition = note.has_definition,
            }) catch |err| {
                alloc.free(label);
                return err;
            };
            const body = &copy.footnotes.items[copy.footnotes.items.len - 1].body;
            try body.appendSlice(alloc, note.body.items);
        }
        return copy;
    }

    /// Renders what the held text would commit, as the events a flush of this
    /// processor produces, without changing this processor
    /// (tests/tla/assistant_stream/StreamTail.tla CommittedIsPrefixOfFinal). The
    /// caller owns the events appended to `tail`.
    pub fn renderProvisional(
        self: *const MarkdownProcessor,
        alloc: Allocator,
        tail: *std.ArrayList(Event),
    ) !ProvisionalResult {
        return self.renderProvisionalWithPolicy(alloc, tail, .decided);
    }

    /// Reports progress for a code block or markdown table currently held off
    /// the provisional tail until it closes (`UI-3.6`), or `null` when prose is
    /// streaming normally.
    pub fn heldBlockProgress(self: *const MarkdownProcessor) ?types.HeldBlockProgress {
        if (self.in_code_block) {
            const committed_lines = std.mem.count(u8, self.code_buf.items, "\n");
            const partial = self.line_buf.items;
            const has_open_line = partial.len > 0 and !couldBeClosingFencePrefix(partial, self.code_fence);
            return .{ .kind = .code, .lines = committed_lines + @intFromBool(has_open_line) };
        }
        if (self.in_pipe_block and bp.isValidTable(self.pipe_buf.items)) {
            const committed_rows = std.mem.count(u8, self.pipe_buf.items, "\n");
            const partial = self.line_buf.items;
            const has_open_row = partial.len > 0 and bp.isPipeLine(partial);
            return .{ .kind = .table, .lines = committed_rows + @intFromBool(has_open_row) };
        }
        return null;
    }

    /// Discards an unclosed, undrawn held code block or table on a recovery
    /// retry (`beginRecoveryAttempt`), leaving any earlier committed prose
    /// Safe snapshot of the currently held code block or confirmed table,
    /// used to ship O(new bytes) cancel-freeze deltas without re-parsing.
    /// `committed` already passed `handleModelLine` (`appendTerminalSafeText`);
    /// `open_line` is escaped with the exact same encoding (plus fence/code
    /// indent stripping) so model-controlled terminal escapes can never reach
    /// the terminal on cancel or exit.
    pub const HeldBlockRaw = struct {
        kind: types.HeldBlockProgress.Kind,
        language: []const u8,
        committed: []const u8,
        open_line: []u8,

        pub fn deinit(self: *HeldBlockRaw, alloc: Allocator) void {
            if (self.open_line.len > 0) alloc.free(self.open_line);
            self.* = undefined;
        }
    };

    pub fn heldBlockRaw(self: *const MarkdownProcessor, alloc: Allocator) !?HeldBlockRaw {
        if (self.in_code_block) {
            const partial = withoutIncompleteUtf8(self.line_buf.items);
            const open_line: []u8 = if (partial.len == 0 or self.isPartialClosingFence(partial))
                &.{}
            else blk: {
                var safe: std.ArrayList(u8) = .empty;
                defer safe.deinit(alloc);
                try text_utils.appendTerminalSafeText(alloc, &safe, partial);
                const stripped: []const u8 = if (self.code_fence) |fence|
                    bp.stripFenceIndent(safe.items, fence.indent)
                else if (bp.hasIndentedCodePrefix(safe.items))
                    bp.deindentCodeLine(safe.items)
                else
                    // Inside an indented code block, a non-indented partial
                    // line is not part of the block (either <4 leading spaces
                    // or prose that will close the block on '\n'); leave it
                    // out of the snapshot until normal line handling runs.
                    "";
                break :blk if (stripped.len > 0) try alloc.dupe(u8, stripped) else &.{};
            };
            return .{
                .kind = .code,
                .language = self.code_language.items,
                .committed = self.code_buf.items,
                .open_line = open_line,
            };
        }
        if (self.in_pipe_block and bp.isValidTable(self.pipe_buf.items)) {
            const partial = withoutIncompleteUtf8(self.line_buf.items);
            const open_line: []u8 = if (partial.len > 0 and bp.isPipeLine(partial))
                try text_utils.dupeTerminalSafeText(alloc, partial)
            else
                &.{};
            return .{
                .kind = .table,
                .language = "",
                .committed = self.pipe_buf.items,
                .open_line = open_line,
            };
        }
        return null;
    }

    fn isPartialClosingFence(self: *const MarkdownProcessor, line: []const u8) bool {
        const fence = self.code_fence orelse return false;
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (trimmed.len == 0 or trimmed.len > fence.run + 8) return false;
        if (line.len - trimmed.len > fence.indent + 3) return false;
        var count: usize = 0;
        while (count < trimmed.len and trimmed[count] == fence.marker) : (count += 1) {}
        if (count == 0) return false;
        return std.mem.trim(u8, trimmed[count..], " \t\r").len == 0;
    }

    /// Finalizes buffered held table markdown into a semantic `TablePayload`
    /// for synchronous cancel-freeze on the UI thread (`freezeAssistantTail`).
    pub fn parseHeldTableForFreeze(alloc: Allocator, raw_table: []const u8) !?TablePayload {
        if (raw_table.len == 0) return null;
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        const Capture = struct {
            alloc: Allocator,
            table: ?TablePayload = null,
            fn deliver(ctx: *anyopaque, table_payload: TablePayload, _: *std.ArrayList(u8)) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (self.table) |*prev| prev.deinit(self.alloc);
                self.table = table_payload;
            }
        };
        var capture = Capture{ .alloc = alloc };
        errdefer if (capture.table) |*prev| prev.deinit(alloc);
        const table_completion = TableCompletion{
            .ctx = &capture,
            .deliver = Capture.deliver,
        };
        try processor.pushWithCompletions(alloc, raw_table, &out, .{ .table = &table_completion });
        try processor.flushWithCompletions(alloc, &out, .{ .table = &table_completion });
        return capture.table;
    }

    /// untouched.
    pub fn discardHeldBlock(self: *MarkdownProcessor) void {
        if (self.in_code_block) {
            self.code_buf.clearRetainingCapacity();
            self.code_language.clearRetainingCapacity();
            self.line_buf.clearRetainingCapacity();
            self.open_line_lookahead = .empty;
            self.in_code_block = false;
            self.code_fence = null;
            self.code_last_line_has_lf = false;
        }
        if (self.in_pipe_block) {
            self.pipe_buf.clearRetainingCapacity();
            self.line_buf.clearRetainingCapacity();
            self.open_line_lookahead = .empty;
            self.in_pipe_block = false;
            self.pipe_last_line_has_lf = false;
        }
    }

    /// Renders what the held text would show under `open_line_preview`, without
    /// changing this processor. `.decided` holds unfinished marks and the open
    /// line's last word (`fx ask`); `.live` shows safe partial words and
    /// open-end formatted Markdown for the interactive TUI. The caller owns the
    /// events appended to `tail`.
    pub fn renderProvisionalWithPolicy(
        self: *const MarkdownProcessor,
        alloc: Allocator,
        tail: *std.ArrayList(Event),
        open_line_preview: OpenLinePreview,
    ) !ProvisionalResult {
        // Hold open code blocks and confirmed markdown tables (header +
        // delimiter seen) completely off the provisional tail until they close
        // (or flush at EOF / cancel), so every drawn code/table row is final on
        // first paint (UI-3.6). Prose after an open table stays behind it until
        // the table commits so output order never inverts.
        if (self.in_code_block) {
            return .{ .open_end_applied = true };
        }
        if (self.in_pipe_block and bp.isValidTable(self.pipe_buf.items)) {
            return .{ .open_end_applied = true };
        }
        const first = tail.items.len;
        errdefer deinitEventsFrom(alloc, tail, first);
        var preview_link_id = self.link_ids.*;
        var preview = try self.cloneForPreview(alloc, &preview_link_id);
        defer preview.deinit(alloc);
        preview.open_line_mode = .{ .open_end = &preview.open_end_fired };
        var result = ProvisionalResult{};
        var collector = EventCollector{ .alloc = alloc, .events = tail };
        const completions = collector.completions();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        {
            const held_bytes = preview.line_buf.items.len;
            const held_pipe_rows = preview.in_pipe_block;
            if (open_line_preview == .live) dropTrailingCarriageReturn(&preview.line_buf);
            dropIncompleteUtf8(&preview.line_buf);
            const table_row = try opensTableRowSafe(alloc, &preview);
            if (held_pipe_rows) {
                // Only one unconfirmed pipe line is buffered so far (no
                // delimiter row yet). Keep holding a pipe-starting header only
                // while the open line is empty or still looks like a delimiter
                // row; any prose line (or a line that does not start with `|`)
                // releases as plain prose immediately.
                const header_starts_with_pipe = isSingleHeaderLine(preview.pipe_buf.items) and
                    startsWithPipe(std.mem.trimEnd(u8, preview.pipe_buf.items, "\n"));
                if (header_starts_with_pipe and (preview.line_buf.items.len == 0 or table_row)) {
                    return .{ .open_end_applied = true };
                }
                try preview.finalizePipeBlock(alloc, &out, completions.table);
            }
            if (preview.line_buf.items.len != held_bytes) result.open_end_applied = true;
            if (!held_pipe_rows and table_row) {
                // Hold an opening pipe line until the next line decides whether
                // it starts a table or plain prose, never flashing a fake box.
                preview.line_buf.clearRetainingCapacity();
                result.open_end_applied = true;
            } else {
                switch (open_line_preview) {
                    .decided => {
                        // The open line shows only what later bytes cannot change, so no
                        // shown word changes its style or kind.
                        try preview.makeOpenLineTerminalSafe(alloc);
                        const shown_bytes = preview.line_buf.items.len;
                        preview.line_buf.shrinkRetainingCapacity(try inline_render.decidedOpenLength(alloc, preview.line_buf.items));
                        if (preview.line_buf.items.len != shown_bytes) result.open_end_applied = true;
                        // What is left is decided, so it renders as committed text does.
                        preview.open_line_mode = .committed;
                    },
                    .live => {
                        // Keep all safe complete characters and render unfinished
                        // Markdown through `open_end` rules so partial words and
                        // formatted runs show without waiting for a space or finish.
                    },
                }
                hideOpenCodeFenceLine(&preview, &result);
                hideOpenIndentedCodeLine(&preview, &result);
            }
            hideBlockMarkersOnlyLine(&preview, &result);
        }
        try preview.flushWithCompletions(alloc, &out, completions);
        try collector.appendPendingText(&out);
        result.open_end_applied = result.open_end_applied or preview.open_end_fired;
        return result;
    }

    /// True when a held pipe block takes `line` as one more row: a pipe line
    /// that fits under the pipe buffer cap. Any other line ends the block first.
    fn pipeBlockTakes(self: *const MarkdownProcessor, line: []const u8) bool {
        return bp.isPipeLine(line) and self.pipeBlockHasRoom(line.len);
    }

    /// True when a line of `line_bytes` bytes fits after the held pipe rows
    /// under the pipe buffer cap.
    fn pipeBlockHasRoom(self: *const MarkdownProcessor, line_bytes: usize) bool {
        return self.pipe_buf.items.len < ansi.max_pipe_buffer_bytes and
            line_bytes < ansi.max_pipe_buffer_bytes - self.pipe_buf.items.len;
    }

    /// True when `line` goes on the footnote body being read, which the line
    /// handler checks before any pipe line or other block.
    fn continuesFootnote(self: *const MarkdownProcessor, line: []const u8) bool {
        return self.active_footnote != null and bp.footnoteContinuationBody(line) != null;
    }

    /// The mode for a line: a finished line commits as it is, and the open line of the preview is open text.
    fn inlineMode(self: *const MarkdownProcessor, line_has_lf: bool) inline_render.Mode {
        return if (line_has_lf) .committed else self.open_line_mode;
    }

    /// Marks the footnote body whose last line is the open line, so the preview renders it as open text.
    fn markOpenBodyLine(self: *MarkdownProcessor, line_has_lf: bool) void {
        const active = self.active_footnote orelse return;
        if (!line_has_lf and active.append_body) self.open_body_note = active.index;
    }

    /// The held table rows that the stream has not finished. Committed text has none.
    fn openRows(self: *const MarkdownProcessor) block_render.OpenRows {
        if (!self.open_line_mode.isOpenEnd()) return .{};
        if (self.open_pipe_row) |first| return .{ .first = first, .mode = self.open_line_mode };
        if (self.pipe_last_line_has_lf) return .{};
        const lines = std.mem.count(u8, self.pipe_buf.items, "\n");
        return .{ .first = lines -| 1, .mode = self.open_line_mode };
    }

    pub fn push(self: *MarkdownProcessor, alloc: Allocator, input: []const u8, out: *std.ArrayList(u8)) !void {
        try self.pushWithCompletions(alloc, input, out, .{});
    }

    pub fn pushWithTableCompletion(
        self: *MarkdownProcessor,
        alloc: Allocator,
        input: []const u8,
        out: *std.ArrayList(u8),
        completion: ?*const payload.TableCompletion,
    ) !void {
        try self.pushWithCompletions(alloc, input, out, .{ .table = completion });
    }

    pub fn pushWithCompletions(
        self: *MarkdownProcessor,
        alloc: Allocator,
        input: []const u8,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        for (input) |byte| {
            if (byte == '\n') {
                const line_end = self.line_buf.items.len - @intFromBool(
                    self.line_buf.items.len > 0 and self.line_buf.items[self.line_buf.items.len - 1] == '\r',
                );
                try self.handleModelLine(alloc, self.line_buf.items[0..line_end], true, out, completions);
                self.line_buf.clearRetainingCapacity();
                self.open_line_lookahead = .empty;
            } else {
                try self.line_buf.append(alloc, byte);
                self.open_line_lookahead = self.open_line_lookahead.advance(byte);
                if (completions.thematic_rule != null and
                    self.pending_top_level_line.items.len > 0 and
                    !self.open_line_lookahead.couldWait())
                {
                    self.active_definition = false;
                    try self.flushPendingTopLevelLine(alloc, out);
                }
            }
        }
    }

    pub fn flush(self: *MarkdownProcessor, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        try self.flushWithCompletions(alloc, out, .{});
    }

    pub fn flushWithTableCompletion(
        self: *MarkdownProcessor,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        completion: ?*const payload.TableCompletion,
    ) !void {
        try self.flushWithCompletions(alloc, out, .{ .table = completion });
    }

    pub fn flushWithCompletions(
        self: *MarkdownProcessor,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        defer self.active_blockquote = null;
        defer self.lazy_blockquote_credit_bytes = ansi.max_lazy_blockquote_credit_bytes;
        defer self.active_definition = false;
        defer self.active_footnote = null;
        defer self.open_ordered_items.clearRetainingCapacity();
        const had_partial_line = self.line_buf.items.len > 0;
        const len_before = out.items.len;
        if (self.line_buf.items.len > 0) {
            try self.handleModelLine(alloc, self.line_buf.items, false, out, completions);
            self.line_buf.clearRetainingCapacity();
            self.open_line_lookahead = .empty;
        }
        try self.flushPendingTopLevelLine(alloc, out);
        if (had_partial_line and out.items.len > len_before and out.items[out.items.len - 1] == '\n') {
            out.items.len -= 1;
        }
        if (self.in_pipe_block) try self.finalizePipeBlock(alloc, out, completions.table);
        if (self.in_code_block) {
            try self.finalizeCodeBlock(alloc, out, completions.code);
            self.in_code_block = false;
            self.code_fence = null;
        }
        try self.flushFootnotes(alloc, out);
    }

    /// Renders one line of model text. Control bytes, C1 controls, and invalid
    /// UTF-8 become visible text such as `\x1b[2J` first, so a reply can never
    /// clear the screen, erase scrollback, or switch the terminal's screen.
    /// Joiners and other invisible format characters stay, since emoji
    /// sequences and some scripts need them.
    fn handleModelLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        // Refill after handling a complete line so `.decided` truncation matches commit (`tests/tla/assistant_stream/StreamTail.tla` NoUnfinalCell).
        defer if (line_has_lf) {
            const gain = (line.len +| 1) *| ansi.max_lazy_blockquote_prefix_multiplier;
            self.lazy_blockquote_credit_bytes = @min(ansi.max_lazy_blockquote_credit_bytes, self.lazy_blockquote_credit_bytes +| gain);
        };
        self.safe_line.clearRetainingCapacity();
        try text_utils.appendTerminalSafeText(alloc, &self.safe_line, line);
        try self.handleLine(alloc, self.safe_line.items, line_has_lf, out, completions);
    }

    /// Replaces the open line with the copy that `handleModelLine` renders.
    /// The copy holds no control byte and no invalid UTF-8, so the copy that
    /// `handleModelLine` makes of it later is the same bytes.
    fn makeOpenLineTerminalSafe(self: *MarkdownProcessor, alloc: Allocator) !void {
        self.safe_line.clearRetainingCapacity();
        try text_utils.appendTerminalSafeText(alloc, &self.safe_line, self.line_buf.items);
        std.mem.swap(std.ArrayList(u8), &self.line_buf, &self.safe_line);
    }

    fn handleLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        const fs = self.footnoteSink();
        defer self.previous_line_was_blank = tu.isBlankMarkdownLine(line);

        if (self.in_code_block) {
            self.active_definition = false;
            if (self.code_fence) |fence| {
                if (bp.closesCodeFence(line, fence)) {
                    try self.finalizeCodeBlock(alloc, out, completions.code);
                    self.in_code_block = false;
                    self.code_fence = null;
                    return;
                }
            } else if (!tu.isBlankMarkdownLine(line) and !bp.hasIndentedCodePrefix(line)) {
                try self.finalizeCodeBlock(alloc, out, completions.code);
                self.in_code_block = false;
                try self.handleLine(alloc, line, line_has_lf, out, completions);
                return;
            }
            const code_line = if (self.code_fence) |fence|
                bp.stripFenceIndent(line, fence.indent)
            else if (!tu.isBlankMarkdownLine(line))
                bp.deindentCodeLine(line)
            else
                line;
            try self.appendCodeLine(alloc, code_line, line_has_lf, out, completions.code);
            return;
        }

        if (self.in_pipe_block) {
            self.active_definition = false;
            if (self.pipeBlockTakes(line)) {
                try self.pipe_buf.appendSlice(alloc, line);
                try self.pipe_buf.append(alloc, '\n');
                self.pipe_last_line_has_lf = line_has_lf;
                return;
            }
            try self.finalizePipeBlock(alloc, out, completions.table);
        }

        if (self.active_footnote) |active| {
            if (bp.footnoteContinuationBody(line)) |body| {
                if (active.append_body) {
                    var note = &self.footnotes.items[active.index];
                    try note.body.append(alloc, '\n');
                    try note.body.appendSlice(alloc, body);
                    self.markOpenBodyLine(line_has_lf);
                }
                return;
            }
            self.active_footnote = null;
        }

        if (bp.parseFootnoteDefinition(line)) |definition| {
            self.active_definition = false;
            try self.flushPendingTopLevelLine(alloc, out);
            try self.beginFootnoteDefinition(alloc, definition);
            self.markOpenBodyLine(line_has_lf);
            return;
        }

        if (completions.thematic_rule != null and self.pending_top_level_line.items.len > 0) {
            if (bp.parseSetextUnderline(line)) |level| {
                self.active_definition = false;
                try block_render.writeHeading(alloc, level, tu.withoutTerminalHardBreakMarker(self.pending_top_level_line.items, true), out, &fs, self.link_ids, .committed);
                try out.append(alloc, '\n');
                self.pending_top_level_line.clearRetainingCapacity();
                return;
            }
            if (bp.definitionMarkerBody(line)) |body| {
                try self.flushPendingTopLevelLine(alloc, out);
                try block_render.writeDefinitionLine(alloc, body, line_has_lf, out, &fs, self.link_ids, self.inlineMode(line_has_lf));
                self.active_definition = true;
                return;
            }
            self.active_definition = false;
            try self.flushPendingTopLevelLine(alloc, out);
        }

        if (self.active_blockquote) |blockquote| {
            self.active_definition = false;
            if (bp.isLazyBlockquoteContinuation(line)) {
                const prefix_bytes = block_render.blockquotePrefixBytes(blockquote);
                if (prefix_bytes <= self.lazy_blockquote_credit_bytes) {
                    self.lazy_blockquote_credit_bytes -= prefix_bytes;
                    try block_render.writeBlockquoteLine(alloc, blockquote, line, line_has_lf, out, &fs, self.link_ids, self.inlineMode(line_has_lf));
                    try out.append(alloc, '\n');
                    return;
                }
            }
            self.active_blockquote = null;
        }

        // An indented list marker continues a list, except that a plus sign in
        // indented-code position stays code so diff-style lines are preserved.
        const indented_list_item = bp.hasIndentedCodePrefix(line) and
            (bp.parseUnorderedList(line) != null or bp.parseOrderedList(line) != null);
        const plus_in_code_position = indented_list_item and self.previous_line_was_blank and tu.leftTrim(line)[0] == '+';
        if (indented_list_item and !plus_in_code_position) {
            self.active_definition = false;
            try self.processLine(alloc, line, line_has_lf, out);
            try out.append(alloc, '\n');
            return;
        }

        if (self.previous_line_was_blank and bp.hasIndentedCodePrefix(line)) {
            self.active_definition = false;
            self.in_code_block = true;
            self.code_fence = null;
            self.code_language.clearRetainingCapacity();
            try self.appendCodeLine(alloc, bp.deindentCodeLine(line), line_has_lf, out, completions.code);
            return;
        }

        if (!self.in_code_block and bp.isPipeLine(line)) {
            self.active_definition = false;
            self.in_pipe_block = true;
            try self.pipe_buf.appendSlice(alloc, line);
            try self.pipe_buf.append(alloc, '\n');
            self.pipe_last_line_has_lf = line_has_lf;
            return;
        }

        if (bp.parseCodeFence(line)) |fence| {
            self.active_definition = false;
            self.in_code_block = true;
            self.code_fence = fence;
            self.code_language.clearRetainingCapacity();
            try self.code_language.appendSlice(alloc, bp.codeFenceLanguage(line));
            return;
        }

        if (self.active_definition) {
            if (bp.definitionMarkerBody(line)) |body| {
                try block_render.writeDefinitionLine(alloc, body, line_has_lf, out, &fs, self.link_ids, self.inlineMode(line_has_lf));
                return;
            }
        }
        self.active_definition = false;

        if (line_has_lf and completions.thematic_rule != null and bp.isSetextCandidate(line)) {
            try self.pending_top_level_line.appendSlice(alloc, line);
            return;
        }

        if (bp.isHorizontalRule(line)) {
            if (completions.thematic_rule) |completion| {
                try completion.deliver(completion.ctx, out);
                return;
            }
        }

        try self.processLine(alloc, line, line_has_lf, out);
        try out.append(alloc, '\n');
    }

    fn appendCodeLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
        completion: ?*const payload.CodeBlockCompletion,
    ) !void {
        if (completion != null) {
            if (!line_has_lf and line.len == 0) return;
            try self.code_buf.appendSlice(alloc, line);
            try self.code_buf.append(alloc, '\n');
            self.code_last_line_has_lf = line_has_lf;
            return;
        }
        try self.processLine(alloc, line, line_has_lf, out);
        try out.append(alloc, '\n');
    }

    fn flushPendingTopLevelLine(self: *MarkdownProcessor, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        if (self.pending_top_level_line.items.len == 0) return;
        try self.processLine(alloc, self.pending_top_level_line.items, true, out);
        try out.append(alloc, '\n');
        self.pending_top_level_line.clearRetainingCapacity();
    }

    fn processLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
    ) !void {
        const fs = self.footnoteSink();
        if (self.in_code_block) {
            try ansi.writeMarked(alloc, out, shared_theme.current().rule_open, ansi.vertical_rule_prefix, .dim);
            try out.appendSlice(alloc, line);
            return;
        }

        const shift = self.orderedItemShift(line);

        if (bp.isHorizontalRule(line)) {
            try ansi.writeHorizontalRule(alloc, out);
            return;
        }

        if (bp.parseHeader(tu.withoutTerminalHardBreakMarker(line, line_has_lf))) |header| {
            try block_render.writeHeading(alloc, header.level, header.content, out, &fs, self.link_ids, self.inlineMode(line_has_lf));
            return;
        }

        if (bp.parseBlockquote(line)) |parsed| {
            const blockquote = bp.BlockquotePrefix{
                .indent = shift + parsed.indent.len,
                .depth = parsed.depth,
            };
            self.active_blockquote = if (bp.isBlockquoteParagraph(parsed.content)) blockquote else null;
            try block_render.writeBlockquoteLine(alloc, blockquote, parsed.content, line_has_lf, out, &fs, self.link_ids, self.inlineMode(line_has_lf));
            return;
        }

        try out.appendNTimes(alloc, ' ', shift);
        if (try block_render.writeListLine(alloc, line, line_has_lf, .right_aligned, out, &fs, self.link_ids, self.inlineMode(line_has_lf))) {
            if (bp.parseOrderedList(line)) |item| {
                try self.open_ordered_items.append(alloc, .{
                    .content_column = item.indent.len + item.marker.len + 1,
                    .shift = shift + block_render.orderedMarkerPad(item.marker),
                });
            }
            return;
        }

        try inline_render.writeInline(alloc, tu.withoutTerminalHardBreakMarker(line, line_has_lf), out, &fs, self.link_ids, self.inlineMode(line_has_lf));
    }

    /// Returns how far padded ordered markers move `line`, first closing the
    /// open items it is not indented into. Blank lines keep items open.
    fn orderedItemShift(self: *MarkdownProcessor, line: []const u8) usize {
        if (tu.isBlankMarkdownLine(line)) return 0;
        const indent = line.len - tu.leftTrim(line).len;
        while (self.open_ordered_items.last()) |item| {
            if (indent >= item.content_column) return item.shift;
            _ = self.open_ordered_items.pop();
        }
        return 0;
    }

    fn finalizePipeBlock(
        self: *MarkdownProcessor,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        completion: ?*const payload.TableCompletion,
    ) !void {
        const fs = self.footnoteSink();
        defer {
            self.pipe_buf.clearRetainingCapacity();
            self.in_pipe_block = false;
            self.pipe_last_line_has_lf = false;
        }

        if (bp.isValidTable(self.pipe_buf.items)) {
            if (completion) |sink| {
                var table = try block_render.parseTablePayloadWithFootnotes(alloc, self.pipe_buf.items, &fs, self.link_ids, self.openRows());
                var delivered = false;
                errdefer if (!delivered) table.deinit(alloc);
                try sink.deliver(sink.ctx, table, out);
                delivered = true;
                return;
            }
            try block_render.renderTable(alloc, self.pipe_buf.items, out, &fs, self.link_ids, self.openRows());
            return;
        }

        var start: usize = 0;
        while (start < self.pipe_buf.items.len) {
            const end = std.mem.findScalarPos(u8, self.pipe_buf.items, start, '\n') orelse self.pipe_buf.items.len;
            const line_has_lf = if (end + 1 == self.pipe_buf.items.len) self.pipe_last_line_has_lf else true;
            try self.processLine(alloc, self.pipe_buf.items[start..end], line_has_lf, out);
            if (line_has_lf) try out.append(alloc, '\n');
            start = end + 1;
        }
    }

    fn finalizeCodeBlock(
        self: *MarkdownProcessor,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        completion: ?*const payload.CodeBlockCompletion,
    ) !void {
        defer {
            self.code_buf.clearRetainingCapacity();
            self.code_language.clearRetainingCapacity();
            self.code_last_line_has_lf = false;
        }

        const sink = completion orelse return;
        var language: ?[]u8 = try alloc.dupe(u8, self.code_language.items);
        errdefer if (language) |owned| alloc.free(owned);
        const code = try alloc.dupe(u8, self.code_buf.items);
        var block = payload.CodeBlockPayload{
            .language = language.?,
            .code = code,
            .last_line_has_lf = self.code_buf.items.len == 0 or self.code_last_line_has_lf,
        };
        language = null;
        var delivered = false;
        errdefer if (!delivered) block.deinit(alloc);
        try sink.deliver(sink.ctx, block, out);
        delivered = true;
    }

    fn deinitFootnotes(self: *MarkdownProcessor, alloc: Allocator) void {
        for (self.footnotes.items) |*note| note.deinit(alloc);
        self.footnotes.clearAndFree(alloc);
    }

    fn findOrAppendFootnote(self: *MarkdownProcessor, alloc: Allocator, label: []const u8) !usize {
        for (self.footnotes.items, 0..) |note, index| {
            if (std.mem.eql(u8, note.label, label)) return index;
        }

        const owned_label = try alloc.dupe(u8, label);
        errdefer alloc.free(owned_label);
        try self.footnotes.append(alloc, .{ .label = owned_label });
        return self.footnotes.items.len - 1;
    }

    fn footnoteSink(self: *MarkdownProcessor) payload.FootnoteSink {
        return .{ .ctx = self, .register = registerFootnoteThunk, .file_links = self.file_links };
    }

    fn registerFootnoteReference(self: *MarkdownProcessor, alloc: Allocator, label: []const u8) !usize {
        const index = try self.findOrAppendFootnote(alloc, label);
        if (self.footnotes.items[index].number == null) {
            self.next_footnote_number += 1;
            self.footnotes.items[index].number = self.next_footnote_number;
        }
        return self.footnotes.items[index].number.?;
    }

    fn beginFootnoteDefinition(
        self: *MarkdownProcessor,
        alloc: Allocator,
        definition: bp.ParsedFootnoteDefinition,
    ) !void {
        const index = try self.findOrAppendFootnote(alloc, definition.label);
        const note = &self.footnotes.items[index];
        if (note.has_definition) {
            self.active_footnote = .{ .index = index, .append_body = false };
            return;
        }
        try note.body.appendSlice(alloc, definition.body);
        note.has_definition = true;
        self.active_footnote = .{ .index = index, .append_body = true };
    }

    fn flushFootnotes(self: *MarkdownProcessor, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        const fs = self.footnoteSink();
        defer self.deinitFootnotes(alloc);
        defer self.next_footnote_number = 0;

        var has_note = false;
        for (self.footnotes.items) |note| {
            if (note.number != null and note.has_definition) {
                has_note = true;
                break;
            }
        }
        if (!has_note) return;

        while (out.items.len > 0 and out.items[out.items.len - 1] == '\n') {
            out.items.len -= 1;
        }
        if (out.items.len > 0) {
            try out.appendSlice(alloc, "\n\n");
        } else {
            try out.append(alloc, '\n');
        }

        var number: usize = 1;
        while (number <= self.next_footnote_number) : (number += 1) {
            for (self.footnotes.items, 0..) |*note, index| {
                if (note.number != number or !note.has_definition) continue;
                try block_render.writeFootnoteDefinitionMarker(alloc, out, number);
                const last_line_mode = if (self.open_body_note == index) self.open_line_mode else .committed;
                try block_render.writeFootnoteBody(alloc, note.body.items, out, &fs, number, self.link_ids, last_line_mode);
                break;
            }
        }
    }
};

const pipe_byte: u8 = '|';
const max_utf8_sequence_bytes = 4;

const block_marker_bytes = "-=*#>|`_+~";

/// A line made only of block markers and spaces shows nothing until it has
/// text, since the text after the markers decides what block they open, or
/// whether they open one at all. Such a line would otherwise reach the block
/// parser, which reads `** **` as a thematic break.
fn opensWithBlockMarkersOnly(text: []const u8) bool {
    var rest = std.mem.trim(u8, text, " \t");
    while (rest.len > 0) {
        const marker_len = leadingBlockMarkerLength(rest);
        if (marker_len == 0) return false;
        rest = std.mem.trimStart(u8, rest[marker_len..], " \t");
    }
    return true;
}

/// Length of the block marker that starts `text`, or 0: one byte of
/// `block_marker_bytes`, a list number with its `.` or `)`, a literal bullet,
/// a footnote label with its `:`, or a definition's `:` (block_parse.zig).
fn leadingBlockMarkerLength(text: []const u8) usize {
    if (std.mem.findScalar(u8, block_marker_bytes, text[0]) != null or text[0] == ':') return 1;
    if (std.mem.startsWith(u8, text, bp.literal_bullet)) return bp.literal_bullet.len;
    const digits = digitPrefixLength(text);
    if (digits > 0 and digits < text.len and (text[digits] == '.' or text[digits] == ')')) {
        if (digits + 1 == text.len or text[digits + 1] == ' ' or text[digits + 1] == '\t') return digits + 1;
    }
    if (std.mem.startsWith(u8, text, "[^")) {
        const close = std.mem.findScalarPos(u8, text, 2, ']') orelse return 0;
        if (close > 2 and close + 1 < text.len and text[close + 1] == ':') return close + 2;
    }
    return 0;
}

fn hideBlockMarkersOnlyLine(preview: *MarkdownProcessor, result: *ProvisionalResult) void {
    if (preview.line_buf.items.len == 0 or !opensWithBlockMarkersOnly(preview.line_buf.items)) return;
    preview.line_buf.clearRetainingCapacity();
    result.open_end_applied = true;
}

/// An opening code fence line that has not ended with a newline yet is still
/// receiving its info string, so hiding it avoids flashing an empty code block.
fn hideOpenCodeFenceLine(preview: *MarkdownProcessor, result: *ProvisionalResult) void {
    const line = preview.line_buf.items;
    if (line.len == 0 or preview.active_blockquote != null or preview.continuesFootnote(line)) return;
    if (preview.previous_line_was_blank and bp.hasIndentedCodePrefix(line)) return;
    if (bp.parseCodeFence(line) == null) return;
    preview.line_buf.clearRetainingCapacity();
    result.open_end_applied = true;
}

/// An indented code line after a blank line becomes a code block on its
/// newline, so holding its open line prevents flashing raw text before it
/// enters the held code block.
fn hideOpenIndentedCodeLine(preview: *MarkdownProcessor, result: *ProvisionalResult) void {
    const line = preview.line_buf.items;
    if (line.len == 0 or !preview.previous_line_was_blank or preview.active_blockquote != null or preview.continuesFootnote(line)) return;
    if (!bp.hasIndentedCodePrefix(line)) return;
    const is_list = bp.parseUnorderedList(line) != null or bp.parseOrderedList(line) != null;
    if (is_list and tu.leftTrim(line)[0] != '+') return;
    preview.line_buf.clearRetainingCapacity();
    result.open_end_applied = true;
}

/// True when `line` could be the start of a closing fence matching `open`
/// (e.g. `` ` `` or `` `` `` on its own line), so the held line counter does
/// not briefly count a closing fence as an extra code line.
fn couldBeClosingFencePrefix(line: []const u8, open: ?bp.CodeFence) bool {
    const fence = open orelse return false;
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    if (i >= line.len or line[i] != fence.marker) return false;
    while (i < line.len and line[i] == fence.marker) : (i += 1) {}
    return tu.isBlankMarkdownLine(line[i..]);
}

/// Drops a lone trailing CR that may belong to a CRLF split across chunks, so
/// the live preview does not flash `\r` before `\n` arrives.
fn dropTrailingCarriageReturn(held: *std.ArrayList(u8)) void {
    if (held.items.len > 0 and held.items[held.items.len - 1] == '\r') {
        held.items.len -= 1;
    }
}

fn digitPrefixLength(text: []const u8) usize {
    var length: usize = 0;
    while (length < text.len and std.ascii.isDigit(text[length])) length += 1;
    return length;
}

/// How a provisional preview renders the unfinished last line.
pub const OpenLinePreview = enum {
    /// Holds unfinished marks and the open line's last word (`fx ask`,
    /// `tests/tla/assistant_stream/StreamTail.tla` `design_a`).
    decided,
    /// Shows all safe complete characters and open-end formatted Markdown
    /// (interactive TUI).
    live,
};

/// What a provisional render found on the held text.
const ProvisionalResult = struct {
    /// An open-end rule, a hidden block-marker line, or split UTF-8 changed the open line.
    open_end_applied: bool = false,
    /// The held pipe row was completed with a display delimiter row.
    table_header_completed: bool = false,
};

/// Frees the events from `first` on, then removes them from `events`.
fn deinitEventsFrom(alloc: Allocator, events: *std.ArrayList(Event), first: usize) void {
    for (events.items[first..]) |*event| event.deinit(alloc);
    events.shrinkRetainingCapacity(first);
}

/// Frees every event in `events`, then the list.
pub fn deinitEvents(alloc: Allocator, events: *std.ArrayList(Event)) void {
    deinitEventsFrom(alloc, events, 0);
    events.deinit(alloc);
}

/// Collects a flush as events in stream order: the text before each table,
/// code block, or rule, then that block. Its completions are the ones the
/// stream uses for committed text.
const EventCollector = struct {
    alloc: Allocator,
    events: *std.ArrayList(Event),
    table_sink: TableCompletion = undefined,
    code_sink: CodeBlockCompletion = undefined,
    rule_sink: ThematicRuleCompletion = undefined,

    fn completions(self: *EventCollector) MarkdownCompletions {
        self.table_sink = .{ .ctx = self, .deliver = deliverTable };
        self.code_sink = .{ .ctx = self, .deliver = deliverCode };
        self.rule_sink = .{ .ctx = self, .deliver = deliverRule };
        return .{ .table = &self.table_sink, .code = &self.code_sink, .thematic_rule = &self.rule_sink };
    }

    fn appendPendingText(self: *EventCollector, out: *std.ArrayList(u8)) !void {
        if (out.items.len == 0) return;
        const text = try self.alloc.dupe(u8, out.items);
        errdefer self.alloc.free(text);
        try self.events.append(self.alloc, .{ .text = text });
        out.clearRetainingCapacity();
    }

    /// On error the caller still owns the payload and frees it.
    fn deliverTable(raw: *anyopaque, table: TablePayload, out: *std.ArrayList(u8)) anyerror!void {
        const self: *EventCollector = @ptrCast(@alignCast(raw));
        try self.appendPendingText(out);
        try self.events.append(self.alloc, .{ .table = table });
    }

    /// On error the caller still owns the payload and frees it.
    fn deliverCode(raw: *anyopaque, block: CodeBlockPayload, out: *std.ArrayList(u8)) anyerror!void {
        const self: *EventCollector = @ptrCast(@alignCast(raw));
        try self.appendPendingText(out);
        try self.events.append(self.alloc, .{ .code_block = block });
    }

    fn deliverRule(raw: *anyopaque, out: *std.ArrayList(u8)) anyerror!void {
        const self: *EventCollector = @ptrCast(@alignCast(raw));
        try self.appendPendingText(out);
        try self.events.append(self.alloc, .thematic_rule);
    }
};

/// True when the committed path turns the open pipe row into a table once a
/// delimiter row follows it. It runs the committed path on a copy, so the context
/// the row sits in (a footnote, a quote, a list) decides, as it does for the commit.
fn wouldFormTable(alloc: Allocator, preview: *const MarkdownProcessor, columns: usize) !bool {
    var copy_link_id = preview.link_ids.*;
    var copy = try preview.cloneForPreview(alloc, &copy_link_id);
    defer copy.deinit(alloc);
    var found: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &found);
    var collector = EventCollector{ .alloc = alloc, .events = &found };
    const completions = collector.completions();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var delimiter: std.ArrayList(u8) = .empty;
    defer delimiter.deinit(alloc);
    try delimiter.append(alloc, '\n');
    try delimiter.append(alloc, pipe_byte);
    for (0..columns) |_| try delimiter.appendSlice(alloc, "---|");
    try delimiter.append(alloc, '\n');
    try copy.pushWithCompletions(alloc, delimiter.items, &out, completions);
    try copy.flushWithCompletions(alloc, &out, completions);
    for (found.items) |event| {
        if (event == .table) return true;
    }
    return false;
}

fn isSingleHeaderLine(pipe_buf: []const u8) bool {
    return pipe_buf.len > 0 and std.mem.findScalar(u8, pipe_buf, '\n') == pipe_buf.len - 1;
}

/// True when the open line is a table row, which keeps the table preview. It
/// follows the order of `handleLine`, and `line` is the open line as that
/// handler sees it: terminal-safe, as `handleModelLine` passes it, so escapes
/// count toward the pipe buffer cap. With no held pipe rows, a row that starts
/// with a pipe may be a header, unless the footnote body being read or an
/// indented code block after a blank line takes it first. With held rows, it
/// joins a table only when the block takes it (it fits under the cap) and the
/// rows already form a table, or they are one header row and the open line can
/// still be its delimiter row. Any other line ends as prose, as the commit
/// renders it, so the open-line rules decide it, even when it holds a `|`
/// (`finalizePipeBlock`).
fn opensTableRow(p: *const MarkdownProcessor, line: []const u8) bool {
    if (!p.in_pipe_block) {
        if (p.continuesFootnote(line)) return false;
        if (p.previous_line_was_blank and bp.hasIndentedCodePrefix(line)) return false;
        return startsWithPipe(line);
    }
    if (!p.pipeBlockTakes(line)) return false;
    if (bp.isValidTable(p.pipe_buf.items)) return true;
    return isSingleHeaderLine(p.pipe_buf.items) and hasOnlyDelimiterBytes(line);
}

/// `opensTableRow` for the processor's raw open line. With no held rows, a
/// pipe line is a table row only when the preview can show it as a header:
/// a delimiter row after it would make a table (`completeOpenTableHeader`).
/// Any other pipe line ends as prose, so the open-line rules decide it.
fn opensTableRowSafe(alloc: Allocator, p: *const MarkdownProcessor) !bool {
    // Escaping keeps a leading pipe, and every escape starts with a backslash,
    // so prose, most of a reply, stops here without a copy.
    if (!p.in_pipe_block and !startsWithPipe(p.line_buf.items)) return false;
    var safe: std.ArrayList(u8) = .empty;
    defer safe.deinit(alloc);
    try text_utils.appendTerminalSafeText(alloc, &safe, p.line_buf.items);
    if (!opensTableRow(p, safe.items)) return false;
    if (p.in_pipe_block or bp.isSeparatorLine(safe.items)) return true;
    return wouldFormTable(alloc, p, tableColumnCount(safe.items));
}

/// Only a row that starts with a pipe may be a guessed table header. A list
/// item, quote, or sentence with a pipe in it, such as `a || b` in inline
/// code, stays text until a real delimiter row follows it.
fn startsWithPipe(row: []const u8) bool {
    const trimmed = tu.leftTrim(row);
    return trimmed.len > 0 and trimmed[0] == pipe_byte;
}

fn hasOnlyDelimiterBytes(line: []const u8) bool {
    for (line) |byte| switch (byte) {
        pipe_byte, ':', '-', ' ', '\t' => {},
        else => return false,
    };
    return true;
}

/// Counts the columns of a header row: the unescaped pipes between its outer pipes, plus one.
fn tableColumnCount(row: []const u8) usize {
    var body = std.mem.trim(u8, row, " \t");
    if (body.len > 0 and body[0] == pipe_byte) body = body[1..];
    if (body.len > 0 and body[body.len - 1] == pipe_byte and !tu.isEscapedPunctuationAt(body, body.len - 1)) {
        body = body[0 .. body.len - 1];
    }
    var pipes: usize = 0;
    for (body, 0..) |byte, index| {
        if (byte == pipe_byte and !tu.isEscapedPunctuationAt(body, index)) pipes += 1;
    }
    return pipes + 1;
}

/// Drops the bytes of a multi-byte character that has not finished arriving,
/// so the preview never shows them as escapes.
fn dropIncompleteUtf8(held: *std.ArrayList(u8)) void {
    held.shrinkRetainingCapacity(withoutIncompleteUtf8(held.items).len);
}

fn withoutIncompleteUtf8(text: []const u8) []const u8 {
    var index = text.len;
    var scanned: usize = 0;
    while (index > 0 and scanned < max_utf8_sequence_bytes) : (scanned += 1) {
        index -= 1;
        if (isUtf8Continuation(text[index])) continue;
        const length = std.unicode.utf8ByteSequenceLength(text[index]) catch return text;
        return if (text.len - index < length) text[0..index] else text;
    }
    return text;
}

fn isUtf8Continuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

fn registerFootnoteThunk(ctx: *anyopaque, alloc: Allocator, label: []const u8) anyerror!usize {
    const self: *MarkdownProcessor = @ptrCast(@alignCast(ctx));
    return self.registerFootnoteReference(alloc, label);
}

test "markdown link is blue and underlined inside its OSC 8 scope" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(alloc, "see [docs](https://example.com) please\n", &out);

    var expected_buf: [256]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "see \x1b]8;id=fx-{d};https://example.com\x1b\\\x1b[4m\x1b[38;5;75mdocs\x1b[39m\x1b[24m\x1b]8;;\x1b\\ please\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "markdown link destination keeps balanced parentheses" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(alloc, "[w](https://en.wikipedia.org/wiki/Foo_(bar)) tail\n", &out);

    var expected_buf: [256]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "\x1b]8;id=fx-{d};https://en.wikipedia.org/wiki/Foo_(bar)\x1b\\\x1b[4m\x1b[38;5;75mw\x1b[39m\x1b[24m\x1b]8;;\x1b\\ tail\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "a preview counts link ids in its own counter and never writes the shared one" {
    const alloc = std.testing.allocator;
    link_id_counter = 1;
    const shared_before = link_id_counter;
    var processor_link_id: u32 = 4242;
    var processor = MarkdownProcessor{ .link_ids = &processor_link_id };
    defer processor.deinit(alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    try processor.push(alloc, "see [docs](https://example.com) please", &committed);

    var preview: std.ArrayList(u8) = .empty;
    defer preview.deinit(alloc);
    try renderPreviewDisplay(alloc, &processor, &preview);
    try std.testing.expect(std.mem.find(u8, preview.items, "id=fx-4242;https://example.com") != null);
    try std.testing.expectEqual(@as(u32, 4242), processor_link_id);
    try std.testing.expectEqual(shared_before, link_id_counter);
}

test "a streamed preview starts with no copy of the escaped-line scratch buffer" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    // A committed line leaves its escaped copy in `safe_line`.
    try processor.push(alloc, "plain prose line\nnext ", &committed);
    try std.testing.expect(processor.safe_line.capacity > 0);

    var link_id: u32 = 1;
    var copy = try processor.cloneForPreview(alloc, &link_id);
    defer copy.deinit(alloc);
    // Each use clears the buffer before it writes, so a preview needs none
    // of it, and copying it would cost every preview an allocation.
    try std.testing.expectEqual(@as(usize, 0), copy.safe_line.items.len);
    try std.testing.expectEqual(@as(usize, 0), copy.safe_line.capacity);
    try std.testing.expectEqualStrings(processor.line_buf.items, copy.line_buf.items);
}

test "markdown link drops its title and unwraps angle destinations" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(
        alloc,
        "[t](https://example.com \"Title text\") [s](https://example.com/s 'single') [a](<https://example.com/a b>)\n",
        &out,
    );

    var expected_buf: [512]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "\x1b]8;id=fx-{d};https://example.com\x1b\\\x1b[4m\x1b[38;5;75mt\x1b[39m\x1b[24m\x1b]8;;\x1b\\ " ++
            "\x1b]8;id=fx-{d};https://example.com/s\x1b\\\x1b[4m\x1b[38;5;75ms\x1b[39m\x1b[24m\x1b]8;;\x1b\\ " ++
            "\x1b]8;id=fx-{d};https://example.com/a b\x1b\\\x1b[4m\x1b[38;5;75ma\x1b[39m\x1b[24m\x1b]8;;\x1b\\\n",
        .{ id_before, id_before + 1, id_before + 2 },
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "markdown link with unbalanced or spaced destination stays literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "[u](https://e.com/(x) [v](https://e.com/a b) [w](https://e.com \"open)\n", &out);
    try std.testing.expectEqualStrings("[u](https://e.com/(x) [v](https://e.com/a b) [w](https://e.com \"open)\n", out.items);
}

test "markdown image renders its alt text with an image marker inside one OSC 8 scope" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(alloc, "see ![architecture diagram](https://example.com/diagram.png) please\n", &out);

    var expected_buf: [512]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "see \x1b]8;id=fx-{d};https://example.com/diagram.png\x1b\\\x1b[4m\x1b[38;5;75m▧ architecture diagram\x1b[39m\x1b[24m\x1b]8;;\x1b\\ please\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "markdown image uses a stable fallback for empty alt text" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(alloc, "![](https://example.com/diagram.png)\n", &out);

    var expected_buf: [256]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "\x1b]8;id=fx-{d};https://example.com/diagram.png\x1b\\\x1b[4m\x1b[38;5;75m▧ image\x1b[39m\x1b[24m\x1b]8;;\x1b\\\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "markdown image unescapes alt punctuation through the existing link emitter" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(alloc, "![architecture \\*diagram\\*](https://example.com/diagram.png)\n", &out);

    var expected_buf: [256]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "\x1b]8;id=fx-{d};https://example.com/diagram.png\x1b\\\x1b[4m\x1b[38;5;75m▧ architecture *diagram*\x1b[39m\x1b[24m\x1b]8;;\x1b\\\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "escaped and malformed markdown images remain literal without OSC 8" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "\\![alt](https://example.com/diagram.png) and \\!\n", &out);
    try std.testing.expectEqualStrings("![alt](https://example.com/diagram.png) and !\n", out.items);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);

    out.clearRetainingCapacity();
    try processor.push(alloc, "![alt](https://example.com/diagram.png\n", &out);
    try std.testing.expectEqualStrings("![alt](https://example.com/diagram.png\n", out.items);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);

    var oversized_url: [max_link_url_bytes + 1]u8 = undefined;
    @memset(&oversized_url, 'a');
    var input_buf: [max_link_url_bytes + 16]u8 = undefined;
    const oversized = try std.mem.print(&input_buf, "![alt]({s})\n", .{oversized_url[0..]});
    out.clearRetainingCapacity();
    try processor.push(alloc, oversized, &out);
    try std.testing.expectEqualStrings(oversized, out.items);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);
}

test "model control sequences render as visible text while markdown keeps its own styling" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    // A stream can split an escape sequence and a UTF-8 C1 control across chunks.
    try processor.push(alloc, "**bold** \x1b[2J \x1b[?10", &out);
    try processor.push(alloc, "49h \xc2", &out);
    try processor.push(alloc, "\x9b31m \x1b[3J end\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[1mbold\x1b[22m \\x1b[2J \\x1b[?1049h \\u{009b}31m \\x1b[3J end\n",
        out.items,
    );

    // A control byte inside a link target becomes text before the link is
    // parsed, so the OSC 8 hyperlink fx writes carries no raw control byte.
    out.clearRetainingCapacity();
    try processor.push(alloc, "![alt](https://example.com/\x1bdiagram.png)\n", &out);
    try std.testing.expect(std.mem.find(u8, out.items, "https://example.com/\\x1bdiagram.png") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "example.com/\x1b") == null);

    out.clearRetainingCapacity();
    try processor.push(alloc, "`https://example.com\x07`\n", &out);
    try std.testing.expect(std.mem.find(u8, out.items, "https://example.com\\x07") != null);
    try std.testing.expect(std.mem.findScalar(u8, out.items, 0x07) == null);

    // Joined emoji keep their zero-width joiner.
    out.clearRetainingCapacity();
    try processor.push(alloc, "team \u{1f469}\u{200d}\u{1f4bb}\n", &out);
    try std.testing.expectEqualStrings("team \u{1f469}\u{200d}\u{1f4bb}\n", out.items);

    // The last line has no newline and reaches the output through flush.
    out.clearRetainingCapacity();
    try processor.push(alloc, "last \x1b]0;title\x07 line", &out);
    try processor.flush(alloc, &out);
    try std.testing.expectEqualStrings("last \\x1b]0;title\\x07 line", out.items);
}

test "markdown images preserve code isolation, chunk buffering, and heading underline" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "`![literal](https://example.com/literal.png)`\n", &out);
    try std.testing.expectEqualStrings(
        shared_theme.fx_dark.inline_code_open ++ "![literal](https://example.com/literal.png)\x1b[39m\n",
        out.items,
    );
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);

    out.clearRetainingCapacity();
    try processor.push(alloc, "![architecture", &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try processor.push(alloc, "](https://example.com/diagram.png)\n", &out);
    try std.testing.expect(std.mem.find(u8, out.items, "▧ architecture") != null);

    out.clearRetainingCapacity();
    const id_before = link_id_counter;
    try processor.push(alloc, "### before ![diagram](https://example.com/diagram.png) after\n", &out);
    var expected_buf: [512]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "\x1b[4mbefore \x1b]8;id=fx-{d};https://example.com/diagram.png\x1b\\\x1b[4m\x1b[38;5;75m▧ diagram\x1b[39m\x1b[24m\x1b]8;;\x1b\\\x1b[4m after\x1b[24m\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "table payload measures markdown images by their visible label" {
    const alloc = std.testing.allocator;
    var table = try parseTablePayload(
        alloc,
        "| Asset | Status |\n" ++
            "| --- | --- |\n" ++
            "| ![diagram](https://example.com/diagram.png) | ready |\n",
    );
    defer table.deinit(alloc);

    const cell = table.rows[1].cells[0];
    try std.testing.expect(std.mem.find(u8, cell, "▧ diagram") != null);
    try std.testing.expect(std.mem.find(u8, cell, "![diagram]") == null);
    try std.testing.expectEqual(
        display_width.visibleWidthIgnoringAnsi("▧ diagram"),
        display_width.visibleWidthIgnoringAnsi(cell),
    );
}

test "a table cell shows a link label's code, bold, and italic as styles and measures the label as shown" {
    const alloc = std.testing.allocator;
    const input =
        "| Link | Note |\n" ++
        "|------|------|\n" ++
        "| [`fx ask --json` tool calls](https://example.com/a) | code |\n" ++
        "| [**bold label**](https://example.com/b) | bold |\n" ++
        "| [*italic label*](https://example.com/c) | italic |\n";
    const shown_labels = [_][]const u8{ "fx ask --json tool calls", "bold label", "italic label" };
    // The widest label as shown, a separator, and the widest note, `italic`.
    const row_width = shown_labels[0].len + display_width.visibleWidthIgnoringAnsi(ansi.table_column_sep) + "italic".len;

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try processor.push(alloc, input, &out);
    try processor.flush(alloc, &out);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.items, "\n"), '\n');
    while (lines.next()) |line| {
        try std.testing.expectEqual(row_width, display_width.visibleWidthIgnoringAnsi(line));
        try std.testing.expect(std.mem.findAny(u8, line, "`*") == null);
    }

    var table = try parseTablePayload(alloc, input);
    defer table.deinit(alloc);
    for (shown_labels, table.rows[1..]) |label, row| {
        const cell = row.cells[0];
        try std.testing.expect(std.mem.findAny(u8, cell, "`*") == null);
        try std.testing.expectEqual(label.len, display_width.visibleWidthIgnoringAnsi(cell));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, cell, "\x1b]8;id="));
    }
    try std.testing.expect(std.mem.find(u8, table.rows[2].cells[0], ansi.bold_open ++ "bold label" ++ ansi.bold_close) != null);
    try std.testing.expect(std.mem.find(u8, table.rows[3].cells[0], ansi.italic_open ++ "italic label" ++ ansi.italic_close) != null);
}

test "table payload links use the shared OSC 8 identifier sequence" {
    const alloc = std.testing.allocator;
    const id_before = link_id_counter;

    var first = try parseTablePayload(
        alloc,
        "| Link |\n" ++
            "|------|\n" ++
            "| [first](https://first.example) |\n",
    );
    defer first.deinit(alloc);

    var second = try parseTablePayload(
        alloc,
        "| Link |\n" ++
            "|------|\n" ++
            "| [second](https://second.example) |\n",
    );
    defer second.deinit(alloc);

    var first_id_buf: [64]u8 = undefined;
    const first_id = try std.mem.print(&first_id_buf, "\x1b]8;id=fx-{d};https://first.example", .{id_before});
    try std.testing.expect(std.mem.find(u8, first.rows[1].cells[0], first_id) != null);

    var second_id_buf: [64]u8 = undefined;
    const second_id = try std.mem.print(&second_id_buf, "\x1b]8;id=fx-{d};https://second.example", .{id_before +% 1});
    try std.testing.expect(std.mem.find(u8, second.rows[1].cells[0], second_id) != null);
}

test "bare URL is underlined and leaves sentence punctuation literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(alloc, "visit https://example.com/docs, now\n", &out);

    var expected_buf: [256]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "visit \x1b]8;id=fx-{d};https://example.com/docs\x1b\\\x1b[4m\x1b[38;5;75mhttps://example.com/docs\x1b[39m\x1b[24m\x1b]8;;\x1b\\, now\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "bare URL is recognized after streamed input chunks" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(alloc, "visit https", &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try processor.push(alloc, "://example.com/docs\n", &out);

    var expected_buf: [256]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "visit \x1b]8;id=fx-{d};https://example.com/docs\x1b\\\x1b[4m\x1b[38;5;75mhttps://example.com/docs\x1b[39m\x1b[24m\x1b]8;;\x1b\\\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "angle autolinks use literal URI and email labels" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(
        alloc,
        "see <https://example.com/docs\\_literal> and <dev@example.com> plus <git+ssh://example.com/repo>\n",
        &out,
    );

    var expected_buf: [1024]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "see \x1b]8;id=fx-{d};https://example.com/docs\\_literal\x1b\\\x1b[4m\x1b[38;5;75mhttps://example.com/docs\\_literal\x1b[39m\x1b[24m\x1b]8;;\x1b\\ and " ++
            "\x1b]8;id=fx-{d};mailto:dev@example.com\x1b\\\x1b[4m\x1b[38;5;75mdev@example.com\x1b[39m\x1b[24m\x1b]8;;\x1b\\ plus " ++
            "\x1b]8;id=fx-{d};git+ssh://example.com/repo\x1b\\\x1b[4m\x1b[38;5;75mgit+ssh://example.com/repo\x1b[39m\x1b[24m\x1b]8;;\x1b\\\n",
        .{ id_before, id_before +% 1, id_before +% 2 },
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "rejected angle candidates suppress nested link emission" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "<not-an-autolink https://inner.example>\n" ++
        "\\<not-an-autolink https://inner.example>\n" ++
        "<<https://inner.example>>\n" ++
        "<[inner](https://inner.example)>\n" ++
        "<[inner](https://one.example) https://two.example>\n" ++
        "\\<https://escaped.example>\n" ++
        "<a:x> <dev@bad-.example> <https://has space>\n" ++
        "<not-an-autolink https://unterminated.example\n" ++
        "`<https://code.example>`\n";
    const expected =
        "<not-an-autolink https://inner.example>\n" ++
        "<not-an-autolink https://inner.example>\n" ++
        "<<https://inner.example>>\n" ++
        "<[inner](https://inner.example)>\n" ++
        "<[inner](https://one.example) https://two.example>\n" ++
        "<https://escaped.example>\n" ++
        "<a:x> <dev@bad-.example> <https://has space>\n" ++
        "<not-an-autolink https://unterminated.example\n" ++
        shared_theme.fx_dark.inline_code_open ++ "<https://code.example>\x1b[39m\n";

    try processor.push(alloc, input, &out);
    try std.testing.expectEqualStrings(expected, out.items);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);
}

test "angle email autolink applies the destination cap including mailto" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const suffix = "@a.com";
    var local: [max_link_url_bytes]u8 = undefined;
    @memset(&local, 'a');
    const local_len = max_link_url_bytes - "mailto:".len - suffix.len + 1;
    var input_buf: [max_link_url_bytes + 32]u8 = undefined;
    const input = try std.mem.print(&input_buf, "<{s}{s}>\n", .{ local[0..local_len], suffix });

    try processor.push(alloc, input, &out);
    try std.testing.expectEqualStrings(input, out.items);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);
}

test "standalone URL in code is linked while excluded boundaries stay literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(
        alloc,
        "`https://code.example` wordhttps://word.example <<https://angle.example>>\n",
        &out,
    );
    var expected_buf: [512]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        shared_theme.fx_dark.inline_code_open ++ "\x1b]8;id=fx-{d};https://code.example\x1b\\https://code.example\x1b]8;;\x1b\\\x1b[39m wordhttps://word.example <<https://angle.example>>\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "inline code URLs keep literal bytes and trailing punctuation outside links" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(alloc, "See `https://example.com/path_~*.` and `https://example.com/a\\_b`.\n", &out);
    var expected_buf: [1024]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "See " ++ shared_theme.fx_dark.inline_code_open ++ "\x1b]8;id=fx-{d};https://example.com/path_~*\x1b\\https://example.com/path_~*\x1b]8;;\x1b\\.\x1b[39m and " ++
            shared_theme.fx_dark.inline_code_open ++ "\x1b]8;id=fx-{d};https://example.com/a\\_b\x1b\\https://example.com/a\\_b\x1b]8;;\x1b\\\x1b[39m.\n",
        .{ id_before, id_before +% 1 },
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "inline code URLs preserve literal trailing URI punctuation" {
    const alloc = std.testing.allocator;
    const urls = [_][]const u8{
        "https://example.com/a!",
        "https://example.com/a?",
        "https://example.com/a;",
        "https://example.com/a:",
        "https://example.com/a,",
    };
    for (urls) |url| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var input_buf: [128]u8 = undefined;
        const input = try std.mem.print(&input_buf, "Open `{s}`\n", .{url});
        const id_before = link_id_counter;
        try processor.push(alloc, input, &out);
        var expected_buf: [256]u8 = undefined;
        const expected = try std.mem.print(
            &expected_buf,
            "Open " ++ shared_theme.fx_dark.inline_code_open ++ "\x1b]8;id=fx-{d};{s}\x1b\\{s}\x1b]8;;\x1b\\\x1b[39m\n",
            .{ id_before, url, url },
        );
        try std.testing.expectEqualStrings(expected, out.items);
    }
}

test "non-URL and unsafe inline code stays literal" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "`not a URL`\n",
        "`curl https://example.com`\n",
        "`https://example.com more`\n",
        "`http://`\n",
        "`<https://example.com>`\n",
    };
    for (cases) |input| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try processor.push(alloc, input, &out);
        try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);
    }

    var oversized: [max_link_url_bytes + 1]u8 = undefined;
    @memset(&oversized, 'a');
    var input_buf: [max_link_url_bytes + 32]u8 = undefined;
    const input = try std.mem.print(&input_buf, "`https://{s}`\n", .{oversized[0..]});
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try processor.push(alloc, input, &out);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);
}

// No part of a link's address may turn around or hide from the
// reader, who sees only its text in the reply.
test "a link whose address holds a character that draws nothing or turns text around stays text" {
    const alloc = std.testing.allocator;
    const forms = [_][]const u8{ "See [x](https://a.example/{s}y) now.\n", "See <https://a.example/{s}y> now.\n", "See https://a.example/{s}y now.\n" };
    // From U+00AD on, format characters that the escapes' list lacks.
    const hidden_characters = [_][]const u8{ "\u{202e}", "\u{200b}", "\u{feff}", "\u{00ad}", "\u{180e}", "\u{0600}", "\u{fff9}", "\u{110bd}", "\u{1d173}" };
    for (hidden_characters) |hidden| for (forms) |form| {
        const input = try std.mem.replaceOwned(u8, alloc, form, "{s}", hidden);
        defer alloc.free(input);
        errdefer std.debug.print("input {f}\n", .{std.zig.fmtString(input)});
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try processor.push(alloc, input, &out);
        try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);
        try std.testing.expectEqualStrings(input, out.items);
    };
}

// In prose, a control in an address becomes its visible escape
// before the parser reads the line, so the link it makes holds only text
// and no control reaches the terminal.
test "prose shows a control in a link's address as its escape, so the link holds no control" {
    const alloc = std.testing.allocator;
    const forms = [_][]const u8{ "See [x](https://a.example/{s}y) now.\n", "See <https://a.example/{s}y> now.\n", "See https://a.example/{s}y now.\n" };
    const Case = struct { control: []const u8, shown: []const u8 };
    const cases = [_]Case{
        .{ .control = "\x1b", .shown = "\\x1b" },
        .{ .control = "\x07", .shown = "\\x07" },
        .{ .control = "\x7f", .shown = "\\x7f" },
        .{ .control = "\u{9b}", .shown = "\\u{009b" },
    };
    for (cases) |case| for (forms) |form| {
        const input = try std.mem.replaceOwned(u8, alloc, form, "{s}", case.control);
        defer alloc.free(input);
        errdefer std.debug.print("input {f}\n", .{std.zig.fmtString(input)});
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try processor.push(alloc, input, &out);
        errdefer std.debug.print("out {f}\n", .{std.zig.fmtString(out.items)});
        const target = try std.mem.concat(alloc, u8, &.{ ";https://a.example/", case.shown });
        defer alloc.free(target);
        try std.testing.expect(std.mem.find(u8, out.items, target) != null);
        // fx's own escapes are the only ones: each opens a style or a link,
        // or ends a link.
        for (out.items, 0..) |byte, index| {
            if (byte == 0x1b) {
                try std.testing.expect(index + 1 < out.items.len and std.mem.findScalar(u8, "[]\\", out.items[index + 1]) != null);
            } else {
                try std.testing.expect(byte >= 0x20 or byte == '\n');
            }
            try std.testing.expect(byte != 0x7f);
        }
        try std.testing.expect(std.mem.find(u8, out.items, "\u{9b}") == null);
    };
}

test "a link whose address holds other UTF-8 text, or whose text holds an emoji sequence, stays a link" {
    const alloc = std.testing.allocator;
    const Case = struct { input: []const u8, target: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{ .input = "See [Zürich](https://例え.jp/Zürich) now.\n", .target = ";https://例え.jp/Zürich\x1b\\", .text = "Zürich" },
        .{ .input = "See <https://例え.jp/Zürich> now.\n", .target = ";https://例え.jp/Zürich\x1b\\", .text = "https://例え.jp/Zürich" },
        .{ .input = "See https://例え.jp/Zürich now.\n", .target = ";https://例え.jp/Zürich\x1b\\", .text = "https://例え.jp/Zürich" },
        // The link's text keeps its emoji sequence, joiner and all.
        .{ .input = "See [\u{1f469}\u{200d}\u{1f4bb} dev](https://example.com/dev) now.\n", .target = ";https://example.com/dev\x1b\\", .text = "\u{1f469}\u{200d}\u{1f4bb} dev" },
    };
    for (cases) |case| {
        errdefer std.debug.print("input {f}\n", .{std.zig.fmtString(case.input)});
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try processor.push(alloc, case.input, &out);
        try std.testing.expect(std.mem.find(u8, out.items, case.target) != null);
        try std.testing.expect(std.mem.find(u8, out.items, case.text) != null);
    }
}

test "unsafe bare URL renders literally" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    var oversized: [max_link_url_bytes + 1]u8 = undefined;
    @memset(&oversized, 'a');
    var input_buf: [max_link_url_bytes + 16]u8 = undefined;
    const input = try std.mem.print(&input_buf, "https://{s}\n", .{oversized[0..]});

    try processor.push(alloc, input, &out);
    try std.testing.expectEqualStrings(input, out.items);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);
}

test "bare URLs leave closing emphasis delimiters for the inline scanner" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(
        alloc,
        "**https://bold.example** *https://italic.example* ~~https://strike.example~~ tail\n",
        &out,
    );

    var expected_buf: [1024]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "\x1b[1m\x1b]8;id=fx-{d};https://bold.example\x1b\\\x1b[4m\x1b[38;5;75mhttps://bold.example\x1b[39m\x1b[24m\x1b]8;;\x1b\\\x1b[1m\x1b[22m " ++
            "\x1b[3m\x1b]8;id=fx-{d};https://italic.example\x1b\\\x1b[4m\x1b[38;5;75mhttps://italic.example\x1b[39m\x1b[24m\x1b]8;;\x1b\\\x1b[3m\x1b[23m " ++
            "\x1b[9m\x1b]8;id=fx-{d};https://strike.example\x1b\\\x1b[4m\x1b[38;5;75mhttps://strike.example\x1b[39m\x1b[24m\x1b]8;;\x1b\\\x1b[29m tail\n",
        .{ id_before, id_before +% 1, id_before +% 2 },
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "malformed formatted link suppresses bare URL recognition" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "see [docs](https://example.com missing close\n", &out);
    try std.testing.expectEqualStrings("see [docs](https://example.com missing close\n", out.items);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);
}

test "heading underline resumes after a link closes its local underline" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(alloc, "### before [link](https://example.com) after\nbody\n", &out);

    var expected_buf: [512]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "\x1b[4mbefore \x1b]8;id=fx-{d};https://example.com\x1b\\\x1b[4m\x1b[38;5;75mlink\x1b[39m\x1b[24m\x1b]8;;\x1b\\\x1b[4m after\x1b[24m\nbody\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "two markdown links get distinct ids" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "[a](https://a.example) and [b](https://b.example)\n", &out);
    var seq_buf: [32]u8 = undefined;
    const first_marker = try std.mem.print(&seq_buf, "id=fx-", .{});
    var occurrences: usize = 0;
    var idx: usize = 0;
    while (std.mem.find(u8, out.items[idx..], first_marker)) |off| : (idx += off + first_marker.len) {
        occurrences += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), occurrences);
}

test "url over OSC 8 size cap renders literally" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    var oversized_buf: [3000]u8 = undefined;
    @memset(&oversized_buf, 'a');
    const url = oversized_buf[0 .. max_link_url_bytes + 1];
    var input_buf: [4000]u8 = undefined;
    const input = try std.mem.print(&input_buf, "see [x]({s}) end\n", .{url});

    try processor.push(alloc, input, &out);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);
    try std.testing.expect(std.mem.find(u8, out.items, "[x](") != null);
}

test "unmatched bracket renders literally" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "list [1, 2, 3] of items\n", &out);
    try std.testing.expectEqualStrings("list [1, 2, 3] of items\n", out.items);
}

test "link with empty url renders literally" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "see [docs]() now\n", &out);
    try std.testing.expectEqualStrings("see [docs]() now\n", out.items);
}

test "plain text passes through unchanged" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "hello world\n", &out);
    try std.testing.expectEqualStrings("hello world\n", out.items);
}

test "backslash escapes keep inline punctuation literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "literal \\*em\\* \\*\\*bold\\*\\* \\_italic\\_ \\_\\_strong\\_\\_ \\~\\~strike\\~\\~ \\`code\\` \\[docs](https://example.com) \\\\ \\| \\! \\# \\>\n",
        &out,
    );

    try std.testing.expectEqualStrings(
        "literal *em* **bold** _italic_ __strong__ ~~strike~~ `code` [docs](https://example.com) \\ | ! # >\n",
        out.items,
    );
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b") == null);
}

test "backslash escapes survive heading preprocessing and code spans" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "## \\*\\*literal bold\\*\\* and `\\*code\\*`\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[1m**literal bold** and " ++ shared_theme.fx_dark.inline_code_open ++ "\\*code\\*\x1b[39m\x1b[1m\x1b[22m\n",
        out.items,
    );
}

test "completed Markdown lines consume one terminal hard-break backslash" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "plain\\\n" ++
            "# heading\\\n" ++
            "- list\\\n" ++
            "> quote\\\n" ++
            "two\\\\\n" ++
            "three\\\\\\\n",
        &out,
    );

    try std.testing.expectEqualStrings(
        "plain\n" ++
            "\x1b[1m\x1b[4mheading\x1b[24m\x1b[22m\n" ++
            "\x1b[2m\xe2\x80\xa2 \x1b[22mlist\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mquote\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mtwo\\\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mthree\\\n",
        out.items,
    );
}

test "terminal hard-break backslashes preserve EOF and code content" {
    const alloc = std.testing.allocator;

    {
        const Capture = struct {
            fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
        };
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var capture: u8 = 0;
        var completion = ThematicRuleCompletion{
            .ctx = &capture,
            .deliver = Capture.deliver,
        };

        try processor.pushWithCompletions(alloc, "eof\\", &out, .{ .thematic_rule = &completion });
        try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });
        try std.testing.expectEqualStrings("eof\\", out.items);
    }

    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, "```\ncode\\\n```\n", &out);
        try std.testing.expectEqualStrings("\x1b[2m\xe2\x94\x82 \x1b[22mcode\\\n", out.items);
    }
}

test "Setext and invalid pipe fallback retain source line completion" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        calls: usize = 0,

        fn deliver(raw: *anyopaque, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };

    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var capture = Capture{};
        var completion = ThematicRuleCompletion{
            .ctx = &capture,
            .deliver = Capture.deliver,
        };

        try processor.pushWithCompletions(
            alloc,
            "Setext\\\n---\n",
            &out,
            .{ .thematic_rule = &completion },
        );
        try std.testing.expectEqualStrings("\x1b[1mSetext\x1b[22m\n", out.items);
        try std.testing.expectEqual(@as(usize, 0), capture.calls);
    }

    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, "| prior\\\n| eof\\", &out);
        try processor.flush(alloc, &out);
        try std.testing.expectEqualStrings("| prior\n| eof\\", out.items);
    }
}

test "link labels unescape visible punctuation" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(alloc, "[docs \\*literal\\*](https://example.com)\n", &out);

    var expected_buf: [256]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "\x1b]8;id=fx-{d};https://example.com\x1b\\\x1b[4m\x1b[38;5;75mdocs *literal*\x1b[39m\x1b[24m\x1b]8;;\x1b\\\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "backslash escapes stay literal in Setext headings" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        calls: usize = 0,

        fn deliver(raw: *anyopaque, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "\\*\\*literal bold\\*\\*\n---\n",
        &out,
        .{ .thematic_rule = &completion },
    );

    try std.testing.expectEqualStrings("\x1b[1m**literal bold**\x1b[22m\n", out.items);
    try std.testing.expectEqual(@as(usize, 0), capture.calls);
}

test "bold double-asterisk wraps with ANSI" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "hi **there** friend\n", &out);
    try std.testing.expectEqualStrings("hi \x1b[1mthere\x1b[22m friend\n", out.items);
}

test "italic single-asterisk wraps with ANSI" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "use *this* quickly\n", &out);
    try std.testing.expectEqualStrings("use \x1b[3mthis\x1b[23m quickly\n", out.items);
}

test "underscore emphasis styles valid spans and preserves invalid markers" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "paragraph _italic_ and __bold__ with snake_case, snake__case, _ spaced_, and __ spaced__.\n",
        &out,
    );
    try std.testing.expectEqualStrings(
        "paragraph \x1b[3mitalic\x1b[23m and \x1b[1mbold\x1b[22m with snake_case, snake__case, _ spaced_, and __ spaced__.\n",
        out.items,
    );
}

test "underscore emphasis renders in list, blockquote, and table cells" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "- _item_\n> __quote__\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[2m• \x1b[22m\x1b[3mitem\x1b[23m\n" ++
            "\x1b[2m│ \x1b[22m\x1b[1mquote\x1b[22m\n",
        out.items,
    );

    var table = try parseTablePayload(
        alloc,
        "| Name | Value |\n" ++
            "|------|-------|\n" ++
            "| _row_ | __cell__ |\n",
    );
    defer table.deinit(alloc);
    out.clearRetainingCapacity();
    try renderTablePayload(alloc, table, &out);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[3mrow\x1b[23m") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[1mcell\x1b[22m") != null);
}

test "underscore formatted bare URLs retain path underscores and matching closers" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const id_before = link_id_counter;
    try processor.push(
        alloc,
        "_https://example.com/snake_case_ tail __https://example.com/snake_case__ tail\n",
        &out,
    );

    var expected_buf: [1024]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "\x1b[3m\x1b]8;id=fx-{d};https://example.com/snake_case\x1b\\\x1b[4m\x1b[38;5;75mhttps://example.com/snake_case\x1b[39m\x1b[24m\x1b]8;;\x1b\\\x1b[3m\x1b[23m tail " ++
            "\x1b[1m\x1b]8;id=fx-{d};https://example.com/snake_case\x1b\\\x1b[4m\x1b[38;5;75mhttps://example.com/snake_case\x1b[39m\x1b[24m\x1b]8;;\x1b\\\x1b[1m\x1b[22m tail\n",
        .{ id_before, id_before +% 1 },
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "underscore formatted URLs require exact active markers" {
    const alloc = std.testing.allocator;
    const no_link_inputs = [_][]const u8{
        "snake_https://example.com\n",
        "snake__https://example.com\n",
        "_prefix__https://example.com\n",
        "__prefix__https://example.com\n",
    };

    for (no_link_inputs) |input| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, input, &out);
        try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);
    }

    // Trailing underscores are outside the URL, as in GFM autolinks, so the
    // mismatched runs pair on their shared length and the extra underscore
    // stays literal next to the styled link.
    const mismatched_run_cases = [_]struct {
        input: []const u8,
        url: []const u8,
        prefix: []const u8,
        tail: []const u8,
    }{
        .{ .input = "_https://example.com/path__ tail\n", .url = ";https://example.com/path\x1b\\", .prefix = "\x1b[3m\x1b]8;", .tail = "\x1b[23m_ tail\n" },
        .{ .input = "__https://example.com/path_ tail\n", .url = ";https://example.com/path\x1b\\", .prefix = "_\x1b[3m\x1b]8;", .tail = "\x1b[23m tail\n" },
    };

    for (mismatched_run_cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try std.testing.expect(std.mem.find(u8, out.items, case.url) != null);
        try std.testing.expect(std.mem.startsWith(u8, out.items, case.prefix));
        try std.testing.expect(std.mem.endsWith(u8, out.items, case.tail));
    }
}

test "underscore emphasis preserves code literals and keeps unpaired markers literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "_unclosed\n__unclosed\n`_literal_ __literal__`\n", &out);
    try std.testing.expectEqualStrings(
        "_unclosed\n" ++
            "__unclosed\n" ++
            shared_theme.fx_dark.inline_code_open ++ "_literal_ __literal__\x1b[39m\n",
        out.items,
    );
}

test "headings preserve literal underscores and suppress valid double-underscore strong markers" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "## __Strong__ snake__case __ spaced__\n", &out);
    try std.testing.expectEqualStrings("\x1b[1mStrong snake__case __ spaced__\x1b[22m\n", out.items);
}

test "cross-form nested strong spans reassert the remaining bold style" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "**outer __inner__ suffix** __outer **inner** suffix__\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[1mouter \x1b[1minner\x1b[22m\x1b[1m suffix\x1b[22m " ++
            "\x1b[1mouter \x1b[1minner\x1b[22m\x1b[1m suffix\x1b[22m\n",
        out.items,
    );
}

test "cross-form nested italic spans reassert the remaining italic style" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "*outer _inner_ suffix* _outer *inner* suffix_\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[3mouter \x1b[3minner\x1b[23m\x1b[3m suffix\x1b[23m " ++
            "\x1b[3mouter \x1b[3minner\x1b[23m\x1b[3m suffix\x1b[23m\n",
        out.items,
    );
}

test "table payload headers draw an inline strong span in the header's own bold" {
    const alloc = std.testing.allocator;
    var table = try parseTablePayload(
        alloc,
        "| prefix __strong__ suffix |\n" ++
            "|------|\n" ++
            "| value |\n",
    );
    defer table.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try renderTablePayload(alloc, table, &out);
    try std.testing.expect(std.mem.find(
        u8,
        out.items,
        "\x1b[1mprefix strong suffix\x1b[22m",
    ) != null);
}

test "double backtick code span keeps inner backticks and trims one padding space" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "use `` a ` b `` and ``x`` here\n", &out);
    try std.testing.expectEqualStrings(
        "use " ++ shared_theme.fx_dark.inline_code_open ++ "a ` b\x1b[39m and " ++ shared_theme.fx_dark.inline_code_open ++ "x\x1b[39m here\n",
        out.items,
    );
}

test "code span closes only on a backtick run of the same length" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "`a``b` and ``` lonely **bold**\n", &out);
    try std.testing.expectEqualStrings(
        shared_theme.fx_dark.inline_code_open ++ "a``b\x1b[39m and ``` lonely \x1b[1mbold\x1b[22m\n",
        out.items,
    );
}

test "numeric entities for control characters stay literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "x&#27;[2Ky &#x1b;[31m &#7; &#127;&#x9b; &#0; &#x41;\n", &out);
    try std.testing.expectEqualStrings("x&#27;[2Ky &#x1b;[31m &#7; &#127;&#x9b; \xef\xbf\xbd A\n", out.items);
    try std.testing.expect(std.mem.findScalar(u8, out.items, 0x1b) == null);
}

test "entity lookup is bounded and a long ampersand line renders in bounded time" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    // A semicolon farther than the longest accepted name never forms an entity.
    try processor.push(alloc, "&ampersand; &amp;\n", &out);
    try std.testing.expectEqualStrings("&ampersand; &\n", out.items);

    out.clearRetainingCapacity();
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    try line.appendNTimes(alloc, '&', 64 * 1024);
    try line.append(alloc, '\n');
    const io_mod = @import("../shared/io.zig");
    const started = io_mod.nanoTimestamp();
    try processor.push(alloc, line.items, &out);
    try std.testing.expect(@divTrunc(io_mod.nanoTimestamp() - started, std.time.ns_per_ms) < 500);
    try std.testing.expectEqualStrings(line.items, out.items);
}

test "code span content is not entity decoded but prose is" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "a &amp; b &lt;c&gt; &quot;d&quot; &#39;e&#39; &#x2192; `&amp;` &unknown; &amp\n", &out);
    try std.testing.expectEqualStrings(
        "a & b <c> \"d\" 'e' \xe2\x86\x92 " ++ shared_theme.fx_dark.inline_code_open ++ "&amp;\x1b[39m &unknown; &amp\n",
        out.items,
    );
}

test "heading strips emphasis markers around a multi backtick code span" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "## Run ``**raw**`` now\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[1mRun " ++ shared_theme.fx_dark.inline_code_open ++ "**raw**\x1b[39m\x1b[1m now\x1b[22m\n",
        out.items,
    );
}

test "inline code backticks wrap with ANSI" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "run `zig build` now\n", &out);
    try std.testing.expectEqualStrings("run " ++ shared_theme.fx_dark.inline_code_open ++ "zig build\x1b[39m now\n", out.items);
}

test "inline code uses the selected light background" {
    const alloc = std.testing.allocator;
    setInlineCodeTheme(true);
    defer setInlineCodeTheme(false);

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "run `zig build` now\n", &out);
    try std.testing.expectEqualStrings("run " ++ shared_theme.fx_light.inline_code_open ++ "zig build\x1b[39m now\n", out.items);
}

test "stray asterisk between spaces stays literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "3 * 5 = 15\n", &out);
    try std.testing.expectEqualStrings("3 * 5 = 15\n", out.items);
}

test "headings use level-specific ANSI styles" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "# Workspace overview\n", .expected = "\x1b[1m\x1b[4mWorkspace overview\x1b[24m\x1b[22m\n" },
        .{ .input = "## Installation\n", .expected = "\x1b[1mInstallation\x1b[22m\n" },
        .{ .input = "### macOS\n", .expected = "\x1b[4mmacOS\x1b[24m\n" },
        .{ .input = "#### Shell setup\n", .expected = "\x1b[1m\x1b[2mShell setup\x1b[22m\n" },
        .{ .input = "##### Optional tools\n", .expected = "\x1b[2m\x1b[4mOptional tools\x1b[24m\x1b[22m\n" },
        .{ .input = "###### Troubleshooting\n", .expected = "\x1b[2mTroubleshooting\x1b[22m\n" },
    };

    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try std.testing.expectEqualStrings(case.expected, out.items);
        try std.testing.expect(std.mem.find(u8, out.items, "\x1b[1;4m") == null);
    }
}

test "setext headings use ATX styles and bypass thematic rule completion" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        calls: usize = 0,

        fn deliver(raw: *anyopaque, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(alloc, "Workspace *overview*\n", &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    try processor.pushWithCompletions(
        alloc,
        "===\nInstallation **guide**\n---\n",
        &out,
        .{ .thematic_rule = &completion },
    );
    try std.testing.expectEqualStrings(
        "\x1b[1m\x1b[4mWorkspace \x1b[3moverview\x1b[23m\x1b[24m\x1b[22m\n" ++
            "\x1b[1mInstallation guide\x1b[22m\n",
        out.items,
    );
    try std.testing.expectEqual(@as(usize, 0), capture.calls);

    try processor.pushWithCompletions(alloc, "\n---\n", &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
}

test "setext candidate flushes at EOF and reset discards it" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        calls: usize = 0,

        fn deliver(raw: *anyopaque, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(alloc, "ordinary title\n", &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqualStrings("ordinary title\n", out.items);

    out.clearRetainingCapacity();
    try processor.pushWithCompletions(alloc, "discarded title\n", &out, .{ .thematic_rule = &completion });
    processor.reset(alloc);
    try processor.pushWithCompletions(alloc, "---\n", &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

test "definition lists render adjacent markers through thematic completion" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture: u8 = 0;
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "Status\n: **Running**\n: second definition\n",
        &out,
        .{ .thematic_rule = &completion },
    );
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });

    try std.testing.expectEqualStrings(
        "Status\n" ++
            "\x1b[2m  \x1b[22m\x1b[1mRunning\x1b[22m\n" ++
            "\x1b[2m  \x1b[22msecond definition\n",
        out.items,
    );
}

test "definition state stops before a fenced code block" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture: u8 = 0;
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "Status\n: accepted\n```\ncode\n```\n: stale\n",
        &out,
        .{ .thematic_rule = &completion },
    );
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });

    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[2m  \x1b[22maccepted\n") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\n: stale\n") != null);
}

test "definition state stops before a pipe table" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture: u8 = 0;
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "Status\n: accepted\n| Name |\n| --- |\n| value |\n: stale\n",
        &out,
        .{ .thematic_rule = &completion },
    );
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });

    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[2m  \x1b[22maccepted\n") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\n: stale\n") != null);
}

test "definition marker cannot skip a fenced code block" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture: u8 = 0;
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "Status\n```\ncode\n```\n: stale\n",
        &out,
        .{ .thematic_rule = &completion },
    );
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });

    try std.testing.expect(std.mem.find(u8, out.items, "Status\n") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\n: stale\n") != null);
}

test "definition marker cannot skip a pipe table" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture: u8 = 0;
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "Status\n| Name |\n| --- |\n| value |\n: stale\n",
        &out,
        .{ .thematic_rule = &completion },
    );
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });

    try std.testing.expect(std.mem.find(u8, out.items, "Status\n") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\n: stale\n") != null);
}

test "definition markers without a term stay literal" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture: u8 = 0;
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        ": orphan\n: second marker\n",
        &out,
        .{ .thematic_rule = &completion },
    );
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });

    try std.testing.expectEqualStrings(": orphan\n: second marker\n", out.items);
}

test "definition markers require a separator and adjacency" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };
    var capture: u8 = 0;
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.pushWithCompletions(
            alloc,
            "Status\n:no-space\nEmpty\n: \t\nSeparated\n\n: body\n",
            &out,
            .{ .thematic_rule = &completion },
        );
        try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });
        try std.testing.expectEqualStrings(
            "Status\n:no-space\nEmpty\n: \t\nSeparated\n\n: body\n",
            out.items,
        );
    }

    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, "Direct\n: body\n", &out);
        try std.testing.expectEqualStrings("Direct\n: body\n", out.items);
    }
}

test "definition bodies preserve LF and EOF hard-break behavior" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture: u8 = 0;
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "Status\n: line\\\n: eof\\",
        &out,
        .{ .thematic_rule = &completion },
    );
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });

    try std.testing.expectEqualStrings(
        "Status\n" ++
            "\x1b[2m  \x1b[22mline\n" ++
            "\x1b[2m  \x1b[22meof\\",
        out.items,
    );
}

test "definition state resets with the processor" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture: u8 = 0;
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(alloc, "Status\n: accepted\n", &out, .{ .thematic_rule = &completion });
    processor.reset(alloc);
    out.clearRetainingCapacity();
    try processor.pushWithCompletions(alloc, ": stale\n", &out, .{ .thematic_rule = &completion });
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });

    try std.testing.expectEqualStrings(": stale\n", out.items);
}

test "setext lookahead leaves structural predecessors as standalone rules" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        calls: usize = 0,

        fn deliver(raw: *anyopaque, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "# ATX heading\n---\n- list item\n---\n> quoted text\n---\nordinary prose\n___\n",
        &out,
        .{ .thematic_rule = &completion },
    );

    try std.testing.expectEqual(@as(usize, 4), capture.calls);
    try std.testing.expectEqualStrings(
        "\x1b[1m\x1b[4mATX heading\x1b[24m\x1b[22m\n" ++
            "\x1b[2m\xe2\x80\xa2 \x1b[22mlist item\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mquoted text\n" ++
            "ordinary prose\n",
        out.items,
    );
}

fn checkSetextLookaheadAllocationFailures(alloc: Allocator) !void {
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture: u8 = 0;
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(alloc, "allocation title\n---\n", &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqualStrings("\x1b[1mallocation title\x1b[22m\n", out.items);
}

test "setext lookahead frees allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkSetextLookaheadAllocationFailures,
        .{},
    );
}

fn checkDefinitionListAllocationFailures(alloc: Allocator) !void {
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture: u8 = 0;
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "Status\n: **Running**\n: second definition\n",
        &out,
        .{ .thematic_rule = &completion },
    );
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqualStrings(
        "Status\n" ++
            "\x1b[2m  \x1b[22m\x1b[1mRunning\x1b[22m\n" ++
            "\x1b[2m  \x1b[22msecond definition\n",
        out.items,
    );
}

test "definition lists free allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkDefinitionListAllocationFailures,
        .{},
    );
}

test "footnote references emit dim markers and defer definitions" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "The cache is scoped to this request.[^cache]\n" ++
            "[^cache]: It is discarded after the request completes.\n",
        &out,
    );
    try processor.flush(alloc, &out);

    try std.testing.expectEqualStrings(
        "The cache is scoped to this request.\x1b[2m[1]\x1b[22m\n\n" ++
            "\x1b[2m[1] \x1b[22mIt is discarded after the request completes.\n",
        out.items,
    );
}

test "table cell footnote references project deferred definitions" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "| Component | State |\n" ++
            "| --- | --- |\n" ++
            "| api | [^state] |\n" ++
            "[^state]: The state comes from the deployment record.\n",
        &out,
    );
    try processor.flush(alloc, &out);

    try std.testing.expect(std.mem.find(u8, out.items, "[^state]") == null);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[2m[1] \x1b[22m") != null);
    try std.testing.expect(std.mem.endsWith(
        u8,
        out.items,
        "\n\n\x1b[2m[1] \x1b[22mThe state comes from the deployment record.\n",
    ));
}

test "footnotes normalize the final separator after blank source lines" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "The cache is scoped to this request.[^cache]\n\n" ++
            "[^cache]: It is discarded after the request completes.\n",
        &out,
    );
    try processor.flush(alloc, &out);

    try std.testing.expectEqualStrings(
        "The cache is scoped to this request.\x1b[2m[1]\x1b[22m\n\n" ++
            "\x1b[2m[1] \x1b[22mIt is discarded after the request completes.\n",
        out.items,
    );
}

test "footnotes use first reference order and keep the first definition" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "[^second]: The second definition arrives first.\n" ++
            "[^first]: The first definition arrives second.\n" ++
            "First[^first], second[^second], and first again[^first].\n" ++
            "[^first]: This duplicate definition is ignored.\n",
        &out,
    );
    try processor.flush(alloc, &out);

    try std.testing.expectEqualStrings(
        "First\x1b[2m[1]\x1b[22m, second\x1b[2m[2]\x1b[22m, and first again\x1b[2m[1]\x1b[22m.\n\n" ++
            "\x1b[2m[1] \x1b[22mThe first definition arrives second.\n" ++
            "\x1b[2m[2] \x1b[22mThe second definition arrives first.\n",
        out.items,
    );
}

test "footnote definitions format multiline bodies and retain EOF separators" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "[^cache]: First **formatted** line.\n" ++
            "  Second continuation line.\n" ++
            "\tThird continuation line.\n" ++
            "The cache is scoped to this request.[^cache]",
        &out,
    );
    try processor.flush(alloc, &out);

    try std.testing.expectEqualStrings(
        "The cache is scoped to this request.\x1b[2m[1]\x1b[22m\n\n" ++
            "\x1b[2m[1] \x1b[22mFirst \x1b[1mformatted\x1b[22m line.\n" ++
            "\x1b[2m    \x1b[22mSecond continuation line.\n" ++
            "\x1b[2m    \x1b[22mThird continuation line.\n",
        out.items,
    );
}

test "escaped malformed and code footnote candidates remain literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "\\[^escaped] \x60[^code]\x60 [^] [^missing]:\n\n" ++
            "    [^block]: literal code\n",
        &out,
    );
    try processor.flush(alloc, &out);

    try std.testing.expect(std.mem.find(u8, out.items, "[1]") == null);
    try std.testing.expect(std.mem.find(u8, out.items, "[^escaped]") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "[^code]") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "[^missing]:") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "[^block]: literal code") != null);
}

fn checkFootnoteAllocationFailures(alloc: Allocator) !void {
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "The cache is scoped to this request.[^cache]\n" ++
            "[^cache]: First **formatted** line.\n" ++
            "  Second continuation line.\n",
        &out,
    );
    try processor.flush(alloc, &out);
}

test "footnotes free allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkFootnoteAllocationFailures,
        .{},
    );
}

test "heading keeps inline emphasis without nested bold markers" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "# **Strong** *emphasis*\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[1m\x1b[4mStrong \x1b[3memphasis\x1b[23m\x1b[24m\x1b[22m\n",
        out.items,
    );
}

test "hash without trailing space is literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "#notATag\n", &out);
    try std.testing.expectEqualStrings("#notATag\n", out.items);
}

test "unordered list dash gets bullet" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "- first item\n", &out);
    try std.testing.expectEqualStrings("\x1b[2m\xe2\x80\xa2 \x1b[22mfirst item\n", out.items);
}

test "unordered list asterisk gets bullet" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "* second item\n", &out);
    try std.testing.expectEqualStrings("\x1b[2m\xe2\x80\xa2 \x1b[22msecond item\n", out.items);
}

test "unordered list literal bullet gets dim marker" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "\xe2\x80\xa2 third item\n  \xe2\x80\xa2 nested\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x80\xa2 \x1b[22mthird item\n" ++
            "  \x1b[2m\xe2\x80\xa2 \x1b[22mnested\n",
        out.items,
    );
}

test "unordered list plus marker and tab separator get bullet" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "+ plus item\n-\ttabbed item\n+not a list\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x80\xa2 \x1b[22mplus item\n" ++
            "\x1b[2m\xe2\x80\xa2 \x1b[22mtabbed item\n" ++
            "+not a list\n",
        out.items,
    );
}

test "ordered list accepts paren markers and rejects long numbers" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "1) first\n12) twelfth\n1234567890. too long\n", &out);
    try std.testing.expectEqualStrings(
        "  \x1b[2m1)\x1b[22m first\n" ++
            " \x1b[2m12)\x1b[22m twelfth\n" ++
            "1234567890. too long\n",
        out.items,
    );
}

test "atx heading strips closing hashes and allows small indent" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "## Title ##\n   ## Indented\n## Keep#\n## Trail ##   \n    ## code\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[1mTitle\x1b[22m\n" ++
            "\x1b[1mIndented\x1b[22m\n" ++
            "\x1b[1mKeep#\x1b[22m\n" ++
            "\x1b[1mTrail\x1b[22m\n" ++
            "    ## code\n",
        out.items,
    );
}

test "longer code fence contains shorter fences" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "````md\n```zig\ninner\n```\n````\nafter\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x94\x82 \x1b[22m```zig\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22minner\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m```\n" ++
            "after\n",
        out.items,
    );
    try std.testing.expectEqual(@as(?bp.CodeFence, null), processor.code_fence);
}

test "code fence language skips the whole marker run" {
    try std.testing.expectEqualStrings("md", bp.codeFenceLanguage("````md"));
    try std.testing.expectEqualStrings("zig", bp.codeFenceLanguage("```   zig extra"));
    try std.testing.expectEqualStrings("", bp.codeFenceLanguage("~~~"));
}

test "closing fence needs matching marker length and nothing after it" {
    const open = bp.CodeFence{ .marker = '`', .run = 4, .indent = 0 };
    try std.testing.expect(bp.closesCodeFence("````", open));
    try std.testing.expect(bp.closesCodeFence("`````  ", open));
    try std.testing.expect(!bp.closesCodeFence("```", open));
    try std.testing.expect(!bp.closesCodeFence("~~~~", open));
    try std.testing.expect(!bp.closesCodeFence("```` trailing", open));
}

test "fenced code inside a list item drops the item indentation" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "1. step\n   ```sh\n   ls -la\n     nested\n   ```\n- next\n", &out);
    try std.testing.expectEqualStrings(
        "  \x1b[2m1.\x1b[22m step\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mls -la\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m  nested\n" ++
            "\x1b[2m\xe2\x80\xa2 \x1b[22mnext\n",
        out.items,
    );
}

test "tab indented fence inside a list item closes on a tab indented fence" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "1. item\n\t```\n\tcode\n\t```\n\tprose after\n", &out);
    try std.testing.expectEqualStrings(
        "  \x1b[2m1.\x1b[22m item\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mcode\n" ++
            "\tprose after\n",
        out.items,
    );
}

// Known cost of the plus rule: a loose nested list written as "- a", a blank
// line, then "    + nested" renders the nested line as indented code, while
// "-" or "*" at the same indent still become list items.
test "indented plus line after a blank stays indented code" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "    + value\n    second\ntext\n- a\n    + nested\n", &out);
    try processor.flush(alloc, &out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x94\x82 \x1b[22m+ value\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22msecond\n" ++
            "text\n" ++
            "\x1b[2m\xe2\x80\xa2 \x1b[22ma\n" ++
            "    \x1b[2m\xe2\x80\xa2 \x1b[22mnested\n",
        out.items,
    );
}

test "heading keeps a backslash exposed by removing closing hashes" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "## C:\\ ###\n## trailing\\\n> ## C:\\ ###\n> ## quoted\\\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[1mC:\\\x1b[22m\n" ++
            "\x1b[1mtrailing\x1b[22m\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[1mC:\\\x1b[22m\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[1mquoted\x1b[22m\n",
        out.items,
    );
}

test "blockquote renders headings and list items inside the quote" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "> ## Note\n> - one\n> 2. two\n> - [x] done\n> plain\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[1mNote\x1b[22m\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x80\xa2 \x1b[22mone\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m2.\x1b[22m two\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m" ++ shared_theme.fx_dark.task_completed_open ++ "\xe2\x9c\x93\x1b[39m done\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mplain\n",
        out.items,
    );
}

test "ordered lists inside a quote keep their markers as written" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "> 9. nine\n>    - child\n> 10. ten\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m9.\x1b[22m nine\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m   \x1b[2m\xe2\x80\xa2 \x1b[22mchild\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m10.\x1b[22m ten\n",
        out.items,
    );
}

test "literal bullet without trailing space stays prose" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "\xe2\x80\xa2item\n\xe2\x80\xa2\n", &out);
    try std.testing.expectEqualStrings("\xe2\x80\xa2item\n\xe2\x80\xa2\n", out.items);
}

test "ordered list keeps number marker" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "1. step one\n", &out);
    try std.testing.expectEqualStrings("  \x1b[2m1.\x1b[22m step one\n", out.items);
}

test "ordered list markers end in one column through 999" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "9. nine\n10. ten\n100. hundred\n1000. thousand\n", &out);
    try std.testing.expectEqualStrings(
        "  \x1b[2m9.\x1b[22m nine\n" ++
            " \x1b[2m10.\x1b[22m ten\n" ++
            "\x1b[2m100.\x1b[22m hundred\n" ++
            "\x1b[2m1000.\x1b[22m thousand\n",
        out.items,
    );
}

test "content nested in an ordered item moves with its padded marker" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "1. Parent\n" ++
            "   - child\n" ++
            "   continuation\n" ++
            "   > quoted\n" ++
            "   lazy\n" ++
            "\n" ++
            "   after blank\n" ++
            "   1. nested\n" ++
            "      - grandchild\n" ++
            "after list\n" ++
            "   indented prose\n",
        &out,
    );
    try std.testing.expectEqualStrings(
        "  \x1b[2m1.\x1b[22m Parent\n" ++
            "     \x1b[2m\xe2\x80\xa2 \x1b[22mchild\n" ++
            "     continuation\n" ++
            "     \x1b[2m\xe2\x94\x82 \x1b[22mquoted\n" ++
            "     \x1b[2m\xe2\x94\x82 \x1b[22m   lazy\n" ++
            "\n" ++
            "     after blank\n" ++
            "       \x1b[2m1.\x1b[22m nested\n" ++
            "          \x1b[2m\xe2\x80\xa2 \x1b[22mgrandchild\n" ++
            "after list\n" ++
            "   indented prose\n",
        out.items,
    );
}

test "flushing assistant text closes open ordered items" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "1. item\n", &out);
    try processor.flush(alloc, &out);
    try processor.push(alloc, "   prose\n", &out);
    try std.testing.expectEqualStrings("  \x1b[2m1.\x1b[22m item\n   prose\n", out.items);
}

const fuzz_markdown_list_pieces = [_][]const u8{
    "1. ",   "9. ",      "10. ",  "100) ", "1000. ", "123456789. ", "1234567890. ", "1.",
    "- ",    "* ",       "+ ",    "[x] ",  "[ ] ",   " ",           "   ",          "    ",
    "\t",    "\n",       "\n\n",  "\r\n",  "> ",     ">> ",         "```",          "~~~",
    "|a|\n", "---\n",    "===\n", "# ",    "[^1]: ", ": ",          "word",         "**b**",
    "`c`",   "\u{754c}",
};

/// Open items nest strictly inward, and each level pads by at most two.
fn expectOpenOrderedItemsNested(processor: *const MarkdownProcessor) !void {
    const items = processor.open_ordered_items.items;
    for (items, 0..) |item, i| {
        try std.testing.expect(item.shift <= 2 * (i + 1));
        if (i == 0) continue;
        try std.testing.expect(items[i - 1].content_column < item.content_column);
        try std.testing.expect(items[i - 1].shift <= item.shift);
    }
}

fn fuzzMarkdownLists(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    for (0..smith.valueRangeAtMost(u8, 0, 64)) |_| {
        try source.appendSlice(alloc, fuzz_markdown_list_pieces[smith.index(fuzz_markdown_list_pieces.len)]);
    }

    var whole = MarkdownProcessor{};
    defer whole.deinit(alloc);
    var whole_out: std.ArrayList(u8) = .empty;
    defer whole_out.deinit(alloc);
    try whole.push(alloc, source.items, &whole_out);
    try expectOpenOrderedItemsNested(&whole);
    try whole.flush(alloc, &whole_out);
    try std.testing.expectEqual(@as(usize, 0), whole.open_ordered_items.items.len);

    var split = MarkdownProcessor{};
    defer split.deinit(alloc);
    var split_out: std.ArrayList(u8) = .empty;
    defer split_out.deinit(alloc);
    var start: usize = 0;
    while (start < source.items.len) {
        const len: usize = smith.valueRangeAtMost(u16, 1, @intCast(source.items.len - start));
        try split.push(alloc, source.items[start..][0..len], &split_out);
        try expectOpenOrderedItemsNested(&split);
        start += len;
    }
    try split.flush(alloc, &split_out);
    try std.testing.expectEqualStrings(whole_out.items, split_out.items);
}

test "Markdown lists render the same however assistant text is split" {
    try std.testing.fuzz({}, fuzzMarkdownLists, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").markdown_lists.*),
    });
}

test "task list items render static pending and completed markers" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "- [ ] pending **task**\n" ++
            "- [x] done\n" ++
            "  * [X] nested done\n" ++
            "- [ ]\n",
        &out,
    );
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x98\x90 \x1b[22mpending \x1b[1mtask\x1b[22m\n" ++
            shared_theme.fx_dark.task_completed_open ++ "\xe2\x9c\x93\x1b[39m done\n" ++
            "  " ++ shared_theme.fx_dark.task_completed_open ++ "\xe2\x9c\x93\x1b[39m nested done\n" ++
            "\x1b[2m\xe2\x98\x90\x1b[22m\n",
        out.items,
    );
}

test "ordered task list items retain their number markers" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "1. [ ] first\n2. [X] done\n", &out);
    try std.testing.expectEqualStrings(
        "  \x1b[2m1.\x1b[22m \x1b[2m\xe2\x98\x90 \x1b[22mfirst\n" ++
            "  \x1b[2m2.\x1b[22m " ++ shared_theme.fx_dark.task_completed_open ++ "\xe2\x9c\x93\x1b[39m done\n",
        out.items,
    );
}

test "task list syntax remains literal outside its bounded grammar" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "- [x]done\n" ++
            "- [-] unsupported\n" ++
            "- [ ]pending\n" ++
            "ordinary [x] prose\n" ++
            "```text\n" ++
            "- [x] literal code\n" ++
            "```\n",
        &out,
    );
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x80\xa2 \x1b[22m[x]done\n" ++
            "\x1b[2m\xe2\x80\xa2 \x1b[22m[-] unsupported\n" ++
            "\x1b[2m\xe2\x80\xa2 \x1b[22m[ ]pending\n" ++
            "ordinary [x] prose\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m- [x] literal code\n",
        out.items,
    );
}

test "task list prefix is retained across streamed input chunks" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "- [x]", &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try processor.push(alloc, " streamed task\n", &out);
    try std.testing.expectEqualStrings(shared_theme.fx_dark.task_completed_open ++ "\xe2\x9c\x93\x1b[39m streamed task\n", out.items);
}

test "blockquote gets a dim vertical rule and renders inline markdown" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "  > **important** note\n", &out);
    try std.testing.expectEqualStrings("  \x1b[2m\xe2\x94\x82 \x1b[22m\x1b[1mimportant\x1b[22m note\n", out.items);
}

test "lazy nested blockquote continuations retain their rules" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "> > first **quoted** line\n", &out);
    try processor.push(alloc, "lazy second line\n> > explicit third line\nlazy fourth line\n\noutside\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22mfirst \x1b[1mquoted\x1b[22m line\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22mlazy second line\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22mexplicit third line\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22mlazy fourth line\n\n" ++
            "outside\n",
        out.items,
    );
}

test "lazy blockquote continuations retain inline links" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "> source\nlazy [link](https://example.com/lazy)\n", &out);
    try std.testing.expect(std.mem.find(u8, out.items, "\n\x1b[2m\xe2\x94\x82 \x1b[22mlazy ") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;id=fx-") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "https://example.com/lazy") != null);
}

test "bounded code tab and blockquote lazy credit bucket, themes, preview parity, and >16 text" {
    const alloc = std.testing.allocator;
    const rail = ansi.vertical_rule_prefix;

    // lazy8: 512 cap, 8*13=104/line -> header + 5 lazy lines = 48 rails; all text kept.
    {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(alloc);
        for (0..8) |_| try input.appendSlice(alloc, "> ");
        try input.appendSlice(alloc, "x\n");
        for (0..200) |_| try input.appendSlice(alloc, "a\n");
        try input.appendSlice(alloc, "TAIL_END\n");
        var p = MarkdownProcessor{};
        defer p.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try p.push(alloc, input.items, &out);
        try p.flush(alloc, &out);
        try std.testing.expectEqual(@as(usize, 6 * 8), std.mem.count(u8, out.items, rail));
        const plain = try stripEscapes(alloc, out.items);
        defer alloc.free(plain);
        try std.testing.expectEqual(@as(usize, 200), std.mem.count(u8, plain, "a\n"));
        try std.testing.expect(std.mem.find(u8, plain, "TAIL_END") != null);
    }

    // lazy16: 16*13=208/line -> header + 2 lazy lines = 48 rails.
    {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(alloc);
        for (0..16) |_| try input.appendSlice(alloc, "> ");
        try input.appendSlice(alloc, "x\n");
        for (0..100) |_| try input.appendSlice(alloc, "a\n");
        var p = MarkdownProcessor{};
        defer p.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try p.push(alloc, input.items, &out);
        try p.flush(alloc, &out);
        try std.testing.expectEqual(@as(usize, 3 * 16), std.mem.count(u8, out.items, rail));
    }

    // lazy32/300/2000: capped at 16, excess '>' blocks lazy continuation -> only 16 rails total.
    for ([_]usize{ 32, 300, 2000 }) |depth| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(alloc);
        for (0..depth) |_| try input.appendSlice(alloc, "> ");
        try input.appendSlice(alloc, "x\n");
        for (0..30) |_| try input.appendSlice(alloc, "a\n");
        var p = MarkdownProcessor{};
        defer p.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try p.push(alloc, input.items, &out);
        try p.flush(alloc, &out);
        try std.testing.expectEqual(@as(usize, 16), std.mem.count(u8, out.items, rail));
        const plain = try stripEscapes(alloc, out.items);
        defer alloc.free(plain);
        try std.testing.expectEqual(@as(usize, 30), std.mem.count(u8, plain, "a\n"));
    }

    // 500sp and 3000sp blockquote.indent: 0 lazy lines (500+13=513 > 512).
    for ([_]usize{ 500, 3000 }) |spaces| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(alloc);
        try input.appendSlice(alloc, "p\n");
        try input.appendNTimes(alloc, ' ', spaces);
        try input.appendSlice(alloc, "> x\n");
        for (0..20) |_| try input.appendSlice(alloc, "a\n");
        var p = MarkdownProcessor{};
        defer p.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try p.push(alloc, input.items, &out);
        try p.flush(alloc, &out);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, rail));
        try std.testing.expect(out.items.len < spaces + 256);
    }

    // RGB theme (28B/rail): depth=8 costs 224B/line -> header + 2 lazy lines = 24 rails.
    {
        var theme = shared_theme.fx_dark;
        theme.quote_open = "\x1b[38;2;240;120;60m";
        shared_theme.activate(theme);
        defer shared_theme.activate(shared_theme.fx_dark);
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(alloc);
        for (0..8) |_| try input.appendSlice(alloc, "> ");
        try input.appendSlice(alloc, "x\n");
        for (0..20) |_| try input.appendSlice(alloc, "a\n");
        var p = MarkdownProcessor{};
        defer p.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try p.push(alloc, input.items, &out);
        try p.flush(alloc, &out);
        try std.testing.expectEqual(@as(usize, 3 * 8), std.mem.count(u8, out.items, rail));
    }

    // cloneForPreview / .decided parity: post-check refill keeps truncated preview and commit equal.
    {
        var p = MarkdownProcessor{};
        defer p.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        for (0..16) |_| try p.push(alloc, "> ", &out);
        try p.push(alloc, "x\na\na\n", &out);
        out.clearRetainingCapacity();

        try p.push(alloc, "hello ", &out);
        var tail_word: std.ArrayList(u8) = .empty;
        defer tail_word.deinit(alloc);
        try tail_word.appendNTimes(alloc, 'x', 300);
        try p.push(alloc, tail_word.items, &out);

        const before = try heldState(alloc, &p);
        defer alloc.free(before);
        var events: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &events);
        _ = try p.renderProvisionalWithPolicy(alloc, &events, .decided);
        const after = try heldState(alloc, &p);
        defer alloc.free(after);
        try std.testing.expectEqualSlices(u8, before, after);

        var preview_text: std.ArrayList(u8) = .empty;
        defer preview_text.deinit(alloc);
        for (events.items) |ev| switch (ev) {
            .text => |t| try preview_text.appendSlice(alloc, t),
            else => {},
        };
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, preview_text.items, rail));

        try p.push(alloc, "\n", &out);
        try p.flush(alloc, &out);
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.items, rail));
        try std.testing.expect(std.mem.find(u8, out.items, "hello ") != null);
    }

    // reset and flushWithCompletions restore the lazy credit bucket.
    {
        var p = MarkdownProcessor{};
        defer p.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var header_16: std.ArrayList(u8) = .empty;
        defer header_16.deinit(alloc);
        for (0..16) |_| try header_16.appendSlice(alloc, "> ");
        try header_16.appendSlice(alloc, "x\n");

        // Exhaust credit down to 104 via 2 lazy lines, then break with blank line.
        try p.push(alloc, header_16.items, &out);
        try p.push(alloc, "a\na\n\n", &out);
        out.clearRetainingCapacity();
        try p.push(alloc, header_16.items, &out);
        try p.push(alloc, "a\n", &out);
        try std.testing.expectEqual(@as(usize, 16), std.mem.count(u8, out.items, rail));

        // reset restores 512 credit.
        p.reset(alloc);
        out.clearRetainingCapacity();
        try p.push(alloc, header_16.items, &out);
        try p.push(alloc, "a\n", &out);
        try std.testing.expectEqual(@as(usize, 32), std.mem.count(u8, out.items, rail));

        // Exhaust again, then flushWithCompletions restores 512 credit.
        try p.push(alloc, "a\n", &out);
        try p.flushWithCompletions(alloc, &out, .{});
        out.clearRetainingCapacity();
        try p.push(alloc, header_16.items, &out);
        try p.push(alloc, "a\n", &out);
        try std.testing.expectEqual(@as(usize, 32), std.mem.count(u8, out.items, rail));
    }

    // >16-level quote keeps ALL text: 16 rails + exact excess '>' markers + prefix/middle/suffix.
    {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(alloc);
        for (0..20) |_| try input.appendSlice(alloc, "> ");
        try input.appendSlice(alloc, "START-MARK middle-payload-123 END-MARK\n");
        var p = MarkdownProcessor{};
        defer p.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try p.push(alloc, input.items, &out);
        try p.flush(alloc, &out);
        const plain = try stripEscapes(alloc, out.items);
        defer alloc.free(plain);
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(alloc);
        for (0..16) |_| try expected.appendSlice(alloc, rail);
        try expected.appendSlice(alloc, "> > > > START-MARK middle-payload-123 END-MARK\n");
        try std.testing.expectEqualStrings(expected.items, plain);
    }
}

test "lazy blockquotes stop before structural rows and preserve EOF backslashes" {
    const alloc = std.testing.allocator;
    const RuleCapture = struct {
        calls: usize = 0,

        fn deliver(raw: *anyopaque, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = RuleCapture{};
    var rule_completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = RuleCapture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "> quote\nlazy continuation\n===\n---\noutside\n> quote again\n- list item\n> quote at EOF\nlazy EOF\\",
        &out,
        .{ .thematic_rule = &rule_completion },
    );
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &rule_completion });
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x94\x82 \x1b[22mquote\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mlazy continuation\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m===\n" ++
            "outside\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mquote again\n" ++
            "\x1b[2m\xe2\x80\xa2 \x1b[22mlist item\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mquote at EOF\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mlazy EOF\\",
        out.items,
    );
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
}

test "lazy blockquotes end before headings and fences" {
    const alloc = std.testing.allocator;
    const RuleCapture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture: u8 = 0;
    var rule_completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = RuleCapture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "> quote before heading\n# heading\nheading outside\n> quote before fence\n```zig\ncode\n```\nafter fence\n",
        &out,
        .{ .thematic_rule = &rule_completion },
    );
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &rule_completion });
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x94\x82 \x1b[22mquote before heading\n" ++
            "\x1b[1m\x1b[4mheading\x1b[24m\x1b[22m\n" ++
            "heading outside\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mquote before fence\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22mcode\n" ++
            "after fence\n",
        out.items,
    );
}

test "reset clears lazy blockquote state" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "> quote\n", &out);
    processor.reset(alloc);
    try processor.push(alloc, "next turn\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x94\x82 \x1b[22mquote\nnext turn\n",
        out.items,
    );
}

test "flushing ends lazy blockquote state" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "> quote\n", &out);
    try processor.flush(alloc, &out);
    try processor.push(alloc, "next stream\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x94\x82 \x1b[22mquote\nnext stream\n",
        out.items,
    );
}

test "nested blockquotes render every valid marker and preserve malformed inner syntax" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "  > > **deep** note\n" ++
            "> > > third depth\n" ++
            "> >\n" ++
            ">> compact\n" ++
            "> >not\n",
        &out,
    );
    try std.testing.expectEqualStrings(
        "  \x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[1mdeep\x1b[22m note\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22mthird depth\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22m\n" ++
            ">> compact\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m>not\n",
        out.items,
    );
}

test "nested blockquote remains buffered until its terminating newline" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "> > **chunked", &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try processor.push(alloc, " nested**\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[1mchunked nested\x1b[22m\n",
        out.items,
    );
}

test "blockquote without a marker separator stays literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, ">not a blockquote\n", &out);
    try std.testing.expectEqualStrings(">not a blockquote\n", out.items);
}

test "code fence toggles block state" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "```zig\nconst x = 1;\n```\n", &out);
    const expected = "\x1b[2m\xe2\x94\x82 \x1b[22mconst x = 1;\n";
    try std.testing.expectEqualStrings(expected, out.items);
    try std.testing.expect(!processor.in_code_block);
}

test "code block preserves inline markers literally" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "```\nfoo **bar** baz\n```\n", &out);
    const expected = "\x1b[2m\xe2\x94\x82 \x1b[22mfoo **bar** baz\n";
    try std.testing.expectEqualStrings(expected, out.items);
}

test "tilde code fence keeps literal code and ignores backtick fence" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "~~~zig\nconst value = **1**;\n```\n~~~\n", &out);

    const expected =
        "\x1b[2m\xe2\x94\x82 \x1b[22mconst value = **1**;\n" ++
        "\x1b[2m\xe2\x94\x82 \x1b[22m```\n";
    try std.testing.expectEqualStrings(expected, out.items);
    try std.testing.expect(!processor.in_code_block);
}

test "tilde code fence completion retains language and literal source" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        block: ?CodeBlockPayload = null,

        fn deinit(self: *@This()) void {
            if (self.block) |*block| block.deinit(alloc);
        }

        fn deliver(raw: *anyopaque, block: CodeBlockPayload, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.block = block;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    defer capture.deinit();
    var completion = CodeBlockCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "Before block.\n~~~  Zig example\n  const value = **1**;\n```\n~~~\nAfter block.\n",
        &out,
        .{ .code = &completion },
    );

    try std.testing.expectEqualStrings("Before block.\nAfter block.\n", out.items);
    const block = capture.block orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Zig", block.language);
    try std.testing.expectEqualStrings("  const value = **1**;\n```\n", block.code);
}

test "unterminated tilde code fence flushes its semantic payload" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        block: ?CodeBlockPayload = null,

        fn deinit(self: *@This()) void {
            if (self.block) |*block| block.deinit(alloc);
        }

        fn deliver(raw: *anyopaque, block: CodeBlockPayload, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.block = block;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    defer capture.deinit();
    var completion = CodeBlockCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(alloc, "~~~text\nlast line", &out, .{ .code = &completion });
    try processor.flushWithCompletions(alloc, &out, .{ .code = &completion });

    const block = capture.block orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("text", block.language);
    try std.testing.expectEqualStrings("last line\n", block.code);
}

test "markdown completion normalizes CRLF across chunks before capturing code fences" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        block: ?CodeBlockPayload = null,

        fn deinit(self: *@This()) void {
            if (self.block) |*block| block.deinit(alloc);
        }

        fn deliver(raw: *anyopaque, block: CodeBlockPayload, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.block = block;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    defer capture.deinit();
    var completion = CodeBlockCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "Before block.\r\n```  Zig example\r",
        &out,
        .{ .code = &completion },
    );
    try processor.pushWithCompletions(
        alloc,
        "\n  const value = **1**;\r\n```\r\nAfter block.\r\n",
        &out,
        .{ .code = &completion },
    );

    try std.testing.expectEqualStrings("Before block.\nAfter block.\n", out.items);
    const block = capture.block orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Zig", block.language);
    try std.testing.expectEqualStrings("  const value = **1**;\n", block.code);
}

test "indented code completion deindents literal lines and reprocesses its terminator" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        block: ?CodeBlockPayload = null,

        fn deinit(self: *@This()) void {
            if (self.block) |*block| block.deinit(alloc);
        }

        fn deliver(raw: *anyopaque, block: CodeBlockPayload, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.block = block;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    defer capture.deinit();
    var completion = CodeBlockCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "\n    | literal | pipe |\n    ```zig\n    const value = **1**;\n        nested\nplain text\n",
        &out,
        .{ .code = &completion },
    );

    const block = capture.block orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("", block.language);
    try std.testing.expectEqualStrings(
        "| literal | pipe |\n```zig\nconst value = **1**;\n    nested\n",
        block.code,
    );
    try std.testing.expectEqualStrings("\nplain text\n", out.items);
    try std.testing.expect(!processor.in_code_block);
}

test "indented code completion accepts a response-leading tab and flushes at EOF" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        block: ?CodeBlockPayload = null,

        fn deinit(self: *@This()) void {
            if (self.block) |*block| block.deinit(alloc);
        }

        fn deliver(raw: *anyopaque, block: CodeBlockPayload, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.block = block;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    defer capture.deinit();
    var completion = CodeBlockCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(alloc, "\t  tail", &out, .{ .code = &completion });
    try processor.flushWithCompletions(alloc, &out, .{ .code = &completion });

    const block = capture.block orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("", block.language);
    try std.testing.expectEqualStrings("  tail\n", block.code);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

test "indented code requires a blank boundary and yields to list and lazy quote content" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        block: ?CodeBlockPayload = null,

        fn deinit(self: *@This()) void {
            if (self.block) |*block| block.deinit(alloc);
        }

        fn deliver(raw: *anyopaque, block: CodeBlockPayload, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.block = block;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    defer capture.deinit();
    var completion = CodeBlockCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(
        alloc,
        "paragraph\n    continuation\n\n   three spaces\n\n    - list item\n> quote\n    lazy continuation\n\nafter quote\n",
        &out,
        .{ .code = &completion },
    );

    try std.testing.expect(capture.block == null);
    try std.testing.expect(std.mem.find(u8, out.items, "    continuation") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "   three spaces") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[2m\xe2\x94\x82 \x1b[22m    lazy continuation") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[2m\xe2\x94\x82 \x1b[22m- list item") == null);
}

test "reset clears an unfinished indented code block" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "    stale code\n", &out);
    try std.testing.expect(processor.in_code_block);

    processor.reset(alloc);
    try std.testing.expect(!processor.in_code_block);
    try processor.push(alloc, "after reset\n", &out);

    try std.testing.expectEqualStrings("\x1b[2m\xe2\x94\x82 \x1b[22mstale code\nafter reset\n", out.items);
}

test "code block payload clone frees language if code allocation fails" {
    const alloc = testing_allocator.no_resize;
    var source = CodeBlockPayload{
        .language = try alloc.dupe(u8, "zig"),
        .code = try alloc.dupe(u8, "const value = 1;\n"),
    };
    defer source.deinit(alloc);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, source.clone(failing.allocator()));
}

test "markdown completion flushes an unterminated code fence" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        block: ?CodeBlockPayload = null,

        fn deinit(self: *@This()) void {
            if (self.block) |*block| block.deinit(alloc);
        }

        fn deliver(raw: *anyopaque, block: CodeBlockPayload, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.block = block;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    defer capture.deinit();
    var completion = CodeBlockCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(alloc, "```text\nlast line", &out, .{ .code = &completion });
    try processor.flushWithCompletions(alloc, &out, .{ .code = &completion });

    const block = capture.block orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("text", block.language);
    try std.testing.expectEqualStrings("last line\n", block.code);
}

test "line intake buffers partial lines and shows standalone carriage returns as text" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, ">", &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    try processor.push(alloc, "\n", &out);
    try std.testing.expectEqualStrings("\x1b[2m\xe2\x94\x82 \x1b[22m\n", out.items);

    out.clearRetainingCapacity();
    try processor.push(alloc, "**bol", &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try processor.push(alloc, "d** rest\n", &out);
    try std.testing.expectEqualStrings("\x1b[1mbold\x1b[22m rest\n", out.items);

    out.clearRetainingCapacity();
    try processor.push(alloc, "run `zig", &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try processor.push(alloc, " build` now\n", &out);
    try std.testing.expectEqualStrings("run " ++ shared_theme.fx_dark.inline_code_open ++ "zig build\x1b[39m now\n", out.items);

    out.clearRetainingCapacity();
    // Only a line feed ends a line. A carriage return inside one would move the
    // cursor back over the line's gutter, so it shows as text.
    try processor.push(alloc, "left\rright\n", &out);
    try std.testing.expectEqualStrings("left\\x0dright\n", out.items);
}

test "flush emits pending line without newline" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "partial", &out);
    try processor.flush(alloc, &out);
    try std.testing.expectEqualStrings("partial", out.items);
}

test "flush keeps an unmatched emphasis opener literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "oops **never closed", &out);
    try processor.flush(alloc, &out);
    try std.testing.expectEqualStrings("oops **never closed", out.items);
}

test "flush keeps an unpaired backtick literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "run `zig build", &out);
    try processor.flush(alloc, &out);
    try std.testing.expectEqualStrings("run `zig build", out.items);
}

test "emphasis pairs by the delimiter stack and unmatched runs stay literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "*not a list item\n" ++
            "**bold** then **open\n" ++
            "~~gone~~ and ~~stays\n" ++
            "a ` b **bold**\n" ++
            "**bold with `code` inside** *it*\n" ++
            "***both*** and **`code`**\n" ++
            "See *italic** plain\n" ++
            "text **** here **bold** and ~~~~ then ~~gone~~ and *** end\n" ++
            "**a __b__ c** and *x _y_ z*\n" ++
            "foo*bar*baz and snake_case_name and 3 * 5 = 15\n",
        &out,
    );
    try std.testing.expectEqualStrings(
        "*not a list item\n" ++
            "\x1b[1mbold\x1b[22m then **open\n" ++
            "\x1b[9mgone\x1b[29m and ~~stays\n" ++
            "a ` b \x1b[1mbold\x1b[22m\n" ++
            "\x1b[1mbold with " ++ shared_theme.fx_dark.inline_code_open ++ "code\x1b[39m\x1b[1m inside\x1b[22m \x1b[3mit\x1b[23m\n" ++
            "\x1b[3m\x1b[1mboth\x1b[22m\x1b[23m and \x1b[1m" ++ shared_theme.fx_dark.inline_code_open ++ "code\x1b[39m\x1b[1m\x1b[22m\n" ++
            "See \x1b[3mitalic\x1b[23m* plain\n" ++
            "text **** here \x1b[1mbold\x1b[22m and ~~~~ then \x1b[9mgone\x1b[29m and *** end\n" ++
            "\x1b[1ma \x1b[1mb\x1b[22m\x1b[1m c\x1b[22m and \x1b[3mx \x1b[3my\x1b[23m\x1b[3m z\x1b[23m\n" ++
            "foo\x1b[3mbar\x1b[23mbaz and snake_case_name and 3 * 5 = 15\n",
        out.items,
    );
}

test "emphasis lookahead agrees with links, code spans, and bare URLs" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    // A backtick inside link text is not a code opener and a star inside a
    // code span is not a closer.
    try processor.push(alloc, "[use `](https://example.com) **bold** `code`\n[use `](https://example.com) *open `code*`\n", &out);
    try std.testing.expect(std.mem.endsWith(u8, tu.nthLine(out.items, 0).?, " \x1b[1mbold\x1b[22m " ++ shared_theme.fx_dark.inline_code_open ++ "code\x1b[39m"));
    try std.testing.expect(std.mem.endsWith(u8, tu.nthLine(out.items, 1).?, " *open " ++ shared_theme.fx_dark.inline_code_open ++ "code*\x1b[39m"));

    // Emphasis around a multi backtick code span still pairs.
    out.clearRetainingCapacity();
    try processor.push(alloc, "See _a ``b`c`` d_ end\n", &out);
    try std.testing.expectEqualStrings("See \x1b[3ma " ++ shared_theme.fx_dark.inline_code_open ++ "b`c\x1b[39m\x1b[3m d\x1b[23m end\n", out.items);

    // URL punctuation is never read as markup, and a delimiter that ends a
    // URL still closes the span around it.
    out.clearRetainingCapacity();
    try processor.push(alloc, "https://example.com/`x*y` **bold** `code`\n", &out);
    try std.testing.expect(std.mem.find(u8, out.items, ";https://example.com/`x*y`\x1b\\") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.items, " \x1b[1mbold\x1b[22m " ++ shared_theme.fx_dark.inline_code_open ++ "code\x1b[39m\n"));
    // A trailing delimiter is trimmed from the URL and closes the span.
    out.clearRetainingCapacity();
    try processor.push(alloc, "*see https://example.com/a* and `code`\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b[3msee \x1b]8;id=fx-"));
    try std.testing.expect(std.mem.endsWith(
        u8,
        out.items,
        ";https://example.com/a\x1b\\\x1b[4m\x1b[38;5;75mhttps://example.com/a\x1b[39m\x1b[24m\x1b]8;;\x1b\\\x1b[3m\x1b[23m and " ++ shared_theme.fx_dark.inline_code_open ++ "code\x1b[39m\n",
    ));
    // Like a GFM autolink, a URL extends to the next whitespace regardless of
    // active styles, so interior punctuation belongs to the URL and the rest
    // of the line is read after it.
    out.clearRetainingCapacity();
    try processor.push(alloc, "*https://example.com/a*`some code` **bold** `x`\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "*\x1b]8;"));
    try std.testing.expect(std.mem.find(u8, out.items, ";https://example.com/a*`some\x1b\\") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.items, " code" ++ shared_theme.fx_dark.inline_code_open ++ "**bold**\x1b[39mx`\n"));
    out.clearRetainingCapacity();
    try processor.push(alloc, "text **** https://example.com\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "text **** \x1b]8;"));
}

test "emphasis flanking reads neighbouring code points not bytes" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    // An em dash, curly quotes, and a fullwidth comma are punctuation, so the
    // marker beside them opens or closes; CJK letters are word characters,
    // so a star still delimits between them while an underscore does not.
    // Letters outside ASCII such as the micro sign are still letters, so an
    // underscore between them stays intraword.
    try processor.push(alloc, "a\xc2\xb5_b_ and x\xc2\xaa_y_ and \xe3\x80\xb1_z_\n", &out);
    try std.testing.expectEqualStrings("a\xc2\xb5_b_ and x\xc2\xaa_y_ and \xe3\x80\xb1_z_\n", out.items);
    out.clearRetainingCapacity();
    try processor.push(alloc, "a\xe2\x80\x94_b_ \xe2\x80\x9c*q*\xe2\x80\x9d \xe4\xb8\xad*\xe5\xbc\xb7*\xe8\xaa\xbf \xe4\xb8\xad_\xe5\xbc\xb7_\xe8\xaa\xbf **x**\xef\xbc\x8c\n", &out);
    try std.testing.expectEqualStrings(
        "a\xe2\x80\x94\x1b[3mb\x1b[23m \xe2\x80\x9c\x1b[3mq\x1b[23m\xe2\x80\x9d \xe4\xb8\xad\x1b[3m\xe5\xbc\xb7\x1b[23m\xe8\xaa\xbf \xe4\xb8\xad_\xe5\xbc\xb7_\xe8\xaa\xbf \x1b[1mx\x1b[22m\xef\xbc\x8c\n",
        out.items,
    );
}

test "heading with unmatched strong marker keeps it literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "## 2 ** 8 and **strong** and __also__\n", &out);
    try std.testing.expectEqualStrings("\x1b[1m2 ** 8 and strong and also\x1b[22m\n", out.items);
}

test "long lines of unmatched or unbalanced delimiters render in linear time" {
    const alloc = std.testing.allocator;
    const io_mod = @import("../shared/io.zig");
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);

    const shapes = [_]struct { prefix: []const u8, unit: []const u8, repeat: usize, suffix: []const u8 }{
        .{ .prefix = "", .unit = "*a _b ~~c ", .repeat = 40_000, .suffix = "\n" },
        .{ .prefix = "", .unit = "a* b_ c~~ ", .repeat = 40_000, .suffix = "\n" },
        .{ .prefix = "", .unit = "*a https://example.com/b _c ~~d ", .repeat = 20_000, .suffix = "\n" },
        .{ .prefix = "text ", .unit = "*", .repeat = 64 * 1024, .suffix = "x\n" },
        .{ .prefix = "https://example.com ", .unit = "*", .repeat = 64 * 1024, .suffix = "\n" },
        .{ .prefix = "*a", .unit = "*", .repeat = 64 * 1024, .suffix = "x\n" },
        .{ .prefix = "", .unit = "[", .repeat = 64 * 1024, .suffix = "\n" },
        .{ .prefix = "", .unit = "![", .repeat = 32 * 1024, .suffix = "\n" },
        .{ .prefix = "", .unit = "[", .repeat = 64 * 1024, .suffix = "]\n" },
        .{ .prefix = "", .unit = "![", .repeat = 32 * 1024, .suffix = "]\n" },
        .{ .prefix = "", .unit = "[^", .repeat = 32 * 1024, .suffix = "]\n" },
    };
    // Deeply nested successful pairs must not re-walk consumed ranges.
    out.clearRetainingCapacity();
    line.clearRetainingCapacity();
    for (0..32_000) |_| try line.appendSlice(alloc, "*a ");
    for (0..32_000) |_| try line.appendSlice(alloc, "b* ");
    try line.append(alloc, '\n');
    const nested_started = io_mod.nanoTimestamp();
    try processor.push(alloc, line.items, &out);
    try std.testing.expect(@divTrunc(io_mod.nanoTimestamp() - nested_started, std.time.ns_per_ms) < 500);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b[3ma \x1b[3ma "));
    // A closer that matches part of its run and then fails to place the rest
    // must cache that failed remainder instead of rescanning other openers.
    out.clearRetainingCapacity();
    line.clearRetainingCapacity();
    for (0..32_000) |_| try line.appendSlice(alloc, "*a ");
    for (0..32_000) |_| try line.appendSlice(alloc, "_b c__ ");
    try line.append(alloc, '\n');
    const residual_started = io_mod.nanoTimestamp();
    try processor.push(alloc, line.items, &out);
    try std.testing.expect(@divTrunc(io_mod.nanoTimestamp() - residual_started, std.time.ns_per_ms) < 500);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[3mb c\x1b[23m_ ") != null);
    for (shapes) |shape| {
        out.clearRetainingCapacity();
        line.clearRetainingCapacity();
        try line.appendSlice(alloc, shape.prefix);
        for (0..shape.repeat) |_| try line.appendSlice(alloc, shape.unit);
        try line.appendSlice(alloc, shape.suffix);
        const started = io_mod.nanoTimestamp();
        try processor.push(alloc, line.items, &out);
        const elapsed_ms = @divTrunc(io_mod.nanoTimestamp() - started, std.time.ns_per_ms);
        try std.testing.expect(elapsed_ms < 500);
    }
}

test "header with inline markdown" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "## Using `fx` in CI\n", &out);
    try std.testing.expectEqualStrings("\x1b[1mUsing " ++ shared_theme.fx_dark.inline_code_open ++ "fx\x1b[39m\x1b[1m in CI\x1b[22m\n", out.items);
}

test "inline code ignores bold markers inside" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "use `**literal**` here\n", &out);
    try std.testing.expectEqualStrings("use " ++ shared_theme.fx_dark.inline_code_open ++ "**literal**\x1b[39m here\n", out.items);
}

test "pipe table header separator has junction aligned with column pipes" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "| Name | Age |\n" ++
        "|------|-----|\n" ++
        "| Ana  | 30  |\n" ++
        "| Bob  | 7   |\n";
    try processor.push(alloc, input, &out);
    try processor.flush(alloc, &out);

    const expected =
        "\x1b[1mName\x1b[22m \xe2\x94\x82 \x1b[1mAge\x1b[22m\n" ++
        "\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\xbc\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\n" ++
        "Ana  \xe2\x94\x82 30 \n" ++
        "Bob  \xe2\x94\x82 7  \n";
    try std.testing.expectEqualStrings(expected, out.items);
}

test "single-column pipe table has no junction on separator" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "| Header |\n" ++
        "|--------|\n" ++
        "| data   |\n";
    try processor.push(alloc, input, &out);
    try processor.flush(alloc, &out);

    try std.testing.expect(std.mem.find(u8, out.items, "\xe2\x94\xbc") == null);
    try std.testing.expect(std.mem.find(u8, out.items, "\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80") != null);
}

test "pipe table with markdown in cells aligns dividers across all rows" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "| Aspect | Value |\n" ++
        "|--------|-------|\n" ++
        "| **bold** | x |\n" ++
        "| plain    | y |\n";
    try processor.push(alloc, input, &out);
    try processor.flush(alloc, &out);

    const expected =
        "\x1b[1mAspect\x1b[22m \xe2\x94\x82 \x1b[1mValue\x1b[22m\n" ++
        "\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\xbc\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\n" ++
        "\x1b[1mbold\x1b[22m   \xe2\x94\x82 x    \n" ++
        "plain  \xe2\x94\x82 y    \n";
    try std.testing.expectEqualStrings(expected, out.items);
}

test "escaped pipes stay inside table cells while even backslashes retain delimiters" {
    const alloc = std.testing.allocator;
    var table = try parseTablePayload(
        alloc,
        "| Command | Result |\n" ++
            "| --- | --- |\n" ++
            "| printf \\| grep | works |\n",
    );
    defer table.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), table.column_count);
    try std.testing.expectEqualStrings("printf | grep", table.rows[1].cells[0]);
    try std.testing.expect(!isPipeLine("literal \\| pipe"));
    try std.testing.expect(isPipeLine("literal \\\\| delimiter"));
}

test "three-column pipe table aligns junctions with every column pipe" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "| A | B  | C   |\n" ++
        "|---|----|-----|\n" ++
        "| 1 | 22 | 333 |\n";
    try processor.push(alloc, input, &out);
    try processor.flush(alloc, &out);

    const expected_separator =
        "\xe2\x94\x80\xe2\x94\x80\xe2\x94\xbc\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\xbc\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\n";
    try std.testing.expect(std.mem.find(u8, out.items, expected_separator) != null);
    try std.testing.expect(std.mem.find(u8, out.items, "1 \xe2\x94\x82 22 \xe2\x94\x82 333\n") != null);
}

test "pipe table without separator falls back to plain lines" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input = "| just one |\n| stray pipes |\n";
    try processor.push(alloc, input, &out);
    try processor.flush(alloc, &out);
    try std.testing.expectEqualStrings("| just one |\n| stray pipes |\n", out.items);
}

test "pipe table preceded by paragraph and followed by paragraph" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "Before table.\n" ++
        "| a | b |\n" ++
        "|---|---|\n" ++
        "| 1 | 2 |\n" ++
        "After table.\n";
    try processor.push(alloc, input, &out);

    try std.testing.expect(std.mem.startsWith(u8, out.items, "Before table.\n"));
    try std.testing.expect(std.mem.endsWith(u8, out.items, "After table.\n"));
}

test "borderless GFM table (no leading/trailing pipes) is detected and rendered" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "Name | Age\n" ++
        "-----|-----\n" ++
        "Ana  | 30\n" ++
        "Bob  | 7\n";
    try processor.push(alloc, input, &out);
    try processor.flush(alloc, &out);

    try std.testing.expect(std.mem.find(u8, out.items, "\xe2\x94\x82") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\xe2\x94\xbc") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[1mName\x1b[22m") != null);
}

test "borderless separator with spaces around pipe is accepted" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "Característica | Vercel | Cloudflare\n" ++
        "-------------- | ------ | ----------\n" ++
        "Enfoque principal | Frontend | Edge compute\n";
    try processor.push(alloc, input, &out);
    try processor.flush(alloc, &out);

    try std.testing.expect(std.mem.find(u8, out.items, "\xe2\x94\x82") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\xe2\x94\xbc") != null);
}

test "paragraph with single inline pipe falls back to plain (no separator)" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "Use cmd | grep foo to filter.\n" ++
        "Then review the output.\n";
    try processor.push(alloc, input, &out);

    try std.testing.expect(std.mem.find(u8, out.items, "\xe2\x94\x82") == null);
    try std.testing.expect(std.mem.find(u8, out.items, "Use cmd | grep foo") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "Then review the output.") != null);
}

test "header with nested **bold** stays fully bold across the whole line" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "## **Directory** Structure\n", &out);
    try std.testing.expectEqualStrings("\x1b[1mDirectory Structure\x1b[22m\n", out.items);
}

test "header keeps italic and code inline" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "# *note* about `fx`\n", &out);
    try std.testing.expectEqualStrings(
        "\x1b[1m\x1b[4m\x1b[3mnote\x1b[23m about " ++ shared_theme.fx_dark.inline_code_open ++ "fx\x1b[39m\x1b[1m\x1b[4m\x1b[24m\x1b[22m\n",
        out.items,
    );
}

test "strikethrough wraps with ANSI" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "was ~~wrong~~ now right\n", &out);
    try std.testing.expectEqualStrings("was \x1b[9mwrong\x1b[29m now right\n", out.items);
}

test "stray tildes between spaces stay literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "path is ~~ /tmp\n", &out);
    try std.testing.expectEqualStrings("path is ~~ /tmp\n", out.items);
}

test "horizontal rule with dashes renders dim line" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "---\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, out.items, dim_open));
    try std.testing.expect(std.mem.endsWith(u8, out.items, dim_close ++ "\n"));
    const glyphs = std.mem.count(u8, out.items, table_horiz);
    try std.testing.expectEqual(@as(usize, horizontal_rule_width), glyphs);
}

test "thematic rule completion handles newline and EOF without matching H6 content" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        calls: usize = 0,

        fn deliver(raw: *anyopaque, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = Capture{};
    var completion = ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };

    try processor.pushWithCompletions(alloc, "---\n", &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    try processor.pushWithCompletions(alloc, "___", &out, .{ .thematic_rule = &completion });
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    var h6: std.ArrayList(u8) = .empty;
    defer h6.deinit(alloc);
    try h6.appendSlice(alloc, "###### ");
    var i: usize = 0;
    while (i < horizontal_rule_width) : (i += 1) try h6.appendSlice(alloc, table_horiz);
    try h6.append(alloc, '\n');
    try processor.pushWithCompletions(alloc, h6.items, &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
    try std.testing.expect(out.items.len > 0);
}

test "horizontal rule with asterisks and spaces also renders" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "* * *\n", &out);
    try std.testing.expect(std.mem.find(u8, out.items, table_horiz) != null);
    try std.testing.expect(std.mem.find(u8, out.items, "*") == null);
}

test "hyphen-space line is a list, not a rule" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "- item\n", &out);
    try std.testing.expect(std.mem.find(u8, out.items, "\xe2\x80\xa2") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\xe2\x94\x80") == null);
}

test "nested unordered list preserves indent" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "  - nested item\n", &out);
    try std.testing.expectEqualStrings("  \x1b[2m\xe2\x80\xa2 \x1b[22mnested item\n", out.items);
}

test "nested ordered list preserves indent" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "    1. sub-step\n", &out);
    try std.testing.expectEqualStrings("      \x1b[2m1.\x1b[22m sub-step\n", out.items);
}

test "right-aligned GFM column pads cell on the left" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "| Name | Score |\n" ++
        "|:-----|------:|\n" ++
        "| Ana  |     5 |\n";
    try processor.push(alloc, input, &out);
    try processor.flush(alloc, &out);

    try std.testing.expect(std.mem.find(u8, out.items, "    5\n") != null);
}

test "center-aligned GFM column pads both sides" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "| Name | Note |\n" ++
        "|------|:----:|\n" ++
        "| Ana  | ok   |\n";
    try processor.push(alloc, input, &out);
    try processor.flush(alloc, &out);

    try std.testing.expect(std.mem.find(u8, out.items, " ok \n") != null);
}

test "pipe table parsing retains styled cells alignment and ragged rows" {
    const alloc = std.testing.allocator;
    var table = try parseTablePayload(
        alloc,
        "| Name | State | Count |\n" ++
            "|:-----|:-----:|------:|\n" ++
            "| **api** | ready | 7 | extra |\n" ++
            "| worker | |\n",
    );
    defer table.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 4), table.column_count);
    try std.testing.expectEqual(@as(usize, 3), table.rows.len);
    try std.testing.expectEqual(TableColumnAlign.center, table.alignments[1]);
    try std.testing.expectEqual(TableColumnAlign.right, table.alignments[2]);
    try std.testing.expectEqualStrings("\x1b[1mapi\x1b[22m", table.rows[1].cells[0]);
    try std.testing.expectEqualStrings("extra", table.rows[1].cells[3]);
    try std.testing.expectEqual(@as(usize, 2), table.rows[2].cells.len);
}

test "pipe table inside code block stays literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "```\n" ++
        "| not | a |\n" ++
        "|-----|---|\n" ++
        "| table | really |\n" ++
        "```\n";
    try processor.push(alloc, input, &out);

    try std.testing.expect(std.mem.find(u8, out.items, "| not | a |") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "| table | really |") != null);
}

const PreviewDoc = struct { name: []const u8, source: []const u8 };

const preview_docs = [_]PreviewDoc{
    .{ .name = "s1-reply", .source = "Streaming **bold words** and `inline code` with a [link](https://example.com) here.\n\n## Heading\n\n- item one\n- item two\n\n```zig\nconst x = 1;\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nTitle line\n===\n\nEnd *italic* text.\n" },
    .{ .name = "setext-thematic", .source = "Workspace *overview*\n===\nInstallation **guide**\n---\n\n---\n" },
    .{ .name = "setext-eof", .source = "ordinary title\n" },
    .{ .name = "definition-list", .source = "Status\n: **Running**\n: second definition\n" },
    .{ .name = "footnote", .source = "The cache is scoped to this request.[^cache]\n[^cache]: It is discarded after the request completes.\n" },
    .{ .name = "nested-fence", .source = "````md\n```zig\ninner\n```\n````\nafter\n" },
    .{ .name = "blockquote", .source = "> ## Note\n> - one\n> 2. two\n> - [x] done\n> plain\n" },
    .{ .name = "list-with-fence", .source = "1. step\n   ```sh\n   ls -la\n     nested\n   ```\n- next\n" },
    .{ .name = "ordered-list", .source = "1. step one\n" },
    .{ .name = "bold-italic", .source = "hi **there** friend\nuse *this* quickly\n" },
    .{ .name = "nested-strong", .source = "**outer __inner__ suffix** __outer **inner** suffix__\n" },
    .{ .name = "heading-code-span", .source = "## Run ``**raw**`` now\n" },
    .{ .name = "link-osc8", .source = "see [docs](https://example.com) please\n" },
    .{ .name = "link-parens", .source = "[w](https://en.wikipedia.org/wiki/Foo_(bar)) tail\n" },
    .{ .name = "image", .source = "![](https://example.com/diagram.png)\n" },
    .{ .name = "autolinks", .source = "see <https://example.com/docs\\_literal> and <dev@example.com> plus <git+ssh://example.com/repo>\n" },
    .{ .name = "table", .source = "Before table.\n| Name | Age |\n|------|-----|\n| Ana  | 30  |\n| Bob  | 7   |\nAfter table.\n" },
    .{ .name = "table-links", .source = "| Link |\n|------|\n| [first](https://first.example) |\n" },
    .{ .name = "s4-table-code", .source = "Before the table.\n\n| Key | Value |\n|-----|-------|\n| mode | **fast** |\n\n```sh\nls -la\n```\n\nAfter the code.\n" },
    .{ .name = "list-pipes-in-code", .source = list_with_pipes_in_code },
    .{ .name = "prose-pipes-in-code", .source = "Use `a || b` when the left side may be null.\nThen `c || d` falls back too.\n" },
    .{ .name = "quote-pipes-in-code", .source = "> run `x | y` here\n> and `y | z` too\n" },
    .{ .name = "pipes-then-table", .source = "1. use `a || b`\n2. or `c || d`\n\n| a | b |\n|---|---|\n| 1 | 2 |\n" },
};

const equal_docs = [_]PreviewDoc{
    .{ .name = "tall-table", .source = "| Item | Count | Note |\n|------|------:|------|\n| item-1 | 3 | **note 1** |\n| item-2 | 6 | **note 2** |\n| item-3 | 9 | **note 3** |\n| item-4 | 12 | **note 4** |\n| item-5 | 15 | **note 5** |\n| item-6 | 18 | **note 6** |\n| item-7 | 21 | **note 7** |\n| item-8 | 24 | **note 8** |\n| item-9 | 27 | **note 9** |\n| item-10 | 30 | **note 10** |\n| item-11 | 33 | **note 11** |\n| item-12 | 36 | **note 12** |\n| item-13 | 39 | **note 13** |\n| item-14 | 42 | **note 14** |\n| item-15 | 45 | **note 15** |\n| item-16 | 48 | **note 16** |\n| item-17 | 51 | **note 17** |\n| item-18 | 54 | **note 18** |\n| item-19 | 57 | **note 19** |\n| item-20 | 60 | **note 20** |\n| item-21 | 63 | **note 21** |\n| item-22 | 66 | **note 22** |\n| item-23 | 69 | **note 23** |\n| item-24 | 72 | **note 24** |\n| item-25 | 75 | **note 25** |\n| item-26 | 78 | **note 26** |\n| item-27 | 81 | **note 27** |\n| item-28 | 84 | **note 28** |\n| item-29 | 87 | **note 29** |\n| item-30 | 90 | **note 30** |\n| item-31 | 93 | **note 31** |\n| item-32 | 96 | **note 32** |\n| item-33 | 99 | **note 33** |\n| item-34 | 102 | **note 34** |\n| item-35 | 105 | **note 35** |\n| item-36 | 108 | **note 36** |\n| item-37 | 111 | **note 37** |\n| item-38 | 114 | **note 38** |\n| item-39 | 117 | **note 39** |\n| item-40 | 120 | **note 40** |\n" },
    .{ .name = "table-marks-links", .source = "| `code` | [link](https://a.example) | **bold** |\n|---|---|---|\n| x | y | z |\n" },
    .{ .name = "table-then-text", .source = "| A | B |\n|---|---|\n| 1 | 2 |\nAfter the table.\n" },
    .{ .name = "table-alignment", .source = "| Left | Center | Right |\n|:-----|:------:|------:|\n| a | b | c |\n" },
    .{ .name = "table-ragged", .source = "| a | b |\n|---|---|\n| c |\n| d | e | f |\n" },
    .{ .name = "table-escaped-pipe", .source = "| a | b \\| c |\n|---|---|\n| 1 | 2 |\n" },
    .{ .name = "two-tables", .source = "| a |\n|---|\n| 1 |\n\n| b |\n|---|\n| 2 |\n" },
    .{ .name = "table-header-only", .source = "| Only | Header |\n|------|--------|\n" },
    .{ .name = "table-then-code", .source = "| a |\n|---|\n| 1 |\n```sh\nls\n```\n" },
    .{ .name = "fence-language", .source = "```zig\nconst x = 1;\n```\n" },
    .{ .name = "fence-unclosed", .source = "```sh\nls -la\necho **raw**\n" },
    .{ .name = "fence-tall", .source = "```txt\nline 1 of the block\nline 2 of the block\nline 3 of the block\nline 4 of the block\nline 5 of the block\nline 6 of the block\nline 7 of the block\nline 8 of the block\nline 9 of the block\nline 10 of the block\nline 11 of the block\nline 12 of the block\nline 13 of the block\nline 14 of the block\nline 15 of the block\nline 16 of the block\nline 17 of the block\nline 18 of the block\nline 19 of the block\nline 20 of the block\nline 21 of the block\nline 22 of the block\nline 23 of the block\nline 24 of the block\nline 25 of the block\nline 26 of the block\nline 27 of the block\nline 28 of the block\nline 29 of the block\nline 30 of the block\nline 31 of the block\nline 32 of the block\nline 33 of the block\nline 34 of the block\nline 35 of the block\nline 36 of the block\nline 37 of the block\nline 38 of the block\nline 39 of the block\nline 40 of the block\n```\n" },
    .{ .name = "fence-after-text", .source = "Intro text.\n\n```py\nprint('hi')\n```\nOutro.\n" },
    .{ .name = "indented-code", .source = "    indented one\n    indented two\n" },
    .{ .name = "fence-marks", .source = "```md\n**not bold** `x` [a](b)\n```\n" },
    .{ .name = "fence-empty", .source = "```\n```\n" },
    .{ .name = "tilde-fence", .source = "~~~js\nlet y = 2\n~~~\n" },
};

/// Every document the commit checks use: the reply documents, then tables and code.
const commit_documents = preview_docs ++ equal_docs;

const Chunking = enum { byte1, byte3, word, whole };

const PreviewCheck = enum { none, state, marks, words };

const PreviewTally = struct {
    renders: usize = 0,
    marks_checked: usize = 0,
    marks_skipped: usize = 0,
    words_checked: usize = 0,
};

fn nextChunkEnd(source: []const u8, start: usize, chunking: Chunking) usize {
    return switch (chunking) {
        .byte1 => start + 1,
        .byte3 => @min(start + 3, source.len),
        .whole => source.len,
        .word => blk: {
            var end = start;
            while (end < source.len) {
                end += 1;
                if (source[end - 1] == ' ' or source[end - 1] == '\n') break;
            }
            break :blk end;
        },
    };
}

/// Pushes `bytes`, or flushes when null, and collects the events it commits.
fn commitCollect(alloc: Allocator, processor: *MarkdownProcessor, bytes: ?[]const u8, events: *std.ArrayList(Event)) !void {
    var collector = EventCollector{ .alloc = alloc, .events = events };
    const completions = collector.completions();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    if (bytes) |input| {
        try processor.pushWithCompletions(alloc, input, &out, completions);
    } else {
        try processor.flushWithCompletions(alloc, &out, completions);
    }
    try collector.appendPendingText(&out);
}

/// Renders the provisional tail of `processor` as the text a reader sees.
fn renderPreviewDisplay(alloc: Allocator, processor: *const MarkdownProcessor, out: *std.ArrayList(u8)) !void {
    var tail: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &tail);
    _ = try processor.renderProvisional(alloc, &tail);
    for (tail.items) |event| try appendEventDisplay(alloc, event, out);
}

fn displayOf(alloc: Allocator, events: []const Event) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (events) |event| try appendEventDisplay(alloc, event, &out);
    return out.toOwnedSlice(alloc);
}

fn appendEventDisplay(alloc: Allocator, event: Event, out: *std.ArrayList(u8)) !void {
    switch (event) {
        .text => |text| try out.appendSlice(alloc, text),
        .attempt_restart => |text| try out.appendSlice(alloc, text),
        .table => |table| try renderTablePayload(alloc, table, out),
        .code_block => |block| try renderCodeBlockPayload(alloc, block, out),
        .thematic_rule => try writeHorizontalRule(alloc, out),
        .attempt_start, .operational_text_shown, .cancelled_held_begin, .cancelled_held_end, .assistant_tail, .staged_assistant_tail => {},
    }
}

/// The shown text of `events` with ANSI removed: text, then table cells. Code
/// lines count only with `with_code`, since code may show marks on purpose.
fn plainOf(alloc: Allocator, events: []const Event, with_code: bool) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    for (events) |event| switch (event) {
        .text => |text| try raw.appendSlice(alloc, text),
        .table => |table| try appendTableCells(alloc, &raw, table),
        .code_block => |block| if (with_code) try raw.appendSlice(alloc, block.code),
        else => {},
    };
    if (with_code) return stripEscapes(alloc, raw.items);
    const unlinked = try withoutInlineCode(alloc, raw.items);
    defer alloc.free(unlinked);
    return stripEscapes(alloc, unlinked);
}

/// Removes inline code spans, whose marks show on purpose.
fn withoutInlineCode(alloc: Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var rest = bytes;
    while (std.mem.find(u8, rest, ansi.inline_code_open)) |start| {
        try out.appendSlice(alloc, rest[0..start]);
        const after = rest[start + ansi.inline_code_open.len ..];
        const end = std.mem.find(u8, after, ansi.inline_code_close) orelse after.len;
        rest = after[@min(end + ansi.inline_code_close.len, after.len)..];
    }
    try out.appendSlice(alloc, rest);
    return out.toOwnedSlice(alloc);
}

fn appendTableCells(alloc: Allocator, raw: *std.ArrayList(u8), table: TablePayload) !void {
    for (table.rows) |row| {
        for (row.cells) |cell| {
            try raw.appendSlice(alloc, cell);
            try raw.append(alloc, ' ');
        }
        try raw.append(alloc, '\n');
    }
}

/// A copy of `events` with adjacent text merged and empty text dropped, so two
/// runs that split text differently compare equal.
fn normalizedEvents(alloc: Allocator, events: []const Event) !std.ArrayList(Event) {
    var out: std.ArrayList(Event) = .empty;
    errdefer deinitEvents(alloc, &out);
    for (events) |event| {
        if (event == .text and event.text.len == 0) continue;
        if (event == .text and out.items.len > 0 and std.meta.activeTag(out.items[out.items.len - 1]) == .text) {
            const last = &out.items[out.items.len - 1];
            const old_len = last.text.len;
            const merged = try alloc.realloc(last.text, old_len + event.text.len);
            @memcpy(merged[old_len..], event.text);
            last.text = merged;
            continue;
        }
        var copy = try event.clone(alloc);
        errdefer copy.deinit(alloc);
        try out.append(alloc, copy);
    }
    return out;
}

fn expectSameEvents(alloc: Allocator, expected: []const Event, actual: []const Event) !void {
    var want = try normalizedEvents(alloc, expected);
    defer deinitEvents(alloc, &want);
    var got = try normalizedEvents(alloc, actual);
    defer deinitEvents(alloc, &got);
    try std.testing.expectEqualDeep(want.items, got.items);
}

fn countTag(events: []const Event, tag: std.meta.Tag(Event)) usize {
    var count: usize = 0;
    for (events) |event| count += @intFromBool(std.meta.activeTag(event) == tag);
    return count;
}

/// Feeds `source` in `chunking` pieces and returns the committed events. With
/// `check`, every push also renders a provisional tail and checks it.
fn runPreviewDocument(alloc: Allocator, source: []const u8, chunking: Chunking, check: PreviewCheck, tally: *PreviewTally) !std.ArrayList(Event) {
    link_id_counter = 1;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var events: std.ArrayList(Event) = .empty;
    errdefer deinitEvents(alloc, &events);
    var pos: usize = 0;
    while (pos < source.len) {
        const end = nextChunkEnd(source, pos, chunking);
        try commitCollect(alloc, &processor, source[pos..end], &events);
        pos = end;
        if (check != .none) try checkPreview(alloc, &processor, check, tally);
    }
    try commitCollect(alloc, &processor, null, &events);
    return events;
}

fn checkPreview(alloc: Allocator, processor: *const MarkdownProcessor, check: PreviewCheck, tally: *PreviewTally) !void {
    const before = try heldState(alloc, processor);
    defer alloc.free(before);
    const counter_before = link_id_counter;
    var tail: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &tail);
    _ = try processor.renderProvisional(alloc, &tail);
    const after = try heldState(alloc, processor);
    defer alloc.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    try std.testing.expectEqual(counter_before, link_id_counter);
    tally.renders += 1;
    if (check == .state) return;
    if (check == .marks) {
        const shown = try plainOf(alloc, tail.items, false);
        defer alloc.free(shown);
        tally.marks_checked += 1;
        try expectNoRawMarks(shown);
        return;
    }
    const shown = try plainOf(alloc, tail.items, true);
    defer alloc.free(shown);
    tally.words_checked += try expectHeldWordsShown(alloc, processor, shown);
}

/// Everything the processor holds, so a preview that changes any of it fails.
fn heldState(alloc: Allocator, p: *const MarkdownProcessor) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    const parts = [_][]const u8{ p.line_buf.items, p.pending_top_level_line.items, p.pipe_buf.items, p.code_buf.items, p.code_language.items };
    for (parts) |part| {
        try buf.appendSlice(alloc, part);
        try buf.append(alloc, 0);
    }
    try buf.append(alloc, @intFromBool(p.in_code_block));
    try buf.append(alloc, @intFromBool(p.in_pipe_block));
    try buf.append(alloc, @intFromBool(p.active_definition));
    try buf.appendSlice(alloc, std.mem.asBytes(&p.lazy_blockquote_credit_bytes));
    try buf.append(alloc, @intFromBool(p.previous_line_was_blank));
    const footnote_count = p.footnotes.items.len;
    try buf.appendSlice(alloc, std.mem.asBytes(&footnote_count));
    try buf.appendSlice(alloc, std.mem.asBytes(&p.next_footnote_number));
    for (p.footnotes.items) |note| {
        try buf.appendSlice(alloc, note.label);
        try buf.append(alloc, 0);
        try buf.appendSlice(alloc, note.body.items);
        try buf.append(alloc, 0);
    }
    return buf.toOwnedSlice(alloc);
}

fn stripEscapes(alloc: Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] != 0x1b) {
            try out.append(alloc, bytes[i]);
            i += 1;
            continue;
        }
        if (i + 1 < bytes.len and bytes[i + 1] == ']') {
            // The OSC ends where the terminal ends it (R1.8).
            i = display_width.ansiSequenceEnd(bytes, i);
            continue;
        }
        i += 1;
        if (i >= bytes.len) break;
        if (bytes[i] == '[') {
            i += 1;
            while (i < bytes.len and (bytes[i] < 0x40 or bytes[i] > 0x7e)) i += 1;
            i += 1;
            continue;
        }
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// Checks the shown preview text: no raw `**`, `~~`, or `](`, no unpaired
/// backtick, no line that starts with a pipe, and no visible byte escape.
fn expectNoRawMarks(plain: []const u8) !void {
    for ([_][]const u8{ "**", "~~", "](", "\\x" }) |needle| {
        if (std.mem.find(u8, plain, needle) != null) return error.RawMarkShown;
    }
    var ticks: usize = 0;
    for (plain) |byte| ticks += @intFromBool(byte == '`');
    if (ticks % 2 == 1) return error.RawMarkShown;
    var lines = std.mem.splitScalar(u8, plain, '\n');
    while (lines.next()) |line| {
        if (std.mem.trimStart(u8, line, " \t").len > 0 and std.mem.trimStart(u8, line, " \t")[0] == pipe_byte) {
            return error.RawPipeShown;
        }
    }
}

/// Counts the held words and checks each is in the preview. Open code blocks
/// and held tables are intentionally kept off the provisional tail until they
/// close (UI-3.6), so only held prose words are expected in the preview.
fn expectHeldWordsShown(alloc: Allocator, p: *const MarkdownProcessor, plain: []const u8) !usize {
    if (p.in_code_block) return 0;
    if (p.in_pipe_block and bp.isValidTable(p.pipe_buf.items)) return 0;
    const line_is_table_row = try opensTableRowSafe(alloc, p);
    if (p.in_pipe_block and (p.line_buf.items.len == 0 or line_is_table_row)) return 0;
    if (!p.in_pipe_block and line_is_table_row) return 0;
    var checked: usize = 0;
    // Only the decided words of the open line show; the rest waits for later
    // bytes. The preview cuts the line as it shows, its terminal-safe copy.
    var safe_open: std.ArrayList(u8) = .empty;
    defer safe_open.deinit(alloc);
    try text_utils.appendTerminalSafeText(alloc, &safe_open, withoutIncompleteUtf8(p.line_buf.items));
    const decided = safe_open.items[0..try inline_render.decidedOpenLength(alloc, safe_open.items)];
    const open_line_hidden = decided.len > 0 and (opensWithBlockMarkersOnly(decided) or
        (p.active_blockquote == null and !p.continuesFootnote(decided) and
            ((p.previous_line_was_blank and bp.hasIndentedCodePrefix(decided) and
                ((bp.parseUnorderedList(decided) == null and bp.parseOrderedList(decided) == null) or tu.leftTrim(decided)[0] == '+')) or
                (!(p.previous_line_was_blank and bp.hasIndentedCodePrefix(decided)) and bp.parseCodeFence(decided) != null))));
    const parts = [_][]const u8{ p.pending_top_level_line.items, if (open_line_hidden) "" else decided, p.pipe_buf.items };
    for (parts) |held| {
        var i: usize = 0;
        while (i < held.len) {
            if (held[i] == '[' and i + 1 < held.len and held[i + 1] == '^') {
                i = (std.mem.findScalarPos(u8, held, i, ']') orelse held.len - 1) + 1;
                continue;
            }
            if (held[i] == ']' and i + 1 < held.len and held[i + 1] == '(') {
                i = (std.mem.findScalarPos(u8, held, i, ')') orelse held.len - 1) + 1;
                continue;
            }
            if (held[i] == '[' and i + 2 < held.len and held[i + 2] == ']' and
                std.mem.findScalar(u8, " xX", held[i + 1]) != null and
                (i + 3 == held.len or held[i + 3] == ' '))
            {
                i += 3;
                continue;
            }
            if (!std.ascii.isAlphanumeric(held[i])) {
                i += 1;
                continue;
            }
            const start = i;
            while (i < held.len and std.ascii.isAlphanumeric(held[i])) i += 1;
            const word = held[start..i];
            checked += 1;
            if (std.mem.find(u8, plain, word) == null) return error.WordNotShown;
        }
    }
    return checked;
}

test "provisional render never changes committed output" {
    const alloc = std.testing.allocator;
    var tally = PreviewTally{};
    for (preview_docs) |doc| {
        var whole = try runPreviewDocument(alloc, doc.source, .whole, .none, &tally);
        defer deinitEvents(alloc, &whole);
        for ([_]Chunking{ .byte1, .byte3, .word }) |chunking| {
            var plain = try runPreviewDocument(alloc, doc.source, chunking, .none, &tally);
            defer deinitEvents(alloc, &plain);
            try expectSameEvents(alloc, whole.items, plain.items);
            var previewed = try runPreviewDocument(alloc, doc.source, chunking, .state, &tally);
            defer deinitEvents(alloc, &previewed);
            try expectSameEvents(alloc, whole.items, previewed.items);
        }
    }
}

test "provisional text shows no raw marks" {
    const alloc = std.testing.allocator;
    var tally = PreviewTally{};
    for (commit_documents) |doc| {
        for ([_]Chunking{ .byte1, .byte3, .word }) |chunking| {
            var events = try runPreviewDocument(alloc, doc.source, chunking, .marks, &tally);
            deinitEvents(alloc, &events);
        }
    }
}

test "provisional text shows every received word" {
    const alloc = std.testing.allocator;
    var tally = PreviewTally{};
    for (commit_documents) |doc| {
        var events = try runPreviewDocument(alloc, doc.source, .word, .words, &tally);
        deinitEvents(alloc, &events);
    }
}

/// Replies whose open line is prose, a list item, a heading, or a quote: the
/// open-line rules decide everything a reader sees of them while they stream.
const open_line_documents = [_]PreviewDoc{
    .{ .name = "bullets", .source = "Here is the plan:\n\n- First item with a few words\n- Second item that is long enough to wrap onto a second row\n* Star bullet item\n+ Plus bullet item\n\nDone with bullets.\n" },
    .{ .name = "ordered", .source = "Steps:\n\n1. Build the binary\n2. Run the tests\n10. Ship it with a longer line of text\n" },
    .{ .name = "nested", .source = "- Outer one\n  - Inner one\n  - Inner two with `code` inside\n    1. Deep ordered\n- Outer two\n" },
    .{ .name = "inline-code", .source = "Run `zig build test` and then `bun test tui-resize.test.ts` to check it.\n\nThe value `x` is set, and ``a `tick` inside`` works too.\n" },
    .{ .name = "emphasis", .source = "This is **bold text** and *italic text* and ***both*** here.\n\nA __strong__ word and _em_ word, and a snake_case_name stays plain.\n" },
    .{ .name = "links", .source = "See [the docs](https://fx.sh/docs) and https://example.com/page for more.\n" },
    .{ .name = "lookalike", .source = "It was -5 degrees outside.\n* note this is a star line\n2024. was a year.\na - b - c is a dash list in prose\nPrice is $5 * 3 = $15.\n" },
    .{ .name = "cjk", .source = "日本語のテキストです。**太字**と`コード`があります。\n\n- 項目一 rocket\n- 項目二 thumbs\n" },
    .{ .name = "headings-quote", .source = "# Title here\n\n## Section two\n\n> quoted **line** with `code`\n" },
    .{ .name = "tasks", .source = "- [ ] open task\n- [x] done task\n" },
    .{ .name = "after-pipe-prose", .source = "Use `a | b` for OR.\nThis is **bold text** here.\n10. Ship it now\n" },
    .{ .name = "footnote-pipe-body", .source = "A claim[^1] here.\n\n[^1]: first line\n  | note **bold** here\n" },
    .{ .name = "consecutive-pipe-prose", .source = "Use `a | b` for OR.\nUse `c | d` and **bold text** here.\nThen `e | f` with *em* and 10. more\n" },
    .{ .name = "quote-ordered", .source = "> 1. first item here\n> 2. second item\n" },
    .{ .name = "literal-bullet", .source = "• first item here\n• second item\n" },
    .{ .name = "footnote-definition", .source = "A claim[^1] here.\n\n[^1]: the body of the note\n" },
    .{ .name = "definition-list", .source = "Term\n: the body here\n" },
    .{ .name = "link-title", .source = "See [docs](https://fx.sh \"a) b\") now and [x](<https://fx.sh/a b>) too.\n" },
    .{ .name = "footnote-reference", .source = "See [^a **b] text here.\n" },
    .{ .name = "escaped-bracket", .source = "a \\[see https://fx.sh ](bad) end\n" },
    .{ .name = "joined-graphemes", .source = "A \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} family, \u{1F44D}\u{1F3FD} ok, and \u{304B}\u{3099}\u{304D} kana.\n" },
};

/// One cell of shown text: a byte and the style it shows in.
const StyledByte = struct { byte: u8, style: u64 };

/// The bytes of `display` with ANSI removed, each with the SGR and link state it shows in.
fn styledBytes(alloc: Allocator, display: []const u8) ![]StyledByte {
    var out: std.ArrayList(StyledByte) = .empty;
    errdefer out.deinit(alloc);
    var style: u64 = 0;
    var i: usize = 0;
    while (i < display.len) {
        if (display[i] != 0x1b) {
            try out.append(alloc, .{ .byte = display[i], .style = style });
            i += 1;
            continue;
        }
        if (i + 1 < display.len and display[i + 1] == ']') {
            // The OSC ends where the terminal ends it, and an OSC 8 that it
            // reads as no link changes nothing (R1.8).
            const end = display_width.ansiSequenceEnd(display, i);
            if (link_rows.linkSequence(display[i..end])) |effect| switch (effect) {
                .open => style |= 1 << 63,
                .close => style &= ~@as(u64, 1 << 63),
            };
            i = end;
            continue;
        }
        if (i + 1 < display.len and display[i + 1] == '[') {
            var end = i + 2;
            while (end < display.len and (display[end] < 0x40 or display[end] > 0x7e)) end += 1;
            if (end < display.len and display[end] == 'm') {
                var hash = std.hash.Wyhash.init(style);
                hash.update(display[i + 2 .. end]);
                // A reset ends the SGR state, not the link.
                const reset = end == i + 2 or std.mem.eql(u8, display[i + 2 .. end], "0");
                style = (if (reset) 0 else hash.final() & ~@as(u64, 1 << 63)) | (style & (1 << 63));
            }
            i = end + 1;
            continue;
        }
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

// The helper does not end an OSC at its first ESC, nor look for its address
// after a second `;` that need not be there.
test "the shown cells of a reply link only where the terminal reads an OSC 8 link" {
    const link: u64 = 1 << 63;
    const cases = [_]struct { display: []const u8, text: []const u8, linked: []const bool }{
        // No BEL or ST ends it, so the terminal reads the rest as the OSC.
        .{ .display = "x\x1b]8;;https://a.example\x1b[31mred", .text = "x", .linked = &.{false} },
        // An ESC inside it is part of it, up to its BEL.
        .{ .display = "\x1b]8;;https://a.example\x1b[31m\x07a\x1b]8;;\x07b", .text = "ab", .linked = &.{ true, false } },
        // With no second `;`, it is no link, and no close either.
        .{ .display = "\x1b]8;;https://a.example\x07a\x1b]8;id=1\x07b\x1b]8;;\x1b\\c", .text = "abc", .linked = &.{ true, true, false } },
    };
    for (cases) |case| {
        errdefer std.debug.print("{f}\n", .{std.zig.fmtString(case.display)});
        const cells = try styledBytes(std.testing.allocator, case.display);
        defer std.testing.allocator.free(cells);
        try std.testing.expectEqual(case.text.len, cells.len);
        for (cells, case.text, case.linked) |cell, byte, linked| {
            try std.testing.expectEqual(byte, cell.byte);
            try std.testing.expectEqual(linked, cell.style & link != 0);
        }
    }
}

// An SGR reset keeps the link of the cells after it, as the terminal keeps
// the link open to its close.
test "the shown cells of a reply keep their link across an SGR reset" {
    const link: u64 = 1 << 63;
    for ([_][]const u8{ "\x1b[0m", "\x1b[m" }) |reset| {
        const display = try std.mem.concat(std.testing.allocator, u8, &.{ "\x1b]8;;https://a.example\x1b\\\x1b[31mx", reset, "y\x1b]8;;\x1b\\z" });
        defer std.testing.allocator.free(display);
        errdefer std.debug.print("{f}\n", .{std.zig.fmtString(display)});
        const cells = try styledBytes(std.testing.allocator, display);
        defer std.testing.allocator.free(cells);
        try std.testing.expectEqual(3, cells.len);
        try std.testing.expectEqual(link, cells[1].style);
        try std.testing.expect(cells[0].style & link != 0);
        try std.testing.expectEqual(0, cells[2].style);
    }
}

test "the plain text of a preview drops an OSC up to where the terminal ends it" {
    const cases = [_]struct { display: []const u8, plain: []const u8 }{
        // No BEL or ST ends it, so the terminal reads the rest as the OSC.
        .{ .display = "x\x1b]8;;https://a.example\x1b[31mred", .plain = "x" },
        // An ESC inside it is part of it, up to its BEL or ST.
        .{ .display = "\x1b]8;;https://a.example\x1b[31m\x07a\x1b]8;;\x07b", .plain = "ab" },
        .{ .display = "\x1b]8;;https://a.example\x1b\x1b\\a\x1b]8;;\x1b\\b", .plain = "ab" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{f}\n", .{std.zig.fmtString(case.display)});
        const plain = try stripEscapes(std.testing.allocator, case.display);
        defer std.testing.allocator.free(plain);
        try std.testing.expectEqualStrings(case.plain, plain);
    }
}

/// Checks that what a reader sees after a push, the committed text and then the
/// tail, is a prefix of the final reply cell for cell, with the same style.
/// SGR state is compared as the sequence of codes that led to it, so two
/// renders that reach one style by different codes count as different.
fn expectShownIsFinalPrefix(alloc: Allocator, shown_display: []const u8, final_display: []const u8) !void {
    const shown = try styledBytes(alloc, shown_display);
    defer alloc.free(shown);
    const final = try styledBytes(alloc, final_display);
    defer alloc.free(final);
    // A tail line ends where the final line goes on, so trailing blanks are not shown cells.
    var len = shown.len;
    while (len > 0 and (shown[len - 1].byte == ' ' or shown[len - 1].byte == '\n')) len -= 1;
    if (len > final.len) return error.ShownCellChanged;
    for (shown[0..len], final[0..len]) |s, f| {
        if (s.byte != f.byte) return error.ShownCellChanged;
        if (s.byte != ' ' and s.byte != '\n' and s.style != f.style) return error.ShownStyleChanged;
    }
}

test "a streamed open line never shows a cell that changes later" {
    const alloc = std.testing.allocator;
    var tally = PreviewTally{};
    for (open_line_documents) |doc| {
        var whole = try runPreviewDocument(alloc, doc.source, .whole, .none, &tally);
        defer deinitEvents(alloc, &whole);
        const final_display = try displayOf(alloc, whole.items);
        defer alloc.free(final_display);
        for ([_]Chunking{ .byte1, .byte3 }) |chunking| {
            link_id_counter = 1;
            var processor = MarkdownProcessor{};
            defer processor.deinit(alloc);
            var committed: std.ArrayList(Event) = .empty;
            defer deinitEvents(alloc, &committed);
            var pos: usize = 0;
            while (pos < doc.source.len) {
                const end = nextChunkEnd(doc.source, pos, chunking);
                try commitCollect(alloc, &processor, doc.source[pos..end], &committed);
                pos = end;
                var shown: std.ArrayList(u8) = .empty;
                defer shown.deinit(alloc);
                for (committed.items) |event| try appendEventDisplay(alloc, event, &shown);
                try renderPreviewDisplay(alloc, &processor, &shown);
                expectShownIsFinalPrefix(alloc, shown.items, final_display) catch |err| {
                    std.debug.print("doc {s} split {s} at byte {d}: shown {f}\n", .{ doc.name, @tagName(chunking), pos, std.zig.fmtString(shown.items) });
                    return err;
                };
            }
        }
    }
}

/// An open line and the source prefix whose committed render the tail shows.
const DecidedCase = struct { open: []const u8, shows: []const u8 };

const decided_cases = [_]DecidedCase{
    .{ .open = "word", .shows = "" },
    .{ .open = "two words", .shows = "two" },
    .{ .open = "Run `zig build", .shows = "Run" },
    .{ .open = "Run `zig build` and", .shows = "Run `zig build`" },
    .{ .open = "a ``x ` y", .shows = "a" },
    .{ .open = "This is **bold te", .shows = "This is" },
    .{ .open = "This is **bold text*", .shows = "This is" },
    .{ .open = "This is **bold text** and", .shows = "This is **bold text**" },
    .{ .open = "and ***both***", .shows = "and" },
    .{ .open = "and ***both*** here", .shows = "and ***both***" },
    .{ .open = "an *open italic", .shows = "an" },
    .{ .open = "x snake_case_name y", .shows = "x snake_case_name" },
    .{ .open = "See [the docs", .shows = "See" },
    .{ .open = "See [the docs]", .shows = "See" },
    .{ .open = "See [the docs](https://fx.sh/do", .shows = "See" },
    .{ .open = "See [the docs](https://fx.sh/docs) and", .shows = "See [the docs](https://fx.sh/docs)" },
    .{ .open = "go <https://exa", .shows = "go" },
    .{ .open = "a b\\", .shows = "a" },
    .{ .open = "- First ite", .shows = "- First" },
    .{ .open = "- ", .shows = "" },
    .{ .open = "1", .shows = "" },
    .{ .open = "10", .shows = "" },
    .{ .open = "10.", .shows = "" },
    .{ .open = "10. Ship it", .shows = "10. Ship" },
    .{ .open = "2024", .shows = "" },
    .{ .open = "* note th", .shows = "* note" },
    .{ .open = "-5 degr", .shows = "-5" },
    .{ .open = "# Tit", .shows = "" },
    .{ .open = "# Title he", .shows = "# Title" },
    .{ .open = "- [ ] do", .shows = "- [ ]" },
    .{ .open = "日本語です", .shows = "日本語で" },
    .{ .open = "日本語です`コー", .shows = "日本語です" },
    .{ .open = "Use `a | b` for OR.\nThis is **bo", .shows = "Use `a | b` for OR.\nThis is" },
    .{ .open = "Use `a | b` for OR.\n1", .shows = "Use `a | b` for OR.\n" },
    .{ .open = "Use `a | b` for OR.\nUse `c | d` and **bo", .shows = "Use `a | b` for OR.\nUse `c | d` and" },
    .{ .open = "| A | B |\nUse `c | d` and **bo", .shows = "| A | B |\nUse `c | d` and" },
    .{ .open = "| A | B |\n| 1 **bo", .shows = "| A | B |\n| 1" },
    .{ .open = "| A | B |\n| x |\nUse `c | d` and **bo", .shows = "| A | B |\n| x |\nUse `c | d` and" },
    // A confirmed table and an incomplete line right after it stay held until
    // the table commits so prose after the table never appears before it (UI-3.6).
    .{ .open = "| A | B |\n| --- | --- |\n| 1 | 2 |\nThis is **bo", .shows = "" },
    .{ .open = "| A | B |\n| --- | --- |\n| 1 | 2 |\n1", .shows = "" },
    .{ .open = "> 1. ", .shows = "" },
    .{ .open = "\u{2022} ", .shows = "" },
    .{ .open = "[^1]: ", .shows = "" },
    .{ .open = "Term\n: ", .shows = "Term" },
    .{ .open = "See [docs](https://fx.sh \"a) ", .shows = "See" },
    .{ .open = "See [docs](<https://fx.sh/a) ", .shows = "See" },
    .{ .open = "See [docs](https://fx.sh \"a\") and", .shows = "See [docs](https://fx.sh \"a\")" },
    .{ .open = "a \\[see https://fx.sh ", .shows = "a" },
    .{ .open = "a \\[see](x) then", .shows = "a \\[see](x)" },
    .{ .open = "[see https://fx.sh more](x y z) and", .shows = "[see https://fx.sh more](x y z)" },
    .{ .open = "[see https://fx.sh more](x y z", .shows = "" },
    .{ .open = "A \u{1F468}\u{200D}", .shows = "A" },
    .{ .open = "A \u{1F468}\u{200D}\u{1F469}", .shows = "A" },
    .{ .open = "A \u{304B}\u{3099}", .shows = "A" },
    .{ .open = "A \u{304B}\u{3099}\u{304D}", .shows = "A \u{304B}\u{3099}" },
};

test "an open line shows only the words whose final form is known" {
    for (decided_cases) |case| {
        expectPreviewShows(std.testing.allocator, case) catch |err| {
            std.debug.print("open line {f}\n", .{std.zig.fmtString(case.open)});
            return err;
        };
    }
}

/// Checks that the tail of `case.open` shows what committing `case.shows` shows.
fn expectPreviewShows(alloc: Allocator, case: DecidedCase) !void {
    link_id_counter = 1;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var pushed: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &pushed);
    try commitCollect(alloc, &processor, case.open, &pushed);
    var preview: std.ArrayList(u8) = .empty;
    defer preview.deinit(alloc);
    try renderPreviewDisplay(alloc, &processor, &preview);

    link_id_counter = 1;
    var reference = MarkdownProcessor{};
    defer reference.deinit(alloc);
    var expected_events: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &expected_events);
    try commitCollect(alloc, &reference, case.shows, &expected_events);
    try commitCollect(alloc, &reference, null, &expected_events);
    const expected = try displayOf(alloc, expected_events.items);
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, expected, "\n"), std.mem.trimEnd(u8, preview.items, "\n"));
}

/// A table of `held_bytes` bytes: a header, a delimiter row, and body rows, so
/// the room left under the pipe buffer cap for the next line is known.
fn heldTable(alloc: Allocator, held_bytes: usize) !std.ArrayList(u8) {
    var table: std.ArrayList(u8) = .empty;
    errdefer table.deinit(alloc);
    try table.appendSlice(alloc, "| A | B |\n| --- | --- |\n");
    while (table.items.len + 32 < held_bytes) try table.appendSlice(alloc, "| x | y |\n");
    const last_row_end = " |\n";
    try table.appendSlice(alloc, "| ");
    try table.appendNTimes(alloc, 'p', held_bytes - table.items.len - last_row_end.len);
    try table.appendSlice(alloc, last_row_end);
    try std.testing.expectEqual(held_bytes, table.items.len);
    return table;
}

/// Checks that once `pushed` has arrived, what a reader sees, the committed
/// text and then the tail, is a prefix of the final render of `whole`.
fn expectShownBeforeFinal(alloc: Allocator, pushed: []const u8, whole: []const u8) !void {
    link_id_counter = 1;
    var reference = MarkdownProcessor{};
    defer reference.deinit(alloc);
    var final_events: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &final_events);
    try commitCollect(alloc, &reference, whole, &final_events);
    try commitCollect(alloc, &reference, null, &final_events);
    const final_display = try displayOf(alloc, final_events.items);
    defer alloc.free(final_display);

    link_id_counter = 1;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &committed);
    try commitCollect(alloc, &processor, pushed, &committed);
    var shown: std.ArrayList(u8) = .empty;
    defer shown.deinit(alloc);
    for (committed.items) |event| try appendEventDisplay(alloc, event, &shown);
    try renderPreviewDisplay(alloc, &processor, &shown);
    try expectShownIsFinalPrefix(alloc, shown.items, final_display);
}

test "a pipe line that the held table cannot take stays held behind the table until commit" {
    const alloc = std.testing.allocator;
    const open_line = "Use `c | d` and **bo";
    const decided_line = "Use `c | d` and";
    // While the table is open, both the table and the following line stay held
    // so prose after a table never appears before the table commits (UI-3.6).
    var table = try heldTable(alloc, ansi.max_pipe_buffer_bytes - decided_line.len);
    defer table.deinit(alloc);
    const open = try std.mem.concat(alloc, u8, &.{ table.items, open_line });
    defer alloc.free(open);
    try expectPreviewShows(alloc, .{ .open = open, .shows = "" });
}

test "a pipe line the held table cannot take stays out of the table while its decided words would fit" {
    const alloc = std.testing.allocator;
    const open_line = "Use `c | d` and **bo";
    // The whole open line passes the cap by one byte, and its decided words fit.
    var table = try heldTable(alloc, ansi.max_pipe_buffer_bytes - open_line.len);
    defer table.deinit(alloc);
    const pushed = try std.mem.concat(alloc, u8, &.{ table.items, open_line });
    defer alloc.free(pushed);
    const whole = try std.mem.concat(alloc, u8, &.{ table.items, "Use `c | d` and **bold** here\n" });
    defer alloc.free(whole);
    try expectShownBeforeFinal(alloc, pushed, whole);
}

test "a pipe line that its escaped bytes push past the cap shows only its decided words" {
    const alloc = std.testing.allocator;
    const open_line = "| \x1b\x1b\x1b **bo";
    // The raw line fits under the cap; the line handler sees it escaped, and then it does not.
    var table = try heldTable(alloc, ansi.max_pipe_buffer_bytes - open_line.len - 2);
    defer table.deinit(alloc);
    var safe: std.ArrayList(u8) = .empty;
    defer safe.deinit(alloc);
    try text_utils.appendTerminalSafeText(alloc, &safe, open_line);
    try std.testing.expect(table.items.len + open_line.len + 1 <= ansi.max_pipe_buffer_bytes);
    try std.testing.expect(table.items.len + safe.items.len + 1 > ansi.max_pipe_buffer_bytes);
    const pushed = try std.mem.concat(alloc, u8, &.{ table.items, open_line });
    defer alloc.free(pushed);
    const whole = try std.mem.concat(alloc, u8, &.{ table.items, "| \x1b\x1b\x1b **bo and no close\n" });
    defer alloc.free(whole);
    try expectShownBeforeFinal(alloc, pushed, whole);
}

test "an open line with a control byte is cut where its shown words are decided" {
    const alloc = std.testing.allocator;
    // Raw, the control byte makes the address no link, so the cut may fall
    // inside the brackets. Escaped, as the line shows, the address is a link.
    try expectShownBeforeFinal(alloc, "[a b](https://x\x01y)", "[a b](https://x\x01y) end");
}

test "a header row that leaves no room for a delimiter row never previews as a table" {
    const alloc = std.testing.allocator;
    var header: std.ArrayList(u8) = .empty;
    defer header.deinit(alloc);
    const header_end = " |\n";
    try header.appendSlice(alloc, "| ");
    // So that the shortest delimiter row, `-|`, does not fit after it.
    try header.appendNTimes(alloc, 'h', ansi.max_pipe_buffer_bytes - "-|".len - "| ".len - header_end.len);
    try header.appendSlice(alloc, header_end);
    const pushed = try std.mem.concat(alloc, u8, &.{ header.items, "| :" });
    defer alloc.free(pushed);
    const whole = try std.mem.concat(alloc, u8, &.{ header.items, "| :--- |\nafter\n" });
    defer alloc.free(whole);
    try expectShownBeforeFinal(alloc, pushed, whole);
}

/// A pipe line of `total_bytes` bytes: `| `, then `fill`, then `line_end`.
fn pipeLineOfLength(alloc: Allocator, total_bytes: usize, fill: u8, line_end: []const u8) ![]u8 {
    const start = "| ";
    const line = try alloc.alloc(u8, total_bytes);
    @memcpy(line[0..start.len], start);
    @memset(line[start.len .. total_bytes - line_end.len], fill);
    @memcpy(line[total_bytes - line_end.len ..], line_end);
    return line;
}

test "a header row whose open delimiter row cannot fit under the cap never previews as a table" {
    const alloc = std.testing.allocator;
    const max = ansi.max_pipe_buffer_bytes;
    // `rest` ends each open line as the shortest delimiter row it can still
    // become: a delimiter row needs a dash and a pipe.
    const cases = [_]struct { header_bytes: usize, open: []const u8, rest: []const u8 }{
        .{ .header_bytes = max - 3, .open = "| :", .rest = "-\nafter\n" },
        .{ .header_bytes = max - 8, .open = "| :-------", .rest = "\nafter\n" },
        .{ .header_bytes = max - 3, .open = ":", .rest = "-|\nafter\n" },
        .{ .header_bytes = max - 3, .open = " ", .rest = "-|\nafter\n" },
        .{ .header_bytes = max - 4, .open = "  ", .rest = "-|\nafter\n" },
        .{ .header_bytes = max - 4, .open = "::", .rest = "-|\nafter\n" },
    };
    for (cases) |case| {
        const header = try pipeLineOfLength(alloc, case.header_bytes, 'h', " |\n");
        defer alloc.free(header);
        // The delimiter row does not fit after the header, so the commit keeps the rows as prose.
        const row_bytes = case.open.len + std.mem.findScalar(u8, case.rest, '\n').?;
        const row = try std.mem.concat(alloc, u8, &.{ case.open, case.rest[0 .. row_bytes - case.open.len] });
        defer alloc.free(row);
        try std.testing.expect(bp.isSeparatorLine(row));
        try std.testing.expect(case.header_bytes + row_bytes >= max);
        const pushed = try std.mem.concat(alloc, u8, &.{ header, case.open });
        defer alloc.free(pushed);
        const whole = try std.mem.concat(alloc, u8, &.{ header, case.open, case.rest });
        defer alloc.free(whole);
        try expectShownBeforeFinal(alloc, pushed, whole);
    }
}

test "a header row followed by a split character never previews as a table" {
    const alloc = std.testing.allocator;
    // The first byte of `é` came, and the second did not: the line is no delimiter row.
    try expectShownBeforeFinal(alloc, "| A | B |\n\xc3", "| A | B |\n\xc3\xa9\n");
    try expectShownBeforeFinal(alloc, "| A | B |\n| :\xc3", "| A | B |\n| :\xc3\xa9\n");
}

test "a header row followed by block markers that start no delimiter row never previews as a table" {
    const alloc = std.testing.allocator;
    try expectShownBeforeFinal(alloc, "| A | B |\n###", "| A | B |\n### Heading\n");
    try expectShownBeforeFinal(alloc, "| A | B |\n> ", "| A | B |\n> quoted\n");
}

test "an open first pipe line with no room for a delimiter row shows only its decided words" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { bytes: usize, fill: u8, end: []const u8 }{
        // One column: the header fits, and the shortest delimiter row does not.
        .{ .bytes = ansi.max_pipe_buffer_bytes - 2, .fill = 'a', .end = " **bo" },
        // Escaped, each control byte takes four bytes (`\x1b`), so the line
        // is one byte under the cap.
        .{ .bytes = "| ".len + (ansi.max_pipe_buffer_bytes - 8) / 4 + " **bo".len, .fill = 0x1b, .end = " **bo" },
        // Two columns: the shortest delimiter row fits, and the committed
        // table probe's `|---|---|` does not.
        .{ .bytes = ansi.max_pipe_buffer_bytes - 6, .fill = 'a', .end = " | b **bo" },
    };
    for (cases) |case| {
        const pushed = try pipeLineOfLength(alloc, case.bytes, case.fill, case.end);
        defer alloc.free(pushed);
        const whole = try std.mem.concat(alloc, u8, &.{ pushed, " and no close\n" });
        defer alloc.free(whole);
        try expectShownBeforeFinal(alloc, pushed, whole);
    }
}

/// Counts what the cut-point check compared and skipped.
const CutTally = struct {
    cuts: usize = 0,
    compared: usize = 0,
    compared_with_table: usize = 0,
    compared_with_code: usize = 0,
    compared_table_header: usize = 0,
    skipped_open_end: usize = 0,
};

/// Adds the delimiter row the preview shows under a held header, and returns the bytes to commit.
fn withDelimiterRow(alloc: Allocator, held: *const MarkdownProcessor, prefix: []const u8, out: *std.ArrayList(u8)) ![]const u8 {
    if (held.in_pipe_block) {
        const header_line = held.pipe_buf.items[0..std.mem.findScalar(u8, held.pipe_buf.items, '\n').?];
        const header_end = prefix.len - held.line_buf.items.len;
        try out.appendSlice(alloc, prefix[0..header_end]);
        try appendLiteralDelimiter(alloc, out, tableColumnCount(header_line));
        try out.appendSlice(alloc, prefix[header_end..]);
    } else {
        try out.appendSlice(alloc, prefix);
        try out.append(alloc, '\n');
        try appendLiteralDelimiter(alloc, out, tableColumnCount(held.line_buf.items));
    }
    return out.items;
}

fn appendLiteralDelimiter(alloc: Allocator, out: *std.ArrayList(u8), columns: usize) !void {
    try out.append(alloc, '|');
    for (0..columns) |_| try out.appendSlice(alloc, "---|");
    try out.append(alloc, '\n');
}

/// Checks one cut point: the provisional tail of the first `cut` bytes equals the
/// events the processor commits for those bytes, unless an open-end rule changed the open line.
fn expectTailMatchesCommit(alloc: Allocator, source: []const u8, cut: usize, tally: *CutTally) !void {
    tally.cuts += 1;
    link_id_counter = 1;
    var held = MarkdownProcessor{};
    defer held.deinit(alloc);
    var pushed: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &pushed);
    try commitCollect(alloc, &held, source[0..cut], &pushed);
    var tail: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &tail);
    const result = try held.renderProvisional(alloc, &tail);
    if (result.open_end_applied) {
        tally.skipped_open_end += 1;
        return;
    }
    var completed: std.ArrayList(u8) = .empty;
    defer completed.deinit(alloc);
    const input = if (result.table_header_completed) try withDelimiterRow(alloc, &held, source[0..cut], &completed) else source[0..cut];
    link_id_counter = 1;
    var fresh = MarkdownProcessor{};
    defer fresh.deinit(alloc);
    var committed: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &committed);
    try commitCollect(alloc, &fresh, input, &committed);
    try commitCollect(alloc, &fresh, null, &committed);
    // What the reader sees: what was committed before the cut, then the tail.
    var shown: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &shown);
    try appendCopies(alloc, &shown, pushed.items);
    try appendCopies(alloc, &shown, tail.items);
    try expectSameEvents(alloc, committed.items, shown.items);
    tally.compared += 1;
    tally.compared_with_table += @intFromBool(countTag(tail.items, .table) > 0);
    tally.compared_with_code += @intFromBool(countTag(tail.items, .code_block) > 0);
    tally.compared_table_header += @intFromBool(result.table_header_completed);
}

/// The commit check above adds the same delimiter row the preview adds, so it
/// cannot see a wrong guess. This checks the guess against the whole reply: the
/// line after a guessed header is a real delimiter row, so the preview never
/// shows a table that the final reply does not have. It holds for real replies
/// such as `commit_documents`, not for fuzzed text, where a header row may be
/// followed by anything and the preview cannot know that yet.
fn expectGuessedDelimiterComesNext(alloc: Allocator, source: []const u8, cut: usize) !void {
    link_id_counter = 1;
    var held = MarkdownProcessor{};
    defer held.deinit(alloc);
    var pushed: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &pushed);
    try commitCollect(alloc, &held, source[0..cut], &pushed);
    var tail: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &tail);
    const result = try held.renderProvisional(alloc, &tail);
    if (!result.table_header_completed) return;
    const held_header_bytes = if (held.in_pipe_block) held.pipe_buf.items.len else 0;
    const header_start = cut - held.line_buf.items.len - held_header_bytes;
    const header_end = std.mem.findScalarPos(u8, source, header_start, '\n') orelse return error.GuessedTableNotInReply;
    const next_start = header_end + 1;
    const next_end = std.mem.findScalarPos(u8, source, next_start, '\n') orelse source.len;
    if (!bp.isSeparatorLine(source[next_start..next_end])) return error.GuessedTableNotInReply;
}

fn appendCopies(alloc: Allocator, dest: *std.ArrayList(Event), src: []const Event) !void {
    for (src) |event| {
        var copy = try event.clone(alloc);
        errdefer copy.deinit(alloc);
        try dest.append(alloc, copy);
    }
}

test "preview equals commit at every cut point" {
    const alloc = std.testing.allocator;
    var tally = CutTally{};
    for (commit_documents) |doc| {
        for (1..doc.source.len + 1) |cut| {
            try expectTailMatchesCommit(alloc, doc.source, cut, &tally);
            try expectGuessedDelimiterComesNext(alloc, doc.source, cut);
        }
    }
}

test "provisional preview of a one megabyte line completes" {
    const alloc = std.testing.allocator;
    var collected: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &collected);
    var collector = EventCollector{ .alloc = alloc, .events = &collected };
    const completions = collector.completions();
    const megabyte = 1024 * 1024;
    const unit = "word **b** ";
    const source = try alloc.alloc(u8, megabyte);
    defer alloc.free(source);
    for (source, 0..) |*byte, index| byte.* = unit[index % unit.len];

    link_id_counter = 1;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    const chunk = 64 * 1024;
    var pos: usize = 0;
    while (pos < source.len) : (pos += chunk) {
        try processor.pushWithCompletions(alloc, source[pos..@min(pos + chunk, source.len)], &committed, completions);
    }
    try std.testing.expectEqual(@as(usize, 0), committed.items.len);

    var preview: std.ArrayList(u8) = .empty;
    defer preview.deinit(alloc);
    try renderPreviewDisplay(alloc, &processor, &preview);
    const plain = try stripEscapes(alloc, preview.items);
    defer alloc.free(plain);
    try expectNoRawMarks(plain);
    try std.testing.expect(std.mem.find(u8, plain, "word") != null);
}

test "UTF-8 split across chunks never shows partial bytes" {
    const alloc = std.testing.allocator;
    var tally = PreviewTally{};
    const source = "Caf\u{e9} \u{2615} **bold** end\n";
    var whole_events = try runPreviewDocument(alloc, source, .whole, .none, &tally);
    defer deinitEvents(alloc, &whole_events);
    const whole = try displayOf(alloc, whole_events.items);
    defer alloc.free(whole);
    var split_events = try runPreviewDocument(alloc, source, .byte1, .marks, &tally);
    defer deinitEvents(alloc, &split_events);
    const split = try displayOf(alloc, split_events.items);
    defer alloc.free(split);
    try std.testing.expectEqualStrings(whole, split);
}

test "unclosed bold stays literal at the end and never shows in a preview" {
    const alloc = std.testing.allocator;
    var tally = PreviewTally{};
    const source = "Start **bold never closed";
    var whole_events = try runPreviewDocument(alloc, source, .whole, .none, &tally);
    defer deinitEvents(alloc, &whole_events);
    const whole = try displayOf(alloc, whole_events.items);
    defer alloc.free(whole);
    try std.testing.expect(std.mem.find(u8, whole, "**bold never closed") != null);
    var split_events = try runPreviewDocument(alloc, source, .byte1, .marks, &tally);
    defer deinitEvents(alloc, &split_events);
    const split = try displayOf(alloc, split_events.items);
    defer alloc.free(split);
    try std.testing.expectEqualStrings(whole, split);
}

test "footnote definitions stay held and preview with their body" {
    const alloc = std.testing.allocator;
    var collected: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &collected);
    var collector = EventCollector{ .alloc = alloc, .events = &collected };
    const completions = collector.completions();
    var tally = PreviewTally{};
    const source = "Cache[^c] is short.\n[^c]: Scoped to the **request** lifetime.\n";
    var whole_events = try runPreviewDocument(alloc, source, .whole, .none, &tally);
    defer deinitEvents(alloc, &whole_events);
    const whole = try displayOf(alloc, whole_events.items);
    defer alloc.free(whole);
    var split_events = try runPreviewDocument(alloc, source, .byte1, .marks, &tally);
    defer deinitEvents(alloc, &split_events);
    const split = try displayOf(alloc, split_events.items);
    defer alloc.free(split);
    try std.testing.expectEqualStrings(whole, split);

    link_id_counter = 1;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    try processor.pushWithCompletions(alloc, source, &committed, completions);
    var preview: std.ArrayList(u8) = .empty;
    defer preview.deinit(alloc);
    try renderPreviewDisplay(alloc, &processor, &preview);
    const plain = try stripEscapes(alloc, preview.items);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "lifetime") != null);
    try expectNoRawMarks(plain);
}

test "a held line and its terminal-safe copy agree on a leading pipe, whatever bytes lead" {
    const alloc = std.testing.allocator;
    var safe: std.ArrayList(u8) = .empty;
    defer safe.deinit(alloc);
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    const leads = [_][]const u8{ "", " ", "\t", " \t", "\r", "\x1b[31m", "\x1b]0;t\x07", "\xc2\x9b", "\xff", "\xef\xbb\xbf", "\xc2\xa0", "\xe2\x80\x8b" };
    for (leads) |lead| {
        for (0..256) |byte| {
            raw.clearRetainingCapacity();
            try raw.appendSlice(alloc, lead);
            try raw.append(alloc, @intCast(byte));
            try raw.appendSlice(alloc, "| a | b");
            safe.clearRetainingCapacity();
            try text_utils.appendTerminalSafeText(alloc, &safe, raw.items);
            try std.testing.expectEqual(startsWithPipe(raw.items), startsWithPipe(safe.items));
        }
    }
}

// No lone "\r": a held header split before its "\n" still previews an
// escaped carriage return that the commit drops.
const fuzz_preview_pieces = [_][]const u8{
    "**",                                 "*",     "~~",       "`",      "[",   "](", ")",       "|",
    "| --- |\n",                          "\n",    " ",        "- ",     "1. ", "> ", "# ",      "[^a]: ",
    "[^a]",                               "```\n", "word",     "\u{e9}", "\\",  "_",  "| a |\n", "\x1b[31m",
    "\x1b]8;;https://example.test\x1b\\", "\x07",  "\xc2\x9b", "\xff",
};

/// The most pieces a fuzz document holds.
const max_fuzz_preview_pieces: u8 = 48;

/// What a `fuzzProvisionalPreviews` input names: the document, the length of each split it is pushed in, and
/// where the preview is cut.
const PreviewPlan = struct {
    source: std.ArrayList(u8) = .empty,
    splits: std.ArrayList(usize) = .empty,
    cut: usize = 0,

    fn deinit(plan: *PreviewPlan, alloc: Allocator) void {
        plan.source.deinit(alloc);
        plan.splits.deinit(alloc);
    }
};

/// Reads a `PreviewPlan`: the number of pieces, each piece's index, the length of each split until the
/// document is pushed whole, then the cut.
fn readPreviewPlan(alloc: Allocator, smith: *std.testing.Smith) !PreviewPlan {
    var plan: PreviewPlan = .{};
    errdefer plan.deinit(alloc);
    for (0..smith.valueRangeAtMost(u8, 0, max_fuzz_preview_pieces)) |_| {
        try plan.source.appendSlice(alloc, fuzz_preview_pieces[smith.index(fuzz_preview_pieces.len)]);
    }
    var start: usize = 0;
    while (start < plan.source.items.len) {
        const len: usize = smith.valueRangeAtMost(u16, 1, @intCast(plan.source.items.len - start));
        try plan.splits.append(alloc, len);
        start += len;
    }
    plan.cut = smith.valueRangeAtMost(u32, 0, @intCast(plan.source.items.len));
    return plan;
}

fn fuzzProvisionalPreviews(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var plan = try readPreviewPlan(alloc, smith);
    defer plan.deinit(alloc);
    const source = plan.source.items;
    var tally = PreviewTally{};
    var whole = try runPreviewDocument(alloc, source, .whole, .none, &tally);
    defer deinitEvents(alloc, &whole);

    link_id_counter = 1;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &committed);
    var preview: std.ArrayList(u8) = .empty;
    defer preview.deinit(alloc);
    var start: usize = 0;
    for (plan.splits.items) |len| {
        try commitCollect(alloc, &processor, source[start..][0..len], &committed);
        preview.clearRetainingCapacity();
        try renderPreviewDisplay(alloc, &processor, &preview);
        start += len;
    }
    try commitCollect(alloc, &processor, null, &committed);
    try expectSameEvents(alloc, whole.items, committed.items);
    var cuts = CutTally{};
    try expectTailMatchesCommit(alloc, source, plan.cut, &cuts);
}

test "an empty fuzz document previews as nothing and matches its commit" {
    var smith: std.testing.Smith = .{ .in = "" };
    try fuzzProvisionalPreviews({}, &smith);
}

/// A saved input as `fuzzProvisionalPreviews` reads it, each value an `int` read (`fuzz_seed.sequence`): the number of
/// pieces, each piece's index in `fuzz_preview_pieces`, the length of each split (the last one takes the rest),
/// and the cut. `source`, `splits` and `cut` are what it names, with the last split written out.
const PreviewSeed = struct { source: []const u8, splits: []const usize, cut: usize, input: []const u8 };

fn previewSeed(comptime pieces: []const []const u8, comptime splits: []const u16, comptime cut: u32) PreviewSeed {
    return comptime encoded: {
        @setEvalBranchQuota(10_000);
        if (pieces.len > max_fuzz_preview_pieces) @compileError("a fuzz document has more than max_fuzz_preview_pieces pieces");
        var source: []const u8 = "";
        var values: []const u64 = &.{pieces.len};
        for (pieces) |piece| {
            const at = for (fuzz_preview_pieces, 0..) |known, i| {
                if (std.mem.eql(u8, known, piece)) break i;
            } else @compileError("not a fuzz preview piece: " ++ piece);
            values = values ++ [_]u64{at};
            source = source ++ piece;
        }
        var lengths: []const usize = &.{};
        var start: usize = 0;
        for (splits) |len| {
            if (len == 0 or len > source.len - start) @compileError("a split takes 1 byte up to the rest");
            lengths = lengths ++ [_]usize{len};
            start += len;
        }
        if (start < source.len) lengths = lengths ++ [_]usize{source.len - start};
        for (lengths) |len| values = values ++ [_]u64{len};
        if (cut > source.len) @compileError("the cut falls inside the document");
        values = values ++ [_]u64{cut};
        const text = source[0..source.len].*;
        const split_lengths = lengths[0..lengths.len].*;
        break :encoded .{ .source = &text, .splits = &split_lengths, .cut = cut, .input = @import("fuzz_seed").sequence(values) };
    };
}

const preview_seeds = [_]PreviewSeed{
    // Bold split inside its marks, then a table cut inside its delimiter row.
    previewSeed(&.{ "**", "word", "**", "\n", "| a |\n", "| --- |\n", "| a |\n" }, &.{ 1, 6, 5, 4 }, 18),
    // The same, cut where its delimiter row starts, while the header row is held.
    previewSeed(&.{ "**", "word", "**", "\n", "| a |\n", "| --- |\n", "| a |\n" }, &.{ 1, 6, 5, 4 }, 15),
    // A code fence split inside its opening marks and cut inside its closing marks.
    previewSeed(&.{ "```\n", "word", "\n", "```\n" }, &.{ 2, 5 }, 11),
    // A letter split between its bytes, then a footnote cut inside its mark.
    previewSeed(&.{ "word", "\u{e9}", " ", "[^a]", "\n", "\n", "[^a]: ", "word" }, &.{5}, 9),
    // A link escape split inside, bytes that are not text, then a quote; cut inside a C1 control.
    previewSeed(&.{ "\x1b]8;;https://example.test\x1b\\", "word", "\x07", "\xc2\x9b", "\xff", "\n", "> ", "word" }, &.{3}, 33),
};

const preview_seed_inputs = inputs: {
    var out: [preview_seeds.len][]const u8 = undefined;
    for (preview_seeds, &out) |seed, *input| input.* = seed.input;
    break :inputs out;
};

test "provisional previews keep committed output for fuzzed splits" {
    try std.testing.fuzz({}, fuzzProvisionalPreviews, .{
        .corpus = &([_][]const u8{""} ++ preview_seed_inputs ++ @import("fuzz_corpus").provisional_previews.*),
    });
}

test "each provisional_previews seed replays as the document, splits and cut written for it, to its last byte" {
    const alloc = std.testing.allocator;
    for (preview_seeds) |seed| {
        var smith: std.testing.Smith = .{ .in = seed.input };
        var plan = try readPreviewPlan(alloc, &smith);
        defer plan.deinit(alloc);
        try @import("fuzz_seed").expectEqualEscaped(seed.source, plan.source.items);
        try std.testing.expectEqualSlices(usize, seed.splits, plan.splits.items);
        try std.testing.expectEqual(seed.cut, plan.cut);
        try std.testing.expectEqual(0, smith.in.?.len);
    }
}

const OpenCase = struct {
    input: []const u8,
    visible: []const u8,
    /// A styled run that must appear in the preview, such as `ansi.bold_open ++ "bold"`.
    styled: []const u8 = "",
    /// A word that must sit inside inline code.
    code: []const u8 = "",
    source: []const u8,
};

// What an open line shows while the stream still sends it: only the whole
// words before the first mark that has no partner yet. An opening
// `**`, backtick, `[`, or `~~` waits for its partner or for the end of the
// line, so it never shows first as one style and then as another.
const open_cases = [_]OpenCase{
    .{ .input = "Text with **bold", .visible = "Text with", .source = "an unclosed bold waits" },
    .{ .input = "**incomplete", .visible = "", .source = "an unclosed bold waits" },
    .{ .input = "Text with **bold text**", .visible = "Text with", .source = "the last word waits, and the bold pair it closes waits with it" },
    .{ .input = "**bold1** and **bold2**", .visible = "bold1 and", .styled = ansi.bold_open ++ "bold1", .source = "a closed bold shows bold" },
    .{ .input = "**first** and **second", .visible = "first and", .styled = ansi.bold_open ++ "first", .source = "a closed bold shows bold" },
    .{ .input = "Here is some **bold tex", .visible = "Here is some", .source = "an unclosed bold waits" },
    .{ .input = "**xxx*", .visible = "", .source = "a half-closed bold waits: the next star may close it" },
    .{ .input = "**bold text*", .visible = "", .source = "a half-closed bold waits" },
    .{ .input = "Text with **bold*", .visible = "Text with", .source = "a half-closed bold waits" },
    .{ .input = "This is **bold text*", .visible = "This is", .source = "a half-closed bold waits" },
    .{ .input = "Text with `code", .visible = "Text with", .source = "an unclosed code span waits" },
    .{ .input = "`incomplete", .visible = "", .source = "an unclosed code span waits" },
    .{ .input = "Text with `inline code`", .visible = "Text with", .source = "the last word waits, and the code span it ends waits with it" },
    .{ .input = "`code1` and `code2`", .visible = "code1 and", .code = "code1", .source = "a closed code span shows as code" },
    .{ .input = "```code```", .visible = "", .source = "a fence line is structure" },
    .{ .input = "Text with __italic", .visible = "Text with", .source = "an unclosed strong waits" },
    .{ .input = "__incomplete", .visible = "", .source = "an unclosed strong waits" },
    .{ .input = "__first__ and __second", .visible = "first and", .styled = ansi.bold_open ++ "first", .source = "a closed strong shows bold" },
    .{ .input = "__xxx_", .visible = "", .source = "a half-closed strong waits" },
    .{ .input = "__bold text_", .visible = "", .source = "a half-closed strong waits" },
    .{ .input = "Text with *italic", .visible = "Text with", .source = "an unclosed italic waits" },
    .{ .input = "*incomplete", .visible = "", .source = "an unclosed italic waits" },
    .{ .input = "~~strikethrough~~", .visible = "", .source = "the only word is the last word, which waits" },
    .{ .input = "~hello", .visible = "", .source = "the only word is the last word, which waits" },
    .{ .input = "hello ~ world", .visible = "hello ~", .source = "one tilde is text" },
    .{ .input = "Text with ~~strike", .visible = "Text with", .source = "an unclosed strike waits" },
    .{ .input = "~~incomplete", .visible = "", .source = "an unclosed strike waits" },
    .{ .input = "~~first~~ and ~~second", .visible = "first and", .styled = ansi.strike_open ++ "first", .source = "a closed strike shows struck" },
    .{ .input = "~~xxx~", .visible = "", .source = "a half-closed strike waits" },
    .{ .input = "~~strike text~", .visible = "", .source = "a half-closed strike waits" },
    .{ .input = "***first*** and ***second", .visible = "first and", .styled = ansi.bold_open ++ "first", .source = "a closed bold italic shows" },
    .{ .input = "***incomplete", .visible = "", .source = "an unclosed bold italic waits" },
    .{ .input = "*italic* **bold** ***both", .visible = "italic bold", .styled = ansi.bold_open ++ "bold", .source = "closed spans show, the open one waits" },
    .{ .input = "Check out [this lin", .visible = "Check out", .source = "an unfinished link waits" },
    .{ .input = "Text [partial", .visible = "Text", .source = "an unfinished link waits" },
    .{ .input = "[link with [brackets] inside](https://example.com)", .visible = "[link with [brackets]", .source = "a bracket that a blank follows is text" },
    .{ .input = "[link1](https://example.com/1) and [link2](https://example.com/2)", .visible = "link1 and", .source = "a complete link shows" },
    .{ .input = "[link1](url1) and [link2](url2)", .visible = "[link1](url1) and", .source = "an unresolved file link stays literal" },
    .{ .input = "[w](https://en.wikipedia.org/wiki/Foo_(bar", .visible = "", .source = "the destination stays open until its parenthesis closes" },
    .{ .input = "[w](https://en.wikipedia.org/wiki/Foo_(bar))", .visible = "", .source = "the only word is the last word, which waits" },
    .{ .input = "snake_case_name", .visible = "", .source = "the only word is the last word, which waits" },
    .{ .input = "* Single item", .visible = "\u{2022} Single", .source = "a bullet shows once its first word is whole" },
    .{ .input = "* Item with *italic* text", .visible = "\u{2022} Item with italic", .styled = ansi.italic_open ++ "italic", .source = "a closed italic in a list item shows" },
    .{ .input = "-", .visible = "", .source = "block markers only show nothing" },
    .{ .input = "1.", .visible = "", .source = "a number and a dot show nothing" },
    .{ .input = "|", .visible = "", .source = "block markers only show nothing" },
    .{ .input = "``````", .visible = "", .source = "backticks only show nothing" },
    .{ .input = "hello~", .visible = "", .source = "the only word is the last word, which waits" },
    .{ .input = "trailing mark *", .visible = "trailing mark", .source = "a lone end mark waits" },
    .{ .input = "Price is 5 _", .visible = "Price is 5", .source = "a lone end mark waits" },
    .{ .input = "Text with **", .visible = "Text with", .source = "an open mark with no content waits" },
    .{ .input = "```sh", .visible = "", .source = "a fence line is structure" },
    .{ .input = "`a``", .visible = "", .source = "fuzz: an unpartnered run waits" },
    .{ .input = "**bold\t", .visible = "", .source = "fuzz: an unclosed bold waits even after a tab" },
    .{ .input = "a](`b) c", .visible = "", .source = "fuzz: an unpartnered backtick holds the word it starts in" },
    .{ .input = "e_case *snake_case *a* _", .visible = "e_case", .source = "fuzz: an opener left over after matching waits" },
    .{ .input = "*one *two*", .visible = "", .source = "fuzz: an opener left over after matching waits" },
    .{ .input = "_one _two_", .visible = "", .source = "fuzz: an opener left over after matching waits" },
    .{ .input = "~~one ~~two~~", .visible = "", .source = "fuzz: an opener left over after matching waits" },
    .{ .input = "word** end", .visible = "word**", .source = "fuzz: a closer with no opener stays literal, as in committed text" },
    .{ .input = "**bold \\", .visible = "", .source = "fuzz: a lone trailing backslash waits" },
};

fn expectPreviewHas(bytes: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, bytes, needle) == null) return error.OpenStyleMissing;
}

// Each named open line previews as its visible text, and as styled text where
// the case names a style. The preview of an open line never commits anything.
test "named open lines preview as open text" {
    const alloc = std.testing.allocator;
    for (open_cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(alloc);
        try processor.push(alloc, case.input, &committed);
        try std.testing.expectEqualStrings("", committed.items);

        var preview: std.ArrayList(u8) = .empty;
        defer preview.deinit(alloc);
        try renderPreviewDisplay(alloc, &processor, &preview);
        const plain = try stripEscapes(alloc, preview.items);
        defer alloc.free(plain);
        try std.testing.expectEqualStrings(case.visible, plain);
        if (case.styled.len > 0) try expectPreviewHas(preview.items, case.styled);
        if (case.code.len > 0) {
            const needle = try alloc.print("{s}{s}", .{ ansi.inline_code_open, case.code });
            defer alloc.free(needle);
            try expectPreviewHas(preview.items, needle);
        }
    }
}

// Cells of a held table row that the stream has not finished show open text,
// and only that row: the finished rows above it stay committed.
test "an open marker-only line never previews as a rule" {
    const alloc = std.testing.allocator;
    const open_lines = [_][]const u8{
        "** **",
        "---",
        "***",
        "___",
        "```",
        "- ",
        "1. ",
        "> ",
        "# ",
    };
    for (open_lines) |open_line| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        const held = try alloc.print("w1\n{s}", .{open_line});
        defer alloc.free(held);
        try commitCollect(alloc, &processor, held, &committed);
        var tail: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &tail);
        _ = try processor.renderProvisional(alloc, &tail);
        for (committed.items) |event| {
            if (std.meta.activeTag(event) == .thematic_rule) return error.RulePreviewed;
        }
        for (tail.items) |event| {
            if (std.meta.activeTag(event) == .thematic_rule) return error.RulePreviewed;
        }
        const shown_committed = try displayOf(alloc, committed.items);
        defer alloc.free(shown_committed);
        const shown_tail = try displayOf(alloc, tail.items);
        defer alloc.free(shown_tail);
        const shown = try std.mem.concat(alloc, u8, &.{ shown_committed, shown_tail });
        defer alloc.free(shown);
        try std.testing.expectEqualStrings("w1\n", shown);
    }
}

test "an open line with control bytes previews escaped, as committed text shows them" {
    const alloc = std.testing.allocator;
    const open_line = "Streaming \x1b[31mred\x1b[0m \x1b]0;title\x07 done";
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &committed);
    try commitCollect(alloc, &processor, open_line, &committed);
    var tail: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &tail);
    _ = try processor.renderProvisional(alloc, &tail);
    const shown = try displayOf(alloc, tail.items);
    defer alloc.free(shown);

    var reference_processor = MarkdownProcessor{};
    defer reference_processor.deinit(alloc);
    var reference_events: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &reference_events);
    try commitCollect(alloc, &reference_processor, open_line ++ "\n", &reference_events);
    try commitCollect(alloc, &reference_processor, null, &reference_events);
    const reference = try displayOf(alloc, reference_events.items);
    defer alloc.free(reference);

    try std.testing.expect(std.mem.find(u8, shown, "\x1b]0;") == null);
    try std.testing.expect(std.mem.find(u8, shown, "\x1b[31m") == null);
    try std.testing.expect(std.mem.find(u8, shown, "\x07") == null);
    const trimmed = std.mem.trimEnd(u8, reference, "\n");
    try std.testing.expect(std.mem.find(u8, trimmed, shown) != null);
}

test "an open marker line that gains text previews as text, not as a rule" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &committed);
    try commitCollect(alloc, &processor, "w1\n** ****w5", &committed);
    var tail: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &tail);
    _ = try processor.renderProvisional(alloc, &tail);
    for (committed.items) |event| {
        try std.testing.expect(std.meta.activeTag(event) != .thematic_rule);
    }
    for (tail.items) |event| {
        try std.testing.expect(std.meta.activeTag(event) != .thematic_rule);
    }
    const shown_committed = try displayOf(alloc, committed.items);
    defer alloc.free(shown_committed);
    const shown_tail = try displayOf(alloc, tail.items);
    defer alloc.free(shown_tail);
    const shown = try std.mem.concat(alloc, u8, &.{ shown_committed, shown_tail });
    defer alloc.free(shown);
    // "****w5" opens emphasis with no partner yet, so it waits.
    try std.testing.expect(std.mem.find(u8, shown, "w5") == null);
    try std.testing.expectEqualStrings("w1\n", shown);
}

test "open table stays held off provisional tail until closed, then commits styled once" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &committed);
    try commitCollect(alloc, &processor, "| a | b |\n|---|---|\n| c | **d", &committed);
    try std.testing.expectEqual(@as(usize, 0), committed.items.len);
    var preview: std.ArrayList(u8) = .empty;
    defer preview.deinit(alloc);
    try renderPreviewDisplay(alloc, &processor, &preview);
    try std.testing.expectEqualStrings("", preview.items);
    try commitCollect(alloc, &processor, "** |\nAfter.\n", &committed);
    try commitCollect(alloc, &processor, null, &committed);
    try std.testing.expectEqual(@as(usize, 1), countTag(committed.items, .table));
    const table_ev = for (committed.items) |ev| {
        if (ev == .table) break ev.table;
    } else return error.TestMissingTable;
    try std.testing.expect(std.mem.find(u8, table_ev.rows[1].cells[1], ansi.bold_open ++ "d") != null);
    const shown = try displayOf(alloc, committed.items);
    defer alloc.free(shown);
    try std.testing.expect(std.mem.find(u8, shown, "After.") != null);
}

/// The list from a streamed reply that flashed as a table: two items whose
/// inline code holds `||`, and no delimiter row anywhere.
const list_with_pipes_in_code =
    "* **All three fixes:**\n" ++
    "  1. **(a) src/flow.ts:576:** records `cal.object` as mutated.\n" ++
    "  2. **(b) src/facts.ts:829:** when `info === null || info.kind !== \"fn\"`, invalidates every arg.\n" ++
    "  3. **(c) src/frame.ts:929:** drops `f.pinned` (`pRoot === root || overlaps(p)`) instead.\n" ++
    "* And sharing is the follow-up.\n";

/// The provisional tail of `source`, held as streamed text. The caller frees the events.
fn previewTail(alloc: Allocator, source: []const u8, tail: *std.ArrayList(Event)) !void {
    link_id_counter = 1;
    var held = MarkdownProcessor{};
    defer held.deinit(alloc);
    var pushed: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &pushed);
    try commitCollect(alloc, &held, source, &pushed);
    _ = try held.renderProvisional(alloc, tail);
}

fn previewTableCount(alloc: Allocator, source: []const u8) !usize {
    var tail: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &tail);
    try previewTail(alloc, source, &tail);
    return countTag(tail.items, .table);
}

test "list items with pipes in inline code never preview as a table" {
    const alloc = std.testing.allocator;
    var cuts_with_table: usize = 0;
    for (1..list_with_pipes_in_code.len + 1) |cut| {
        cuts_with_table += @intFromBool(try previewTableCount(alloc, list_with_pipes_in_code[0..cut]) > 0);
    }
    try std.testing.expectEqual(@as(usize, 0), cuts_with_table);
}

test "open table header and partial rows stay held off provisional tail until closed" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "| a | b"));
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "| a | b |\n"));
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "| a | b |\n| :"));
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "| a | b |\n|---"));
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "| a | b |\n|---|---|\n| 1 | 2"));
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "| a | b |\n| c"));
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "| a | b |\nnext line"));
}

test "table header with escape sequences stays held while open and commits escaped" {
    const alloc = std.testing.allocator;
    var tail: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &tail);
    const header = "| ColA | \x1b]8;;https://evil.example\x1b\\Click\x1b]8;;\x1b\\ | \x1b]0;title\x07\x1b[31mRED";
    try previewTail(alloc, header, &tail);
    try std.testing.expectEqual(@as(usize, 0), countTag(tail.items, .table));

    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &committed);
    try commitCollect(alloc, &processor, header ++ " |\n|---|---|---|\n| 1 | 2 | 3 |\n\n", &committed);
    try std.testing.expectEqual(@as(usize, 1), countTag(committed.items, .table));
    for (committed.items) |event| {
        if (event != .table) continue;
        // Cells may hold fx's own styles and links, but never the model's escapes.
        for (event.table.rows) |row| for (row.cells) |cell| {
            try std.testing.expect(std.mem.findScalar(u8, cell, 0x07) == null);
            try std.testing.expect(std.mem.find(u8, cell, "\x1b]0;") == null);
            try std.testing.expect(std.mem.find(u8, cell, "\x1b[31m") == null);
            try std.testing.expect(std.mem.find(u8, cell, "\x1b]8;;https://evil.example") == null);
        };
        try std.testing.expect(std.mem.find(u8, event.table.rows[0].cells[2], "\\x1b]0;title\\x07") != null);
    }
}

test "the start of an aligned delimiter row under a header stays held off provisional tail" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "| Left | Center |\n| :", "| Left | Center |\n|:", "| Left | Center |\n| : |" }) |source| {
        var tail: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &tail);
        try previewTail(alloc, source, &tail);
        try std.testing.expectEqual(@as(usize, 0), tail.items.len);
    }
}

test "a lone delimiter row never previews as a table" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "|---|\n"));
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "| :--- | ---: |\n"));
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "text\n\n|---|\n"));
}

test "a row that does not start with a pipe never previews as a table" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "a | b"));
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "a | b |\n"));
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "Use `a || b` here.\nThen `c || d"));
    try std.testing.expectEqual(@as(usize, 0), try previewTableCount(alloc, "> quote `x | y`\n> and `y | z"));
}

fn renderLivePreviewDisplay(alloc: Allocator, processor: *const MarkdownProcessor, out: *std.ArrayList(u8)) !void {
    var tail: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &tail);
    _ = try processor.renderProvisionalWithPolicy(alloc, &tail, .live);
    for (tail.items) |event| try appendEventDisplay(alloc, event, out);
}

const live_open_cases = [_]OpenCase{
    .{ .input = "", .visible = "", .source = "empty input produces no text" },
    .{ .input = "read", .visible = "read", .source = "partial word shows immediately" },
    .{ .input = "reading", .visible = "reading", .source = "completed word replaces partial word" },
    .{
        .input = "I will check the project files before running the tests.",
        .visible = "I will check the project files before running the tests.",
        .source = "ten plain words show together",
    },
    .{
        .input = "I will check the project files before running **the tests.**",
        .visible = "I will check the project files before running the tests.",
        .styled = ansi.bold_open ++ "the tests." ++ ansi.bold_close,
        .source = "ten words with final two bold show styled together",
    },
    .{ .input = "Text with **bold", .visible = "Text with bold", .styled = ansi.bold_open ++ "bold", .source = "unclosed bold previews styled" },
    .{ .input = "**incomplete", .visible = "incomplete", .styled = ansi.bold_open ++ "incomplete", .source = "leading unclosed bold previews styled" },
    .{ .input = "**bold1** and **bold2**", .visible = "bold1 and bold2", .styled = ansi.bold_open ++ "bold2", .source = "trailing closed bold shows" },
    .{ .input = "**first** and **second", .visible = "first and second", .styled = ansi.bold_open ++ "second", .source = "closed and unclosed bold both show" },
    .{ .input = "**bold text*", .visible = "bold text", .source = "half-closed bold hides raw mark" },
    .{ .input = "Text with `code", .visible = "Text with code", .code = "code", .source = "unclosed code span previews as code" },
    .{ .input = "Text with `inline code`", .visible = "Text with inline code", .code = "inline code", .source = "trailing closed code span shows" },
    .{ .input = "Text with __strong", .visible = "Text with strong", .styled = ansi.bold_open ++ "strong", .source = "unclosed strong previews bold" },
    .{ .input = "Text with *italic", .visible = "Text with italic", .styled = ansi.italic_open ++ "italic", .source = "unclosed italic previews italic" },
    .{ .input = "~~strikethrough~~", .visible = "strikethrough", .styled = ansi.strike_open ++ "strikethrough", .source = "closed strike shows" },
    .{ .input = "Text with ~~strike", .visible = "Text with strike", .styled = ansi.strike_open ++ "strike", .source = "unclosed strike previews struck" },
    .{ .input = "~~strike text~", .visible = "strike text", .styled = ansi.strike_open ++ "strike text", .source = "half-closed strike hides trailing tilde" },
    .{ .input = "***first*** and ***second", .visible = "first and second", .styled = ansi.bold_open ++ "second", .source = "triple mark previews styled" },
    .{ .input = "Check out [this lin", .visible = "Check out this lin", .source = "unfinished link shows label text only" },
    .{ .input = "![alt", .visible = "alt", .source = "unfinished image shows alt text only" },
    .{ .input = "[w](https://en.wikipedia.org/wiki/Foo_(bar", .visible = "w", .source = "unfinished destination shows link label only" },
    .{ .input = "[w](https://en.wikipedia.org/wiki/Foo_(bar))", .visible = "w", .source = "complete link at line end shows" },
    .{ .input = "snake_case_name", .visible = "snake_case_name", .source = "intraword underscores stay literal" },
    .{ .input = "* Single item", .visible = "\u{2022} Single item", .source = "bullet shows with its partial text" },
    .{ .input = "# **Head", .visible = "Head", .source = "heading with unclosed bold shows without markers" },
    .{ .input = "> **quote", .visible = "\u{2502} quote", .styled = ansi.bold_open ++ "quote", .source = "blockquote with unclosed bold shows" },
    .{ .input = "-", .visible = "", .source = "block markers only stay hidden" },
    .{ .input = "1.", .visible = "", .source = "ordered marker only stays hidden" },
    .{ .input = "|", .visible = "", .source = "pipe only stays hidden" },
    .{ .input = "```", .visible = "", .source = "fence marker only stays hidden" },
    .{ .input = "```sh", .visible = "", .source = "unfinished opening code fence stays hidden" },
    .{ .input = "```code```", .visible = "", .source = "fence line stays hidden while open" },
    .{ .input = "hello~", .visible = "hello", .source = "trailing tilde stays hidden" },
    .{ .input = "trailing mark *", .visible = "trailing mark ", .source = "lone trailing mark stays hidden" },
    .{ .input = "Price is 5 _", .visible = "Price is 5 ", .source = "lone trailing underscore stays hidden" },
    .{ .input = "Text with **", .visible = "Text with ", .source = "open mark with no text stays hidden" },
    .{ .input = "**bold \\", .visible = "bold ", .styled = ansi.bold_open ++ "bold ", .source = "lone trailing backslash stays hidden" },
};

test "named open lines preview as live open-end text" {
    const alloc = std.testing.allocator;
    for (live_open_cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(alloc);
        try processor.push(alloc, case.input, &committed);
        try std.testing.expectEqualStrings("", committed.items);

        var preview: std.ArrayList(u8) = .empty;
        defer preview.deinit(alloc);
        try renderLivePreviewDisplay(alloc, &processor, &preview);
        const plain = try stripEscapes(alloc, preview.items);
        defer alloc.free(plain);
        try std.testing.expectEqualStrings(case.visible, plain);
        if (case.styled.len > 0) try expectPreviewHas(preview.items, case.styled);
        if (case.code.len > 0) {
            const needle = try alloc.print("{s}{s}", .{ ansi.inline_code_open, case.code });
            defer alloc.free(needle);
            try expectPreviewHas(preview.items, needle);
        }
    }
}

test "live open line handles split UTF-8, combining marks, invalid bytes, CR, and control escapes safely" {
    const alloc = std.testing.allocator;

    // Split UTF-8 drops only the trailing incomplete sequence and never flashes byte escapes.
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(alloc);
        try processor.push(alloc, "Caf\xc3", &committed);
        var preview: std.ArrayList(u8) = .empty;
        defer preview.deinit(alloc);
        try renderLivePreviewDisplay(alloc, &processor, &preview);
        try std.testing.expectEqualStrings("Caf", preview.items);

        try processor.push(alloc, "\xa9", &committed);
        preview.clearRetainingCapacity();
        try renderLivePreviewDisplay(alloc, &processor, &preview);
        try std.testing.expectEqualStrings("Caf\u{e9}", preview.items);
    }

    // Combining marks and split combining marks update in place cleanly.
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(alloc);
        try processor.push(alloc, "e\xcc", &committed);
        var preview: std.ArrayList(u8) = .empty;
        defer preview.deinit(alloc);
        try renderLivePreviewDisplay(alloc, &processor, &preview);
        try std.testing.expectEqualStrings("e", preview.items);

        try processor.push(alloc, "\x81", &committed);
        preview.clearRetainingCapacity();
        try renderLivePreviewDisplay(alloc, &processor, &preview);
        try std.testing.expectEqualStrings("e\u{0301}", preview.items);
    }

    // Invalid bytes and raw control sequences are rendered terminal-safe, never raw.
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(alloc);
        try processor.push(alloc, "safe \xff \x1b[31mred\x1b[0m \x1b]0;title\x07\r", &committed);
        var preview: std.ArrayList(u8) = .empty;
        defer preview.deinit(alloc);
        try renderLivePreviewDisplay(alloc, &processor, &preview);
        try std.testing.expect(std.mem.findScalar(u8, preview.items, 0x1b) == null);
        try std.testing.expect(std.mem.findScalar(u8, preview.items, 0x07) == null);
        try std.testing.expect(std.mem.find(u8, preview.items, "\\xff") != null);
        try std.testing.expect(std.mem.find(u8, preview.items, "\\x1b[31mred\\x1b[0m") != null);
        try std.testing.expect(std.mem.find(u8, preview.items, "\\r") == null);
    }

    // An open fenced code block with split UTF-8 stays held off the provisional
    // tail while open (UI-3.6) and reports held code progress.
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(alloc);
        try processor.push(alloc, "```zig\nconst s = \"Caf\xc3", &committed);
        var tail: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &tail);
        _ = try processor.renderProvisionalWithPolicy(alloc, &tail, .live);
        try std.testing.expectEqual(@as(usize, 0), tail.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, .{ .kind = .code, .lines = 1 }), processor.heldBlockProgress());
    }

    // Live previews over preview_docs never mutate processor state, never leak raw marks,
    // and never change committed output.
    for (preview_docs) |doc| {
        var whole_tally = PreviewTally{};
        var whole = try runPreviewDocument(alloc, doc.source, .whole, .none, &whole_tally);
        defer deinitEvents(alloc, &whole);

        link_id_counter = 1;
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var events: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &events);
        for (0..doc.source.len) |idx| {
            try commitCollect(alloc, &processor, doc.source[idx .. idx + 1], &events);
            const before = try heldState(alloc, &processor);
            defer alloc.free(before);
            const counter_before = link_id_counter;
            var tail: std.ArrayList(Event) = .empty;
            defer deinitEvents(alloc, &tail);
            _ = try processor.renderProvisionalWithPolicy(alloc, &tail, .live);
            const after = try heldState(alloc, &processor);
            defer alloc.free(after);
            try std.testing.expectEqualSlices(u8, before, after);
            try std.testing.expectEqual(counter_before, link_id_counter);
            const shown = try plainOf(alloc, tail.items, false);
            defer alloc.free(shown);
            try expectNoRawMarks(shown);
        }
        try commitCollect(alloc, &processor, null, &events);
        try expectSameEvents(alloc, whole.items, events.items);
    }
}

test "open code blocks and tables stay held off provisional tail across edge cases and commit once on close or EOF" {
    const alloc = std.testing.allocator;

    // 1. Fenced code block streamed 1 byte at a time: 0 provisional tail events
    //    (including opening fence, body, and partial closing fence `` ` `` / `` `` ``),
    //    heldBlockProgress tracks line count without counting closing fence, and
    //    commits once at close followed by prose in exact order.
    {
        const doc = "Intro.\n\n```python\ndef f(x):\n    return x + 1\n```\n\nAfter.\n";
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        var saw_code_progress: usize = 0;
        for (0..doc.len) |idx| {
            try commitCollect(alloc, &processor, doc[idx .. idx + 1], &committed);
            for ([_]OpenLinePreview{ .live, .decided }) |policy| {
                var tail: std.ArrayList(Event) = .empty;
                defer deinitEvents(alloc, &tail);
                _ = try processor.renderProvisionalWithPolicy(alloc, &tail, policy);
                try std.testing.expectEqual(@as(usize, 0), countTag(tail.items, .code_block));
                try std.testing.expectEqual(@as(usize, 0), countTag(tail.items, .table));
            }
            if (processor.heldBlockProgress()) |held| {
                try std.testing.expectEqual(types.HeldBlockProgress.Kind.code, held.kind);
                saw_code_progress = @max(saw_code_progress, held.lines);
            }
        }
        try commitCollect(alloc, &processor, null, &committed);
        try std.testing.expectEqual(@as(usize, 2), saw_code_progress);
        try std.testing.expectEqual(@as(usize, 1), countTag(committed.items, .code_block));
        // Order: Intro text -> code_block -> After text.
        try std.testing.expect(committed.items.len >= 3);
        const cb_idx = for (committed.items, 0..) |ev, i| {
            if (ev == .code_block) break i;
        } else return error.TestMissingCodeBlock;
        const after_idx = for (committed.items, 0..) |ev, i| {
            if (ev == .text and std.mem.find(u8, ev.text, "After.") != null) break i;
        } else return error.TestMissingAfterText;
        try std.testing.expect(cb_idx < after_idx);
        try std.testing.expectEqualStrings("python", committed.items[cb_idx].code_block.language);
        try std.testing.expectEqualStrings("def f(x):\n    return x + 1\n", committed.items[cb_idx].code_block.code);
    }

    // 2. ~~~ fences, 4-backtick nested ``` fences, and indented fence inside a list.
    for ([_][]const u8{
        "~~~zig\nconst a = 1;\n```\n~~~\nAfter.\n",
        "````md\n```python\nx = 1\n```\n````\nAfter.\n",
        "- item\n  ```python\n  x = 1\n  ```\nAfter.\n",
    }) |doc| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        for (0..doc.len) |idx| {
            try commitCollect(alloc, &processor, doc[idx .. idx + 1], &committed);
            var tail: std.ArrayList(Event) = .empty;
            defer deinitEvents(alloc, &tail);
            _ = try processor.renderProvisionalWithPolicy(alloc, &tail, .live);
            try std.testing.expectEqual(@as(usize, 0), countTag(tail.items, .code_block));
        }
        try commitCollect(alloc, &processor, null, &committed);
        try std.testing.expectEqual(@as(usize, 1), countTag(committed.items, .code_block));
    }

    // 3. Unclosed code block commits once at EOF (flush), and 1200-line block holds all lines until close.
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        try commitCollect(alloc, &processor, "```zig\nconst eof = 1;\n", &committed);
        try std.testing.expectEqual(@as(usize, 0), committed.items.len);
        try commitCollect(alloc, &processor, null, &committed);
        try std.testing.expectEqual(@as(usize, 1), countTag(committed.items, .code_block));
        try std.testing.expectEqualStrings("const eof = 1;\n", committed.items[0].code_block.code);
    }
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        try commitCollect(alloc, &processor, "```zig\n", &committed);
        for (0..1200) |_| try commitCollect(alloc, &processor, "const x = 1;\n", &committed);
        try std.testing.expectEqual(@as(usize, 0), committed.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, .{ .kind = .code, .lines = 1200 }), processor.heldBlockProgress());
        try commitCollect(alloc, &processor, "```\n", &committed);
        try std.testing.expectEqual(@as(usize, 1), countTag(committed.items, .code_block));
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, null), processor.heldBlockProgress());
    }

    // 4. Table immediately followed by prose: held until table ends, prose never shown before table.
    {
        const doc = "| Key | Val |\n|---|---|\n| a | 1 |\n| b | 2 |\nFollowing prose.\n";
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        var saw_table_rows: usize = 0;
        for (0..doc.len) |idx| {
            try commitCollect(alloc, &processor, doc[idx .. idx + 1], &committed);
            var tail: std.ArrayList(Event) = .empty;
            defer deinitEvents(alloc, &tail);
            _ = try processor.renderProvisionalWithPolicy(alloc, &tail, .live);
            try std.testing.expectEqual(@as(usize, 0), countTag(tail.items, .table));
            if (countTag(committed.items, .table) == 0) {
                const tail_str = try displayOf(alloc, tail.items);
                defer alloc.free(tail_str);
                try std.testing.expect(std.mem.find(u8, tail_str, "Following") == null);
            }
            if (processor.heldBlockProgress()) |held| {
                if (held.kind == .table) saw_table_rows = @max(saw_table_rows, held.lines);
            }
        }
        try commitCollect(alloc, &processor, null, &committed);
        try std.testing.expectEqual(@as(usize, 4), saw_table_rows);
        try std.testing.expectEqual(@as(usize, 1), countTag(committed.items, .table));
    }

    // 5. C29 shapes (unfinished link-label `[docs]` and entity `R&amp` inside a table cell),
    //    table as the very last thing in the reply (EOF flush), and unconfirmed pipe lines.
    for ([_][2][]const u8{
        .{ "[docs]", "[docs](https://example.com/docs)" },
        .{ "R&amp", "R&amp;D" },
    }) |pair| {
        const prefix = "| Area | File | Function | Notes | Link |\n|---|---|---|---|---|\n| render | transcript_blocks.zig | renderTableForTranscript | draws the boxed grid when every word fits | ";
        const part1 = try std.mem.concat(alloc, u8, &.{ prefix, pair[0] });
        defer alloc.free(part1);
        const part2 = try std.mem.concat(alloc, u8, &.{ pair[1][pair[0].len..], " |\n\nDone.\n" });
        defer alloc.free(part2);

        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        try commitCollect(alloc, &processor, part1, &committed);
        try std.testing.expectEqual(@as(usize, 0), committed.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, .{ .kind = .table, .lines = 3 }), processor.heldBlockProgress());
        var tail: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &tail);
        _ = try processor.renderProvisionalWithPolicy(alloc, &tail, .live);
        try std.testing.expectEqual(@as(usize, 0), tail.items.len);

        try commitCollect(alloc, &processor, part2, &committed);
        try commitCollect(alloc, &processor, null, &committed);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, null), processor.heldBlockProgress());
        try std.testing.expectEqual(@as(usize, 1), countTag(committed.items, .table));
    }
    // Table as the very last thing in the reply (no trailing newline or prose): EOF commits once.
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        try commitCollect(alloc, &processor, "| k | v |\n|---|---|\n| a | 1 |", &committed);
        try std.testing.expectEqual(@as(usize, 0), committed.items.len);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, .{ .kind = .table, .lines = 3 }), processor.heldBlockProgress());
        try commitCollect(alloc, &processor, null, &committed);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, null), processor.heldBlockProgress());
        try std.testing.expectEqual(@as(usize, 1), countTag(committed.items, .table));
    }
    // Unconfirmed single pipe line never reports held table progress until a delimiter row confirms it.
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        try commitCollect(alloc, &processor, "Use `a | b` for OR.\n", &committed);
        try std.testing.expectEqual(@as(?types.HeldBlockProgress, null), processor.heldBlockProgress());
        var tail: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &tail);
        _ = try processor.renderProvisionalWithPolicy(alloc, &tail, .live);
        const shown = try displayOf(alloc, tail.items);
        defer alloc.free(shown);
        try std.testing.expect(std.mem.find(u8, shown, "for OR.") != null);
    }
}

test "indented code block heldBlockRaw handles short non-indented partial prose and random chunking without crashing" {
    const alloc = std.testing.allocator;

    // 0. Direct defense-in-depth bounds checks on bp.deindentCodeLine.
    try std.testing.expectEqualStrings("", bp.deindentCodeLine(""));
    try std.testing.expectEqualStrings("a", bp.deindentCodeLine("a"));
    try std.testing.expectEqualStrings("ab", bp.deindentCodeLine("ab"));
    try std.testing.expectEqualStrings("abc", bp.deindentCodeLine("abc"));
    try std.testing.expectEqualStrings("x", bp.deindentCodeLine("  x"));
    try std.testing.expectEqualStrings("", bp.deindentCodeLine("   "));
    try std.testing.expectEqualStrings("", bp.deindentCodeLine("\t"));
    try std.testing.expectEqualStrings("code", bp.deindentCodeLine("\tcode"));
    try std.testing.expectEqualStrings("x", bp.deindentCodeLine("    x"));
    try std.testing.expectEqualStrings("  x", bp.deindentCodeLine("      x"));

    // 1. Exact failing-first cases after an open indented code block (no trailing newline).
    for ([_][]const u8{ "a", "ab", "abc", "\t", "  x", "   ", "    y", "\tcode", "abcd", "x\x1b]52;c;cHdu\x07" }) |tail_chunk| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);

        try commitCollect(alloc, &processor, "Intro.\n\n    const x = 1;\n", &committed);
        try commitCollect(alloc, &processor, tail_chunk, &committed);

        if (try processor.heldBlockRaw(alloc)) |*raw| {
            var owned = raw.*;
            defer owned.deinit(alloc);
            try std.testing.expectEqual(types.HeldBlockProgress.Kind.code, owned.kind);
            try std.testing.expectEqualStrings("const x = 1;\n", owned.committed);
            if (bp.hasIndentedCodePrefix(tail_chunk)) {
                try std.testing.expectEqualStrings(bp.deindentCodeLine(tail_chunk), owned.open_line);
            } else {
                // Non-indented partial prose is not part of the indented code block.
                try std.testing.expectEqualStrings("", owned.open_line);
            }
        }

        // Complete the line and finish the document; final output must match single-push.
        try commitCollect(alloc, &processor, "\nAfter.\n", &committed);
        try commitCollect(alloc, &processor, null, &committed);

        const full = try std.mem.concat(alloc, u8, &.{ "Intro.\n\n    const x = 1;\n", tail_chunk, "\nAfter.\n" });
        defer alloc.free(full);
        var ref_proc = MarkdownProcessor{};
        defer ref_proc.deinit(alloc);
        var ref_committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &ref_committed);
        try commitCollect(alloc, &ref_proc, full, &ref_committed);
        try commitCollect(alloc, &ref_proc, null, &ref_committed);

        const got_display = try displayOf(alloc, committed.items);
        defer alloc.free(got_display);
        const ref_display = try displayOf(alloc, ref_committed.items);
        defer alloc.free(ref_display);
        try std.testing.expectEqualStrings(ref_display, got_display);
    }

    // 2. Seeded random-chunk property test over markdown mixing indented code,
    //    short 1-3 char prose closers, tabs, fences, and tables.
    const docs = [_][]const u8{
        "Lead\n\n    a = 1\n    b = 2\nx\n\n\trow1\n\trow2\nab\n\n    z = 3\n  p\n\n    end = 4\nabc\n",
        "Start\n\n    line1\n\n    line2\n  \n   \nq\n\n```sh\necho hi\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |\nxy\n",
        "P\n\n\tfirst\n   \n  x\n\n    second\n\x1b]52;c;cHdu\x07\nDone.\n",
    };
    var prng = std.Random.DefaultPrng.init(0x5e334c0de);
    const rand = prng.random();
    for (docs) |doc| {
        var ref_proc = MarkdownProcessor{};
        defer ref_proc.deinit(alloc);
        var ref_committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &ref_committed);
        try commitCollect(alloc, &ref_proc, doc, &ref_committed);
        try commitCollect(alloc, &ref_proc, null, &ref_committed);
        const ref_display = try displayOf(alloc, ref_committed.items);
        defer alloc.free(ref_display);

        for (0..32) |_| {
            var processor = MarkdownProcessor{};
            defer processor.deinit(alloc);
            var committed: std.ArrayList(Event) = .empty;
            defer deinitEvents(alloc, &committed);

            var pos: usize = 0;
            while (pos < doc.len) {
                const step = @min(doc.len - pos, rand.intRangeAtMost(usize, 1, 7));
                try commitCollect(alloc, &processor, doc[pos .. pos + step], &committed);
                _ = processor.heldBlockProgress();
                if (try processor.heldBlockRaw(alloc)) |*raw| {
                    var owned = raw.*;
                    defer owned.deinit(alloc);
                    try std.testing.expect(std.mem.findScalar(u8, owned.open_line, 0x1b) == null);
                    try std.testing.expect(std.mem.findScalar(u8, owned.committed, 0x1b) == null);
                }
                var tail: std.ArrayList(Event) = .empty;
                defer deinitEvents(alloc, &tail);
                _ = try processor.renderProvisionalWithPolicy(alloc, &tail, .live);
                pos += step;
            }
            try commitCollect(alloc, &processor, null, &committed);
            const got_display = try displayOf(alloc, committed.items);
            defer alloc.free(got_display);
            try std.testing.expectEqualStrings(ref_display, got_display);
        }
    }
}

test "tiny terminal scrollback: pending top-level line flushes as soon as open line rules out setext and definition" {
    const alloc = std.testing.allocator;

    // 1. Completed line followed by an open prose line must flush immediately without waiting for `\n`.
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        try commitCollect(
            alloc,
            &processor,
            "STREAM-LINE-A first\nSTREAM-LINE-B second\nSTREAM-PARTIAL-MID long open tail",
            &committed,
        );
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(alloc);
        for (committed.items) |ev| switch (ev) {
            .text => |t| try joined.appendSlice(alloc, t),
            else => {},
        };
        try std.testing.expect(std.mem.find(u8, joined.items, "STREAM-LINE-A first\n") != null);
        try std.testing.expect(std.mem.find(u8, joined.items, "STREAM-LINE-B second\n") != null);
    }

    // 2. A valid setext prefix (`---` or `===`) keeps the pending line held until `\n` turns it into a heading.
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        try commitCollect(alloc, &processor, "Heading Title\n---", &committed);
        try std.testing.expectEqual(@as(usize, 0), committed.items.len);
        try commitCollect(alloc, &processor, "\n", &committed);
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(alloc);
        for (committed.items) |ev| switch (ev) {
            .text => |t| try joined.appendSlice(alloc, t),
            else => {},
        };
        try std.testing.expect(std.mem.find(u8, joined.items, "Heading Title") != null);
        try std.testing.expect(std.mem.find(u8, joined.items, "---") == null);
    }

    // 3. A definition list marker (`: `) keeps pending term held until `\n` renders it as a definition.
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        try commitCollect(alloc, &processor, "Term\n: def", &committed);
        try std.testing.expectEqual(@as(usize, 0), committed.items.len);
        try commitCollect(alloc, &processor, "\n", &committed);
        try std.testing.expect(committed.items.len > 0);
    }

    // 4. A dash followed by non-dash text (`- item`) rules out setext on `'i'` and flushes the pending line immediately.
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &committed);
        try commitCollect(alloc, &processor, "Para line\n- item", &committed);
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(alloc);
        for (committed.items) |ev| switch (ev) {
            .text => |t| try joined.appendSlice(alloc, t),
            else => {},
        };
        try std.testing.expect(std.mem.find(u8, joined.items, "Para line\n") != null);
    }
}

test "tiny terminal scrollback: long whitespace and underline open lines after prose stay O(N)" {
    const alloc = std.testing.allocator;
    // Check 4 KiB first so a quadratic regression fails fast, then verify 256 KiB
    // in both 1-byte and single-chunk delivery.
    for ([_]usize{ 4 * 1024, 256 * 1024 }) |size| {
        for ([_]u8{ ' ', '-' }) |fill| {
            const payload_line = try alloc.alloc(u8, size);
            defer alloc.free(payload_line);
            @memset(payload_line, fill);

            // Large chunk.
            {
                var processor = MarkdownProcessor{};
                defer processor.deinit(alloc);
                var committed: std.ArrayList(Event) = .empty;
                defer deinitEvents(alloc, &committed);
                try commitCollect(alloc, &processor, "Pending prose\n", &committed);
                const before = bp.test_lookahead_byte_steps;
                try commitCollect(alloc, &processor, payload_line, &committed);
                const steps = bp.test_lookahead_byte_steps - before;
                try std.testing.expect(steps <= size * 2);
                try std.testing.expectEqual(@as(usize, 0), committed.items.len);
                try commitCollect(alloc, &processor, "x", &committed);
                try std.testing.expect(committed.items.len > 0);
            }

            // 1-byte chunks (first 4 KiB).
            if (size == 4 * 1024) {
                var processor = MarkdownProcessor{};
                defer processor.deinit(alloc);
                var committed: std.ArrayList(Event) = .empty;
                defer deinitEvents(alloc, &committed);
                try commitCollect(alloc, &processor, "Pending prose\n", &committed);
                const before = bp.test_lookahead_byte_steps;
                for (payload_line) |b| {
                    try commitCollect(alloc, &processor, &.{b}, &committed);
                }
                const steps = bp.test_lookahead_byte_steps - before;
                try std.testing.expect(steps <= size * 2);
            }
        }
    }
}

test "tiny terminal scrollback: PendingLineLookahead matches full-scan oracle on random prefixes" {
    const oracle = struct {
        fn couldWait(prefix: []const u8) bool {
            if (prefix.len == 0) return true;
            if (prefix[0] == ':') return true;
            var level: ?usize = null;
            for (prefix) |byte| {
                if (byte == ' ' or byte == '\t' or byte == '\r') continue;
                const next_level: usize = switch (byte) {
                    '=' => 1,
                    '-' => 2,
                    else => return false,
                };
                if (level) |existing| {
                    if (existing != next_level) return false;
                } else {
                    level = next_level;
                }
            }
            return true;
        }
    }.couldWait;

    const alphabet = " \t\r=-:a#|`*>\x00\xff";
    var prng = std.Random.DefaultPrng.init(0x7306_0324_a5b6);
    const rand = prng.random();
    var buf: [64]u8 = undefined;

    for (0..1000) |_| {
        const len = rand.uintLessThan(usize, buf.len + 1);
        for (0..len) |i| buf[i] = alphabet[rand.uintLessThan(usize, alphabet.len)];
        var state: bp.PendingLineLookahead = .empty;
        try std.testing.expectEqual(oracle(&.{}), state.couldWait());
        for (0..len) |i| {
            state = state.advance(buf[i]);
            try std.testing.expectEqual(oracle(buf[0 .. i + 1]), state.couldWait());
        }
    }
}
