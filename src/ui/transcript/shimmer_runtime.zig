// Activity rendering is surface-owned.

const std = @import("std");
const activity_status = @import("../../core/output/activity_status.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const display_width = @import("../../core/shared/display_width.zig");
const render_request = @import("../render_request.zig");
const ui_render = @import("../render.zig");
const render_engine = @import("../render_engine.zig");
const transcript_blocks = render_engine.transcript_blocks;
const link_rows = render_engine.link_rows;
const vt_emulator = @import("../../core/terminal/engine.zig");

const frame_surface = render_engine.frame_surface;
const paint_plan = render_engine.paint_plan;

const surface_shimmer_paint_trace_fmt = "shimmer_surface_paint row={d} visible={s} over_footer={s} label_bytes={d} label_hash={x}";

const ActivityPaintInput = struct {
    label: []const u8,
    tool_label: ?[]const u8 = null,
    shimmer_pos: i16,
    style: ActivityPaintStyle = .thinking,
    /// How the bullet of a thinking or live row shows: on the row's own
    /// clock, or with `shimmer_pos` for a row with none.
    thinking_blink: render_request.ActivityBlink = .animation,
};

pub const ActivityPaintStyle = enum {
    thinking,
    /// `thinking`'s bullet, color, and blink with a still label, for a
    /// status that is not the thinking row itself.
    live,
    tool_marker,
    neutral,
    warning,
    success,
    danger,
};

fn activityRowLabel(label: []const u8) []const u8 {
    var end = label.len;
    if (std.mem.findScalar(u8, label, '\n')) |idx| end = @min(end, idx);
    if (std.mem.findScalar(u8, label, '\r')) |idx| end = @min(end, idx);
    return label[0..end];
}

fn omissionMarker(cols: u16) []const u8 {
    return switch (cols) {
        0 => "",
        1 => ".",
        2 => "..",
        else => "...",
    };
}

const ActivityLabelPreview = struct {
    bytes: []const u8,
    allocation: ?[]u8 = null,

    fn deinit(self: ActivityLabelPreview, alloc: std.mem.Allocator) void {
        if (self.allocation) |allocation| alloc.free(allocation);
    }
};

fn previewActivityRowLabel(alloc: std.mem.Allocator, label: []const u8, cols: u16) !ActivityLabelPreview {
    const row = activityRowLabel(label);
    if (fitsColumns(row, cols)) {
        if (!link_rows.rowTextLeavesOut(row)) return .{ .bytes = row };
        // A close with no link open closes nothing, and a link that opens
        // after the row's last cell, such as right before the line break
        // the row ends at, holds no cell, so both are left out.
        var kept: std.ArrayList(u8) = .empty;
        errdefer kept.deinit(alloc);
        var held: ?[]const u8 = null;
        try link_rows.appendRowText(alloc, &kept, row, &held);
        const allocation = try kept.toOwnedSlice(alloc);
        return .{ .bytes = allocation, .allocation = allocation };
    }

    const marker = omissionMarker(cols);
    const prefix = display_width.cutPrefixIgnoringAnsi(row, @as(usize, cols) - marker.len);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    // The cut text leaves out a close that closes nothing, as a label that
    // fits does.
    var held: ?[]const u8 = null;
    try link_rows.appendRowText(alloc, &out, prefix, &held);
    // The cut takes the sequences off the text's end; the ones that end a
    // style stay, as on a wrapped label's last row.
    try transcript_blocks.appendStyleEnds(alloc, &out, prefix, row[prefix.len..]);
    // A link that the cut leaves open would take in the marker, so it closes
    // first, and the marker draws outside the text's blank-cell styles, as a
    // wrapped label's does.
    if (held != null) try out.appendSlice(alloc, transcript_blocks.link_close);
    if (hasSgr(prefix)) try out.appendSlice(alloc, blank_cell_styles_off);
    try out.appendSlice(alloc, marker);
    const allocation = try out.toOwnedSlice(alloc);
    return .{ .bytes = allocation, .allocation = allocation };
}

/// Turns off the styles that draw on a blank cell: underline, blink,
/// reverse, strikethrough, and the background. The status's own style, which
/// the painter puts around the whole label, sets only a color, so it stays.
const blank_cell_styles_off = "\x1b[24;25;27;29;49m";

/// Whether `text` holds an SGR sequence.
fn hasSgr(text: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, text, i, 0x1b)) |start| {
        const end = display_width.ansiSequenceEnd(text, start);
        if (end - start >= 3 and text[start + 1] == '[' and text[end - 1] == 'm') return true;
        i = @max(end, start + 1);
    }
    return false;
}

/// Appends the SGR sequences of `text`, in order.
fn appendSgrs(alloc: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, text, i, 0x1b)) |start| {
        const end = display_width.ansiSequenceEnd(text, start);
        if (end - start >= 3 and text[start + 1] == '[' and text[end - 1] == 'm') try out.appendSlice(alloc, text[start..end]);
        i = @max(end, start + 1);
    }
}

/// The columns of the widest character in `text`, outside its sequences,
/// among its characters up to `cells` columns of them. Spaces and tabs do
/// not count toward `cells`, since a break drops them, so each character
/// that rows of `cells` columns in all can draw is read. It stops at the
/// first character as wide as any can be.
fn widestUnitWidth(text: []const u8, cells: usize) usize {
    var widest: usize = 0;
    var counted: usize = 0;
    var index: usize = 0;
    while (index < text.len and widest < display_width.max_cell_width and counted < cells) {
        if (text[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(text, index), index + 1);
            continue;
        }
        const unit = display_width.displayUnitAt(text, index);
        widest = @max(widest, unit.cell_width);
        if (text[index] != ' ' and text[index] != '\t') counted += unit.cell_width;
        index += @max(unit.byte_len, 1);
    }
    return widest;
}

/// Whether `width` columns of `cols` leave room for the widest character
/// that `max_rows` rows of `row` can draw, at least one column. That
/// character's width decides it only when fewer columns are left than the
/// widest any can be, so it reads `row` only then, and only as far as those
/// rows reach: a long label costs a frame no more than a short one.
fn leavesRoomForWidest(row: []const u8, width: usize, cols: usize, max_rows: usize) bool {
    if (width + display_width.max_cell_width <= cols) return true;
    if (width + 1 > cols) return false;
    return width + widestUnitWidth(row, max_rows * cols) <= cols;
}

/// Whether `row` fits in `cols` columns. It reads `row` only up to its first
/// character past `cols` columns, so a long label costs a frame no more than
/// a short one. At no columns, only a row that draws no cell fits.
fn fitsColumns(row: []const u8, cols: u16) bool {
    if (cols == 0) return firstUnitWidth(row) == 0;
    return display_width.prefixByWidthIgnoringAnsi(row, cols).len == row.len;
}

/// The columns of the first character of `text` that draws a cell, after
/// the sequences and zero-width characters at its start, or 0 when it has
/// none.
fn firstUnitWidth(text: []const u8) usize {
    const start = link_rows.rowFirstCell(text, 0, text.len);
    if (start >= text.len) return 0;
    return display_width.displayUnitAt(text, start).cell_width;
}

/// Appends `text`, which starts at `row[start..]`, with the styles and the
/// link that `row` has at the first cell it draws (`link_rows.rowFirstCell`).
/// The sequences before that cell count toward that state and are not
/// written again, and its zero-width characters come first, so a link that
/// they close never opens with no cell in it. A close after it that closes
/// nothing, and an opener after the row's last cell, are left out
/// (`link_rows.appendRowText`).
fn appendTakingBackState(alloc: std.mem.Allocator, out: *std.ArrayList(u8), row: []const u8, start: usize, text: []const u8) !void {
    const lead = link_rows.rowFirstCell(text, 0, text.len);
    try appendWithoutSequences(alloc, out, text[0..lead]);
    const before_text = row[0 .. start + lead];
    try appendSgrs(alloc, out, before_text);
    var held = transcript_blocks.openLinkAfter(before_text);
    if (held) |open| try out.appendSlice(alloc, open);
    try link_rows.appendRowText(alloc, out, text[lead..], &held);
}

/// Appends `text` without its escape sequences.
fn appendWithoutSequences(alloc: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, text, index, 0x1b)) |escape| {
        try out.appendSlice(alloc, text[index..escape]);
        index = @max(display_width.ansiSequenceEnd(text, escape), escape + 1);
    }
    try out.appendSlice(alloc, text[index..]);
}

/// Appends a row of the label: the first after its prefix, the others after
/// the continuation indent. `chunk` starts at `row[drawn_len..]`, after the
/// label the rows above drew. The indent draws outside the link and the
/// blank-cell styles that the text above leaves on, which a row with text of
/// its own takes back after the indent. A row writes no link opener after
/// its last cell: the cut leaves the text it opens for to the next row,
/// which takes the link back from the label (`link_rows.appendRowText`).
fn appendStaticActivityLine(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    prefix: []const u8,
    continuation_indent_width: usize,
    chunk: []const u8,
    first: bool,
    row: []const u8,
    drawn_len: usize,
) !void {
    if (first) {
        try out.appendSlice(alloc, prefix);
        var held = transcript_blocks.openLinkAfter(prefix);
        try link_rows.appendRowText(alloc, out, chunk, &held);
        return;
    }
    // What the rows above wrote, which can leave out the sequences at their
    // end, decides what to close; the label before this row's first
    // character decides what this row takes back.
    if (transcript_blocks.linkOpenAfter(out.items)) try out.appendSlice(alloc, transcript_blocks.link_close);
    if (hasSgr(out.items)) try out.appendSlice(alloc, blank_cell_styles_off);
    try out.append(alloc, '\n');
    try out.appendNTimes(alloc, ' ', continuation_indent_width);
    if (display_width.visibleWidthIgnoringAnsi(chunk) > 0) {
        try appendTakingBackState(alloc, out, row, drawn_len, chunk);
    } else {
        // The rows above closed their link, so a close here closes nothing,
        // and the row draws no cell for an opener.
        var held: ?[]const u8 = null;
        try link_rows.appendRowText(alloc, out, chunk, &held);
    }
}

/// Ends the rows above a last row that draws no text of the label before
/// its marker. The sequences at the end of the row above that open are for
/// the text after its break, which the cut leaves out, so they stay out; the
/// ones that end a style stay (`transcript_blocks.appendStyleEnds`). A link
/// that the row above leaves open closes at its end, so the indent and the
/// marker stay out of it.
fn endRowsAboveMarker(alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    const kept = display_width.withoutTrailingSequences(out.items).len;
    var ends: std.ArrayList(u8) = .empty;
    defer ends.deinit(alloc);
    try transcript_blocks.appendStyleEnds(alloc, &ends, out.items[0..kept], out.items[kept..]);
    out.shrinkRetainingCapacity(kept);
    try out.appendSlice(alloc, ends.items);
    if (transcript_blocks.linkOpenAfter(out.items)) try out.appendSlice(alloc, transcript_blocks.link_close);
}

/// One row of a static status label that wraps.
const StaticLabelLine = union(enum) {
    /// A row of text. `chunk` starts at `row[drawn_len..]`, after the label
    /// that the rows above drew. `rest` is the label after the row when it
    /// draws no cell, so it starts no row, and is empty otherwise.
    text: struct { chunk: []const u8, drawn_len: usize, first: bool, rest: []const u8 },
    /// The last row, which cuts the label after `row[0..drawn_len]` to fit
    /// its `available` columns with the omission marker.
    cut: struct { available: usize, drawn_len: usize, first: bool },
};

/// The rows that a static status label wraps to. The painter draws them,
/// and the activity band takes its height from how many there are
/// (`staticActivityLabelRows`), so the band holds each row that it paints.
const StaticLabelRows = struct {
    row: []const u8,
    prefix: []const u8,
    prefix_width: usize,
    continuation_indent_width: usize,
    cols: usize,
    max_rows: u16,
    remaining: []const u8,
    count: u16 = 0,

    /// Whether `row` is wider than `cols`, so it wraps, or is cut in one row.
    /// It reads `row` only up to its first character past `cols` columns.
    fn wraps(row: []const u8, cols: u16) bool {
        return cols > 0 and !fitsColumns(row, cols);
    }

    fn init(row: []const u8, cols: u16, max_rows: u16) StaticLabelRows {
        std.debug.assert(wraps(row, cols) and max_rows > 0);
        // The marker and the indent under it hang only while they leave room
        // for the label's widest character; at narrower widths the label
        // wraps as plain text, with no indent once even one column would
        // leave no room.
        var prefix_end = display_width.statusPrefixEnd(row);
        var prefix_width = display_width.visibleWidthIgnoringAnsi(row[0..prefix_end]);
        // A label with no marker has none to drop, so it reads nothing for
        // it.
        if (prefix_end > 0 and !leavesRoomForWidest(row, prefix_width, cols, max_rows)) {
            prefix_end = 0;
            prefix_width = 0;
        }
        // The indent under a kept marker takes the marker's columns, which
        // the check above found room beside, so only a one-column indent
        // needs a check of its own.
        const continuation_indent_width: usize = if (prefix_width > 0)
            prefix_width
        else if (leavesRoomForWidest(row, 1, cols, max_rows)) 1 else 0;
        // Rows of only zero-width characters at the label's start, such as a
        // combining mark before a break, go with the break after them
        // (`display_width.zeroWidthRowsLenAtLineStart`).
        const label = row[prefix_end..];
        return .{
            .row = row,
            .prefix = row[0..prefix_end],
            .prefix_width = prefix_width,
            .continuation_indent_width = continuation_indent_width,
            .cols = cols,
            .max_rows = max_rows,
            .remaining = label[display_width.zeroWidthRowsLenAtLineStart(label, cols - prefix_width)..],
        };
    }

    fn next(self: *StaticLabelRows) ?StaticLabelLine {
        if (self.remaining.len == 0 or self.count == self.max_rows) return null;
        const first = self.count == 0;
        self.count += 1;
        const remaining = self.remaining;
        // `remaining` is always the end of `row`, so `row` up to it is the
        // text that the rows above drew.
        const drawn_len = self.row.len - remaining.len;
        const available = self.cols - if (first) self.prefix_width else self.continuation_indent_width;
        const cut: StaticLabelLine = .{ .cut = .{ .available = available, .drawn_len = drawn_len, .first = first } };
        self.remaining = "";
        // A character wider than the whole row cannot draw, so the row
        // draws the marker, as a one-row cut does.
        if (firstUnitWidth(remaining) > available) return cut;
        var chunk = display_width.wrapCutIgnoringAnsi(remaining, available);
        if (display_width.visibleWidthIgnoringAnsi(chunk) == 0) {
            // A row that would end at a break before it draws a cell, such
            // as at a tab, which draws none, takes the sequences and
            // zero-width characters before its first cell with the text
            // after them, so no row is empty.
            const first_cell = link_rows.rowFirstCell(remaining, 0, remaining.len);
            const after_lead = remaining[first_cell..];
            var more = display_width.wrapCutIgnoringAnsi(after_lead, available);
            if (more.len == 0 and after_lead.len > 0) more = after_lead[0..display_width.displayUnitAt(after_lead, 0).byte_len];
            chunk = remaining[0 .. first_cell + more.len];
        }
        var after = display_width.trimBreakWhitespace(remaining[chunk.len..]);
        // Rows of only zero-width characters after the break, such as a
        // combining mark between two spaces, go with it, so the next row
        // starts at a character that draws.
        after = after[display_width.zeroWidthRowsLenAfterBreak(after, self.cols - self.continuation_indent_width)..];
        var rest: []const u8 = "";
        if (after.len > 0 and link_rows.rowFirstCell(after, 0, after.len) == after.len) {
            // What the label holds after the break draws no cell, so it
            // starts no row. The check stops at the first cell, so a long
            // label is not read again on each row.
            rest = after;
            after = "";
        }
        // The last row cuts the label only when more of it draws after the
        // row: the spaces that the row breaks at do not draw.
        if (after.len > 0 and self.count == self.max_rows) return cut;
        self.remaining = after;
        return .{ .text = .{ .chunk = chunk, .drawn_len = drawn_len, .first = first, .rest = rest } };
    }
};

/// How many rows `wrappedStaticActivityLabel` draws `label` in, at `cols`
/// columns and in at most `max_rows`: the activity band's height for it.
pub fn staticActivityLabelRows(label: []const u8, cols: u16, max_rows: u16) u16 {
    const row = activityRowLabel(label);
    if (max_rows <= 1 or !StaticLabelRows.wraps(row, cols)) return 1;
    var rows = StaticLabelRows.init(row, cols, max_rows);
    while (rows.next()) |_| {}
    return rows.count;
}

/// `previewActivityRowLabel`, with a close after a link that the row leaves
/// open, so the cells after the label take no link.
fn activityRowPreview(alloc: std.mem.Allocator, label: []const u8, cols: u16) !ActivityLabelPreview {
    const preview = try previewActivityRowLabel(alloc, label, cols);
    if (!transcript_blocks.linkOpenAfter(preview.bytes)) return preview;
    defer preview.deinit(alloc);
    const allocation = try std.mem.concat(alloc, u8, &.{ preview.bytes, transcript_blocks.link_close });
    return .{ .bytes = allocation, .allocation = allocation };
}

fn wrappedStaticActivityLabel(
    alloc: std.mem.Allocator,
    label: []const u8,
    cols: u16,
    max_rows: u16,
    preserve_trailing_context: bool,
) !ActivityLabelPreview {
    const row = activityRowLabel(label);
    if (!StaticLabelRows.wraps(row, cols)) return activityRowPreview(alloc, row, cols);
    var rows = StaticLabelRows.init(row, cols, @max(max_rows, 1));
    // A label that is wider than one row only by the spaces it breaks at
    // draws in one row as the wrap's first row, so a band of the rows that
    // the label wraps to draws them as a taller band does. Any other label
    // too wide for one row takes the one-row cut.
    if (max_rows <= 1) {
        var one_row = rows;
        if (one_row.next().? == .cut) return activityRowPreview(alloc, row, cols);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    const prefix = rows.prefix;
    const continuation_indent_width = rows.continuation_indent_width;
    while (rows.next()) |line| switch (line) {
        .cut => |cut| {
            const remaining = row[cut.drawn_len..];
            const marker = omissionMarker(@intCast(@min(cut.available, std.math.maxInt(u16))));
            const content_width = cut.available -| marker.len;
            if (preserve_trailing_context) {
                const suffix = display_width.suffixByWidthIgnoringAnsi(remaining, content_width);
                // This row draws only the marker and the kept end.
                try endRowsAboveMarker(alloc, &out);
                try appendStaticActivityLine(alloc, &out, prefix, continuation_indent_width, "", cut.first, row, cut.drawn_len);
                try out.appendSlice(alloc, marker);
                // The kept end starts where `row` still has a link open, which
                // the cut left out, so it opens again after the marker, and
                // so do the styles the label has there. A kept end too narrow
                // to draw anything is left out whole: it holds only escapes
                // and zero-width marks, which would open a link with no text,
                // close one again, or join the marker.
                if (display_width.visibleWidthIgnoringAnsi(suffix) > 0) {
                    try appendTakingBackState(alloc, &out, row, row.len - suffix.len, suffix);
                }
            } else {
                // A character wider than the room before the marker stays
                // out, so the row keeps its width; the marker says the rest
                // is cut. The sequences after the last drawn character are
                // for the text the cut leaves out, so they stay out too, as
                // in a one-row cut.
                const kept = display_width.wrapCutIgnoringAnsi(remaining, content_width);
                const chunk = display_width.withoutTrailingSequences(kept);
                if (display_width.visibleWidthIgnoringAnsi(chunk) == 0) {
                    // No character fits before the marker, so this row
                    // draws only the marker, as on the other branch.
                    try endRowsAboveMarker(alloc, &out);
                    try appendStaticActivityLine(alloc, &out, prefix, continuation_indent_width, "", cut.first, row, cut.drawn_len);
                } else {
                    try appendStaticActivityLine(alloc, &out, prefix, continuation_indent_width, chunk, cut.first, row, cut.drawn_len);
                    try transcript_blocks.appendStyleEnds(alloc, &out, chunk, kept[chunk.len..]);
                    // A link that the text leaves open would take in the
                    // marker, so it closes first.
                    if (transcript_blocks.linkOpenAfter(row[0 .. cut.drawn_len + chunk.len])) {
                        try out.appendSlice(alloc, transcript_blocks.link_close);
                    }
                    // The marker draws outside the text's blank-cell styles,
                    // as the indent does.
                    if (hasSgr(out.items)) try out.appendSlice(alloc, blank_cell_styles_off);
                }
                try out.appendSlice(alloc, marker);
            }
        },
        .text => |text| {
            try appendStaticActivityLine(alloc, &out, prefix, continuation_indent_width, text.chunk, text.first, row, text.drawn_len);
            // The styles that the rest after the row ends end on this row.
            if (text.rest.len > 0) {
                try transcript_blocks.appendStyleEnds(alloc, &out, row[0 .. row.len - text.rest.len], text.rest);
            }
        },
    };
    // A link that the label leaves open, or that its rest closes, closes on
    // its last row, so the cells after the label take no link.
    if (transcript_blocks.linkOpenAfter(out.items)) try out.appendSlice(alloc, transcript_blocks.link_close);

    const allocation = try out.toOwnedSlice(alloc);
    return .{ .bytes = allocation, .allocation = allocation };
}

pub fn paintActivityIntoSurface(
    surface: *frame_surface.FrameSurface,
    input: ActivityPaintInput,
) !paint_plan.ActivityPaintResult {
    return switch (surface.plan.activity) {
        .none => .{ .painted = false, .overlay = false },
        .transient_row => |activity| blk: {
            if (activity.tool_row) |tool_row| {
                const tool_label = input.tool_label orelse return error.MissingToolActivityLabel;
                _ = try paintPlannedActivityRow(surface, .{
                    .label = tool_label,
                    .shimmer_pos = input.shimmer_pos,
                    .style = .tool_marker,
                }, tool_row);
            }
            const primary = if (activity.tool_row == null) if (input.tool_label) |tool_label|
                ActivityPaintInput{
                    .label = tool_label,
                    .shimmer_pos = input.shimmer_pos,
                    .style = .tool_marker,
                }
            else
                input else input;
            break :blk try paintPlannedActivityRow(surface, primary, activity.row);
        },
    };
}

fn paintPlannedActivityRow(
    surface: *frame_surface.FrameSurface,
    input: ActivityPaintInput,
    row: u16,
) !paint_plan.ActivityPaintResult {
    if (!surface.plan.activity_band.containsRow(row)) return error.WriteOutsideBand;

    traceSurfaceShimmerPaint(surface, row, input.label);

    const max_rows = surface.plan.activity_band.bottom -| row +| 1;
    const static_status = switch (input.style) {
        .live, .neutral, .warning, .success, .danger => true,
        .thinking, .tool_marker => false,
    };
    const preserve_trailing_context = switch (input.style) {
        .live, .warning, .danger => true,
        .thinking, .tool_marker, .neutral, .success => false,
    };
    const preview = if (static_status)
        try wrappedStaticActivityLabel(
            surface.alloc,
            input.label,
            surface.cols,
            max_rows,
            preserve_trailing_context,
        )
    else
        try activityRowPreview(surface.alloc, input.label, surface.cols);
    defer preview.deinit(surface.alloc);
    var buf: [4096]u8 = undefined;
    const text = switch (input.style) {
        .thinking, .live => writeThinkingBlinkText(
            &buf,
            preview.bytes,
            input.thinking_blink.visible(input.shimmer_pos),
        ),
        .tool_marker => writeToolMarkerBlinkText(&buf, preview.bytes, input.shimmer_pos),
        .neutral => writeStaticStyledText(&buf, preview.bytes, ui_render.dim_style),
        .warning => writeStaticStyledText(&buf, preview.bytes, ui_render.warning_style),
        .success => writeStaticStyledText(&buf, preview.bytes, ui_render.green_style),
        .danger => writeStaticStyledText(&buf, preview.bytes, ui_render.red_style),
    };
    const result = if (static_status and max_rows > 1)
        try surface.writeAnsiBandNoWrap(
            row,
            max_rows,
            text,
            .activity,
            .same_owner,
        )
    else
        try surface.writeAnsiBandNoWrap(
            row,
            1,
            text,
            .activity,
            .same_owner,
        );
    std.debug.assert(result.rows_touched <= max_rows);

    return .{
        .painted = true,
        .overlay = false,
    };
}

fn writeBlinkMarker(writer: *std.Io.Writer, marker: []const u8, visible: bool) !void {
    if (visible) {
        try writer.print("{s}{s}{s}", .{ ui_render.accent_style, marker, ui_render.reset_style });
    } else {
        try writer.writeByte(' ');
    }
}

/// Writes a column-1 blinking `•` marker (or space when dark), `label` with
/// one leading `•` stripped, an optional dim suffix, and `reset_style`.
pub fn writeBlinkLabel(writer: *std.Io.Writer, label: []const u8, marker_visible: bool, dim_sep: []const u8, dim_suffix: []const u8) !void {
    try writeBlinkMarker(writer, activity_status.blink_marker, marker_visible);
    const body = if (std.mem.startsWith(u8, label, activity_status.blink_marker)) label[activity_status.blink_marker.len..] else label;
    try writer.print("{s}{s}", .{ ui_render.permission_auto_style, body });
    if (dim_sep.len > 0 or dim_suffix.len > 0) try writer.print("{s}{s}{s}", .{ ui_render.dim_style, dim_sep, dim_suffix });
    try writer.writeAll(ui_render.reset_style);
}

fn writeThinkingBlinkText(out: []u8, label: []const u8, marker_visible: bool) []const u8 {
    if (!std.mem.startsWith(u8, label, activity_status.blink_marker)) {
        return writeStaticStyledText(out, label, ui_render.dim_style);
    }
    const rest = label[activity_status.blink_marker.len..];
    // The token suffix recedes into the muted gray; the verb and elapsed
    // counter keep the brighter label gray.
    const split = activity_status.blink_marker.len + (std.mem.find(u8, rest, " (↑") orelse rest.len);
    var w: std.Io.Writer = .fixed(out);
    writeBlinkLabel(&w, label[0..split], marker_visible, "", label[split..]) catch return label;
    return w.buffered();
}

test "thinking blink keeps the counter bright and dims only the token suffix" {
    var out: [256]u8 = undefined;
    const result = writeThinkingBlinkText(&out, "• Thinking (5s) (↑10 ↓20)", true);

    const label_idx = std.mem.find(u8, result, "Thinking (5s)") orelse return error.TestUnexpectedResult;
    const dim_idx = std.mem.find(u8, result, ui_render.dim_style) orelse return error.TestUnexpectedResult;
    const tokens_idx = std.mem.find(u8, result, "(↑10 ↓20)") orelse return error.TestUnexpectedResult;
    try std.testing.expect(label_idx < dim_idx);
    try std.testing.expect(dim_idx < tokens_idx);

    const plain = writeThinkingBlinkText(&out, "• Thinking (5s)", true);
    try std.testing.expect(std.mem.find(u8, plain, ui_render.dim_style) == null);
}

fn writeStaticStyledText(out: []u8, label: []const u8, style: []const u8) []const u8 {
    const required = style.len + label.len + ui_render.reset_style.len;
    if (required > out.len) return label;
    var end: usize = 0;
    @memcpy(out[end .. end + style.len], style);
    end += style.len;
    @memcpy(out[end .. end + label.len], label);
    end += label.len;
    @memcpy(out[end .. end + ui_render.reset_style.len], ui_render.reset_style);
    end += ui_render.reset_style.len;
    return out[0..end];
}

test "activity status styles paint static colored text" {
    var buf: [128]u8 = undefined;
    const result = writeStaticStyledText(&buf, "⚠ API error", ui_render.warning_style);
    var expected_buf: [128]u8 = undefined;
    const expected = std.mem.print(
        &expected_buf,
        "{s}⚠ API error{s}",
        .{ ui_render.warning_style, ui_render.reset_style },
    ) catch return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(expected, result);
}

fn writeToolMarkerBlinkText(out: []u8, label: []const u8, shimmer_pos: i16) []const u8 {
    var marker_start: usize = 0;
    while (marker_start < label.len and label[marker_start] == 0x1b) {
        const ansi_end = display_width.ansiSequenceEnd(label, marker_start);
        if (ansi_end <= marker_start) break;
        marker_start = ansi_end;
    }
    const marker_unit = display_width.displayUnitAt(label, marker_start);
    if (marker_unit.byte_len == 0) return label;
    const marker_end = @min(marker_start + marker_unit.byte_len, label.len);
    const marker = label[marker_start..marker_end];
    if (!std.mem.eql(u8, marker, "●") and !std.mem.eql(u8, marker, "└")) return label;

    var marker_buf: [64]u8 = undefined;
    var marker_writer: std.Io.Writer = .fixed(&marker_buf);
    writeBlinkMarker(&marker_writer, marker, render_request.markerBlinkVisible(shimmer_pos)) catch return label;
    const animated_marker = marker_writer.buffered();
    const prefix = label[0..marker_start];
    const suffix = label[marker_end..];
    const required = prefix.len * 2 + animated_marker.len + suffix.len + ui_render.reset_style.len;
    if (required > out.len) return label;

    var end: usize = 0;
    @memcpy(out[end .. end + prefix.len], prefix);
    end += prefix.len;
    @memcpy(out[end .. end + animated_marker.len], animated_marker);
    end += animated_marker.len;
    @memcpy(out[end .. end + prefix.len], prefix);
    end += prefix.len;
    @memcpy(out[end .. end + suffix.len], suffix);
    end += suffix.len;
    @memcpy(out[end .. end + ui_render.reset_style.len], ui_render.reset_style);
    end += ui_render.reset_style.len;
    return out[0..end];
}

test "tool marker shimmer accepts the minimal final connector" {
    var out: [256]u8 = undefined;
    const result = writeToolMarkerBlinkText(&out, "└ Running zig build", 0);
    try std.testing.expect(std.mem.find(u8, result, "Running zig build") != null);
    try std.testing.expect(!std.mem.eql(u8, result, "└ Running zig build"));

    const unchanged = writeToolMarkerBlinkText(&out, "├ Read runtime.zig", 0);
    try std.testing.expectEqualStrings("├ Read runtime.zig", unchanged);
}

test "blink marker helpers preserve exact ANSI output and avoid truncation" {
    const alloc = std.testing.allocator;
    const a = ui_render.accent_style;
    const p = ui_render.permission_auto_style;
    const d = ui_render.dim_style;
    const r = ui_render.reset_style;
    var out: [256]u8 = undefined;
    var exp_buf: [256]u8 = undefined;

    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, "{s}•{s}{s} Thinking{s}", .{ a, r, p, r }), writeThinkingBlinkText(&out, "• Thinking", true));
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, " {s} Thinking{s}", .{ p, r }), writeThinkingBlinkText(&out, "• Thinking", false));
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, " {s} Thinking (5s){s} (↑1){s}", .{ p, d, r }), writeThinkingBlinkText(&out, "• Thinking (5s) (↑1)", false));
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, "{s}•{s}{s}• double{s}", .{ a, r, p, r }), writeThinkingBlinkText(&out, "•• double", true));
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, "{s}Waiting{s}", .{ d, r }), writeThinkingBlinkText(&out, "Waiting", true));
    var tiny: [4]u8 = undefined;
    try std.testing.expectEqualStrings("• Thinking", writeThinkingBlinkText(&tiny, "• Thinking", true));

    try std.testing.expect(render_request.markerBlinkVisible(0) and !render_request.markerBlinkVisible(2));
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, "{s}●{s} Run{s}", .{ a, r, r }), writeToolMarkerBlinkText(&out, "● Run", 0));
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, "  Run{s}", .{r}), writeToolMarkerBlinkText(&out, "● Run", 2));
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, "\x1b[36m{s}└{s}\x1b[36m Sub{s}", .{ a, r, r }), writeToolMarkerBlinkText(&out, "\x1b[36m└ Sub", 0));
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, "\x1b[36m \x1b[36m Sub{s}", .{r}), writeToolMarkerBlinkText(&out, "\x1b[36m└ Sub", 2));

    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    try writeBlinkLabel(&w.writer, "• Waiting", true, "", "");
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, "{s}•{s}{s} Waiting{s}", .{ a, r, p, r }), w.written());
    try std.testing.expect(std.mem.find(u8, w.written(), d) == null);
    w.clearRetainingCapacity();
    try writeBlinkLabel(&w.writer, "• Waiting", false, "", "");
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, " {s} Waiting{s}", .{ p, r }), w.written());
    try std.testing.expect(std.mem.find(u8, w.written(), d) == null);
    w.clearRetainingCapacity();
    try writeBlinkLabel(&w.writer, "• Waiting", false, " · ", "Ran 1");
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, " {s} Waiting{s} · Ran 1{s}", .{ p, d, r }), w.written());
    w.clearRetainingCapacity();
    try writeBlinkLabel(&w.writer, "Waiting", true, " · ", "");
    try std.testing.expectEqualStrings(try std.mem.print(&exp_buf, "{s}•{s}{s}Waiting{s} · {s}", .{ a, r, p, d, r }), w.written());

    const long_summary: [5000]u8 = @splat('x');
    w.clearRetainingCapacity();
    try writeBlinkLabel(&w.writer, activity_status.wait_status_prefix, true, " · ", &long_summary);
    const expected_long = try std.mem.concat(alloc, u8, &.{ a, "•", r, p, " Waiting on ", d, " · ", &long_summary, r });
    defer alloc.free(expected_long);
    try std.testing.expect(w.written().len > 4096);
    try std.testing.expectEqualStrings(expected_long, w.written());
}

test "blink label fuzz: fixed seed preserves marker column and closes dim style" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(20261229);
    const rng = prng.random();
    const seps = [_][]const u8{ "", " · ", " " };
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(alloc);
    var label_buf: [24]u8 = undefined;
    var suffix_buf: [16]u8 = undefined;

    for (0..100) |_| {
        const lit = rng.boolean();
        const starts_with_dot = rng.boolean();
        const word_len = rng.intRangeAtMost(usize, 1, 16);
        const prefix = if (starts_with_dot) activity_status.blink_marker ++ " " else " ";
        @memcpy(label_buf[0..prefix.len], prefix);
        for (0..word_len) |i| label_buf[prefix.len + i] = rng.intRangeAtMost(u8, 'a', 'z');
        const label = label_buf[0 .. prefix.len + word_len];
        const dim_sep = seps[rng.uintLessThan(usize, seps.len)];
        const suffix_len = rng.intRangeAtMost(usize, 0, suffix_buf.len);
        for (0..suffix_len) |i| suffix_buf[i] = rng.intRangeAtMost(u8, 'a', 'z');
        const dim_suffix = suffix_buf[0..suffix_len];

        w.clearRetainingCapacity();
        try writeBlinkLabel(&w.writer, label, lit, dim_sep, dim_suffix);
        const raw = w.written();
        try std.testing.expect(std.mem.endsWith(u8, raw, ui_render.reset_style));
        if (dim_sep.len > 0 or dim_suffix.len > 0) {
            const dim_idx = std.mem.find(u8, raw, ui_render.dim_style) orelse return error.TestUnexpectedResult;
            try std.testing.expect(dim_idx + ui_render.dim_style.len <= raw.len - ui_render.reset_style.len);
        } else {
            try std.testing.expect(std.mem.find(u8, raw, ui_render.dim_style) == null);
        }

        plain.clearRetainingCapacity();
        try appendWithoutSequences(alloc, &plain, raw);
        const col1 = if (lit) activity_status.blink_marker else " ";
        try std.testing.expect(std.mem.startsWith(u8, plain.items, col1));
        const after_col1 = plain.items[col1.len..];
        try std.testing.expectEqual(@as(u8, ' '), after_col1[0]);
        try std.testing.expectEqual(label[prefix.len], after_col1[1]);
        try std.testing.expectEqualStrings(dim_suffix, plain.items[plain.items.len - dim_suffix.len ..]);
    }

    var lit_col1_buf: [64]u8 = undefined;
    var dark_col1_buf: [64]u8 = undefined;
    const lit_col1 = try std.mem.print(&lit_col1_buf, "{s}{s}{s}", .{ ui_render.accent_style, activity_status.blink_marker, ui_render.reset_style });
    const dark_col1 = try std.mem.print(&dark_col1_buf, " {s}", .{ui_render.permission_auto_style});
    var full_buf: [256]u8 = undefined;
    var short_buf: [256]u8 = undefined;
    const broken = [_][]const u8{ "", "•", "•••", "• ", "\x1b[31m", "\x1b]", "\xff\xfe", "\x00", "\t\r\n" };
    var rand_buf: [24]u8 = undefined;
    for (0..broken.len + 32) |idx| {
        const sample = if (idx < broken.len) broken[idx] else blk: {
            const n = rng.intRangeAtMost(usize, 0, rand_buf.len);
            rng.bytes(rand_buf[0..n]);
            break :blk rand_buf[0..n];
        };
        for ([_]bool{ true, false }) |lit| {
            w.clearRetainingCapacity();
            try writeBlinkLabel(&w.writer, sample, lit, "", "");
            try std.testing.expect(std.mem.startsWith(u8, w.written(), if (lit) lit_col1 else dark_col1));
            try std.testing.expect(std.mem.endsWith(u8, w.written(), ui_render.reset_style));
            const full = writeThinkingBlinkText(&full_buf, sample, lit);
            try std.testing.expect(full.len > sample.len);
            try std.testing.expectEqualStrings(sample, writeThinkingBlinkText(short_buf[0..0], sample, lit));
            try std.testing.expectEqualStrings(sample, writeThinkingBlinkText(short_buf[0 .. full.len - 1], sample, lit));
        }
    }
}

fn traceSurfaceShimmerPaint(surface: *const frame_surface.FrameSurface, row: u16, label: []const u8) void {
    debug_trace.logf(
        "paint",
        surface_shimmer_paint_trace_fmt,
        .{
            row,
            if (row >= 1 and row <= surface.rows) "true" else "false",
            if (surface.plan.footer_band.containsRow(row)) "true" else "false",
            label.len,
            std.hash.Wyhash.hash(0, label),
        },
    );
}

fn testPlan(
    activity: render_engine.activity_overlay.ActivityPlacement,
    activity_band: paint_plan.FrameBand,
) paint_plan.PaintPlan {
    return .{
        .layout = .{
            .rows = 6,
            .cols = 32,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 5,
        },
        .viewport = .{
            .top_row = 2,
            .bottom_row = 4,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 1,
            .last_visible_row = 3,
        },
        .footer = .{
            .top = 5,
            .top_divider = 5,
            .banner = 5,
            .banner_active = false,
            .input_base = 5,
            .picker_divider = 5,
            .picker_start = 6,
            .bottom_divider = 5,
            .hint = 6,
            .total_rows = 2,
        },
        .activity = activity,
        .preserved_band = .{ .top = 1, .bottom = 1, .owner = .preserved_shell },
        .transcript_band = .{ .top = 2, .bottom = 4, .owner = .transcript },
        .activity_band = activity_band,
        .footer_band = .{ .top = 5, .bottom = 6, .owner = .footer },
        .invalidation = paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = 5, .col = 1, .visible = true },
    };
}

fn testSurface(plan: paint_plan.PaintPlan) !struct {
    shadow: vt_emulator.Grid,
    surface: frame_surface.FrameSurface,
} {
    var shadow = try vt_emulator.Grid.init(std.testing.allocator, plan.layout.cols, plan.layout.rows);
    errdefer shadow.deinit();
    try shadow.feed("\x1b[1;1Hshell");

    var surface = try frame_surface.FrameSurface.initFromShadow(std.testing.allocator, plan, shadow);
    errdefer surface.deinit();
    return .{ .shadow = shadow, .surface = surface };
}

test "activity surface painter writes transient activity only on planned row" {
    var fixtures = try testSurface(testPlan(
        .{ .transient_row = .{ .row = 4, .gap_above_rows = 0 } },
        .{ .top = 4, .bottom = 4, .owner = .activity },
    ));
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();

    const result = try paintActivityIntoSurface(&fixtures.surface, .{ .label = "thinking", .shimmer_pos = 0 });

    try std.testing.expect(result.painted);
    try std.testing.expect(!result.overlay);
    try std.testing.expectEqual(@as(u21, 't'), fixtures.surface.cellAt(4, 1).?.codepoint);
    try std.testing.expectEqual(paint_plan.CellOwner.activity, fixtures.surface.cellAt(4, 1).?.owner);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(3, 1).?.codepoint);
    try std.testing.expectEqual(paint_plan.CellOwner.transcript, fixtures.surface.cellAt(3, 1).?.owner);
    try std.testing.expectEqual(paint_plan.CellOwner.footer, fixtures.surface.cellAt(5, 1).?.owner);
}

test "activity surface painter clamps long transient label to one row" {
    var plan = testPlan(
        .{ .transient_row = .{ .row = 4, .gap_above_rows = 0 } },
        .{ .top = 4, .bottom = 4, .owner = .activity },
    );
    plan.layout.cols = 8;
    var fixtures = try testSurface(plan);
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();

    const result = try paintActivityIntoSurface(&fixtures.surface, .{
        .label = "abcdefghijklmnopqrstuvwxyz",
        .shimmer_pos = -8,
    });

    try std.testing.expect(result.painted);
    try std.testing.expectEqual(@as(u21, 'a'), fixtures.surface.cellAt(4, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, '.'), fixtures.surface.cellAt(4, 6).?.codepoint);
    try std.testing.expectEqual(@as(u21, '.'), fixtures.surface.cellAt(4, 7).?.codepoint);
    try std.testing.expectEqual(@as(u21, '.'), fixtures.surface.cellAt(4, 8).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(5, 1).?.codepoint);
    try std.testing.expectEqual(paint_plan.CellOwner.footer, fixtures.surface.cellAt(5, 1).?.owner);
}

test "activity surface painter wraps static status labels under marker" {
    var plan = testPlan(
        .{ .transient_row = .{ .row = 3, .row_count = 3, .gap_above_rows = 0 } },
        .{ .top = 3, .bottom = 5, .owner = .activity },
    );
    plan.layout.rows = 7;
    plan.layout.cols = 42;
    plan.footer_band = .{ .top = 6, .bottom = 7, .owner = .footer };
    plan.footer.top = 6;
    plan.footer.top_divider = 6;
    plan.footer.banner = 6;
    plan.footer.input_base = 6;
    plan.footer.picker_divider = 6;
    plan.footer.picker_start = 7;
    plan.footer.bottom_divider = 6;
    plan.footer.hint = 7;

    var fixtures = try testSurface(plan);
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();

    const result = try paintActivityIntoSurface(&fixtures.surface, .{
        .label = "⚠ API access denied · HTTP 403 · Provider: wafer · Your team has restricted access to this provider. Contact the owner of the account.",
        .shimmer_pos = -8,
        .style = .danger,
    });

    try std.testing.expect(result.painted);
    try std.testing.expectEqual(@as(u21, '⚠'), fixtures.surface.cellAt(3, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(4, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(4, 2).?.codepoint);
    try std.testing.expect(fixtures.surface.cellAt(4, 3).?.codepoint != ' ');
    try std.testing.expectEqual(paint_plan.CellOwner.activity, fixtures.surface.cellAt(5, 1).?.owner);
    try std.testing.expectEqual(paint_plan.CellOwner.footer, fixtures.surface.cellAt(6, 1).?.owner);
    try fixtures.surface.validate();
}

test "static status truncation preserves recovery action and attempt suffix" {
    const preview = try wrappedStaticActivityLabel(
        std.testing.allocator,
        "⚠ Provider unavailable · no_available_providers: No providers are currently available · retrying request in 4s · attempt 4/10",
        32,
        3,
        true,
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.startsWith(u8, preview.bytes, "⚠ Provider unavailable ·"));
    try std.testing.expect(std.mem.find(u8, preview.bytes, "no_available_providers:") != null);
    try std.testing.expect(std.mem.find(u8, preview.bytes, "...") != null);
    try std.testing.expect(std.mem.endsWith(u8, preview.bytes, "attempt 4/10"));

    var lines = std.mem.splitScalar(u8, preview.bytes, '\n');
    var line_count: usize = 0;
    while (lines.next()) |line| {
        line_count += 1;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 32);
    }
    try std.testing.expectEqual(@as(usize, 3), line_count);
}

test "activity label cuts close a link that the cut leaves open before the marker" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://example.com\x1b\\";
    const close = "\x1b]8;;\x1b\\";

    // One row: the cut comes inside the link.
    const one_row = try previewActivityRowLabel(alloc, "\u{2022} " ++ link ++ "aaaaaaaaaaaaaaaa" ++ close, 10);
    defer one_row.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2022} " ++ link ++ "aaaaa" ++ close ++ "...", one_row.bytes);
    // The cut falls right where the link opens: the link is the text the
    // cut leaves out, so it neither opens nor closes before the marker.
    const at_link = try previewActivityRowLabel(alloc, "\u{2022} aaaaa" ++ link ++ "bbbb" ++ close, 10);
    defer at_link.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2022} aaaaa...", at_link.bytes);

    // The last of 2 rows ends inside the link that the first row opened. The
    // link closes before the break and opens again after the indent.
    const leading = try wrappedStaticActivityLabel(alloc, "\u{2713} " ++ link ++ "aaaa bbbb cccc dddd eeee" ++ close, 10, 2, false);
    defer leading.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2713} " ++ link ++ "aaaa" ++ close ++ "\n  " ++ link ++ "bbbb" ++ close ++ "...", leading.bytes);

    // The last row's cut falls inside a word, right where a link or a style
    // opens: it is for the text the cut leaves out, so it stays out.
    const at_last_row_link = try wrappedStaticActivityLabel(alloc, "\u{2713} aaaa bbbbb" ++ link ++ "cccc" ++ close, 10, 2, false);
    defer at_last_row_link.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2713} aaaa\n  bbbbb...", at_last_row_link.bytes);
    const at_last_row_style = try wrappedStaticActivityLabel(alloc, "\u{2713} aaaa bbbbb\x1b[1mcccc\x1b[22m", 10, 2, false);
    defer at_last_row_style.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2713} aaaa\n  bbbbb...", at_last_row_style.bytes);
    // A link that closes right before the space the last row breaks at still
    // closes before the marker.
    const closes_at_break = try wrappedStaticActivityLabel(alloc, "\u{2713} aaaa " ++ link ++ "bbbb" ++ close ++ " cccc dddd", 10, 2, false);
    defer closes_at_break.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2713} aaaa\n  " ++ link ++ "bbbb" ++ close ++ "...", closes_at_break.bytes);

    // The marker comes before the kept end, after a row that left the link
    // open. The link closes at that row's end, so the indent and the marker
    // are out of it. The kept end is still inside the link, so it opens again,
    // and the label never closes it, so it closes at the end.
    const trailing = try wrappedStaticActivityLabel(alloc, "\u{26a0} " ++ link ++ "aaaa bbbb cccc dddd eeee ffff", 10, 2, true);
    defer trailing.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} " ++ link ++ "aaaa" ++ close ++ "\n  ..." ++ link ++ " ffff" ++ close, trailing.bytes);

    // The link closes in the kept end, so the end opens it again up to there.
    const closes_in_end = try wrappedStaticActivityLabel(alloc, "\u{26a0} " ++ link ++ "aaaa bbbb cccc dddd eeee ff" ++ close ++ "ff", 10, 2, true);
    defer closes_in_end.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} " ++ link ++ "aaaa" ++ close ++ "\n  ..." ++ link ++ " ff" ++ close ++ "ff", closes_in_end.bytes);

    // A link that opens in the kept end opens there, as in the label.
    const opens_in_end = try wrappedStaticActivityLabel(alloc, "\u{26a0} aaaa bbbb cccc dddd eeee f" ++ link ++ "fff", 10, 2, true);
    defer opens_in_end.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} aaaa\n  ... f" ++ link ++ "fff" ++ close, opens_in_end.bytes);

    // The link the kept end opens is the one open where it starts, in the
    // label: here one that opens in the part the cut leaves out...
    const opens_in_middle = try wrappedStaticActivityLabel(alloc, "\u{26a0} aaaa bbbb " ++ link ++ "cccc dddd eeee ffff", 10, 2, true);
    defer opens_in_middle.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} aaaa\n  ..." ++ link ++ " ffff" ++ close, opens_in_middle.bytes);
    // ...and one that takes the place of the drawn row's link there.
    const other = "\x1b]8;;https://other.example\x1b\\";
    const replaced_in_middle = try wrappedStaticActivityLabel(alloc, "\u{26a0} " ++ link ++ "aaaa bbbb " ++ other ++ "cccc dddd eeee ffff", 10, 2, true);
    defer replaced_in_middle.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} " ++ link ++ "aaaa" ++ close ++ "\n  ..." ++ other ++ " ffff" ++ close, replaced_in_middle.bytes);

    // The link opens again with its own parameters and terminator.
    const bel_trailing_link = "\x1b]8;id=1;https://example.com\x07";
    const bel_trailing = try wrappedStaticActivityLabel(alloc, "\u{26a0} " ++ bel_trailing_link ++ "aaaa bbbb cccc dddd eeee ffff", 10, 2, true);
    defer bel_trailing.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} " ++ bel_trailing_link ++ "aaaa" ++ close ++ "\n  ..." ++ bel_trailing_link ++ " ffff" ++ close, bel_trailing.bytes);

    // At 5 columns the last row has room for the marker alone, so no kept
    // end is drawn and no link opens after the marker.
    const narrow = try wrappedStaticActivityLabel(alloc, "\u{26a0} " ++ link ++ "aaaa bbbb cccc", 5, 2, true);
    defer narrow.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} " ++ link ++ "aaa" ++ close ++ "\n  ...", narrow.bytes);

    // At 6 columns the kept end has room for 1 column, so a 2-column last
    // character stays out, and what comes after it draws nothing: a link
    // that opens, a link that closes, or a combining mark. None of it comes
    // after the marker.
    const opens_after_wide = try wrappedStaticActivityLabel(alloc, "\u{26a0} aaaa bbbb \u{6f22}" ++ link, 6, 2, true);
    defer opens_after_wide.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} aaaa\n  ...", opens_after_wide.bytes);
    const closes_after_wide = try wrappedStaticActivityLabel(alloc, "\u{26a0} " ++ link ++ "aaaa bbbb \u{6f22}" ++ close, 6, 2, true);
    defer closes_after_wide.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} " ++ link ++ "aaaa" ++ close ++ "\n  ...", closes_after_wide.bytes);
    const mark_after_wide = try wrappedStaticActivityLabel(alloc, "\u{26a0} aaaa bbbb \u{6f22}\u{0301}", 6, 2, true);
    defer mark_after_wide.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} aaaa\n  ...", mark_after_wide.bytes);
    // A mark whose character the cut left out stays out with it, also when
    // the kept end draws text after it.
    const mark_then_text = try wrappedStaticActivityLabel(alloc, "\u{26a0} aaaa bbbb \u{6f22}\u{0301}x", 6, 2, true);
    defer mark_then_text.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} aaaa\n  ...x", mark_then_text.bytes);

    // The row above the marker ends with a link or a style that opens for
    // the text after its break, which the cut leaves out: neither is written,
    // so the indent and the marker stay out of them. Both are on in the kept
    // end, so both open again for it.
    const opens_at_break = try wrappedStaticActivityLabel(alloc, "\u{26a0} aaaa" ++ link ++ " bbbb cccc dddd", 10, 2, true);
    defer opens_at_break.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} aaaa\n  ..." ++ link ++ " dddd" ++ close, opens_at_break.bytes);
    const style_at_break = try wrappedStaticActivityLabel(alloc, "\u{26a0} aaaa\x1b[1m bbbb cccc dddd", 10, 2, true);
    defer style_at_break.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} aaaa\n  ...\x1b[1m dddd", style_at_break.bytes);

    // A link closed before the cut gets no second close.
    const closed = try previewActivityRowLabel(alloc, "\u{2022} " ++ link ++ "aa" ++ close ++ " bbbbbbbbbbbb", 10);
    defer closed.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2022} " ++ link ++ "aa" ++ close ++ " bb...", closed.bytes);

    // The link opens in the last row's own text, so the rows above do not
    // show it, and it is still open at the cut.
    const own_row = try wrappedStaticActivityLabel(alloc, "\u{2713} aaaa b" ++ link ++ "bbb cccc dddd eeee", 10, 2, false);
    defer own_row.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2713} aaaa\n  b" ++ link ++ "bbb" ++ close ++ "...", own_row.bytes);

    // The link closes in the part that the cut leaves out, but it is open
    // where the marker goes, so it still closes before the marker.
    const middle = try wrappedStaticActivityLabel(alloc, "\u{26a0} " ++ link ++ "aaaa bbbb cccc" ++ close ++ " dddd eeee ffff", 10, 2, true);
    defer middle.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} " ++ link ++ "aaaa" ++ close ++ "\n  ... ffff", middle.bytes);

    // A link with parameters that ends in BEL instead of ST.
    const bel_link = "\x1b]8;id=1;https://example.com\x07";
    const bel = try previewActivityRowLabel(alloc, "\u{2022} " ++ bel_link ++ "aaaaaaaaaaaaaaaa", 10);
    defer bel.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2022} " ++ bel_link ++ "aaaaa" ++ close ++ "...", bel.bytes);
}

test "a cut activity label draws no character wider than the room before its marker" {
    const alloc = std.testing.allocator;
    // At 6 columns the last row has 1 column before "...", and "漢" takes 2.
    const wide = try wrappedStaticActivityLabel(alloc, "\u{2713} aaaa \u{6f22}\u{5b57}\u{6f22}\u{5b57}", 6, 2, false);
    defer wide.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2713} aaaa\n  ...", wide.bytes);
    var rows = std.mem.splitScalar(u8, wide.bytes, '\n');
    while (rows.next()) |row| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= 6);

    // A narrow character that fits still comes before the marker.
    const narrow = try wrappedStaticActivityLabel(alloc, "\u{2713} aaaa bcdefghij", 6, 2, false);
    defer narrow.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2713} aaaa\n  b...", narrow.bytes);
}

test "a wrapped activity label that starts with a wide character fits every row in 1 to 8 columns" {
    const alloc = std.testing.allocator;
    const labels = [_][]const u8{
        "\u{6f22} aaaa bbbb cccc",
        "\u{6f22} \u{5b57}\u{6f22}\u{5b57}\u{6f22} dd",
        "\u{6f22}\u{5b57}\u{6f22}\u{5b57}\u{6f22}\u{5b57}",
        "\u{1F44D} done \u{6f22}\u{5b57} more",
        "\u{2713} \u{6f22}\u{5b57}\u{6f22}\u{5b57} ee",
    };
    for (labels) |label| for ([_]u16{ 2, 3 }) |max_rows| for ([_]bool{ false, true }) |keep_end| {
        var cols: u16 = 1;
        while (cols <= 8) : (cols += 1) {
            const wrapped = try wrappedStaticActivityLabel(alloc, label, cols, max_rows, keep_end);
            defer wrapped.deinit(alloc);
            errdefer std.debug.print("label {s} at {d} columns, {d} rows, keep_end={}: {s}\n", .{ label, cols, max_rows, keep_end, wrapped.bytes });
            var rows = std.mem.splitScalar(u8, wrapped.bytes, '\n');
            var count: usize = 0;
            while (rows.next()) |row| {
                count += 1;
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= cols);
            }
            try std.testing.expect(count <= max_rows);
        }
    };
    // An indent that would leave a wide character no room goes, so each row
    // still draws one, and the marker ends the last.
    const narrow = try wrappedStaticActivityLabel(alloc, "\u{6f22}\u{5b57}\u{6f22}\u{5b57}\u{6f22}\u{5b57}", 2, 3, false);
    defer narrow.deinit(alloc);
    try std.testing.expectEqualStrings("\u{6f22}\n\u{5b57}\n..", narrow.bytes);
    // At 4 columns the marker of `漢 ` and its indent leave no room for a
    // wide character, so the label wraps as plain text.
    const four = try wrappedStaticActivityLabel(alloc, "\u{6f22} \u{5b57}\u{6f22} dd", 4, 3, false);
    defer four.deinit(alloc);
    try std.testing.expectEqualStrings("\u{6f22}\n \u{5b57}\n ...", four.bytes);
}

test "a wrapped activity label at 1 column writes no row that draws nothing" {
    const alloc = std.testing.allocator;
    const Case = struct { label: []const u8, drawn: []const u8 };
    const cases = [_]Case{
        .{ .label = "\x1b[0m\t\x1b[4mde\x1b[22m", .drawn = "de" },
        .{ .label = "abc\x1b]8;id=k1;https://a.example\x1b\\  \u{200d}\t", .drawn = "abc" },
        .{ .label = "a  \x1b[1m\x1b]8;id=k1;https://a.example\x1b\\\t\nmore", .drawn = "a" },
        .{ .label = "\x1b]8;id=k1;https://a.example\x1b\\a  \x1b]8;;\x07\x1b[0m\n", .drawn = "a" },
        // A tab and a character too wide for the row: only the marker draws.
        .{ .label = "\t\u{4e2d}\r", .drawn = "." },
        .{ .label = "ab cd", .drawn = "abcd" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |keep_end| {
        const wrapped = try wrappedStaticActivityLabel(alloc, case.label, 1, 16, keep_end);
        defer wrapped.deinit(alloc);
        errdefer std.debug.print("label {f}, keep_end={}: {f}\n", .{ std.zig.fmtString(case.label), keep_end, std.zig.fmtString(wrapped.bytes) });
        var rows = std.mem.splitScalar(u8, wrapped.bytes, '\n');
        var count: usize = 0;
        while (rows.next()) |row| {
            count += 1;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) == 1);
        }
        try std.testing.expectEqual(case.drawn.len, count);

        const fed = try std.mem.replaceOwned(u8, alloc, wrapped.bytes, "\n", "\r\n");
        defer alloc.free(fed);
        var grid = try vt_emulator.Grid.init(alloc, 1, 20);
        defer grid.deinit();
        try grid.feed(fed);
        for (case.drawn, 1..) |byte, row| {
            try std.testing.expectEqual(@as(u21, byte), grid.cellAt(@intCast(row), 1).?.codepoint);
        }
    };
}

test "a wrapped activity label draws no row for a zero-width character that a break leaves alone" {
    const alloc = std.testing.allocator;
    const Case = struct { label: []const u8, cols: u16, drawn: []const u8 };
    const cases = [_]Case{
        .{ .label = "\u{2022} a \u{301} b", .cols = 3, .drawn = "\u{2022} a\n  b" },
        .{ .label = "\u{2022} a \u{301}\u{302}  \u{200b} b", .cols = 3, .drawn = "\u{2022} a\n  b" },
        .{ .label = "\u{2022} aaaaaaaaaa \u{301} bbbbbbbbbb", .cols = 12, .drawn = "\u{2022} aaaaaaaaaa\n  bbbbbbbbbb" },
        // At the label's start, after its marker or with none.
        .{ .label = "\u{2022} \u{301} bbbbbb", .cols = 5, .drawn = "\u{2022} bbb\n  bbb" },
        .{ .label = "\u{301} abc def", .cols = 3, .drawn = "abc\n de\n f" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |keep_end| {
        const wrapped = try wrappedStaticActivityLabel(alloc, case.label, case.cols, 4, keep_end);
        defer wrapped.deinit(alloc);
        errdefer std.debug.print("label {f} at {d} columns, keep_end={}: {f}\n", .{ std.zig.fmtString(case.label), case.cols, keep_end, std.zig.fmtString(wrapped.bytes) });
        try std.testing.expectEqualStrings(case.drawn, wrapped.bytes);
        try std.testing.expectEqual(std.mem.count(u8, case.drawn, "\n") + 1, staticActivityLabelRows(case.label, case.cols, 4));
    };
    // At every width each row draws a character of the label.
    for (cases) |case| for (1..41) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        const wrapped = try wrappedStaticActivityLabel(alloc, case.label, cols, 16, false);
        defer wrapped.deinit(alloc);
        errdefer std.debug.print("label {f} at {d} columns: {f}\n", .{ std.zig.fmtString(case.label), cols, std.zig.fmtString(wrapped.bytes) });
        var rows = std.mem.splitScalar(u8, wrapped.bytes, '\n');
        while (rows.next()) |row| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(std.mem.trim(u8, row, " ")) > 0);
        }
    };
}

test "the activity band holds as many rows as a static status label paints, at every width" {
    const alloc = std.testing.allocator;
    const render_input = @import("../footer/render_input.zig");
    const labels = [_][]const u8{
        "\x1b[0m\t\x1b[4mde\x1b[22m",
        "a  \x1b[1m\x1b]8;id=k1;https://a.example\x1b\\\t",
        "abc\x1b]8;id=k1;https://a.example\x1b\\  \u{200d}\t",
        "\x1b]8;id=k1;https://a.example\x1b\\a  \x1b]8;;\x07\x1b[0m\n",
        "\t\u{4e2d}\r",
        "\x1b  bcde",
        // Only the first line of a label draws.
        "\u{26a0} short\nand a long second line of text",
        // A marker that leaves no room for a wide character draws no indent.
        "\u{2713} \u{6f22}\u{5b57}\u{6f22}\u{5b57} ee",
        "\u{6f22} \u{5b57}\u{6f22} dd",
        "\u{6f22}\u{5b57}\u{6f22}\u{5b57}\u{6f22}\u{5b57}",
        "\u{26a0} Add credits at \x1b]8;;https://fx.sh/billing\x1b\\fx.sh/billing \x1b]8;;\x1b\\or switch the model now",
        "\u{25cf} \x1b[7mfirst word second word third word",
        "ab cd",
        // Wider than its rows only by the spaces at its end.
        "\u{26a0} Error  ",
        "\u{26a0} Error \u{0301}",
        "\u{26a0} aaaa bbbbb  ",
        // Zero-width characters that a break leaves alone.
        "\u{2022} a \u{301} b",
        "\u{2022} aaaaaaaaaa \u{301} bbbbbbbbbb",
        "\u{2022} \u{301} bbbbbb",
        "\u{301} abc def",
    };
    const max_rows = render_input.max_static_status_activity_rows;
    for (labels) |label| for ([_]bool{ false, true }) |keeps_end| for (1..41) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        // A danger status keeps the label's end, a neutral one its start.
        const band_rows = render_input.activityProjectionRows(.{ .turn_thinking = .{
            .label = label,
            .tone = if (keeps_end) .danger else .neutral,
        } }, cols);
        const painted = try wrappedStaticActivityLabel(alloc, label, cols, max_rows, keeps_end);
        defer painted.deinit(alloc);
        errdefer std.debug.print("label {f} at {d} columns, keeps end {}: band of {d} rows, painted {f}\n", .{
            std.zig.fmtString(label), cols, keeps_end, band_rows, std.zig.fmtString(painted.bytes),
        });
        try std.testing.expectEqual(std.mem.count(u8, painted.bytes, "\n") + 1, band_rows);
        // The painter gets the band's rows, and draws the same rows in them.
        const fitted = try wrappedStaticActivityLabel(alloc, label, cols, band_rows, keeps_end);
        defer fitted.deinit(alloc);
        try std.testing.expectEqualStrings(painted.bytes, fitted.bytes);
    };
}

test "the activity band count of a long label reads only the rows the band holds" {
    const alloc = std.testing.allocator;
    const Case = struct { lead: []const u8, cols: []const u16 };
    for ([_]Case{
        .{ .lead = "", .cols = &.{ 20, 40 } },
        // With one column left after the
        // marker, the label's widest character decides whether the marker
        // hangs, so the count reads the label up to its first character as
        // wide as any can be, here the one right after the marker.
        .{ .lead = "\u{65e5} ", .cols = &.{3} },
    }) |case| {
        var reads: [2]usize = undefined;
        for ([_]usize{ 60, 600 }, 0..) |words, index| {
            var label: std.ArrayList(u8) = .empty;
            defer label.deinit(alloc);
            try label.appendSlice(alloc, "\u{26a0} ");
            try label.appendSlice(alloc, case.lead);
            for (0..words) |_| try label.appendSlice(alloc, "word ");
            const before = display_width.unitReadsForTest();
            for (case.cols) |cols| try std.testing.expectEqual(@as(u16, 3), staticActivityLabelRows(label.items, cols, 3));
            reads[index] = display_width.unitReadsForTest() - before;
        }
        errdefer std.debug.print("columns {any}: {d} reads for 60 words, {d} for 600\n", .{ case.cols, reads[0], reads[1] });
        try std.testing.expectEqual(reads[0], reads[1]);
    }
}

test "a one-row activity label reads its text only up to the columns of its row" {
    const alloc = std.testing.allocator;
    var reads: [2]usize = undefined;
    for ([_]usize{ 60, 600 }, 0..) |words, index| {
        var label: std.ArrayList(u8) = .empty;
        defer label.deinit(alloc);
        try label.appendSlice(alloc, "\u{2022} ");
        for (0..words) |_| try label.appendSlice(alloc, "word ");
        const before = display_width.unitReadsForTest();
        const preview = try previewActivityRowLabel(alloc, label.items, 40);
        defer preview.deinit(alloc);
        reads[index] = display_width.unitReadsForTest() - before;
        try std.testing.expect(std.mem.endsWith(u8, preview.bytes, omissionMarker(40)));
    }
    errdefer std.debug.print("{d} reads for 60 words, {d} for 600\n", .{ reads[0], reads[1] });
    try std.testing.expectEqual(reads[0], reads[1]);
}

test "a static label with one column left after its marker reads only what its rows can draw for its widest character" {
    const alloc = std.testing.allocator;
    var reads: [2]usize = undefined;
    for ([_]usize{ 60, 600 }, 0..) |words, index| {
        var label: std.ArrayList(u8) = .empty;
        defer label.deinit(alloc);
        try label.appendSlice(alloc, "\u{26a0} ");
        for (0..words) |_| try label.appendSlice(alloc, "word ");
        const before = display_width.unitReadsForTest();
        const rows = StaticLabelRows.init(label.items, 3, 3);
        reads[index] = display_width.unitReadsForTest() - before;
        try std.testing.expectEqual(@as(usize, 2), rows.continuation_indent_width);
    }
    errdefer std.debug.print("{d} reads for 60 words, {d} for 600\n", .{ reads[0], reads[1] });
    try std.testing.expectEqual(reads[0], reads[1]);
}

// A label with no marker has no marker to drop, so at one column it never
// reads itself for its widest character. With no row limit the bound above
// reads all of it, so this pins that it reads none.
test "a static label with no marker reads nothing for its widest character" {
    const alloc = std.testing.allocator;
    var reads: [2]usize = undefined;
    for ([_]usize{ 60, 600 }, 0..) |words, index| {
        var label: std.ArrayList(u8) = .empty;
        defer label.deinit(alloc);
        for (0..words) |_| try label.appendSlice(alloc, "word ");
        const before = display_width.unitReadsForTest();
        const rows = StaticLabelRows.init(label.items, 1, std.math.maxInt(u16));
        reads[index] = display_width.unitReadsForTest() - before;
        try std.testing.expectEqual(@as(usize, 0), rows.prefix_width);
        try std.testing.expectEqual(@as(usize, 0), rows.continuation_indent_width);
    }
    errdefer std.debug.print("{d} reads for 60 words, {d} for 600\n", .{ reads[0], reads[1] });
    try std.testing.expectEqual(reads[0], reads[1]);
}

// The marker stays unless a character that the rows can draw has
// no room beside it. The spaces that a break drops do not count toward the
// rows' reach, so a wide character after them still drops the marker.
test "a static label keeps its marker unless a wide character its rows reach has no room" {
    const alloc = std.testing.allocator;
    const Case = struct { label: []const u8, keeps_marker: bool };
    var far: std.ArrayList(u8) = .empty;
    defer far.deinit(alloc);
    try far.appendSlice(alloc, "\u{26a0} ");
    try far.appendNTimes(alloc, 'a', 50);
    try far.appendSlice(alloc, "\u{65e5}");
    var after_spaces: std.ArrayList(u8) = .empty;
    defer after_spaces.deinit(alloc);
    try after_spaces.appendSlice(alloc, "\u{26a0} a");
    try after_spaces.appendNTimes(alloc, ' ', 100);
    try after_spaces.appendSlice(alloc, "\u{65e5}");
    for ([_]Case{
        .{ .label = "\u{26a0} a\u{65e5} bbbbbb", .keeps_marker = false },
        .{ .label = after_spaces.items, .keeps_marker = false },
        // Three rows of one column end long before the wide character.
        .{ .label = far.items, .keeps_marker = true },
        .{ .label = "\u{26a0} aaaaaa bbbbbb", .keeps_marker = true },
    }) |case| {
        errdefer std.debug.print("label {f}\n", .{std.zig.fmtString(case.label)});
        const rows = StaticLabelRows.init(case.label, 3, 3);
        try std.testing.expectEqual(case.keeps_marker, rows.prefix_width == 2);
    }
}

// The fit check counts no escape bytes as cells, and at no columns only a
// row that draws no cell fits.
test "a row fits its columns by the cells it draws, and at no columns only when it draws none" {
    const alloc = std.testing.allocator;
    try std.testing.expect(fitsColumns("\x1b[1mab\x1b[22m", 2));
    try std.testing.expect(fitsColumns("\x1b]8;;https://e.x\x1b\\ab\x1b]8;;\x1b\\", 2));
    try std.testing.expect(!fitsColumns("\x1b[1mabc\x1b[22m", 2));
    for ([_][]const u8{ "", "\x1b[1m\x1b[22m", "\u{301}\u{200b}", "\x1b[1m\u{200b}\x1b[22m" }) |row| {
        errdefer std.debug.print("row {f}\n", .{std.zig.fmtString(row)});
        try std.testing.expect(fitsColumns(row, 0));
        const preview = try previewActivityRowLabel(alloc, row, 0);
        defer preview.deinit(alloc);
        try std.testing.expectEqualStrings(row, preview.bytes);
    }
    for ([_][]const u8{ "a", " ", "\x1b[1ma\x1b[22m", "\u{200b}a" }) |row| {
        errdefer std.debug.print("row {f}\n", .{std.zig.fmtString(row)});
        try std.testing.expect(!fitsColumns(row, 0));
        // At no columns the preview draws no cell of the label.
        const preview = try previewActivityRowLabel(alloc, row, 0);
        defer preview.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), display_width.visibleWidthIgnoringAnsi(preview.bytes));
    }
}

const LeftOn = enum { link, link_and_styles };

test "a static status label wider than its rows only by the spaces at its end draws whole" {
    const alloc = std.testing.allocator;
    const Case = struct { label: []const u8, cols: u16, max_rows: u16, want: []const u8 };
    for ([_]Case{
        .{ .label = "\u{26a0} Error ", .cols = 7, .max_rows = 1, .want = "\u{26a0} Error" },
        .{ .label = "\u{26a0} Error \u{0301}", .cols = 7, .max_rows = 1, .want = "\u{26a0} Error" },
        .{ .label = "\u{26a0} aaaa bbbbb  ", .cols = 7, .max_rows = 2, .want = "\u{26a0} aaaa\n  bbbbb" },
        // `wrapStaticActivityRow` in `tests/e2e/tmux-helpers.test.ts` checks
        // this label too.
        .{ .label = "\u{26a0} aaaa bbbbb ccccc  ", .cols = 7, .max_rows = 3, .want = "\u{26a0} aaaa\n  bbbbb\n  ccccc" },
        // One more character that draws still takes the cut.
        .{ .label = "\u{26a0} Error x", .cols = 7, .max_rows = 1, .want = "\u{26a0} Er..." },
        .{ .label = "\u{26a0} aaaa bbbbb x", .cols = 7, .max_rows = 2, .want = "\u{26a0} aaaa\n  bb..." },
    }) |case| {
        errdefer std.debug.print("label {f} at {d} columns, {d} rows\n", .{ std.zig.fmtString(case.label), case.cols, case.max_rows });
        const wrapped = try wrappedStaticActivityLabel(alloc, case.label, case.cols, case.max_rows, false);
        defer wrapped.deinit(alloc);
        try std.testing.expectEqualStrings(case.want, wrapped.bytes);
    }
}

/// Feeds `bytes`, rows that end with a line feed, into a grid of `cols`,
/// and then a `Z` at the start of the next row, and checks that the `Z`
/// takes no link from them, and with `.link_and_styles` no style either. A
/// failed check prints nothing, as its own test expects it to fail.
fn expectNothingLeftOn(alloc: std.mem.Allocator, bytes: []const u8, cols: u16, check: LeftOn) !void {
    const fed = try std.mem.replaceOwned(u8, alloc, bytes, "\n", "\r\n");
    defer alloc.free(fed);
    const rows: u16 = @intCast(std.mem.count(u8, bytes, "\n") + 2);
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    defer grid.deinit();
    try grid.feed(fed);
    try grid.feed("\r\nZ");
    const cell = grid.cellAt(rows, 1).?;
    try std.testing.expect(cell.codepoint == 'Z');
    try std.testing.expect(cell.style.hyperlink_id == 0);
    if (check == .link_and_styles) try std.testing.expect(cell.style.eql(.{}));
}

test "an activity label ends the styles it ends and closes its link on its last row" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;id=k1;https://a.example\x1b\\";
    const labels = [_][]const u8{
        // What comes after the last break draws no cell.
        "\x1b[1mabcd  \x1b[22m",
        "\x1b[4mabcd \x1b[24m\t",
        "\x1b[1m\x1b[7mabcd  \u{200d}\x1b[0m",
        link ++ "abcd  \x1b]8;;\x07",
        "\x1b[1m" ++ link ++ "abcd  \u{200d}\x1b]8;;\x1b\\\x1b[22m",
        // The label never closes its link.
        "abc" ++ link ++ " x",
        "abc" ++ link ++ "de",
        link ++ "abcdefgh",
        "\x1b[1m" ++ link ++ "ab cd\x1b[22m",
    };
    // At 16 rows every label draws whole; at 2 rows some are cut, and the
    // marker draws in the styles of the text it cuts, so only the link is
    // checked.
    for (labels) |label| for ([_]u16{ 1, 4, 40 }) |cols| for ([_]u16{ 2, 16 }) |max_rows| for ([_]bool{ false, true }) |keeps_end| {
        const wrapped = try wrappedStaticActivityLabel(alloc, label, cols, max_rows, keeps_end);
        defer wrapped.deinit(alloc);
        errdefer std.debug.print("label {f} at {d} columns, {d} rows, keeps end {}: {f}\n", .{
            std.zig.fmtString(label), cols, max_rows, keeps_end, std.zig.fmtString(wrapped.bytes),
        });
        try expectNothingLeftOn(alloc, wrapped.bytes, cols, if (max_rows == 16) .link_and_styles else .link);
    };
    // A thinking or tool row draws one row of its label, which fits at 40.
    for (labels) |label| for ([_]u16{ 1, 4, 40 }) |cols| {
        const preview = try activityRowPreview(alloc, label, cols);
        defer preview.deinit(alloc);
        errdefer std.debug.print("label {f} at {d} columns: {f}\n", .{ std.zig.fmtString(label), cols, std.zig.fmtString(preview.bytes) });
        try expectNothingLeftOn(alloc, preview.bytes, cols, if (cols == 40) .link_and_styles else .link);
    };
}

test "an activity label that ends in a link opener writes neither the opener nor a close" {
    const alloc = std.testing.allocator;
    const openers = [_][]const u8{ "\x1b]8;;https://a.example\x1b\\", "\x1b]8;;https://a.example\x07", "\x1b]8;id=k1;https://a.example\x1b\\" };
    const heads = [_][]const u8{ "abc", "abc def ghi", "\u{25cf} Waiting abc", "\x1b[1mab\x1b[22mc", "\u{65e5}\u{672c}" };
    for (heads) |head| for (openers) |opener| for (1..25) |cols_usize| {
        const label = try std.mem.concat(alloc, u8, &.{ head, opener });
        defer alloc.free(label);
        const cols: u16 = @intCast(cols_usize);
        for ([_]u16{ 1, 3, 16 }) |max_rows| for ([_]bool{ false, true }) |keeps_end| {
            const wrapped = try wrappedStaticActivityLabel(alloc, label, cols, max_rows, keeps_end);
            defer wrapped.deinit(alloc);
            errdefer std.debug.print("label {f} at {d} columns, {d} rows, keeps end {}: {f}\n", .{
                std.zig.fmtString(label), cols, max_rows, keeps_end, std.zig.fmtString(wrapped.bytes),
            });
            try expectNoLinkInLabel(alloc, wrapped.bytes, cols);
        };
        const preview = try activityRowPreview(alloc, label, cols);
        defer preview.deinit(alloc);
        errdefer std.debug.print("preview of {f} at {d} columns: {f}\n", .{ std.zig.fmtString(label), cols, std.zig.fmtString(preview.bytes) });
        try expectNoLinkInLabel(alloc, preview.bytes, cols);
    };
}

/// Checks that `bytes`, a label's rows, write no OSC 8 sequence, and that in
/// the terminal no cell of theirs, nor one written after them, is in a link.
fn expectNoLinkInLabel(alloc: std.mem.Allocator, bytes: []const u8, cols: u16) !void {
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b]8;") == null);
    const fed = try std.mem.replaceOwned(u8, alloc, bytes, "\n", "\r\n");
    defer alloc.free(fed);
    const rows: u16 = @intCast(std.mem.count(u8, bytes, "\n") + 2);
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    defer grid.deinit();
    try grid.feed(fed);
    try grid.feed("\r\nZ");
    var row: u16 = 1;
    while (row <= rows) : (row += 1) {
        var col: u16 = 1;
        while (col <= cols) : (col += 1) try std.testing.expectEqual(@as(u32, 0), grid.cellAt(row, col).?.style.hyperlink_id);
    }
}

test "expectNothingLeftOn fails for a style or a link left on" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example\x1b\\";
    try expectNothingLeftOn(alloc, "ab\x1b[1mc\x1b[22m", 4, .link_and_styles);
    try expectNothingLeftOn(alloc, "ab\x1b[1mc", 4, .link);
    try std.testing.expectError(error.TestUnexpectedResult, expectNothingLeftOn(alloc, "ab" ++ link ++ "c", 4, .link));
    for ([_][]const u8{ "ab\x1b[1mc", "ab\x1b[4mc" }) |bytes| {
        errdefer std.debug.print("bytes {f}\n", .{std.zig.fmtString(bytes)});
        try std.testing.expectError(error.TestUnexpectedResult, expectNothingLeftOn(alloc, bytes, 4, .link_and_styles));
    }
}

test "a wrapped activity label that starts with an escape draws a cell on every row" {
    const alloc = std.testing.allocator;
    const Case = struct { label: []const u8, drawn: []const u8 };
    for ([_]Case{
        .{ .label = "\x1b  bcd", .drawn = "cd" },
        .{ .label = "\x1b  bcde", .drawn = "cde" },
        .{ .label = "\x1b ?x yz", .drawn = "x yz" },
    }) |case| for (1..4) |cols_usize| for ([_]bool{ false, true }) |keeps_end| {
        const cols: u16 = @intCast(cols_usize);
        const wrapped = try wrappedStaticActivityLabel(alloc, case.label, cols, 16, keeps_end);
        defer wrapped.deinit(alloc);
        errdefer std.debug.print("label {f} at {d} columns, keeps end {}: {f}\n", .{
            std.zig.fmtString(case.label), cols, keeps_end, std.zig.fmtString(wrapped.bytes),
        });
        const fed = try std.mem.replaceOwned(u8, alloc, wrapped.bytes, "\n", "\r\n");
        defer alloc.free(fed);
        const rows: u16 = @intCast(std.mem.count(u8, wrapped.bytes, "\n") + 1);
        var grid = try vt_emulator.Grid.init(alloc, cols, rows);
        defer grid.deinit();
        try grid.feed(fed);
        var drawn: std.ArrayList(u8) = .empty;
        defer drawn.deinit(alloc);
        var row: u16 = 1;
        while (row <= rows) : (row += 1) {
            const before = drawn.items.len;
            var col: u16 = 1;
            while (col <= cols) : (col += 1) {
                const codepoint = grid.cellAt(row, col).?.codepoint;
                if (codepoint > ' ' and codepoint < 0x80) try drawn.append(alloc, @intCast(codepoint));
            }
            try std.testing.expect(drawn.items.len > before);
        }
        // The spaces of the label break its rows, so only its other
        // characters are read.
        const want = try std.mem.replaceOwned(u8, alloc, case.drawn, " ", "");
        defer alloc.free(want);
        try std.testing.expectEqualStrings(want, drawn.items);
    };
}

test "a last activity row that draws only its marker keeps the row above's style and link out of it" {
    // For a label that keeps its start, the row above writes a style that
    // opens for the text after its break, and leaves a link open, and the
    // indent and the marker must not take them.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://example.com\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    const Case = struct { label: []const u8, cols: u16, want: []const u8 };
    const cases = [_]Case{
        // At 5 columns the last row has room for the marker alone.
        .{ .label = "\u{2713} aaa\x1b[1m bbbb cccc", .cols = 5, .want = "\u{2713} aaa\n  ..." },
        .{ .label = "\u{2713} aaa" ++ link ++ " bbbb cccc", .cols = 5, .want = "\u{2713} aaa\n  ..." },
        .{ .label = "\u{2713} " ++ link ++ "aaa bbbb cccc", .cols = 5, .want = "\u{2713} " ++ link ++ "aaa" ++ close ++ "\n  ..." },
        // At 6 columns a 2-column character does not fit before the marker.
        .{ .label = "\u{2713} aaaa\x1b[1m \u{6f22}\u{5b57}\u{6f22}", .cols = 6, .want = "\u{2713} aaaa\n  ..." },
        .{ .label = "\u{2713} " ++ link ++ "aaaa \u{6f22}\u{5b57}\u{6f22}", .cols = 6, .want = "\u{2713} " ++ link ++ "aaaa" ++ close ++ "\n  ..." },
    };
    for (cases) |case| {
        const preview = try wrappedStaticActivityLabel(alloc, case.label, case.cols, 2, false);
        defer preview.deinit(alloc);
        try std.testing.expectEqualStrings(case.want, preview.bytes);
    }
}

test "a wrapped activity label draws its indent and marker outside the text's reverse video and link" {
    // A continuation row's indent, and the marker after it, must not take
    // the reverse video and the link that the row above leaves on.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://example.com\x1b\\";
    const Case = struct { label: []const u8, cols: u16, keeps_end: bool };
    const cases = [_]Case{
        .{ .label = "\u{25cf} \x1b[7mfirst word second word third word", .cols = 10, .keeps_end = true },
        .{ .label = "\u{25cf} \x1b[7mfirst word second word third word", .cols = 5, .keeps_end = false },
        .{ .label = "\u{25cf} \x1b[7mfirst word second word third word", .cols = 12, .keeps_end = false },
        .{ .label = "\u{25cf} " ++ link ++ "\x1b[7mfirst word second word third word", .cols = 12, .keeps_end = false },
    };
    for (cases) |case| {
        const preview = try wrappedStaticActivityLabel(alloc, case.label, case.cols, 2, case.keeps_end);
        defer preview.deinit(alloc);
        var rows = std.mem.splitScalar(u8, preview.bytes, '\n');
        _ = rows.next();
        const second = rows.next() orelse return error.TestExpectedSecondRow;
        // Both rows in one grid, so what the first leaves on reaches the second.
        const fed = try std.mem.replaceOwned(u8, alloc, preview.bytes, "\n", "\r\n");
        defer alloc.free(fed);
        var grid = try vt_emulator.Grid.init(alloc, case.cols, 2);
        defer grid.deinit();
        try grid.feed(fed);
        var text_cells: usize = 0;
        const drawn_width = display_width.visibleWidthIgnoringAnsi(second);
        var col: u16 = 1;
        while (col <= drawn_width) : (col += 1) {
            const cell = grid.cellAt(2, col).?;
            // The label's text has no dot, so the dots are the marker's.
            const plain = col <= 2 or cell.codepoint == '.';
            if (plain) {
                try std.testing.expect(cell.style.eql(.{}));
            } else {
                // The row's own text keeps both.
                text_cells += 1;
                try std.testing.expect(cell.style.flags.reverse);
                if (std.mem.find(u8, case.label, link) != null) try std.testing.expect(cell.style.hyperlink_id != 0);
            }
        }
        try std.testing.expectEqual(case.cols != 5, text_cells > 0);
    }
}

/// Feeds `bytes`, rows that end with a line feed, into a grid of `cols` and
/// `rows`, and checks that every cell of the omission marker is plain: no
/// style, both colors the default, and no link. The labels that use it have
/// no dot of their own.
fn expectPlainMarker(alloc: std.mem.Allocator, bytes: []const u8, cols: u16, rows: u16) !void {
    const fed = try std.mem.replaceOwned(u8, alloc, bytes, "\n", "\r\n");
    defer alloc.free(fed);
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    defer grid.deinit();
    try grid.feed(fed);
    var dots: usize = 0;
    var row: u16 = 1;
    while (row <= rows) : (row += 1) {
        var col: u16 = 1;
        while (col <= cols) : (col += 1) {
            const cell = grid.cellAt(row, col).?;
            if (cell.codepoint != '.') continue;
            dots += 1;
            try std.testing.expect(cell.style.eql(.{}));
        }
    }
    try std.testing.expect(dots > 0);
}

test "a one-row activity cut draws its marker outside the text's reverse video" {
    // The one-row cut's marker draws outside the text's blank-cell styles,
    // as the wrapped rows' marker does.
    const alloc = std.testing.allocator;
    const preview = try previewActivityRowLabel(alloc, "\u{25cf} \x1b[7mfirst word second word", 10);
    defer preview.deinit(alloc);
    try expectPlainMarker(alloc, preview.bytes, 10, 1);
}

test "a style that ends right before an activity cut stays ended over the marker" {
    // The cut keeps the sequences off the end of the text before it, so a
    // `22` that ends bold there still ends it before the marker.
    const alloc = std.testing.allocator;
    const Case = struct { label: []const u8, keeps_end: bool };
    for ([_]Case{
        // The row above ends with the end; the last row draws the marker.
        .{ .label = "\u{26a0} \x1b[1maaaa\x1b[22m bbbb cccc dddd", .keeps_end = true },
        // The last row's text ends with the end, right before the marker.
        .{ .label = "\u{26a0} aaaa \x1b[1mbbbb\x1b[22m cccc dddd", .keeps_end = false },
        .{ .label = "\u{26a0} aaaa \x1b[7mbbbb\x1b[0m cccc dddd", .keeps_end = false },
    }) |case| {
        errdefer std.debug.print("label {s} keeps end {}\n", .{ case.label, case.keeps_end });
        const preview = try wrappedStaticActivityLabel(alloc, case.label, 10, 2, case.keeps_end);
        defer preview.deinit(alloc);
        try expectPlainMarker(alloc, preview.bytes, 10, 2);
    }
}

test "a one-row activity cut keeps the style ends right before it" {
    // The one-row cut keeps the sequences right before it, so a 22, a 23, or
    // a 0 there stays, and the marker never draws bold, italic, or in the
    // text's color. An end after a zero-width mark stays on every row too.
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "\u{25cf} \x1b[1mabcde\x1b[22mfghij",
        "\u{26a0} \x1b[1mabcde\x1b[22mfghij",
        "\u{25cf} \x1b[3mabcde\x1b[23mfghij",
        "\u{25cf} \x1b[31mabcde\x1b[0mfghij",
        "\u{25cf} \x1b[1mabcde\x1b[4m\u{0301}\x1b[22;24mfghij",
        "\u{25cf} \x1b[1mabcde\x1b[4m\u{200b}\x1b[22;24mfghij",
    }) |label| {
        errdefer std.debug.print("label {s}\n", .{label});
        const preview = try previewActivityRowLabel(alloc, label, 10);
        defer preview.deinit(alloc);
        try expectPlainMarker(alloc, preview.bytes, 10, 1);
    }
}

test "a wrapped activity cut keeps the style ends after a zero-width mark" {
    // The scan of the sequences that the cut takes off goes past a zero-width
    // mark, so a 22 after it stays and the marker never draws bold.
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "\u{26a0} aaaa \x1b[1mbbbb\x1b[4m\u{0301}\x1b[22;24m cccc dddd",
        "\u{26a0} aaaa \x1b[1mbbbb\x1b[4m\u{200b}\x1b[22;24m cccc dddd",
        "\u{26a0} \x1b[1maaaa\x1b[4m\u{200b}\x1b[22;24m bbbb cccc dddd",
    }) |label| for ([_]bool{ false, true }) |keeps_end| {
        errdefer std.debug.print("label {s} keeps end {}\n", .{ label, keeps_end });
        const preview = try wrappedStaticActivityLabel(alloc, label, 10, 2, keeps_end);
        defer preview.deinit(alloc);
        try expectPlainMarker(alloc, preview.bytes, 10, 2);
    };
}

test "an activity cut keeps the ends of dim, underline, strike, a background, and a link before the marker" {
    // These go through expectPlainMarker, so a helper that checks only
    // reverse, bold, italic, and the foreground fails here.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://example.com\x1b\\";
    const Style = struct { open: []const u8, end: []const u8 };
    for ([_]Style{
        .{ .open = "\x1b[2m", .end = "\x1b[22m" },
        .{ .open = "\x1b[4m", .end = "\x1b[24m" },
        .{ .open = "\x1b[9m", .end = "\x1b[29m" },
        .{ .open = "\x1b[48;5;17m", .end = "\x1b[49m" },
        .{ .open = link, .end = "\x1b]8;;\x1b\\" },
    }) |style| {
        errdefer std.debug.print("open \"{f}\"\n", .{std.zig.fmtString(style.open)});
        const one_row_label = try std.mem.concat(alloc, u8, &.{ "\u{25cf} ", style.open, "abcde", style.end, "fghij" });
        defer alloc.free(one_row_label);
        const one_row = try previewActivityRowLabel(alloc, one_row_label, 10);
        defer one_row.deinit(alloc);
        try expectPlainMarker(alloc, one_row.bytes, 10, 1);

        // A style on the second row reaches the marker only in the cut that
        // drops the label's end, and one that ends on the first row only in
        // the cut that keeps it, so both labels take both cuts.
        const second_row_label = try std.mem.concat(alloc, u8, &.{ "\u{26a0} aaaa ", style.open, "bbbb", style.end, " cccc dddd" });
        defer alloc.free(second_row_label);
        const first_row_label = try std.mem.concat(alloc, u8, &.{ "\u{26a0} ", style.open, "aaaa", style.end, " bbbb cccc dddd" });
        defer alloc.free(first_row_label);
        for ([_][]const u8{ second_row_label, first_row_label }) |wrapped_label| for ([_]bool{ false, true }) |keeps_end| {
            errdefer std.debug.print("label \"{f}\" keeps_end={}\n", .{ std.zig.fmtString(wrapped_label), keeps_end });
            const wrapped = try wrappedStaticActivityLabel(alloc, wrapped_label, 10, 2, keeps_end);
            defer wrapped.deinit(alloc);
            try expectPlainMarker(alloc, wrapped.bytes, 10, 2);
        };
    }
}

test "expectPlainMarker fails for a marker in any style, color, or link" {
    // This pins the helper itself, so a check that
    // reads only some of the style's fields fails here.
    const alloc = std.testing.allocator;
    try expectPlainMarker(alloc, "ab...", 5, 1);
    for ([_][]const u8{
        "\x1b[1m",  "\x1b[2m",       "\x1b[3m",                           "\x1b[4m", "\x1b[7m", "\x1b[9m",
        "\x1b[31m", "\x1b[48;5;17m", "\x1b]8;;https://example.com\x1b\\",
    }) |open| {
        errdefer std.debug.print("open \"{f}\"\n", .{std.zig.fmtString(open)});
        const bytes = try std.mem.concat(alloc, u8, &.{ "ab", open, "..." });
        defer alloc.free(bytes);
        try std.testing.expectError(error.TestUnexpectedResult, expectPlainMarker(alloc, bytes, 5, 1));
    }
}

test "an activity cut keeps no style end that comes after a tab" {
    // The scan of the sequences that the cut takes off stops at a tab, which
    // moves the cursor as a character does, so the 22 after it, which is for
    // the text after the tab, never ends the bold of the text before the cut.
    const alloc = std.testing.allocator;
    const Case = struct { bytes: []const u8, cols: u16, rows: u16 };
    const one_row = try previewActivityRowLabel(alloc, "\u{25cf} \x1b[1mabcde\x1b[4m\t\x1b[22mfghij", 10);
    defer one_row.deinit(alloc);
    // The last row's text ends with the tab, right before the marker.
    const last_row = try wrappedStaticActivityLabel(alloc, "\u{26a0} aaaa \x1b[1mbbbb\x1b[4m\t\x1b[22m cccc dddd", 9, 2, false);
    defer last_row.deinit(alloc);
    // The row above ends with the tab; the last row draws the marker.
    const row_above = try wrappedStaticActivityLabel(alloc, "\u{26a0} \x1b[1maaaa\x1b[4m\t\x1b[22m bbbb cccc dddd", 6, 2, true);
    defer row_above.deinit(alloc);
    for ([_]Case{
        .{ .bytes = one_row.bytes, .cols = 10, .rows = 1 },
        .{ .bytes = last_row.bytes, .cols = 9, .rows = 2 },
        .{ .bytes = row_above.bytes, .cols = 6, .rows = 2 },
    }) |case| {
        errdefer std.debug.print("rows {any}\n", .{case.bytes});
        const fed = try std.mem.replaceOwned(u8, alloc, case.bytes, "\n", "\r\n");
        defer alloc.free(fed);
        var grid = try vt_emulator.Grid.init(alloc, case.cols, case.rows);
        defer grid.deinit();
        try grid.feed(fed);
        var dots: usize = 0;
        for (1..case.rows + 1) |row| for (1..case.cols + 1) |col| {
            const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
            if (cell.codepoint != '.') continue;
            dots += 1;
            try std.testing.expect(cell.style.flags.bold);
        };
        try std.testing.expect(dots > 0);
    }
}

test "a one-row activity cut that draws nothing keeps no style end of its label" {
    // With no column drawn, the label
    // opens no style for the end to end, so an end would end the color the
    // painter puts around the label, and the marker would draw outside it.
    const alloc = std.testing.allocator;
    const preview = try previewActivityRowLabel(alloc, "\x1b[39mhello world", 3);
    defer preview.deinit(alloc);
    try std.testing.expectEqualStrings("...", preview.bytes);
}

test "a wrapped activity row opens no link that closes before its text" {
    // A link that closes right after the space where the row breaks does not
    // open again after the next row's indent only to close at once, with no
    // text.
    const alloc = std.testing.allocator;
    const open = "\x1b]8;;https://fx.sh/billing\x1b\\";
    const label = "\u{26a0} Add credits at " ++ open ++ "fx.sh/billing \x1b]8;;\x1b\\or switch the model now";
    var cols: u16 = 10;
    while (cols <= 40) : (cols += 1) {
        for ([_]u16{ 2, 3 }) |max_rows| for ([_]bool{ false, true }) |keeps_end| {
            const preview = try wrappedStaticActivityLabel(alloc, label, cols, max_rows, keeps_end);
            defer preview.deinit(alloc);
            const fed = try std.mem.replaceOwned(u8, alloc, preview.bytes, "\n", "\r\n");
            defer alloc.free(fed);
            var grid = try vt_emulator.Grid.init(alloc, cols, max_rows);
            defer grid.deinit();
            try grid.feed(fed);
            var rows = std.mem.splitScalar(u8, preview.bytes, '\n');
            var row_number: u16 = 1;
            while (rows.next()) |row| : (row_number += 1) {
                errdefer std.debug.print("cols {d} rows {d} keeps_end {}: row {d} {s}\n", .{ cols, max_rows, keeps_end, row_number, row });
                var linked: [64]u8 = undefined;
                var linked_cells: usize = 0;
                var col: u16 = 1;
                while (col <= cols) : (col += 1) {
                    const cell = grid.cellAt(row_number, col).?;
                    if (cell.style.hyperlink_id == 0) continue;
                    try std.testing.expect(cell.codepoint < 0x80);
                    linked[linked_cells] = @intCast(cell.codepoint);
                    linked_cells += 1;
                }
                // Only the label's linked text, the address and the space
                // after it, takes the link, in one run.
                try std.testing.expect(std.mem.find(u8, "fx.sh/billing ", linked[0..linked_cells]) != null);
                if (std.mem.find(u8, row, open) != null) try std.testing.expect(linked_cells > 0);
            }
        };
    }
}

test "a wrapped activity label links each cell as its text does, and opens no link it draws nothing in, at every width" {
    // A row takes the label's link back only for a cell in it, so a
    // zero-width character before a close or another link never opens it
    // with no cell in it, and a row that draws nothing writes no close with
    // no link open.
    const alloc = std.testing.allocator;
    for (link_rows.test_texts ++ link_rows.test_cut_mark_texts) |case| {
        const text = case.text;
        // A label draws only its text before the first line break, so a
        // link that opens right before the break opens for no cell there.
        if (std.mem.findScalar(u8, text, '\t') != null) continue;
        // One row is the cut `previewActivityRowLabel` draws.
        for (1..33) |cols_usize| for ([_]u16{ 1, 16 }) |max_rows| for ([_]bool{ false, true }) |keeps_end| {
            const cols: u16 = @intCast(cols_usize);
            const preview = try wrappedStaticActivityLabel(alloc, text, cols, max_rows, keeps_end);
            defer preview.deinit(alloc);
            errdefer std.debug.print("{d} columns, {d} rows, keeps end {}: text {any}\nrows: {any}\n", .{ cols, max_rows, keeps_end, text, preview.bytes });
            if (case.row_rule) try link_rows.expectRowsLinkTheirOwnText(preview.bytes);
            try link_rows.expectCellsLinkedAsTheirText(alloc, preview.bytes, cols, .{ .linked_spaces = case.linked_spaces });
        };
    }
}

test "static status truncation preserves leading context for non-error statuses" {
    const preview = try wrappedStaticActivityLabel(
        std.testing.allocator,
        "✓ Recovered · resumed after provider retry · later details are omitted",
        24,
        2,
        false,
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.startsWith(u8, preview.bytes, "✓ Recovered · resumed"));
    try std.testing.expect(std.mem.endsWith(u8, preview.bytes, "..."));
    try std.testing.expect(std.mem.find(u8, preview.bytes, "later details") == null);
}

test "activity surface painter breaks static status rows at word boundaries" {
    var plan = testPlan(
        .{ .transient_row = .{ .row = 3, .row_count = 2, .gap_above_rows = 0 } },
        .{ .top = 3, .bottom = 4, .owner = .activity },
    );
    plan.layout.cols = 12;
    var fixtures = try testSurface(plan);
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();

    const result = try paintActivityIntoSurface(&fixtures.surface, .{
        .label = "⚠ aaaaaa bbbb",
        .shimmer_pos = -8,
        .style = .danger,
    });

    try std.testing.expect(result.painted);
    try std.testing.expectEqual(@as(u21, '⚠'), fixtures.surface.cellAt(3, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'a'), fixtures.surface.cellAt(3, 8).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(3, 10).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(4, 2).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'b'), fixtures.surface.cellAt(4, 3).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'b'), fixtures.surface.cellAt(4, 6).?.codepoint);
    try fixtures.surface.validate();
}

test "activity surface painter falls back to the tool label when the stack cannot fit" {
    var fixtures = try testSurface(testPlan(
        .{ .transient_row = .{ .row = 4, .gap_above_rows = 0 } },
        .{ .top = 4, .bottom = 4, .owner = .activity },
    ));
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();

    _ = try paintActivityIntoSurface(&fixtures.surface, .{
        .label = "• Thinking",
        .tool_label = "● Running read_file",
        .shimmer_pos = 0,
    });

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(std.testing.allocator);
    var target = try fixtures.surface.copyToTargetGrid(std.testing.allocator);
    defer target.deinit();
    try target.rowText(4, &row);
    try std.testing.expect(std.mem.find(u8, row.items, "Running read_file") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "Thinking") == null);
}

test "activity surface painter uses width-fitting omission markers" {
    const Case = struct {
        cols: u16,
        marker: []const u8,
    };
    const cases = [_]Case{
        .{ .cols = 1, .marker = "." },
        .{ .cols = 2, .marker = ".." },
        .{ .cols = 3, .marker = "..." },
    };

    for (cases) |case| {
        var plan = testPlan(
            .{ .transient_row = .{ .row = 4, .gap_above_rows = 0 } },
            .{ .top = 4, .bottom = 4, .owner = .activity },
        );
        plan.layout.cols = case.cols;
        var fixtures = try testSurface(plan);
        defer fixtures.surface.deinit();
        defer fixtures.shadow.deinit();

        const result = try paintActivityIntoSurface(&fixtures.surface, .{
            .label = "\x1b[1mabcdefg\x1b[0m",
            .shimmer_pos = -8,
        });

        try std.testing.expect(result.painted);
        for (case.marker, 0..) |byte, index| {
            try std.testing.expectEqual(@as(u21, byte), fixtures.surface.cellAt(4, @intCast(index + 1)).?.codepoint);
        }
        try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(5, 1).?.codepoint);
        try std.testing.expectEqual(paint_plan.CellOwner.footer, fixtures.surface.cellAt(5, 1).?.owner);
        try fixtures.surface.validate();
    }
}

test "activity surface painter treats multiline transient label as one row" {
    var plan = testPlan(
        .{ .transient_row = .{ .row = 4, .gap_above_rows = 0 } },
        .{ .top = 4, .bottom = 4, .owner = .activity },
    );
    plan.layout.cols = 12;
    var fixtures = try testSurface(plan);
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();

    const result = try paintActivityIntoSurface(&fixtures.surface, .{
        .label = "cat > ~/Desktop/hello-world.html <<'EOF'\n<html>\nEOF",
        .shimmer_pos = -8,
    });

    try std.testing.expect(result.painted);
    try std.testing.expectEqual(@as(u21, 'c'), fixtures.surface.cellAt(4, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, '.'), fixtures.surface.cellAt(4, 12).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(5, 1).?.codepoint);
    try std.testing.expectEqual(paint_plan.CellOwner.footer, fixtures.surface.cellAt(5, 1).?.owner);
}

test "activity surface painter limits tool animation to its marker" {
    const plan = testPlan(
        .{ .transient_row = .{ .row = 4, .gap_above_rows = 0 } },
        .{ .top = 4, .bottom = 4, .owner = .activity },
    );
    var first = try testSurface(plan);
    defer first.surface.deinit();
    defer first.shadow.deinit();
    var second = try testSurface(plan);
    defer second.surface.deinit();
    defer second.shadow.deinit();

    const label = "● Running command\x1b[0m";
    _ = try paintActivityIntoSurface(&first.surface, .{
        .label = label,
        .shimmer_pos = -8,
        .style = .tool_marker,
    });
    _ = try paintActivityIntoSurface(&second.surface, .{
        .label = label,
        .shimmer_pos = 4,
        .style = .tool_marker,
    });

    const first_marker = first.surface.cellAt(4, 1).?;
    const second_marker = second.surface.cellAt(4, 1).?;
    const first_text = first.surface.cellAt(4, 3).?;
    const second_text = second.surface.cellAt(4, 3).?;
    try std.testing.expectEqual(@as(u21, '●'), first_marker.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), second_marker.codepoint);
    try std.testing.expect(first_text.style.eql(second_text.style));
    try std.testing.expect(first_text.codepoint == 'R' and first_text.style.eql(.{}));

    _ = try paintActivityIntoSurface(&first.surface, .{
        .label = "thinking",
        .shimmer_pos = -8,
        .style = .thinking,
    });
    _ = try paintActivityIntoSurface(&second.surface, .{
        .label = "thinking",
        .shimmer_pos = 0,
        .style = .thinking,
    });
    try std.testing.expect(first.surface.cellAt(4, 1).?.style.fg.eql(second.surface.cellAt(4, 1).?.style.fg));
}

test "activity surface painter honors the thinking blink override" {
    const plan = testPlan(
        .{ .transient_row = .{ .row = 4, .gap_above_rows = 0 } },
        .{ .top = 4, .bottom = 4, .owner = .activity },
    );
    var hidden = try testSurface(plan);
    defer hidden.surface.deinit();
    defer hidden.shadow.deinit();
    var visible = try testSurface(plan);
    defer visible.surface.deinit();
    defer visible.shadow.deinit();

    _ = try paintActivityIntoSurface(&hidden.surface, .{
        .label = "• Thinking (1s)",
        .shimmer_pos = -render_request.animation_padding,
        .thinking_blink = .dark,
    });
    _ = try paintActivityIntoSurface(&visible.surface, .{
        .label = "• Thinking (1s)",
        .shimmer_pos = 4,
        .thinking_blink = .lit,
    });

    try std.testing.expectEqual(@as(u21, ' '), hidden.surface.cellAt(4, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, '•'), visible.surface.cellAt(4, 1).?.codepoint);
}

test "activity surface painter blinks the live bullet with the thinking row" {
    const plan = testPlan(
        .{ .transient_row = .{ .row = 4, .gap_above_rows = 0 } },
        .{ .top = 4, .bottom = 4, .owner = .activity },
    );
    var hidden = try testSurface(plan);
    defer hidden.surface.deinit();
    defer hidden.shadow.deinit();
    var visible = try testSurface(plan);
    defer visible.surface.deinit();
    defer visible.shadow.deinit();

    // A retry status blinks its bullet in step with the thinking row, and
    // its text holds still.
    _ = try paintActivityIntoSurface(&hidden.surface, .{
        .label = "• Gateway error · retrying (try 2)",
        .style = .live,
        .shimmer_pos = -render_request.animation_padding,
        .thinking_blink = .dark,
    });
    _ = try paintActivityIntoSurface(&visible.surface, .{
        .label = "• Gateway error · retrying (try 2)",
        .style = .live,
        .shimmer_pos = 4,
        .thinking_blink = .lit,
    });
    try std.testing.expectEqual(@as(u21, ' '), hidden.surface.cellAt(4, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, '•'), visible.surface.cellAt(4, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'G'), hidden.surface.cellAt(4, 3).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'G'), visible.surface.cellAt(4, 3).?.codepoint);
}

test "activity surface painter keeps trailing context when a live row truncates" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { label: []const u8, cols: u16, suffix: []const u8 }{
        .{ .label = "• Waiting for reply (12s) · try 14", .cols = 14, .suffix = "try 14" },
        .{ .label = "• Cannot resolve host (check network) · retrying (try 14)", .cols = 16, .suffix = "(try 14)" },
    };
    for (cases) |case| {
        var plan = testPlan(
            .{ .transient_row = .{ .row = 3, .row_count = 2, .gap_above_rows = 0 } },
            .{ .top = 3, .bottom = 4, .owner = .activity },
        );
        plan.layout.cols = case.cols;
        var fixtures = try testSurface(plan);
        defer fixtures.surface.deinit();
        defer fixtures.shadow.deinit();

        _ = try paintActivityIntoSurface(&fixtures.surface, .{
            .label = case.label,
            .style = .live,
            .shimmer_pos = 4,
            .thinking_blink = .lit,
        });
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        var target = try fixtures.surface.copyToTargetGrid(alloc);
        defer target.deinit();
        try target.rowText(4, &row);
        try std.testing.expect(std.mem.find(u8, row.items, "...") != null);
        try std.testing.expect(std.mem.find(u8, row.items, case.suffix) != null);
        try fixtures.surface.validate();
    }
}

test "activity surface painter rejects activity over footer" {
    var fixtures = try testSurface(testPlan(
        .{ .transient_row = .{ .row = 5, .gap_above_rows = 0 } },
        paint_plan.FrameBand.empty(.activity),
    ));
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();

    try std.testing.expectError(
        error.WriteOutsideBand,
        paintActivityIntoSurface(&fixtures.surface, .{ .label = "go", .shimmer_pos = 0 }),
    );
}

test "activity surface painter skips none placement without writing cells" {
    var fixtures = try testSurface(testPlan(
        .none,
        paint_plan.FrameBand.empty(.activity),
    ));
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();

    const result = try paintActivityIntoSurface(&fixtures.surface, .{ .label = "hidden", .shimmer_pos = 0 });

    try std.testing.expect(!result.painted);
    try std.testing.expect(!result.overlay);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(2, 1).?.codepoint);
    try std.testing.expectEqual(paint_plan.CellOwner.transcript, fixtures.surface.cellAt(2, 1).?.owner);
}

test "activity paint trace formats omit label payload" {
    const label = "secret prompt text";
    const label_hash = std.hash.Wyhash.hash(0, label);

    var surface_buf: [256]u8 = undefined;
    const surface_line = try std.mem.print(
        &surface_buf,
        surface_shimmer_paint_trace_fmt,
        .{ @as(u16, 3), "true", "false", label.len, label_hash },
    );
    try std.testing.expect(std.mem.find(u8, surface_line, "label=\"") == null);
    try std.testing.expect(std.mem.find(u8, surface_line, label) == null);
}
