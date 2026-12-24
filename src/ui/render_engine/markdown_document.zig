//! Renders one complete Markdown text the way the transcript renders an
//! assistant reply: the same inline styles, lists, tables, code panels, and
//! rules, wrapped to a width. Surfaces outside the transcript, such as the
//! question prompt, use it so Markdown looks the same wherever it shows.

const std = @import("std");
const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
const display_width = @import("../../core/shared/display_width.zig");
const link_rows = @import("../../core/shared/link_rows.zig");
const assistant_pacer = @import("../assistant/pacer.zig");
const assistant_wrap = @import("assistant_wrap.zig");
const transcript_blocks = @import("transcript_blocks.zig");
const build_checkpoint = @import("build_checkpoint.zig");

const Allocator = std.mem.Allocator;
const TranscriptEntry = transcript_blocks.TranscriptEntry;

/// Collects what the Markdown processor emits as the entries the transcript
/// would hold for the same reply.
const Collector = struct {
    alloc: Allocator,
    entries: std.ArrayList(TranscriptEntry) = .empty,

    fn deinit(self: *Collector) void {
        for (self.entries.items) |*entry| entry.deinit(self.alloc);
        self.entries.deinit(self.alloc);
    }

    fn nextId(self: *const Collector) u32 {
        return @intCast(self.entries.items.len + 1);
    }

    /// Moves the text rendered so far into the reply's current text entry,
    /// or starts one after a table, code block, or rule.
    fn flushText(self: *Collector, out: *std.ArrayList(u8)) !void {
        if (out.items.len == 0) return;
        if (self.entries.items.len > 0) {
            switch (self.entries.items[self.entries.items.len - 1]) {
                .assistant_turn => |*turn| {
                    try turn.segments.text.appendSlice(self.alloc, out.items);
                    out.clearRetainingCapacity();
                    return;
                },
                else => {},
            }
        }
        try self.entries.ensureUnusedCapacity(self.alloc, 1);
        var segments: transcript_blocks.AssistantTurnSegments = .{};
        errdefer segments.deinit(self.alloc);
        try segments.text.appendSlice(self.alloc, out.items);
        self.entries.appendAssumeCapacity(.{ .assistant_turn = .{ .id = self.nextId(), .segments = segments } });
        out.clearRetainingCapacity();
    }

    // Each deliver function owns its payload only when it returns without an
    // error, which is the processor's contract.
    fn deliverTable(
        raw: *anyopaque,
        table: assistant_presentation.TablePayload,
        out: *std.ArrayList(u8),
    ) anyerror!void {
        const self: *Collector = @ptrCast(@alignCast(raw));
        try self.flushText(out);
        try self.entries.append(self.alloc, .{ .assistant_table = .{ .id = self.nextId(), .table = table } });
    }

    fn deliverCodeBlock(
        raw: *anyopaque,
        block: assistant_presentation.CodeBlockPayload,
        out: *std.ArrayList(u8),
    ) anyerror!void {
        const self: *Collector = @ptrCast(@alignCast(raw));
        try self.flushText(out);
        try self.entries.append(self.alloc, .{ .assistant_code_block = .{ .id = self.nextId(), .block = block } });
    }

    fn deliverThematicRule(raw: *anyopaque, out: *std.ArrayList(u8)) anyerror!void {
        const self: *Collector = @ptrCast(@alignCast(raw));
        try self.flushText(out);
        try self.entries.append(self.alloc, .{ .assistant_thematic_rule = .{ .id = self.nextId() } });
    }
};

/// Renders `markdown` as rows no wider than `cols`, joined by line breaks,
/// with no blank row before the first or after the last. Text rows start
/// after the transcript's gutter (`gutterWidth`), and each row closes the
/// styles and links it opens, so a caller can show any subset of the rows.
/// The caller owns the returned slice.
pub fn renderRows(
    alloc: Allocator,
    markdown: []const u8,
    cols: u16,
    styles: transcript_blocks.Styles,
) ![]u8 {
    return renderRowsInterruptible(alloc, markdown, cols, styles, null) catch |err| switch (err) {
        // With no checkpoint it polls for no input.
        error.InputPending => unreachable,
        else => |other| other,
    };
}

/// How much Markdown `renderRowsInterruptible` hands the parser between two
/// counts of its work, in bytes: one checkpoint quota.
const markdown_piece_bytes: usize = build_checkpoint.work_quota;

/// `renderRows` that counts its work for `checkpoint`: each piece of the
/// Markdown as it parses it, then each entry's render, so a pending key stops
/// a long document (R2.1).
pub fn renderRowsInterruptible(
    alloc: Allocator,
    markdown: []const u8,
    cols: u16,
    styles: transcript_blocks.Styles,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    var collector = Collector{ .alloc = alloc };
    defer collector.deinit();

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    var table_completion = assistant_presentation.TableCompletion{
        .ctx = &collector,
        .deliver = Collector.deliverTable,
    };
    var code_completion = assistant_presentation.CodeBlockCompletion{
        .ctx = &collector,
        .deliver = Collector.deliverCodeBlock,
    };
    var thematic_rule_completion = assistant_presentation.ThematicRuleCompletion{
        .ctx = &collector,
        .deliver = Collector.deliverThematicRule,
    };
    const completions = assistant_presentation.MarkdownCompletions{
        .table = &table_completion,
        .code = &code_completion,
        .thematic_rule = &thematic_rule_completion,
    };
    // The parser holds a line until its end, so the pieces parse as the whole.
    // It then parses that line whole between two polls: it lives in `core/`,
    // where no render checkpoint reaches (R1.1), and a question's line is at
    // most one model reply long.
    var start: usize = 0;
    while (start < markdown.len) {
        const end = @min(markdown.len, start + markdown_piece_bytes);
        try build_checkpoint.consume(checkpoint, end - start);
        try processor.pushWithCompletions(alloc, markdown[start..end], &out, completions);
        start = end;
    }
    try processor.flushWithCompletions(alloc, &out, completions);
    try collector.flushText(&out);

    const rendered = try transcript_blocks.renderEntriesToBytesInterruptible(alloc, collector.entries.items, cols, styles, checkpoint);
    defer alloc.free(rendered);
    return alloc.dupe(u8, trimBlankEdgeRows(rendered));
}

/// How far text rows are indented in `renderRows` output of this width.
pub fn gutterWidth(cols: u16) u16 {
    return assistant_wrap.gutterWidth(cols);
}

/// `rendered` without the blank rows at its start and end.
fn trimBlankEdgeRows(rendered: []const u8) []const u8 {
    var start: usize = 0;
    while (start < rendered.len) {
        const line_end = std.mem.findScalarPos(u8, rendered, start, '\n') orelse rendered.len;
        if (!isBlankRow(rendered[start..line_end])) break;
        start = @min(line_end + 1, rendered.len);
    }
    var end = rendered.len;
    while (end > start) {
        const line_start = if (std.mem.findScalarLast(u8, rendered[start..end], '\n')) |newline| start + newline + 1 else start;
        if (!isBlankRow(rendered[line_start..end])) break;
        end = if (line_start > start) line_start - 1 else start;
    }
    return rendered[start..end];
}

/// True when `row` draws nothing: only spaces and escape sequences.
pub fn isBlankRow(row: []const u8) bool {
    var index: usize = 0;
    while (index < row.len) {
        if (row[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(row, index);
        } else if (row[index] == ' ') {
            index += 1;
        } else return false;
    }
    return true;
}

fn expectRowsFit(rows: []const u8, cols: u16) !usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, rows, '\n');
    while (lines.next()) |line| : (count += 1) {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
    }
    return count;
}

/// `rows` as they draw: each cell after the styles and the link it draws in,
/// which are written again only where they change. Rows whose escapes differ
/// but draw the same cells the same way, such as with a style that opens and
/// closes before any cell, give the same text. The caller owns it.
fn drawnRows(alloc: Allocator, rows: []const u8) ![]u8 {
    const max_opens_bytes = assistant_pacer.SgrState.max_opens_bytes;
    var drawn: std.ArrayList(u8) = .empty;
    errdefer drawn.deinit(alloc);
    var lines = std.mem.splitScalar(u8, rows, '\n');
    var first_row = true;
    while (lines.next()) |row| {
        if (!first_row) try drawn.append(alloc, '\n');
        first_row = false;
        var style: assistant_pacer.SgrState = .{};
        var link: ?[]const u8 = null;
        var drawn_opens: [max_opens_bytes]u8 = undefined;
        var drawn_opens_len: usize = 0;
        var drawn_link: ?[]const u8 = null;
        var index: usize = 0;
        while (index < row.len) {
            if (row[index] == 0x1b) {
                const end = @max(display_width.ansiSequenceEnd(row, index), index + 1);
                const sequence = row[index..end];
                if (sequence.len > 2 and sequence[1] == '[' and sequence[sequence.len - 1] == 'm') style.apply(sequence);
                link_rows.updateLink(sequence, &link);
                index = end;
                continue;
            }
            var opens: [max_opens_bytes]u8 = undefined;
            const opens_len = style.writeOpens(&opens);
            const link_changed = if (link) |open| drawn_link == null or !std.mem.eql(u8, open, drawn_link.?) else drawn_link != null;
            if (link_changed or !std.mem.eql(u8, opens[0..opens_len], drawn_opens[0..drawn_opens_len])) {
                try drawn.appendSlice(alloc, "\x1b[0m");
                try drawn.appendSlice(alloc, opens[0..opens_len]);
                if (link) |open| try drawn.appendSlice(alloc, open) else try drawn.appendSlice(alloc, link_rows.link_close);
                @memcpy(drawn_opens[0..opens_len], opens[0..opens_len]);
                drawn_opens_len = opens_len;
                drawn_link = link;
            }
            const unit_len = @max(display_width.displayUnitAt(row, index).byte_len, 1);
            try drawn.appendSlice(alloc, row[index .. index + unit_len]);
            index += unit_len;
        }
    }
    return drawn.toOwnedSlice(alloc);
}

/// Fails unless `rows` draw what `want` draws (`drawnRows`).
fn expectSameDrawnRows(alloc: Allocator, want: []const u8, rows: []const u8) !void {
    const want_drawn = try drawnRows(alloc, want);
    defer alloc.free(want_drawn);
    const rows_drawn = try drawnRows(alloc, rows);
    defer alloc.free(rows_drawn);
    try std.testing.expectEqualStrings(want_drawn, rows_drawn);
}

test "drawn rows drop the escapes that change no cell and keep each cell's style and link" {
    const alloc = std.testing.allocator;
    const plain = try drawnRows(alloc, "abc\nx");
    defer alloc.free(plain);
    const empty = try drawnRows(alloc, "\x1b[2m\x1b[22mabc\n\x1b]8;;https://a.example\x1b\\\x1b]8;;\x1b\\x\x1b[0m");
    defer alloc.free(empty);
    try std.testing.expectEqualStrings(plain, empty);
    for ([_][]const u8{
        "\x1b[2mabc\x1b[22m\nx",
        "abc\n\x1b]8;;https://a.example\x1b\\x\x1b]8;;\x1b\\",
        "ab\x1b[1mc\x1b[22m\nx",
    }) |rows| {
        const drawn = try drawnRows(alloc, rows);
        defer alloc.free(drawn);
        try std.testing.expect(!std.mem.eql(u8, plain, drawn));
    }
}

test "markdown document renders blocks as the transcript does and fits every width" {
    const alloc = std.testing.allocator;
    const source =
        "The migration can run in **two** ways:\n" ++
        "\n" ++
        "- `online`: no downtime, about two hours of slow writes for every tenant\n" ++
        "- `offline`: ten minutes of downtime\n" ++
        "\n" ++
        "```sh\n" ++
        "fx migrate --mode online\n" ++
        "```\n" ++
        "\n" ++
        "| Mode | Downtime |\n" ++
        "|---|---|\n" ++
        "| online | none |\n" ++
        "\n" ++
        "---\n" ++
        "\n" ++
        "Which one do you want?";

    for ([_]u16{ 1, 2, 3, 8, 24, 60, 120 }) |cols| {
        const rows = try renderRows(alloc, source, cols, .{});
        defer alloc.free(rows);
        _ = try expectRowsFit(rows, cols);
        try std.testing.expect(rows.len > 0);
        try std.testing.expect(rows[0] != '\n' and rows[rows.len - 1] != '\n');
    }

    const rows = try renderRows(alloc, source, 60, .{});
    defer alloc.free(rows);
    try std.testing.expect(std.mem.startsWith(u8, rows, "  The migration can run in \x1b[1mtwo\x1b[22m ways:\n\n"));
    inline for (.{ "• ", "online", "every tenant", "fx", "migrate", "Downtime", "┌", "──────" }) |shown| {
        try std.testing.expect(std.mem.find(u8, rows, shown) != null);
    }
    // No Markdown syntax is left as text.
    inline for (.{ "**", "`", "|---|", "\n- ", "\n---" }) |syntax| {
        try std.testing.expect(std.mem.find(u8, rows, syntax) == null);
    }
    try std.testing.expect(std.mem.endsWith(u8, rows, "  Which one do you want?"));
}

test "markdown document shows control bytes as text and trims blank edge rows" {
    const alloc = std.testing.allocator;
    const rows = try renderRows(alloc, "\n\nClear \x1b[2J the screen?\n\n", 60, .{});
    defer alloc.free(rows);
    try std.testing.expectEqualStrings("  Clear \\x1b[2J the screen?", rows);

    const empty = try renderRows(alloc, " \n", 60, .{});
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

// A Markdown text's rows come from the reply wrap, so a zero-width
// character that a break leaves alone, as between two spaces or after the
// last break, makes no row of its own there either.
test "markdown document rows hold no zero-width characters that a break left alone" {
    const alloc = std.testing.allocator;
    const rows = try renderRows(alloc, "abc \u{200b} de \u{0301}", 3, .{});
    defer alloc.free(rows);
    try std.testing.expectEqualStrings("  a\n  b\n  c\n  d\n  e", rows);
}

test "markdown footnote rows hold no zero-width characters after a label that does not fit" {
    const alloc = std.testing.allocator;
    const rows = try renderRows(alloc, "See[^1]\n\n[^1]: \u{200b}  abc", 4, .{});
    defer alloc.free(rows);
    try std.testing.expect(std.mem.endsWith(u8, rows, "\n\n  ab\n  c"));
    try std.testing.expect(std.mem.find(u8, rows, "\u{200b}") == null);
}

test "markdown rows hold no mark that starts a paragraph or a quote's text" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16, want: []const u8 };
    for ([_]Case{
        .{ .text = "  \u{301}def", .cols = 4, .want = "  de\n  f" },
        .{ .text = "\u{301}def", .cols = 20, .want = "  def" },
    }) |case| {
        const rows = try renderRows(alloc, case.text, case.cols, .{});
        defer alloc.free(rows);
        try std.testing.expectEqualStrings(case.want, rows);
    }
    const quote = try renderRows(alloc, "> \u{301}status", 20, .{});
    defer alloc.free(quote);
    try std.testing.expect(std.mem.find(u8, quote, "status") != null);
    try std.testing.expect(std.mem.find(u8, quote, "\u{301}") == null);
}

test "markdown quote and list rows hold no zero-width characters that start their text" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, without_marks: []const u8, dropped: []const u8 };
    for ([_]Case{
        .{ .text = "> \u{200b}  status", .without_marks = ">   status", .dropped = "> status" },
        .{ .text = "- \u{301}  status", .without_marks = "-   status", .dropped = "- status" },
    }) |case| for (5..13) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), cols });
        const rows = try renderRows(alloc, case.text, cols, .{});
        defer alloc.free(rows);
        // At 5 and 6 columns the first character after the marks does not
        // fit beside them, so they go with the break with the spaces after
        // them, and the text starts right after the marker.
        if (cols <= 6) {
            const want = try renderRows(alloc, case.dropped, cols, .{});
            defer alloc.free(want);
            try std.testing.expectEqualStrings(want, rows);
        }
        // At no width do the marks take a row that the text has not without
        // them.
        const without = try renderRows(alloc, case.without_marks, cols, .{});
        defer alloc.free(without);
        try std.testing.expect(std.mem.count(u8, rows, "\n") <= std.mem.count(u8, without, "\n"));
    };
}

test "markdown rows after a quote rail or a list marker that wraps hold no row of only blanks and marks" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, without: []const u8 };
    for ([_]Case{
        .{ .text = "> > \t \u{301}abc", .without = "> > abc" },
        .{ .text = "> > \t\t \u{301}\u{302}abc", .without = "> > abc" },
        .{ .text = "> > \t\u{200b} \u{301}abc", .without = "> > abc" },
        .{ .text = "> \t \u{301}abc", .without = "> abc" },
        .{ .text = "- \t \u{301}abc", .without = "- abc" },
        // A list in a quote: the marker is the rail and the bullet, so the
        // blanks and the mark after the bullet keep no row of their own.
        .{ .text = "> - \t \u{301}abc", .without = "> - abc" },
        .{ .text = "> > - \t \u{301}abc", .without = "> > - abc" },
        .{ .text = "> 1. \t \u{301}abc", .without = "> 1. abc" },
    }) |case| for (3..7) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), cols });
        const rows = try renderRows(alloc, case.text, cols, .{});
        defer alloc.free(rows);
        const want = try renderRows(alloc, case.without, cols, .{});
        defer alloc.free(want);
        try expectSameDrawnRows(alloc, want, rows);
    };
    // A line of only a mark: at 3 and 5 columns the rail's last space ends
    // its row, and the mark goes with that break, so no row draws it.
    for ([_]u16{ 3, 5 }) |cols| {
        const rows = try renderRows(alloc, "> > \u{301}", cols, .{});
        defer alloc.free(rows);
        errdefer std.debug.print("{d} columns: rows {f}\n", .{ cols, std.zig.fmtString(rows) });
        try std.testing.expect(std.mem.find(u8, rows, "\u{301}") == null);
    }
}

test "markdown rows after a marker that wraps draw no mark that only a tab comes before" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, without: []const u8 };
    for ([_]Case{
        .{ .text = "> > \t{mark}abc", .without = "> > abc" },
        .{ .text = "> \t{mark}abc", .without = "> abc" },
        .{ .text = "- \t{mark}abc", .without = "- abc" },
        .{ .text = "- x\n  - \t{mark}abc", .without = "- x\n  - abc" },
        .{ .text = "1. \t{mark}abc", .without = "1. abc" },
        .{ .text = "1234. \t{mark}abc", .without = "1234. abc" },
        .{ .text = "- [ ] \t{mark}abc", .without = "- [ ] abc" },
        .{ .text = "- [x] \t{mark}abc", .without = "- [x] abc" },
        // A footnote's continuation line comes right after the definition;
        // after a blank line, an indented line is a code block.
        .{ .text = "a[^1]\n\n[^1]: x\n  \t{mark}abc", .without = "a[^1]\n\n[^1]: x\n  abc" },
        // A space after the tab.
        .{ .text = "> > \t {mark}abc", .without = "> > abc" },
        // A list in a quote.
        .{ .text = "> - \t{mark}abc", .without = "> - abc" },
        .{ .text = "> > - \t {mark}abc", .without = "> > - abc" },
    }) |case| for ([_][]const u8{ "\u{301}", "\u{200b}" }) |mark| {
        const text = try std.mem.replaceOwned(u8, alloc, case.text, "{mark}", mark);
        defer alloc.free(text);
        for (1..9) |cols_usize| {
            const cols: u16 = @intCast(cols_usize);
            errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(text), cols });
            const rows = try renderRows(alloc, text, cols, .{});
            defer alloc.free(rows);
            errdefer std.debug.print("rows {f}\n", .{std.zig.fmtString(rows)});
            try assistant_wrap.expectNoMarkOnRowBlanks(rows, cols);
            const without = try renderRows(alloc, case.without, cols, .{});
            defer alloc.free(without);
            try std.testing.expect(std.mem.count(u8, rows, "\n") <= std.mem.count(u8, without, "\n"));
        }
    };
    // The footnote case reaches the wrap as a continuation line, after the
    // definition's dim indent, and its mark goes at every width.
    for (1..9) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        const rows = try renderRows(alloc, "a[^1]\n\n[^1]: x\n  \t\u{301}abc", cols, .{});
        defer alloc.free(rows);
        errdefer std.debug.print("{d} columns: rows {f}\n", .{ cols, std.zig.fmtString(rows) });
        try std.testing.expect(std.mem.find(u8, rows, "\u{301}") == null);
        if (cols == 8) try std.testing.expect(std.mem.endsWith(u8, rows, "\x1b[2m    \x1b[22mab\n      c"));
    }
}

// A link whose text is only a mark, after a space, does not open again on
// the next row over the plain text there, where no row would close it.
test "markdown rows open no link whose text is only a zero-width character" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "aaa [\u{301}](https://example.com/zw)bbbbbb ccc ddd eee",
        "aaa [\u{200b}](https://example.com/zw)bbbbbb ccc ddd eee",
    }) |text| for (8..21) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(text), cols });
        const rows = try renderRows(alloc, text, cols, .{});
        defer alloc.free(rows);
        try std.testing.expect(std.mem.find(u8, rows, "https://example.com/zw") == null);
        try std.testing.expect(std.mem.find(u8, rows, "bbbbbb") != null);
    };
}

test "markdown quote and list rows drop a tab and the mark after it that start their text" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, without: []const u8 };
    for ([_]Case{
        .{ .text = "> > \t\u{301}abc", .without = "> > abc" },
        .{ .text = "> \t\u{301}abc", .without = "> abc" },
        .{ .text = "- \t\u{301}abc", .without = "- abc" },
        // A list in a quote starts its text after the bullet.
        .{ .text = "> - \t\u{301}abc", .without = "> - abc" },
        .{ .text = "> 1. \t\u{301}abc", .without = "> 1. abc" },
    }) |case| for (4..21) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), cols });
        const rows = try renderRows(alloc, case.text, cols, .{});
        defer alloc.free(rows);
        const want = try renderRows(alloc, case.without, cols, .{});
        defer alloc.free(want);
        try expectSameDrawnRows(alloc, want, rows);
    };
    // A space before the mark is the text's own, so the mark stays on it.
    const kept = try renderRows(alloc, "> > \t \u{301}abc", 20, .{});
    defer alloc.free(kept);
    try std.testing.expect(std.mem.endsWith(u8, kept, "\x1b[22m   \u{301}abc"));
}

test "markdown document rows each close the styles and links they open" {
    const alloc = std.testing.allocator;
    const rows = try renderRows(
        alloc,
        "**A long bold sentence that must wrap onto a second row** and [a link label that also wraps](https://example.com/a)",
        24,
        .{},
    );
    defer alloc.free(rows);
    try std.testing.expect(try expectRowsFit(rows, 24) > 2);

    var lines = std.mem.splitScalar(u8, rows, '\n');
    var links: usize = 0;
    while (lines.next()) |line| {
        const left = rowLeavesOpen(line);
        try std.testing.expect(!left.bold);
        try std.testing.expect(!left.link);
        links += std.mem.count(u8, line, "https://example.com/a");
    }
    // The label wraps, so more than one row opens the link and closes it.
    try std.testing.expect(links > 1);
}

test "bounded code tab and blockquote markdown document bounds and preserves text" {
    const alloc = std.testing.allocator;
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(alloc);
    try doc.appendSlice(alloc, "```\n");
    try doc.appendNTimes(alloc, '\t', 50);
    try doc.appendSlice(alloc, "   ");
    try doc.appendNTimes(alloc, 'a', 200);
    try doc.appendSlice(alloc, "CODE_END\n```\n\n");
    for (0..20) |_| try doc.appendSlice(alloc, "> ");
    try doc.appendSlice(alloc, "Q_HEAD middle Q_TAIL\n\n");
    for (0..16) |_| try doc.appendSlice(alloc, "> ");
    try doc.appendSlice(alloc, "x\n");
    for (0..80) |_| try doc.appendSlice(alloc, "a\n");
    try doc.appendSlice(alloc, "LAZY_END\n");

    for ([_]u16{ 0, 1, 2, 7, 20, 80 }) |cols| {
        const rows = try renderRows(alloc, doc.items, cols, .{});
        defer alloc.free(rows);
        if (cols == 0) {
            try std.testing.expectEqual(@as(usize, 0), rows.len);
            continue;
        }
        try std.testing.expect(rows.len <= 10 * doc.items.len + 16 * 1024);
        _ = try expectRowsFit(rows, cols);
        try std.testing.expectEqual(@as(usize, 50), std.mem.count(u8, rows, "\t"));
        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(alloc);
        var i: usize = 0;
        while (i < rows.len) {
            if (rows[i] == 0x1b) {
                i = @max(display_width.ansiSequenceEnd(rows, i), i + 1);
                continue;
            }
            if (rows[i] != ' ' and rows[i] != '\n' and rows[i] != '\t') {
                try plain.append(alloc, rows[i]);
            }
            i += 1;
        }
        for ([_][]const u8{ "CODE_END", ">>>>Q_HEADmiddleQ_TAIL", "LAZY_END" }) |needle| {
            try std.testing.expect(std.mem.find(u8, plain.items, needle) != null);
        }
    }
}

const max_fuzz_markdown_bytes: usize = 4096;

test "markdown code blocks and blockquotes stay bounded in width and bytes on fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    try std.testing.fuzz({}, fuzzMarkdownCodeBlockquoteBounds, .{
        .corpus = &(fuzz_seed.slicesThen(.{
            "",
            "```\n\tabcdefghijkl\n```\n",
            "```\n\t\t\t   1234567890\n```\n",
            "> quote\nlazy\nlazy\n",
        }, &.{
            &.{fuzz_seed.value(u16, 0)},
            &.{fuzz_seed.value(u16, 1)},
            &.{fuzz_seed.value(u16, 2)},
            &.{fuzz_seed.value(u16, 7)},
            &.{fuzz_seed.value(u16, 80)},
        }) ++ @import("fuzz_corpus").markdown_code_blockquote_bounds.*),
    });
}

test "every saved input of the markdown_code_blockquote_bounds fuzz target starts with a length within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").markdown_code_blockquote_bounds, max_fuzz_markdown_bytes);
}

fn fuzzMarkdownCodeBlockquoteBounds(_: void, smith: *std.testing.Smith) !void {
    var input: [max_fuzz_markdown_bytes]u8 = undefined;
    const len = smith.slice(&input);
    const markdown = input[0..len];
    const cols = smith.valueRangeAtMost(u16, 0, 120);
    // Temporarily skip `|` until the separate markdown-table bounding PR merges, then drop this skip to cover tables too.
    if (std.mem.findScalar(u8, markdown, '|') != null) return;
    // Skip links until the separate OSC 8 link-reopen bounding follow-up lands.
    if (std.mem.find(u8, markdown, "://") != null or std.mem.find(u8, markdown, "mailto:") != null) return;

    const alloc = std.testing.allocator;
    const rows = try renderRows(alloc, markdown, cols, .{});
    defer alloc.free(rows);
    if (cols == 0) {
        try std.testing.expectEqual(@as(usize, 0), rows.len);
        return;
    }
    _ = try expectRowsFit(rows, cols);
    // Covers cols=1 syntax-highlight SGR reopens plus 4x terminal-safe escaping and 120-col thematic rules while catching superlinear blowups.
    try std.testing.expect(rows.len <= 160 * markdown.len + 64 * 1024);
}

/// Whether the row `line` leaves bold or a link open at its end. Links are
/// read by the one OSC 8 parser (R1.8): this read an opener with empty
/// parameters as a close, a close with parameters as an opener, and an OSC 8
/// with no second `;`, which is no link, as an opener.
fn rowLeavesOpen(line: []const u8) struct { bold: bool, link: bool } {
    var bold = false;
    var link: ?[]const u8 = null;
    var index: usize = 0;
    while (index < line.len) {
        if (line[index] != 0x1b) {
            index += 1;
            continue;
        }
        const end = display_width.ansiSequenceEnd(line, index);
        const sequence = line[index..end];
        if (std.mem.eql(u8, sequence, "\x1b[1m")) bold = true;
        if (std.mem.eql(u8, sequence, "\x1b[22m") or std.mem.eql(u8, sequence, "\x1b[0m")) bold = false;
        link_rows.updateLink(sequence, &link);
        index = @max(end, index + 1);
    }
    return .{ .bold = bold, .link = link != null };
}

test "rowLeavesOpen reads OSC 8 as the terminal does" {
    const Case = struct { line: []const u8, link: bool };
    for ([_]Case{
        // An opener with empty parameters, ended by ESC \ or by BEL.
        .{ .line = "\x1b]8;;https://example.com\x1b\\a", .link = true },
        .{ .line = "\x1b]8;;https://example.com\x07a", .link = true },
        // A close with parameters, after an opener with them.
        .{ .line = "\x1b]8;id=1;https://example.com\x1b\\a\x1b]8;id=1;\x1b\\", .link = false },
        // A close ended by BEL.
        .{ .line = "\x1b]8;;https://example.com\x07a\x1b]8;;\x07", .link = false },
        // An OSC 8 with no second `;` is no link.
        .{ .line = "\x1b]8;https://example.com\x1b\\a", .link = false },
    }) |case| {
        errdefer std.debug.print("line {f}\n", .{std.zig.fmtString(case.line)});
        try std.testing.expectEqual(case.link, rowLeavesOpen(case.line).link);
    }
}

test "markdown document frees its entries on allocation failure" {
    const testing_allocator = @import("../../core/shared/testing_allocator.zig");
    const Check = struct {
        fn run(alloc: Allocator) !void {
            const rows = try renderRows(
                alloc,
                "Intro\n\n```zig\nconst x = 1;\n```\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n---\n\nEnd",
                40,
                .{},
            );
            alloc.free(rows);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Check.run, .{});
}

// A key that comes in while the Markdown parses does not wait for all of it
// (R2.1).
test "a key that comes in while the Markdown parses stops the render before it parses the rest" {
    const testing_allocator = @import("../../core/shared/testing_allocator.zig");
    const test_alloc = std.testing.allocator;
    var markdown: std.ArrayList(u8) = .empty;
    defer markdown.deinit(test_alloc);
    var index: usize = 0;
    while (markdown.items.len < 16 * build_checkpoint.work_quota) : (index += 1) {
        try markdown.print(test_alloc, "Line **{d}** of the `document`.\n", .{index});
        if (index % 32 == 31) try markdown.appendSlice(test_alloc, "\n| A | B |\n|---|---|\n| 1 | 2 |\n\n");
    }
    // The key comes in after the first poll.
    const Probe = struct {
        polls: usize = 0,

        fn inputPending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return self.polls > 1;
        }
    };
    var counted: testing_allocator.LiveBytes = .{ .child = test_alloc };
    const alloc = counted.allocator();
    var probe = Probe{};
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.inputPending);
    const stopped: anyerror!void = if (renderRowsInterruptible(alloc, markdown.items, 80, .{}, &checkpoint)) |rows| alloc.free(rows) else |err| err;
    try std.testing.expectError(error.InputPending, stopped);
    try std.testing.expectEqual(@as(usize, 2), probe.polls);
    // It stopped before it held the parse of the whole document.
    try std.testing.expect(counted.peak < markdown.items.len / 2);
}
