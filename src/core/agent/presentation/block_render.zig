const std = @import("std");
const Allocator = std.mem.Allocator;
const display_width = @import("../../shared/display_width.zig");
const text_utils = @import("../../shared/text_utils.zig");
const ansi = @import("ansi.zig");
const shared_theme = @import("../../shared/theme.zig");
const tu = @import("text_util.zig");
const bp = @import("block_parse.zig");
const payload = @import("payload.zig");
const inline_render = @import("inline_render.zig");
const theme_retint = @import("../../shared/theme_retint.zig");
const terminal_engine = @import("../../terminal/engine.zig");
const link_rows = @import("../../shared/link_rows.zig");

pub fn writeHeading(
    alloc: Allocator,
    level: usize,
    content: []const u8,
    out: *std.ArrayList(u8),
    footnotes: ?*const payload.FootnoteSink,
    link_id: *u32,
    mode: inline_render.Mode,
) !void {
    const level_open: []const u8 = switch (level) {
        1 => ansi.bold_open ++ ansi.underline_open,
        2 => ansi.bold_open,
        3 => ansi.underline_open,
        4 => ansi.bold_open ++ ansi.dim_open,
        5 => ansi.dim_open ++ ansi.underline_open,
        6 => ansi.dim_open,
        else => unreachable,
    };
    try out.appendSlice(alloc, level_open);
    // A theme's heading color goes on top of the level's attributes.
    const heading_open = shared_theme.current().heading_open;
    if (heading_open.len != 0) try out.appendSlice(alloc, heading_open);
    try inline_render.writeInlineNoBold(
        alloc,
        content,
        out,
        level_open,
        heading_open,
        footnotes,
        link_id,
        mode,
    );
    if (heading_open.len != 0) try out.appendSlice(alloc, shared_theme.closingFor(heading_open));
    switch (level) {
        1 => {
            try out.appendSlice(alloc, ansi.underline_close);
            try out.appendSlice(alloc, ansi.bold_close);
        },
        2, 4, 6 => try out.appendSlice(alloc, ansi.bold_close),
        3 => try out.appendSlice(alloc, ansi.underline_close),
        5 => {
            try out.appendSlice(alloc, ansi.underline_close);
            try out.appendSlice(alloc, ansi.dim_close);
        },
        else => unreachable,
    }
}

pub fn writeBlockquoteLine(
    alloc: Allocator,
    blockquote: bp.BlockquotePrefix,
    content: []const u8,
    line_has_lf: bool,
    out: *std.ArrayList(u8),
    footnotes: ?*const payload.FootnoteSink,
    link_id: *u32,
    mode: inline_render.Mode,
) !void {
    try out.appendNTimes(alloc, ' ', blockquote.indent);
    for (0..blockquote.depth) |_| try ansi.writeMarked(alloc, out, shared_theme.current().quote_open, ansi.vertical_rule_prefix, .dim);
    try writeQuotedBlockContent(alloc, content, line_has_lf, out, footnotes, link_id, mode);
}

/// Renders headings and list items inside a blockquote with their usual
/// styling; everything else is inline prose.
fn writeQuotedBlockContent(
    alloc: Allocator,
    content: []const u8,
    line_has_lf: bool,
    out: *std.ArrayList(u8),
    footnotes: ?*const payload.FootnoteSink,
    link_id: *u32,
    mode: inline_render.Mode,
) !void {
    if (bp.parseHeader(tu.withoutTerminalHardBreakMarker(content, line_has_lf))) |header| {
        try writeHeading(alloc, header.level, header.content, out, footnotes, link_id, mode);
        return;
    }
    if (try writeListLine(alloc, content, line_has_lf, .as_written, out, footnotes, link_id, mode)) return;
    try inline_render.writeInline(alloc, tu.withoutTerminalHardBreakMarker(content, line_has_lf), out, footnotes, link_id, mode);
}

/// How `writeListLine` draws ordered list numbers.
const OrderedMarkers = enum {
    as_written,
    /// Padded by `orderedMarkerPad`. The caller moves the lines nested in
    /// the item by the same amount.
    right_aligned,
};

/// Renders an unordered, ordered, or task list line without a trailing
/// newline. Returns false when `line` is not a list item.
pub fn writeListLine(
    alloc: Allocator,
    line: []const u8,
    line_has_lf: bool,
    ordered_markers: OrderedMarkers,
    out: *std.ArrayList(u8),
    footnotes: ?*const payload.FootnoteSink,
    link_id: *u32,
    mode: inline_render.Mode,
) !bool {
    if (bp.parseUnorderedList(line)) |parsed| {
        try out.appendSlice(alloc, parsed.indent);
        if (bp.parseTaskListItem(parsed.content)) |task| {
            try writeTaskListMarker(alloc, out, task);
            try inline_render.writeInline(alloc, tu.withoutTerminalHardBreakMarker(task.content, line_has_lf), out, footnotes, link_id, mode);
            return true;
        }
        try ansi.writeMarked(alloc, out, shared_theme.current().list_marker_open, ansi.bullet_marker, .dim);
        try inline_render.writeInline(alloc, tu.withoutTerminalHardBreakMarker(parsed.content, line_has_lf), out, footnotes, link_id, mode);
        return true;
    }
    if (bp.parseOrderedList(line)) |parsed| {
        try out.appendSlice(alloc, parsed.indent);
        if (ordered_markers == .right_aligned) try out.appendNTimes(alloc, ' ', orderedMarkerPad(parsed.marker));
        try ansi.writeMarked(alloc, out, shared_theme.current().list_marker_open, parsed.marker, .dim);
        try out.append(alloc, ' ');
        if (bp.parseTaskListItem(parsed.content)) |task| {
            try writeTaskListMarker(alloc, out, task);
            try inline_render.writeInline(alloc, tu.withoutTerminalHardBreakMarker(task.content, line_has_lf), out, footnotes, link_id, mode);
            return true;
        }
        try inline_render.writeInline(alloc, tu.withoutTerminalHardBreakMarker(parsed.content, line_has_lf), out, footnotes, link_id, mode);
        return true;
    }
    return false;
}

/// Ordered list numbers are right-aligned in this many columns, so the
/// markers of items 1 through 999 end in the same column.
const ordered_number_columns = 3;

/// Returns the spaces that right-align the number of `marker`, such as `1.`
/// or `12)`. A number wider than `ordered_number_columns` gets none.
pub fn orderedMarkerPad(marker: []const u8) usize {
    return ordered_number_columns -| (marker.len - 1);
}

pub fn writeDefinitionLine(
    alloc: Allocator,
    body: []const u8,
    line_has_lf: bool,
    out: *std.ArrayList(u8),
    footnotes: ?*const payload.FootnoteSink,
    link_id: *u32,
    mode: inline_render.Mode,
) !void {
    try ansi.writeDim(alloc, out, "  ");
    try inline_render.writeInline(alloc, tu.withoutTerminalHardBreakMarker(body, line_has_lf), out, footnotes, link_id, mode);
    try out.append(alloc, '\n');
}

fn writeTaskListMarker(alloc: Allocator, out: *std.ArrayList(u8), task: bp.ParsedTaskListItem) !void {
    if (task.completed) {
        try out.appendSlice(alloc, ansi.task_completed_open);
        try out.appendSlice(alloc, ansi.task_completed_marker);
        try out.appendSlice(alloc, ansi.task_completed_close);
        if (task.has_separator) try out.append(alloc, ' ');
        return;
    }

    try out.appendSlice(alloc, ansi.dim_open);
    try out.appendSlice(alloc, ansi.task_pending_marker);
    if (task.has_separator) try out.append(alloc, ' ');
    try out.appendSlice(alloc, ansi.dim_close);
}

/// The rows of a held table that are still open: rows from `first` on render with `mode`.
pub const OpenRows = struct {
    first: ?usize = null,
    mode: inline_render.Mode = .committed,
};

/// Renders the rows of a held table; `open` marks the rows the stream has not finished.
pub fn renderTable(
    alloc: Allocator,
    buf: []const u8,
    out: *std.ArrayList(u8),
    footnotes: ?*const payload.FootnoteSink,
    link_id: *u32,
    open: OpenRows,
) !void {
    var table = try parseTablePayloadWithFootnotes(alloc, buf, footnotes, link_id, open);
    defer table.deinit(alloc);
    try renderTablePayload(alloc, table, out);
}

fn rowMode(open: OpenRows, line_idx: usize) inline_render.Mode {
    if (comptime !inline_render.builds_previews) return .committed;
    const first = open.first orelse return .committed;
    return if (line_idx >= first) open.mode else .committed;
}

fn splitCells(line: []const u8, max_cells: usize, alloc: Allocator, cells: *std.ArrayList([]const u8)) !void {
    if (max_cells == 0) return;
    const rest = bp.trimOuterPipes(line);

    var cell_start: usize = 0;
    var i: usize = 0;
    while (i <= rest.len) : (i += 1) {
        if (i == rest.len or (rest[i] == '|' and !tu.isEscapedPunctuationAt(rest, i))) {
            const cell = std.mem.trim(u8, rest[cell_start..i], " \t");
            try cells.append(alloc, cell);
            if (cells.items.len == max_cells) return;
            cell_start = i + 1;
        }
    }
}

/// Writes one cell's text as the link-row rule draws it (`link_rows`): no
/// lone link close and no link opener after its last character, and a link
/// it opens closed before the padding and the column rule, so neither takes
/// the link. A cell that a caller built itself can hold any of these.
fn writeTableCell(alloc: Allocator, out: *std.ArrayList(u8), cell: []const u8, is_header: bool, budget: *ansi.TableBudget) !void {
    const header_wrap = if (is_header) ansi.bold_open.len + ansi.bold_close.len else 0;
    if (std.mem.find(u8, cell, link_rows.osc8_prefix) == null) {
        try ansi.TableBudget.consume(budget, cell.len +| header_wrap);
        return if (is_header) writeTableHeaderCell(alloc, out, cell) else out.appendSlice(alloc, cell);
    }
    try ansi.TableBudget.consume(budget, cell.len +| link_rows.link_close.len +| header_wrap);
    var held: ?[]const u8 = null;
    if (!is_header) {
        // A body cell is written in place; only the header needs the cell's
        // text whole, to wrap it in bold.
        try link_rows.appendRowText(alloc, out, cell, &held);
        if (held != null) try out.appendSlice(alloc, link_rows.link_close);
        return;
    }
    var shown: std.ArrayList(u8) = .empty;
    defer shown.deinit(alloc);
    try link_rows.appendRowText(alloc, &shown, cell, &held);
    if (held != null) try shown.appendSlice(alloc, link_rows.link_close);
    try writeTableHeaderCell(alloc, out, shown.items);
}

/// Writes a header cell in bold. The cell draws the bold again after each
/// span whose close ends it (`inline_render.writeTableCellInline`).
pub fn writeTableHeaderCell(alloc: Allocator, out: *std.ArrayList(u8), cell: []const u8) !void {
    try out.appendSlice(alloc, ansi.bold_open);
    try out.appendSlice(alloc, cell);
    try out.appendSlice(alloc, ansi.bold_close);
}

fn writeTableSeparator(alloc: Allocator, widths: []const usize, out: *std.ArrayList(u8), budget: *ansi.TableBudget) !void {
    const rule = ansi.mark(shared_theme.current().rule_open, .plain);
    try ansi.TableBudget.consumeRule(budget, widths, 0, ansi.table_horiz.len, ansi.table_junction.len, rule.open.len +| rule.close.len +| 1);
    try out.appendSlice(alloc, rule.open);
    for (widths, 0..) |col_width, col| {
        if (col > 0) try out.appendSlice(alloc, ansi.table_junction);
        var remaining = col_width;
        while (remaining > 0) : (remaining -= 1) try out.appendSlice(alloc, ansi.table_horiz);
    }
    try out.appendSlice(alloc, rule.close);
    try out.append(alloc, '\n');
}

fn parseColumnAlignments(alloc: Allocator, buf: []const u8, alignments: []payload.TableColumnAlign) void {
    @memset(alignments, .left);
    const sep_line = tu.nthLine(buf, 1) orelse return;

    var cells: std.ArrayList([]const u8) = .empty;
    defer cells.deinit(alloc);
    splitCells(sep_line, alignments.len, alloc, &cells) catch return;

    for (cells.items, 0..) |cell, col| {
        if (col >= alignments.len) break;
        const trimmed = std.mem.trim(u8, cell, " \t");
        if (trimmed.len == 0) continue;
        const starts = trimmed[0] == ':';
        const ends = trimmed[trimmed.len - 1] == ':';
        alignments[col] = if (starts and ends) .center else if (ends) .right else .left;
    }
}

pub fn renderTablePayload(alloc: Allocator, table: payload.TablePayload, out: *std.ArrayList(u8)) !void {
    if (table.rows.len == 0 or table.column_count == 0) return;
    if (!ansi.TableBudget.withinCaps(table.rows.len, table.column_count)) return renderTablePlain(alloc, table, out);
    const start_len = out.items.len;
    var budget = ansi.TableBudget.forTable(table.source_bytes, table.rows);
    renderTablePayloadBudgeted(alloc, table, out, &budget) catch |err| switch (err) {
        error.TableBudgetExceeded => {
            out.shrinkRetainingCapacity(start_len);
            try renderTablePlain(alloc, table, out);
        },
        else => |other| return other,
    };
}

fn renderTablePayloadBudgeted(alloc: Allocator, table: payload.TablePayload, out: *std.ArrayList(u8), budget: *ansi.TableBudget) !void {
    const widths = try alloc.alloc(usize, table.column_count);
    defer alloc.free(widths);
    computeTablePayloadWidths(table.rows, widths);

    for (table.rows, 0..) |row, row_idx| {
        const is_header = row_idx == 0;
        try writeTablePayloadRow(alloc, row.cells, widths, table.alignments, is_header, out, budget);
        if (is_header) try writeTableSeparator(alloc, widths, out, budget);
    }
}

fn renderTablePlain(alloc: Allocator, table: payload.TablePayload, out: *std.ArrayList(u8)) !void {
    for (table.rows) |row| {
        if (row.cells.len == 0) {
            try out.append(alloc, '\n');
            continue;
        }
        for (row.cells, 0..) |cell, col| {
            try out.appendSlice(alloc, if (col == 0) "| " else " | ");
            try appendPlainTableCell(alloc, out, cell);
        }
        try out.appendSlice(alloc, " |\n");
    }
}

fn appendPlainTableCell(alloc: Allocator, out: *std.ArrayList(u8), cell: []const u8) !void {
    var i: usize = 0;
    while (i < cell.len) {
        if (cell[i] == 0x1b) {
            i = @max(display_width.ansiSequenceEnd(cell, i), i + 1);
            continue;
        }
        if (cell[i] == payload.table_cell_line_break) {
            try out.appendSlice(alloc, "<br>");
            i += 1;
            continue;
        }
        const start = i;
        while (i < cell.len and cell[i] != 0x1b and cell[i] != payload.table_cell_line_break) : (i += 1) {}
        try out.print(alloc, "{f}", .{text_utils.terminalSafeTextLine(cell[start..i])});
    }
}

fn computeTablePayloadWidths(rows: []const payload.TableRow, widths: []usize) void {
    @memset(widths, 0);
    for (rows) |row| {
        for (row.cells, 0..) |cell, col| {
            if (col >= widths.len) break;
            var lines = std.mem.splitScalar(u8, cell, payload.table_cell_line_break);
            while (lines.next()) |line| widths[col] = @max(widths[col], display_width.visibleWidthIgnoringAnsi(line));
        }
    }
}

/// Writes a row as many lines as its tallest cell has. Each line of a cell
/// stands on its own: the inline renderer closes a style before a line break
/// and opens it again after (`writeTableCellInline`).
fn writeTablePayloadRow(
    alloc: Allocator,
    cells: []const []u8,
    widths: []const usize,
    alignments: []const payload.TableColumnAlign,
    is_header: bool,
    out: *std.ArrayList(u8),
    budget: *ansi.TableBudget,
) !void {
    const lines = try alloc.alloc(std.mem.SplitIterator(u8, .scalar), widths.len);
    defer alloc.free(lines);
    var height: usize = 1;
    for (lines, 0..) |*cell_lines, col| {
        const cell = if (col < cells.len) cells[col] else "";
        cell_lines.* = std.mem.splitScalar(u8, cell, payload.table_cell_line_break);
        height = @max(height, std.mem.count(u8, cell, &.{payload.table_cell_line_break}) + 1);
    }
    for (0..height) |_| {
        for (widths, lines, 0..) |col_width, *cell_lines, col| {
            if (col > 0) {
                const rule = ansi.mark(shared_theme.current().rule_open, .plain);
                try ansi.TableBudget.consume(budget, rule.open.len +| ansi.table_column_sep.len +| rule.close.len);
                try ansi.writeMarked(alloc, out, shared_theme.current().rule_open, ansi.table_column_sep, .plain);
            }
            const line = cell_lines.next() orelse {
                try ansi.TableBudget.writeNTimes(budget, alloc, out, ' ', col_width);
                continue;
            };
            const col_align: payload.TableColumnAlign = if (is_header or col >= alignments.len) .left else alignments[col];
            const pad = col_width -| display_width.visibleWidthIgnoringAnsi(line);
            const left_pad: usize = switch (col_align) {
                .left => 0,
                .right => pad,
                .center => pad / 2,
            };
            try ansi.TableBudget.writeNTimes(budget, alloc, out, ' ', left_pad);
            try writeTableCell(alloc, out, line, is_header, budget);
            try ansi.TableBudget.writeNTimes(budget, alloc, out, ' ', pad - left_pad);
        }
        try ansi.TableBudget.writeSlice(budget, alloc, out, "\n");
    }
}

pub fn parseTablePayload(alloc: Allocator, buf: []const u8, link_id: *u32) !payload.TablePayload {
    return parseTablePayloadWithFootnotes(alloc, buf, null, link_id, .{});
}

pub fn parseTablePayloadWithFootnotes(
    alloc: Allocator,
    buf: []const u8,
    footnotes: ?*const payload.FootnoteSink,
    link_id: *u32,
    open: OpenRows,
) !payload.TablePayload {
    var rows: std.ArrayList(payload.TableRow) = .empty;
    errdefer {
        payload.deinitTableRows(alloc, rows.items);
        rows.deinit(alloc);
    }

    var column_count: usize = 0;
    var line_idx: usize = 0;
    var start: usize = 0;
    while (start < buf.len) {
        const end = std.mem.findScalarPos(u8, buf, start, '\n') orelse buf.len;
        defer {
            line_idx += 1;
            start = end + 1;
        }
        if (line_idx == 1) continue;

        var raw: std.ArrayList([]const u8) = .empty;
        defer raw.deinit(alloc);
        const max_cells = if (line_idx == 0) ansi.max_table_columns else column_count;
        try splitCells(buf[start..end], max_cells, alloc, &raw);
        if (line_idx == 0) column_count = raw.items.len;

        var rendered_cells: std.ArrayList([]u8) = .empty;
        errdefer {
            for (rendered_cells.items) |cell| alloc.free(cell);
            rendered_cells.deinit(alloc);
        }
        try rendered_cells.ensureTotalCapacity(alloc, raw.items.len);
        for (raw.items) |raw_cell| {
            var rendered: std.ArrayList(u8) = .empty;
            errdefer rendered.deinit(alloc);
            try inline_render.writeTableCellInline(alloc, raw_cell, &rendered, line_idx == 0, footnotes, link_id, rowMode(open, line_idx));
            rendered_cells.appendAssumeCapacity(try rendered.toOwnedSlice(alloc));
        }

        const cells = try rendered_cells.toOwnedSlice(alloc);

        var handed_off = false;
        errdefer if (!handed_off) {
            for (cells) |cell| alloc.free(cell);
            alloc.free(cells);
        };
        try rows.append(alloc, .{ .cells = cells });
        handed_off = true;
    }

    const alignments = try alloc.alloc(payload.TableColumnAlign, column_count);
    errdefer alloc.free(alignments);
    parseColumnAlignments(alloc, buf, alignments);
    return .{
        .rows = try rows.toOwnedSlice(alloc),
        .alignments = alignments,
        .column_count = column_count,
        .source_bytes = buf.len,
    };
}

pub fn writeFootnoteDefinitionMarker(alloc: Allocator, out: *std.ArrayList(u8), number: usize) !void {
    var marker: [32]u8 = undefined;
    const bytes = try std.mem.print(&marker, "[{d}] ", .{number});
    try ansi.writeDim(alloc, out, bytes);
}

pub fn writeFootnoteBody(
    alloc: Allocator,
    body: []const u8,
    out: *std.ArrayList(u8),
    sink: *const payload.FootnoteSink,
    number: usize,
    link_id: *u32,
    last_line_mode: inline_render.Mode,
) !void {
    var start: usize = 0;
    var is_first = true;
    while (start <= body.len) {
        const end = std.mem.findScalarPos(u8, body, start, '\n') orelse body.len;
        if (!is_first) {
            try out.append(alloc, '\n');
            var marker: [32]u8 = undefined;
            const marker_bytes = try std.mem.print(&marker, "[{d}] ", .{number});
            @memset(marker[0..marker_bytes.len], ' ');
            try ansi.writeDim(alloc, out, marker[0..marker_bytes.len]);
        }
        const line_mode = if (end == body.len) last_line_mode else .committed;
        try inline_render.writeInline(alloc, body[start..end], out, sink, link_id, line_mode);
        if (end == body.len) break;
        is_first = false;
        start = end + 1;
    }
    try out.append(alloc, '\n');
}

pub fn renderCodeBlockPayload(
    alloc: Allocator,
    block: payload.CodeBlockPayload,
    out: *std.ArrayList(u8),
) !void {
    var start: usize = 0;
    while (start < block.code.len) {
        const end = std.mem.findScalarPos(u8, block.code, start, '\n') orelse block.code.len;
        try ansi.writeMarked(alloc, out, shared_theme.current().rule_open, ansi.vertical_rule_prefix, .dim);
        try out.appendSlice(alloc, block.code[start..end]);
        try out.append(alloc, '\n');
        if (end == block.code.len) break;
        start = end + 1;
    }
}

test "markdown structure takes the theme's heading, list, quote, and rule colors" {
    const alloc = std.testing.allocator;
    var theme = shared_theme.fx_dark;
    theme.heading_open = "\x1b[38;5;1m";
    theme.list_marker_open = "\x1b[38;5;2m";
    theme.quote_open = "\x1b[38;5;3m";
    theme.rule_open = "\x1b[38;5;4m";
    shared_theme.activate(theme);
    defer shared_theme.activate(shared_theme.fx_dark);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var link_id: u32 = 0;
    try writeHeading(alloc, 2, "Plan", &out, null, &link_id, .committed);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[38;5;1mPlan\x1b[39m") != null);

    // Text after a code span or a link inside the heading keeps its color.
    out.clearRetainingCapacity();
    try writeHeading(alloc, 2, "Use `foo` then [docs](https://x.dev) end", &out, null, &link_id, .committed);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[39m\x1b[1m\x1b[38;5;1m then ") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[38;5;1m end") != null);

    out.clearRetainingCapacity();
    try std.testing.expect(try writeListLine(alloc, "- water", false, .as_written, &out, null, &link_id, .committed));
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b[38;5;2m" ++ ansi.bullet_marker ++ "\x1b[39m"));

    out.clearRetainingCapacity();
    try writeBlockquoteLine(alloc, .{ .indent = 0, .depth = 1 }, "note", false, &out, null, &link_id, .committed);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b[38;5;3m" ++ ansi.vertical_rule_prefix ++ "\x1b[39m"));

    out.clearRetainingCapacity();
    try ansi.writeHorizontalRule(alloc, &out);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b[38;5;4m"));
}

test "builtin markdown structure keeps its terminal attributes" {
    const alloc = std.testing.allocator;
    shared_theme.activate(shared_theme.fx_dark);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var link_id: u32 = 0;
    try std.testing.expect(try writeListLine(alloc, "- water", false, .as_written, &out, null, &link_id, .committed));
    try std.testing.expect(std.mem.startsWith(u8, out.items, ansi.dim_open ++ ansi.bullet_marker ++ ansi.dim_close));
}

test "a live switch retints a heading or a link drawn with inline styles as a render in the new theme draws it" {
    // In 256 colors too, the retint pairs no link's `ESC[24m` or emphasis's
    // `ESC[23m` with a missing open, and sixteen inline code spans in a
    // heading do not fill its span stack, so the close of the link's or the
    // heading's new open is written, and no bold or italic leaks past it into
    // the next paragraph.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    const geist_bytes = shared_theme.namedTheme("geist").?.bytes(false);
    const geist = try shared_theme.parse(alloc, geist_bytes, .{ .truecolor = false });
    var boldlink = geist;
    boldlink.name = "boldlink";
    boldlink.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[1;", geist.link_style[2..] });
    var italichead = geist;
    italichead.name = "italichead";
    italichead.heading_open = try std.mem.concat(alloc, u8, &.{ "\x1b[3;", geist.heading_open[2..] });
    var plainhead = geist;
    plainhead.name = "plainhead";
    plainhead.heading_open = "\x1b[38;5;250m";
    // A heading style that sets no bold of its own, so only the level's
    // `ESC[1m` makes the heading bold, and nothing draws it again after a
    // link: a stray `ESC[22m` there shows.
    var boldlink_plainhead = boldlink;
    boldlink_plainhead.name = "boldlink-plainhead";
    boldlink_plainhead.heading_open = plainhead.heading_open;
    var italiclink = geist;
    italiclink.name = "italiclink";
    italiclink.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[3;", geist.link_style[2..] });
    var bglink = geist;
    bglink.name = "bglink";
    bglink.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[48;5;236;", geist.link_style[2..] });
    var boldlink_italichead = boldlink;
    boldlink_italichead.name = "boldlink-italichead";
    boldlink_italichead.heading_open = italichead.heading_open;
    // Emphasis inside a link label must not change
    // the label's escapes with the theme's link style, or a switch leaks styles.
    const styled_labels = "before [**PR** #536](https://example.com) after_bold [*it* rest](https://example.com) after_it";

    const Case = struct { name: []const u8, from: shared_theme.Theme, to: shared_theme.Theme, level: usize, text: []const u8 };
    for ([_]Case{
        .{ .name = "boldlink->italiclink", .from = boldlink, .to = italiclink, .level = 0, .text = styled_labels },
        .{ .name = "italiclink->boldlink", .from = italiclink, .to = boldlink, .level = 0, .text = styled_labels },
        .{ .name = "boldlink->bglink", .from = boldlink, .to = bglink, .level = 0, .text = styled_labels },
        .{ .name = "boldlink->geist", .from = boldlink, .to = geist, .level = 0, .text = styled_labels },
        .{ .name = "geist->boldlink", .from = geist, .to = boldlink, .level = 0, .text = styled_labels },
        .{ .name = "boldlink-italichead->plainhead", .from = boldlink_italichead, .to = plainhead, .level = 2, .text = "Head *em* " ++ styled_labels },
        .{ .name = "outer-emphasis", .from = boldlink, .to = italiclink, .level = 0, .text = "**a [**b** c](https://example.com) d** e *f [*g* h](https://example.com) i* j" },
        .{ .name = "T5a", .from = geist, .to = boldlink, .level = 0, .text = "before [docs](https://example.com) after_link" },
        .{ .name = "T5b", .from = boldlink_plainhead, .to = plainhead, .level = 2, .text = "Title [docs](https://example.com) heading_tail" },
        .{ .name = "T6a", .from = geist, .to = italichead, .level = 2, .text = "Head ~~strike~~ tail" },
        .{ .name = "T6b", .from = plainhead, .to = geist, .level = 3, .text = "Head *em* tail" },
        .{ .name = "T7a", .from = plainhead, .to = geist, .level = 3, .text = "`a` `b` `c` `d` `e` `f` `g` `h` `i` `j` `k` `l` `m` `n` `o` `p` end" },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        const drawn = try renderLineThenDone(alloc, case.from, case.level, case.text);
        var buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
        const retinted = (try theme_retint.rewrite(alloc, drawn, theme_retint.tokens(case.from, case.to, &buf))) orelse drawn;
        const direct = try renderLineThenDone(alloc, case.to, case.level, case.text);
        try expectSameCellsOnRows(alloc, direct, retinted, 2);
    }
}

test "a link with a code span or emphasis in its label closes each span it opens, so a live switch keeps none open after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    const geist = try shared_theme.parse(alloc, shared_theme.namedTheme("geist").?.bytes(false), .{ .truecolor = false });
    var boldlink = geist;
    boldlink.name = "boldlink";
    boldlink.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[1;", geist.link_style[2..] });
    var italiclink = geist;
    italiclink.name = "italiclink";
    italiclink.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[3;", geist.link_style[2..] });
    var bglink = geist;
    bglink.name = "bglink";
    bglink.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[48;5;236;", geist.link_style[2..] });
    const styled_labels = "before [**PR** #536](https://example.com) after_bold [*it* rest](https://example.com) after_it";

    const Case = struct { name: []const u8, from: shared_theme.Theme, to: shared_theme.Theme, text: []const u8 };
    for ([_]Case{
        .{ .name = "code", .from = geist, .to = boldlink, .text = "before [`code` docs](https://example.com) after" },
        .{ .name = "boldlink->italiclink", .from = boldlink, .to = italiclink, .text = styled_labels },
        .{ .name = "italiclink->boldlink", .from = italiclink, .to = boldlink, .text = styled_labels },
        .{ .name = "boldlink->bglink", .from = boldlink, .to = bglink, .text = styled_labels },
        .{ .name = "boldlink->geist", .from = boldlink, .to = geist, .text = styled_labels },
        .{ .name = "outer-emphasis", .from = boldlink, .to = italiclink, .text = "**a [**b** c](https://example.com) d** e *f [*g* h](https://example.com) i* j" },
        .{ .name = "nested-emphasis", .from = boldlink, .to = italiclink, .text = "[*a **b** c*](https://example.com) d [**e *f* g**](https://example.com) h" },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        activateTestTheme(case.from);
        var drawn: std.ArrayList(u8) = .empty;
        var link_id: u32 = 1;
        try inline_render.writeInline(alloc, case.text, &drawn, null, &link_id, .committed);
        if (std.mem.findScalar(u8, case.text, '`') != null) try std.testing.expect(std.mem.find(u8, drawn.items, case.from.inline_code_open) != null);
        var buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
        var retint: theme_retint.Retint = .{};
        var retinted: std.Io.Writer.Allocating = .init(alloc);
        _ = try retint.feed(&retinted.writer, drawn.items, theme_retint.tokens(case.from, case.to, &buf));
        try std.testing.expectEqual(@as(usize, 0), retint.spans.len);
    }
}

test "emphasis inside a link label or a heading leaves the theme's bold, italic, and color on after it closes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    const geist = try shared_theme.parse(alloc, shared_theme.namedTheme("geist").?.bytes(false), .{ .truecolor = false });
    var bolditalic = geist;
    bolditalic.name = "bolditalic";
    bolditalic.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[1;3;", geist.link_style[2..] });
    bolditalic.heading_open = try std.mem.concat(alloc, u8, &.{ "\x1b[3;", geist.heading_open[2..] });

    const Case = struct { level: usize, styled: []const u8, plain: []const u8 };
    for ([_]Case{
        .{ .level = 0, .styled = "[**PR** #536](https://example.com) after", .plain = "[PR #536](https://example.com) after" },
        .{ .level = 0, .styled = "[*it* rest](https://example.com) after", .plain = "[it rest](https://example.com) after" },
        .{ .level = 2, .styled = "Head *em* rest", .plain = "Head em rest" },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.styled});
        const styled = try renderLineThenDone(alloc, bolditalic, case.level, case.styled);
        const plain = try renderLineThenDone(alloc, bolditalic, case.level, case.plain);
        try expectSameCellsOnRows(alloc, plain, styled, 2);
    }
}

test "a link label or heading keeps the theme's bold or italic after a span closes inside another span" {
    // A close inside an open span draws the link style or heading color
    // again, so the theme's bold or italic stays.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    const geist = try shared_theme.parse(alloc, shared_theme.namedTheme("geist").?.bytes(false), .{ .truecolor = false });
    var boldlink = geist;
    boldlink.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[1;", geist.link_style[2..] });
    var italiclink = geist;
    italiclink.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[3;", geist.link_style[2..] });
    var italichead = geist;
    italichead.heading_open = try std.mem.concat(alloc, u8, &.{ "\x1b[3;", geist.heading_open[2..] });

    const Want = struct { word: []const u8, bold: bool, italic: bool, strike: bool };
    const Case = struct { theme: shared_theme.Theme, level: usize, text: []const u8, want: []const Want };
    for ([_]Case{
        .{ .theme = boldlink, .level = 0, .text = "[*aa **bb** cc*](https://example.com) dd", .want = &.{
            .{ .word = "cc", .bold = true, .italic = true, .strike = false },
            .{ .word = "dd", .bold = false, .italic = false, .strike = false },
        } },
        .{ .theme = boldlink, .level = 0, .text = "[~~aa **bb** cc~~](https://example.com) dd", .want = &.{
            .{ .word = "cc", .bold = true, .italic = false, .strike = true },
            .{ .word = "dd", .bold = false, .italic = false, .strike = false },
        } },
        .{ .theme = italiclink, .level = 0, .text = "[**aa *bb* cc**](https://example.com) dd", .want = &.{
            .{ .word = "cc", .bold = true, .italic = true, .strike = false },
            .{ .word = "dd", .bold = false, .italic = false, .strike = false },
        } },
        .{ .theme = italiclink, .level = 0, .text = "[~~aa *bb* cc~~](https://example.com) dd", .want = &.{
            .{ .word = "cc", .bold = false, .italic = true, .strike = true },
        } },
        .{ .theme = geist, .level = 0, .text = "**aa [**bb** cc](https://example.com) dd** ee", .want = &.{
            .{ .word = "cc", .bold = true, .italic = false, .strike = false },
            .{ .word = "dd", .bold = true, .italic = false, .strike = false },
            .{ .word = "ee", .bold = false, .italic = false, .strike = false },
        } },
        .{ .theme = italichead, .level = 2, .text = "Head **aa *bb* cc** rest", .want = &.{
            .{ .word = "cc", .bold = true, .italic = true, .strike = false },
            .{ .word = "rest", .bold = true, .italic = true, .strike = false },
        } },
        .{ .theme = italichead, .level = 2, .text = "Head ~~aa *bb* cc~~ rest", .want = &.{
            .{ .word = "cc", .bold = true, .italic = true, .strike = true },
            .{ .word = "rest", .bold = true, .italic = true, .strike = false },
        } },
    }) |case| {
        const drawn = try renderLineThenDone(alloc, case.theme, case.level, case.text);
        for (case.want) |want| {
            errdefer std.debug.print("case {s}, word {s}\n", .{ case.text, want.word });
            const flags = try flagsOfWord(alloc, drawn, want.word);
            try std.testing.expectEqual(want.bold, flags.bold);
            try std.testing.expectEqual(want.italic, flags.italic);
            try std.testing.expectEqual(want.strike, flags.strike);
        }
    }
}

test "a style a heading or an image description hides draws no link style or heading color again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    const geist = try shared_theme.parse(alloc, shared_theme.namedTheme("geist").?.bytes(false), .{ .truecolor = false });
    var italichead = geist;
    italichead.heading_open = try std.mem.concat(alloc, u8, &.{ "\x1b[3;", geist.heading_open[2..] });

    const heading = try renderLineThenDone(alloc, italichead, 2, "Head **bold** tail");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, heading, italichead.heading_open));
    const image = try renderLineThenDone(alloc, geist, 0, "![**alt** text](https://example.com/a.png)");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, image, geist.link_style));
}

/// Themes whose link style, code style, or heading color sets bold, italic,
/// or a background, so a close inside a link or a heading can end them. Test helper.
const StyledThemes = struct {
    geist: shared_theme.Theme,
    boldlink: shared_theme.Theme,
    italiclink: shared_theme.Theme,
    bglink: shared_theme.Theme,
    boldcode: shared_theme.Theme,
    italiccode: shared_theme.Theme,
    italichead: shared_theme.Theme,
    plainhead: shared_theme.Theme,
    /// No heading color, as the builtins, so a heading draws no base.
    nohead: shared_theme.Theme,
    nohead_boldlink: shared_theme.Theme,
    nohead_boldcode: shared_theme.Theme,

    fn init(alloc: Allocator) !StyledThemes {
        const geist = try shared_theme.parse(alloc, shared_theme.namedTheme("geist").?.bytes(false), .{ .truecolor = false });
        var themes: StyledThemes = .{
            .geist = geist,
            .boldlink = geist,
            .italiclink = geist,
            .bglink = geist,
            .boldcode = geist,
            .italiccode = geist,
            .italichead = geist,
            .plainhead = geist,
            .nohead = geist,
            .nohead_boldlink = geist,
            .nohead_boldcode = geist,
        };
        themes.boldcode.name = "boldcode";
        themes.boldcode.inline_code_open = try std.mem.concat(alloc, u8, &.{ "\x1b[1;", geist.inline_code_open[2..] });
        themes.italiccode.name = "italiccode";
        themes.italiccode.inline_code_open = try std.mem.concat(alloc, u8, &.{ "\x1b[3;", geist.inline_code_open[2..] });
        themes.boldlink.name = "boldlink";
        themes.boldlink.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[1;", geist.link_style[2..] });
        themes.italiclink.name = "italiclink";
        themes.italiclink.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[3;", geist.link_style[2..] });
        themes.bglink.name = "bglink";
        themes.bglink.link_style = try std.mem.concat(alloc, u8, &.{ "\x1b[48;5;236;", geist.link_style[2..] });
        themes.italichead.name = "italichead";
        themes.italichead.heading_open = try std.mem.concat(alloc, u8, &.{ "\x1b[3;", geist.heading_open[2..] });
        themes.plainhead.name = "plainhead";
        themes.plainhead.heading_open = "\x1b[38;5;250m";
        themes.nohead.name = "nohead";
        themes.nohead.heading_open = "";
        themes.nohead_boldlink = themes.boldlink;
        themes.nohead_boldlink.name = "nohead-boldlink";
        themes.nohead_boldlink.heading_open = "";
        themes.nohead_boldcode = themes.boldcode;
        themes.nohead_boldcode.name = "nohead-boldcode";
        themes.nohead_boldcode.heading_open = "";
        return themes;
    }

    /// Each theme, then the theme a live switch goes to from it. A switch
    /// cannot color a heading that had no color, so a theme with no heading
    /// color goes only to another one.
    fn switches(self: StyledThemes) [11][2]shared_theme.Theme {
        return .{
            .{ shared_theme.fx_dark, shared_theme.fx_dark },
            .{ self.nohead, self.nohead_boldlink },
            .{ self.nohead_boldcode, self.nohead },
            .{ self.geist, self.italichead },
            .{ self.boldlink, self.italiclink },
            .{ self.italiclink, self.boldlink },
            .{ self.boldcode, self.italiccode },
            .{ self.italiccode, self.boldcode },
            .{ self.bglink, self.plainhead },
            .{ self.italichead, self.bglink },
            .{ self.plainhead, self.geist },
        };
    }
};

/// Two words a line must draw in the same style.
const SameStyle = struct { []const u8, []const u8 };

/// Checks, in every theme of `StyledThemes.switches`, that each pair of
/// words in `same` draws alike, and that a live switch to the next theme
/// draws the line as a render in that theme does. Test helper.
fn expectSameStylesInEveryTheme(alloc: Allocator, level: usize, text: []const u8, same: []const SameStyle) !void {
    return expectSameStylesInEveryThemeWithNotes(alloc, level, text, same, null);
}

fn expectSameStylesInEveryThemeWithNotes(
    alloc: Allocator,
    level: usize,
    text: []const u8,
    same: []const SameStyle,
    footnotes: ?*const payload.FootnoteSink,
) !void {
    const themes = try StyledThemes.init(alloc);
    for (themes.switches()) |pair| {
        errdefer std.debug.print("text {s}, theme {s} -> {s}\n", .{ text, pair[0].name, pair[1].name });
        const drawn = try renderLineWithNotesThenDone(alloc, pair[0], level, text, footnotes);
        for (same) |words| {
            errdefer std.debug.print("words {s} and {s}\n", .{ words[0], words[1] });
            const first = try styleOfWord(alloc, drawn, words[0]);
            const second = try styleOfWord(alloc, drawn, words[1]);
            try std.testing.expect(first.eql(second));
        }
        var buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
        const retinted = (try theme_retint.rewrite(alloc, drawn, theme_retint.tokens(pair[0], pair[1], &buf))) orelse drawn;
        const direct = try renderLineWithNotesThenDone(alloc, pair[1], level, text, footnotes);
        try expectSameCellsOnRows(alloc, direct, retinted, 2);
    }
}

test "a code span or a link inside emphasis in a link label or a heading keeps the emphasis and the base on after it" {
    // `DrawnStyles.redrawBase` with styles drawn on top of the base.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    try expectSameStylesInEveryTheme(alloc, 0, "zz [*aa `code` bb*](https://example.com) cc", &.{ .{ "aa", "bb" }, .{ "zz", "cc" } });
    try expectSameStylesInEveryTheme(alloc, 0, "zz [**aa `code` bb**](https://example.com) cc", &.{ .{ "aa", "bb" }, .{ "zz", "cc" } });
    try expectSameStylesInEveryTheme(alloc, 2, "Head *aa `code` bb* tail", &.{ .{ "aa", "bb" }, .{ "Head", "tail" } });
    try expectSameStylesInEveryTheme(alloc, 2, "Head *aa [docs](https://example.com) bb* tail", &.{ .{ "aa", "bb" }, .{ "Head", "tail" } });
    try expectSameStylesInEveryTheme(alloc, 4, "Head ~~aa `code` bb~~ tail", &.{ .{ "aa", "bb" }, .{ "Head", "tail" } });
}

test "an unfinished heading closes the emphasis it draws on its base at the end of the line" {
    // The `closeAll` at the end of an open-end heading, whose emphasis has
    // no close yet.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    const themes = try StyledThemes.init(alloc);
    for (themes.switches()) |pair| {
        errdefer std.debug.print("theme {s} -> {s}\n", .{ pair[0].name, pair[1].name });
        const drawn = try renderOpenHeadingThenDone(alloc, pair[0], "Head *aa bb");
        try std.testing.expect((try styleOfWord(alloc, drawn, "bb")).flags.italic);
        try std.testing.expect((try styleOfWordOnRow(alloc, drawn, "DONE", 2)).eql(.{}));
        var buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
        const retinted = (try theme_retint.rewrite(alloc, drawn, theme_retint.tokens(pair[0], pair[1], &buf))) orelse drawn;
        try expectSameCellsOnRows(alloc, try renderOpenHeadingThenDone(alloc, pair[1], "Head *aa bb"), retinted, 2);
    }
}

test "a heading or bold text keeps its style after a footnote marker" {
    // The marker's dim close does not end the heading's bold or the bold
    // around it.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    var note_number: usize = 1;
    const notes: payload.FootnoteSink = .{ .ctx = &note_number, .register = registerTestNote };
    for (1..7) |level| {
        try expectSameStylesInEveryThemeWithNotes(alloc, level, "Head[^a] tail", &.{.{ "Head", "tail" }}, &notes);
        try expectSameStylesInEveryThemeWithNotes(alloc, level, "Head *aa[^a] bb* tail", &.{ .{ "aa", "bb" }, .{ "Head", "tail" } }, &notes);
    }
    try expectSameStylesInEveryThemeWithNotes(alloc, 0, "zz **aa[^a] bb** cc", &.{ .{ "aa", "bb" }, .{ "zz", "cc" } }, &notes);
}

test "a code span in a link label keeps the emphasis and the heading around the link on after it" {
    // A code style's bold or italic close in a label does not end the
    // emphasis or the heading's bold or dim around the link, and the label
    // draws them again, not only the link style.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    const label_words: []const SameStyle = &.{ .{ "bb", "dd" }, .{ "aa", "ee" }, .{ "zz", "ff" } };
    try expectSameStylesInEveryTheme(alloc, 0, "zz **aa [bb `cc` dd](https://example.com) ee** ff", label_words);
    try expectSameStylesInEveryTheme(alloc, 0, "zz *aa [bb `cc` dd](https://example.com) ee* ff", label_words);
    try expectSameStylesInEveryTheme(alloc, 0, "zz [bb **aa `cc` ee** dd](https://example.com) ff", &.{ .{ "bb", "dd" }, .{ "aa", "ee" }, .{ "zz", "ff" } });
    for (1..7) |level| {
        try expectSameStylesInEveryTheme(alloc, level, "Head [bb `cc` dd](https://example.com) tail", &.{ .{ "bb", "dd" }, .{ "Head", "tail" } });
        try expectSameStylesInEveryTheme(alloc, level, "Head *aa [bb `cc` dd](https://example.com) ee* tail", &.{ .{ "bb", "dd" }, .{ "aa", "ee" }, .{ "Head", "tail" } });
    }
}

test "a link in an underlined heading or inside emphasis leaves the heading and the emphasis on after it" {
    // The underline drawn again after a link does not go on top of the
    // heading color, and a bold or italic link style's close does not end the
    // emphasis around the link.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    for ([_]usize{ 1, 3, 5 }) |level| {
        try expectSameStylesInEveryTheme(alloc, level, "Head [docs](https://example.com) tail", &.{.{ "Head", "tail" }});
        try expectSameStylesInEveryTheme(alloc, level, "Head *aa [docs](https://example.com) bb* tail", &.{ .{ "aa", "bb" }, .{ "Head", "tail" } });
    }
    try expectSameStylesInEveryTheme(alloc, 0, "zz **aa [docs](https://example.com) bb** cc", &.{ .{ "aa", "bb" }, .{ "zz", "cc" } });
    try expectSameStylesInEveryTheme(alloc, 0, "zz *aa [docs](https://example.com) bb* cc", &.{ .{ "aa", "bb" }, .{ "zz", "cc" } });
    try expectSameStylesInEveryTheme(alloc, 0, "zz ***aa [docs](https://example.com) bb*** cc", &.{ .{ "aa", "bb" }, .{ "zz", "cc" } });
}

test "a table header cell stays bold around links and emphasis, and a live switch draws it as the new theme does" {
    // The header puts no bold open after a close inside a link, so the bold
    // never goes on top of the link's underline and color. A code span in a
    // label does not end the header's bold, the italic around a link does not
    // stay open for a live switch, and a footnote marker in a header draws
    // too. An italic or strikethrough that the span's close leaves open does
    // not stay open under the bold drawn again.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    var note_number: usize = 1;
    const notes: payload.FootnoteSink = .{ .ctx = &note_number, .register = registerTestNote };
    const themes = try StyledThemes.init(alloc);
    const table = "| zz [**aa** bb](https://example.com) cc | [*dd*](https://example.com) ee `ff` gg | hh [ii `jj` kk](https://example.com) ll " ++
        "| *mm [nn](https://example.com) oo* pp | qq[^a] rr | *ss[^a] tt* | ~~uu [vv](https://example.com) ww~~ | *~~AB `CD` EF~~* |\n" ++
        "|---|---|---|---|---|---|---|---|\n| x | y | z | w | v | u | t | s |\n";
    for (themes.switches()) |pair| {
        errdefer std.debug.print("theme {s} -> {s}\n", .{ pair[0].name, pair[1].name });
        const drawn = try renderTableIn(alloc, pair[0], table, &notes);
        for ([_][]const u8{ "zz", "aa", "bb", "cc", "dd", "ee", "ff", "gg", "hh", "ii", "jj", "kk", "ll", "mm", "nn", "oo", "pp", "qq", "rr", "ss", "tt", "uu", "vv", "ww", "AB", "CD", "EF" }) |word| {
            errdefer std.debug.print("word {s}\n", .{word});
            try std.testing.expect((try styleOfWord(alloc, drawn, word)).flags.bold);
        }
        for ([_]SameStyle{ .{ "zz", "cc" }, .{ "cc", "ee" }, .{ "ee", "gg" }, .{ "gg", "hh" }, .{ "hh", "ll" }, .{ "ii", "kk" }, .{ "mm", "oo" }, .{ "ll", "pp" }, .{ "pp", "qq" }, .{ "qq", "rr" }, .{ "ss", "tt" }, .{ "uu", "ww" }, .{ "AB", "EF" } }) |words| {
            errdefer std.debug.print("words {s} and {s}\n", .{ words[0], words[1] });
            try std.testing.expect((try styleOfWord(alloc, drawn, words[0])).eql(try styleOfWord(alloc, drawn, words[1])));
        }
        var buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
        const map = theme_retint.tokens(pair[0], pair[1], &buf);
        const header = drawn[0..std.mem.findScalar(u8, drawn, '\n').?];
        var retint: theme_retint.Retint = .{};
        var sink: std.Io.Writer.Allocating = .init(alloc);
        _ = try retint.feed(&sink.writer, header, map);
        try std.testing.expectEqual(@as(usize, 0), retint.spans.len);
        const retinted = (try theme_retint.rewrite(alloc, drawn, map)) orelse drawn;
        try expectSameCellsOnRows(alloc, try renderTableIn(alloc, pair[1], table, &notes), retinted, 4);
    }
}

test "a heading with no heading color closes the emphasis around a span before it draws the level again, so a live switch keeps none open" {
    // In a theme with no heading color, as the builtins, an italic or
    // strikethrough that the span's close leaves open does not stay open
    // under the level's bold or dim drawn again.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    var note_number: usize = 1;
    const notes: payload.FootnoteSink = .{ .ctx = &note_number, .register = registerTestNote };
    const themes = try StyledThemes.init(alloc);
    for (1..7) |level| {
        for ([_][]const u8{
            "Head *aa[^a] bb* tail",
            "Head ~~aa [docs](https://example.com) bb~~ tail",
            "Head *~~aa `cc` bb~~* tail",
        }) |text| {
            try expectSameStylesInEveryThemeWithNotes(alloc, level, text, &.{ .{ "aa", "bb" }, .{ "Head", "tail" } }, &notes);
            // Levels 2, 3, and 6 draw one attribute, so the level drawn again
            // goes back on the span of the one a close ended.
            if (level != 2 and level != 3 and level != 6) continue;
            for (themes.switches()) |pair| {
                if (pair[0].heading_open.len != 0) continue;
                errdefer std.debug.print("level {d}, text {s}, theme {s} -> {s}\n", .{ level, text, pair[0].name, pair[1].name });
                const drawn = try renderLineWithNotesThenDone(alloc, pair[0], level, text, &notes);
                var buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
                var retint: theme_retint.Retint = .{};
                var sink: std.Io.Writer.Allocating = .init(alloc);
                _ = try retint.feed(&sink.writer, drawn[0..std.mem.findScalar(u8, drawn, '\r').?], theme_retint.tokens(pair[0], pair[1], &buf));
                try std.testing.expectEqual(@as(usize, 0), retint.spans.len);
            }
        }
    }
}

test "emphasis in a link label keeps an italic heading's italic on the label after it" {
    // The italic's close in the label does not end the heading color's
    // italic, and the label draws it again, not only the link style.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer activateTestTheme(shared_theme.fx_dark);
    for (1..7) |level| {
        try expectSameStylesInEveryTheme(alloc, level, "Head [aa *bb* cc](https://example.com) tail", &.{ .{ "aa", "cc" }, .{ "Head", "tail" } });
        try expectSameStylesInEveryTheme(alloc, level, "Head [aa ~~*bb*~~ cc](https://example.com) tail", &.{ .{ "aa", "cc" }, .{ "Head", "tail" } });
    }
}

fn registerTestNote(ctx: *anyopaque, _: Allocator, _: []const u8) anyerror!usize {
    const number: *usize = @ptrCast(@alignCast(ctx));
    return number.*;
}

/// Makes `theme` the theme a render draws in, its code style too. Test helper.
fn activateTestTheme(theme: shared_theme.Theme) void {
    shared_theme.activate(theme);
    ansi.applyTheme(theme);
}

/// `table` drawn in `theme`. Test helper.
fn renderTableIn(alloc: Allocator, theme: shared_theme.Theme, table: []const u8, footnotes: ?*const payload.FootnoteSink) ![]u8 {
    activateTestTheme(theme);
    var out: std.ArrayList(u8) = .empty;
    var link_id: u32 = 0;
    try renderTable(alloc, table, &out, footnotes, &link_id, .{});
    return out.toOwnedSlice(alloc);
}

/// `text` drawn in `theme` as a level 2 heading the stream has not finished,
/// then "DONE" on the row below. Test helper.
fn renderOpenHeadingThenDone(alloc: Allocator, theme: shared_theme.Theme, text: []const u8) ![]u8 {
    activateTestTheme(theme);
    var out: std.ArrayList(u8) = .empty;
    var link_id: u32 = 0;
    var fired = false;
    try writeHeading(alloc, 2, text, &out, null, &link_id, .{ .open_end = &fired });
    try out.appendSlice(alloc, "\r\nDONE");
    return out.toOwnedSlice(alloc);
}

/// The style flags of the first cell of `word` on the first row `rendered` draws. Test helper.
fn flagsOfWord(alloc: Allocator, rendered: []const u8, word: []const u8) !terminal_engine.StyleFlags {
    return (try styleOfWord(alloc, rendered, word)).flags;
}

/// The style of the first cell of `word` on the first row `rendered` draws,
/// without its link. Test helper.
fn styleOfWord(alloc: Allocator, rendered: []const u8, word: []const u8) !terminal_engine.Style {
    return styleOfWordOnRow(alloc, rendered, word, 1);
}

fn styleOfWordOnRow(alloc: Allocator, rendered: []const u8, word: []const u8, row: u16) !terminal_engine.Style {
    const cols: u16 = 200;
    const rows: u16 = 8;
    var grid = try terminal_engine.Grid.init(alloc, cols, rows);
    defer grid.deinit();
    // A table's rows end with a bare line feed.
    const crlf = try std.mem.replaceOwned(u8, alloc, rendered, "\n", "\r\n");
    defer alloc.free(crlf);
    try grid.feed(crlf);
    var col: u16 = 1;
    next_col: while (col + word.len <= cols) : (col += 1) {
        for (word, 0..) |byte, offset| {
            if (grid.cellAt(row, col + @as(u16, @intCast(offset))).?.codepoint != byte) continue :next_col;
        }
        var style = grid.cellAt(row, col).?.style;
        style.hyperlink_id = 0;
        return style;
    }
    return error.WordNotDrawn;
}

/// `text` drawn in `theme` as a heading of `level`, or as a paragraph for
/// level 0, then a next paragraph, "DONE", on the row below. Test helper.
fn renderLineThenDone(alloc: Allocator, theme: shared_theme.Theme, level: usize, text: []const u8) ![]u8 {
    return renderLineWithNotesThenDone(alloc, theme, level, text, null);
}

fn renderLineWithNotesThenDone(
    alloc: Allocator,
    theme: shared_theme.Theme,
    level: usize,
    text: []const u8,
    footnotes: ?*const payload.FootnoteSink,
) ![]u8 {
    activateTestTheme(theme);
    var out: std.ArrayList(u8) = .empty;
    var link_id: u32 = 0;
    if (level == 0) {
        try inline_render.writeInline(alloc, text, &out, footnotes, &link_id, .committed);
    } else {
        try writeHeading(alloc, level, text, &out, footnotes, &link_id, .committed);
    }
    try out.appendSlice(alloc, "\r\nDONE");
    return out.toOwnedSlice(alloc);
}

/// Checks that `got` draws the cells of `want`, each with its whole style,
/// on the first `rows` rows. Test helper.
fn expectSameCellsOnRows(alloc: Allocator, want: []const u8, got: []const u8, rows: u16) !void {
    const cols: u16 = 200;
    var want_grid = try terminal_engine.Grid.init(alloc, cols, rows);
    defer want_grid.deinit();
    try want_grid.feed(want);
    var got_grid = try terminal_engine.Grid.init(alloc, cols, rows);
    defer got_grid.deinit();
    try got_grid.feed(got);
    var row: u16 = 1;
    while (row <= rows) : (row += 1) {
        var col: u16 = 1;
        while (col <= cols) : (col += 1) {
            const expected = want_grid.cellAt(row, col).?;
            const actual = got_grid.cellAt(row, col).?;
            errdefer std.debug.print("row {d} col {d} '{u}': want {any} got {any}\n", .{ row, col, expected.codepoint, expected.style, actual.style });
            try std.testing.expectEqual(expected.codepoint, actual.codepoint);
            try std.testing.expect(expected.style.eql(actual.style));
        }
    }
}

test "a table row draws a cell's <br> as a new line of the cell, with its style on both lines" {
    const alloc = std.testing.allocator;
    var link_id: u32 = 1;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try renderTable(alloc, "| a | b |\n|---|--:|\n| x<br>yy | **p<br>q** |\n| `c<br>d` | z |\n", &out, null, &link_id, .{});

    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(alloc);
    var index: usize = 0;
    while (index < out.items.len) {
        if (out.items[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(out.items, index), index + 1);
            continue;
        }
        try plain.append(alloc, out.items[index]);
        index += 1;
    }
    try std.testing.expectEqualStrings(
        "a      │ b\n───────┼──\nx      │ p\nyy     │ q\nc<br>d │ z\n",
        plain.items,
    );
    // The bold closes before the rule on the cell's first line and opens again on its second.
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    _ = lines.next();
    _ = lines.next();
    try std.testing.expect(std.mem.endsWith(u8, lines.next().?, ansi.bold_open ++ "p" ++ ansi.bold_close));
    try std.testing.expect(std.mem.endsWith(u8, lines.next().?, ansi.bold_open ++ "q" ++ ansi.bold_close));
}

test "a table cell of many styled spans and line breaks draws in bytes linear in its source" {
    const alloc = std.testing.allocator;
    const spans = 2000;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try source.appendSlice(alloc, "| a | b |\n|---|---|\n| x | ");
    for (0..spans) |_| try source.appendSlice(alloc, "**c**`d`<br>");
    try source.appendSlice(alloc, "e |\n");
    var link_id: u32 = 1;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try renderTable(alloc, source.items, &out, null, &link_id, .{});
    try std.testing.expectEqual(@as(usize, spans + 3), std.mem.count(u8, out.items, "\n"));
    try std.testing.expect(out.items.len < 64 * source.items.len);
}

test "a table payload cell closes the link it opens and drops a lone close and an opener after its text" {
    // A caller that builds a table payload itself can
    // leave a link open into the padding and the column rule.
    const alloc = std.testing.allocator;
    var header = [_][]u8{ @constCast("H1"), @constCast("H2") };
    var first = [_][]u8{ @constCast("\x1b]8;;https://a.example\x1b\\x"), @constCast("\x1b]8;;\x1b\\y") };
    var second = [_][]u8{ @constCast("z\x1b]8;;https://b.example\x1b\\"), @constCast("\x1b]8;;https://c.example\x1b\\head") };
    var rows = [_]payload.TableRow{ .{ .cells = &header }, .{ .cells = &first }, .{ .cells = &second } };
    var alignments = [_]payload.TableColumnAlign{ .left, .left };
    const table: payload.TablePayload = .{ .rows = &rows, .alignments = &alignments, .column_count = 2 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try renderTablePayload(alloc, table, &out);
    try link_rows.expectRowsLinkTheirOwnText(out.items);
    try std.testing.expect(std.mem.find(u8, out.items, "https://b.example") == null);
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    while (lines.next()) |line| {
        // No row ends with a link open, and a link closes before the rule.
        var link: ?[]const u8 = null;
        var offset: usize = 0;
        while (std.mem.findPos(u8, line, offset, link_rows.osc8_prefix)) |start| {
            const end = display_width.ansiSequenceEnd(line, start);
            link_rows.updateLink(line[start..end], &link);
            offset = end;
            if (std.mem.findPos(u8, line, end, ansi.table_column_sep)) |rule| {
                if (link != null) try std.testing.expect(std.mem.findPos(u8, line, end, link_rows.link_close).? < rule);
            }
        }
        try std.testing.expect(link == null);
    }
}

test "a table payload's header and aligned body cells keep each link on its own text in the grid" {
    // A header cell with an open link, BEL and id=
    // openers, centered and right-aligned padding, and an opener followed
    // only by a zero-width character. In the grid, `a` and `b` carry their
    // links, and no padding space, `o`, or column rule carries one.
    const alloc = std.testing.allocator;
    // The centered header is two cells wider than its body cell, so that
    // cell takes a space on each side.
    var header = [_][]u8{ @constCast(link_rows.test_link_a ++ "aaa"), @constCast("oo") };
    var first = [_][]u8{ @constCast("\x1b]8;;https://a.example\x07a"), @constCast("\x1b]8;id=x;https://b.example\x1b\\b") };
    var second = [_][]u8{ @constCast("o"), @constCast(link_rows.test_link_b ++ "\u{200b}") };
    var rows = [_]payload.TableRow{ .{ .cells = &header }, .{ .cells = &first }, .{ .cells = &second } };
    var alignments = [_]payload.TableColumnAlign{ .center, .right };
    const table: payload.TablePayload = .{ .rows = &rows, .alignments = &alignments, .column_count = 2 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try renderTablePayload(alloc, table, &out);
    try link_rows.expectRowsLinkTheirOwnText(out.items);
    try link_rows.expectCellsLinkedAsTheirText(alloc, out.items, 20, .{});
    // The opener before only a zero-width character opens no link.
    try std.testing.expect(std.mem.find(u8, out.items, "https://b.example\x1b\\\u{200b}") == null);
    // The centered and right-aligned cells take their padding outside the link.
    try std.testing.expect(std.mem.find(u8, out.items, " \x1b]8;;https://a.example\x07a" ++ link_rows.link_close ++ " ") != null);
    try std.testing.expect(std.mem.find(u8, out.items, " \x1b]8;id=x;https://b.example\x1b\\b") != null);
}

test "bounded markdown table truncates ragged body rows to header columns" {
    const alloc = std.testing.allocator;
    var link_id: u32 = 1;
    var table = try parseTablePayload(alloc, "| A | B | C |\n|---|---|---|\n| 1 | 2 | 3 | 4 | 5 |\n| x |\n", &link_id);
    defer table.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), table.column_count);
    try std.testing.expectEqual(@as(usize, 3), table.rows[1].cells.len);
    try std.testing.expectEqual(@as(usize, 1), table.rows[2].cells.len);
}

test "bounded markdown table bounds br-padded renderTable and synthetic payloads" {
    const alloc = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(alloc);
    try src.appendSlice(alloc, "| a | b |\n|---|---|\n| ");
    try src.appendNTimes(alloc, '1', 16_000);
    try src.appendSlice(alloc, " | ");
    for (0..4_000) |_| try src.appendSlice(alloc, "<br>");
    try src.appendSlice(alloc, " |\n");

    var link_id: u32 = 1;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "KEEP:");
    try renderTable(alloc, src.items, &out, null, &link_id, .{});
    const limit = 10 * src.items.len + 64 * 1024;
    try std.testing.expect(std.mem.startsWith(u8, out.items, "KEEP:"));
    try std.testing.expect(out.items.len <= limit);
    try std.testing.expect(std.mem.find(u8, out.items, "<br>") != null);

    // Synthetic payload (source_bytes == 0) with ANSI/OSC 8 and raw controls exceeding column cap.
    const wide_cols = 65;
    var hdr = try alloc.alloc([]u8, wide_cols);
    defer alloc.free(hdr);
    for (hdr) |*c| c.* = @constCast("h");
    hdr[0] = @constCast("\x1b[31mred\x1b[0m\n\x1b]8;;https://example.com\x1b\\lnk\x1b]8;;\x1b\\\x07");
    var rows = [_]payload.TableRow{.{ .cells = hdr }};
    const aligns = try alloc.alloc(payload.TableColumnAlign, wide_cols);
    defer alloc.free(aligns);
    @memset(aligns, .left);
    var synth_out: std.ArrayList(u8) = .empty;
    defer synth_out.deinit(alloc);
    try renderTablePayload(alloc, .{ .rows = &rows, .alignments = aligns, .column_count = wide_cols }, &synth_out);
    try std.testing.expect(std.mem.findScalar(u8, synth_out.items, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, synth_out.items, 0x07) == null);
    try std.testing.expect(std.mem.find(u8, synth_out.items, "red<br>lnk") != null);

    // Synthetic payload (source_bytes == 0) with <br> padding blowup.
    const wide_cell = try alloc.alloc(u8, 16_000);
    defer alloc.free(wide_cell);
    @memset(wide_cell, 'z');
    const br_cell = try alloc.alloc(u8, 4_000);
    defer alloc.free(br_cell);
    @memset(br_cell, payload.table_cell_line_break);
    var sh = [_][]u8{ @constCast("a"), @constCast("b") };
    var sb = [_][]u8{ wide_cell, br_cell };
    var srows = [_]payload.TableRow{ .{ .cells = &sh }, .{ .cells = &sb } };
    var saligns = [_]payload.TableColumnAlign{ .left, .left };
    var pad_out: std.ArrayList(u8) = .empty;
    defer pad_out.deinit(alloc);
    try renderTablePayload(alloc, .{ .rows = &srows, .alignments = &saligns, .column_count = 2 }, &pad_out);
    try std.testing.expect(pad_out.items.len <= 256 * 1024);

    // Synthetic payload with more row cells than column_count and fewer alignments than column_count.
    var extra_row = [_][]u8{ @constCast("1"), @constCast("2"), @constCast("3"), @constCast("4") };
    var erows = [_]payload.TableRow{ .{ .cells = &sh }, .{ .cells = &extra_row } };
    var short_align = [_]payload.TableColumnAlign{.right};
    var oob_out: std.ArrayList(u8) = .empty;
    defer oob_out.deinit(alloc);
    try renderTablePayload(alloc, .{ .rows = &erows, .alignments = &short_align, .column_count = 2 }, &oob_out);
    try std.testing.expect(std.mem.find(u8, oob_out.items, "1") != null);
}
