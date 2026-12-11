// Activity rendering is surface-owned.

const std = @import("std");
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

pub const ActivityPaintInput = struct {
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
    if (display_width.visibleWidthIgnoringAnsi(row) <= cols) {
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
    // fits does (#5352's deep review).
    var held: ?[]const u8 = null;
    try link_rows.appendRowText(alloc, &out, prefix, &held);
    // The cut takes the sequences off the text's end; the ones that end a
    // style stay, as on a wrapped label's last row (FXC-3392).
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

/// The columns of the widest character in `text`, outside its sequences.
fn widestUnitWidth(text: []const u8) usize {
    var widest: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(text, index), index + 1);
            continue;
        }
        const unit = display_width.displayUnitAt(text, index);
        widest = @max(widest, unit.cell_width);
        index += @max(unit.byte_len, 1);
    }
    return widest;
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

fn wrappedStaticActivityLabel(
    alloc: std.mem.Allocator,
    label: []const u8,
    cols: u16,
    max_rows: u16,
    preserve_trailing_context: bool,
) !ActivityLabelPreview {
    const row = activityRowLabel(label);
    if (max_rows <= 1 or display_width.visibleWidthIgnoringAnsi(row) <= cols) {
        return previewActivityRowLabel(alloc, row, cols);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    const safe_cols = @max(@as(usize, cols), 1);
    // The marker and the indent under it hang only while they leave room for
    // the label's widest character; at narrower widths the label wraps as
    // plain text, with no indent once even one column would leave no room.
    const room = @max(widestUnitWidth(row), 1);
    var prefix_end = display_width.statusPrefixEnd(row);
    if (display_width.visibleWidthIgnoringAnsi(row[0..prefix_end]) + room > safe_cols) prefix_end = 0;
    const prefix = row[0..prefix_end];
    const prefix_width = display_width.visibleWidthIgnoringAnsi(prefix);
    const continuation_indent_width: usize = if (@max(prefix_width, 1) + room <= safe_cols) @max(prefix_width, 1) else 0;
    var remaining = row[prefix_end..];
    var row_count: u16 = 0;
    var first = true;
    while (remaining.len > 0 and row_count < max_rows) {
        const indent_width = if (first) prefix_width else continuation_indent_width;
        const available = safe_cols - indent_width;
        // A character wider than the whole row cannot draw, so the row
        // draws the marker, as a one-row cut does.
        const last_row = row_count + 1 == max_rows or firstUnitWidth(remaining) > available;
        if (last_row and display_width.visibleWidthIgnoringAnsi(remaining) > available) {
            const marker = omissionMarker(@intCast(@min(available, std.math.maxInt(u16))));
            const content_width = available -| marker.len;
            // `remaining` is always the end of `row`, so `row` up to it is the
            // text the rows above drew. A link that it leaves open would take
            // in the marker, so it closes first.
            const drawn = row[0 .. row.len - remaining.len];
            if (preserve_trailing_context) {
                const suffix = display_width.suffixByWidthIgnoringAnsi(remaining, content_width);
                // This row draws only the marker and the kept end.
                try endRowsAboveMarker(alloc, &out);
                try appendStaticActivityLine(alloc, &out, prefix, continuation_indent_width, "", first, row, drawn.len);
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
                const cut = display_width.wrapCutIgnoringAnsi(remaining, content_width);
                const chunk = display_width.withoutTrailingSequences(cut);
                if (display_width.visibleWidthIgnoringAnsi(chunk) == 0) {
                    // No character fits before the marker, so this row
                    // draws only the marker, as on the other branch.
                    try endRowsAboveMarker(alloc, &out);
                    try appendStaticActivityLine(alloc, &out, prefix, continuation_indent_width, "", first, row, drawn.len);
                } else {
                    try appendStaticActivityLine(alloc, &out, prefix, continuation_indent_width, chunk, first, row, drawn.len);
                    try transcript_blocks.appendStyleEnds(alloc, &out, chunk, cut[chunk.len..]);
                    const through_chunk = row[0 .. drawn.len + chunk.len];
                    if (transcript_blocks.linkOpenAfter(through_chunk)) {
                        try out.appendSlice(alloc, transcript_blocks.link_close);
                    }
                    // The marker draws outside the text's blank-cell styles,
                    // as the indent does.
                    if (hasSgr(out.items)) try out.appendSlice(alloc, blank_cell_styles_off);
                }
                try out.appendSlice(alloc, marker);
            }
            remaining = "";
        } else {
            var chunk = display_width.wrapCutIgnoringAnsi(remaining, available);
            if (display_width.visibleWidthIgnoringAnsi(chunk) == 0) {
                // A row that would end at a break before it draws a cell,
                // such as at a tab, which draws none, takes the sequences
                // and zero-width characters before its first cell with the
                // text after them, so no row is empty.
                const first_cell = link_rows.rowFirstCell(remaining, 0, remaining.len);
                const rest = remaining[first_cell..];
                var more = display_width.wrapCutIgnoringAnsi(rest, available);
                if (more.len == 0 and rest.len > 0) more = rest[0..display_width.displayUnitAt(rest, 0).byte_len];
                chunk = remaining[0 .. first_cell + more.len];
            }
            try appendStaticActivityLine(alloc, &out, prefix, continuation_indent_width, chunk, first, row, row.len - remaining.len);
            remaining = display_width.trimBreakWhitespace(remaining[chunk.len..]);
            if (remaining.len > 0 and link_rows.rowFirstCell(remaining, 0, remaining.len) == remaining.len) {
                // What the label holds after the break draws no cell, so it
                // starts no row: the styles it ends end on this row, and a
                // link it closes closes here. The check stops at the first
                // cell, so a long label is not read again on each row.
                const through = row[0 .. row.len - remaining.len];
                try transcript_blocks.appendStyleEnds(alloc, &out, through, remaining);
                if (transcript_blocks.linkOpenAfter(out.items) and !transcript_blocks.linkOpenAfter(row)) {
                    try out.appendSlice(alloc, transcript_blocks.link_close);
                }
                remaining = "";
            }
        }
        row_count += 1;
        first = false;
    }

    if (row.len == 0) try out.appendSlice(alloc, row);
    const allocation = try out.toOwnedSlice(alloc);
    return .{ .bytes = allocation, .allocation = allocation };
}

pub fn paintActivityIntoSurface(
    surface: *frame_surface.FrameSurface,
    input: ActivityPaintInput,
) !paint_plan.ActivityPaintResult {
    return switch (surface.plan.activity) {
        .none => .{ .painted = false, .row = 0, .overlay = false },
        .transient_row => |activity| blk: {
            if (activity.tool_row) |tool_row| {
                const tool_label = input.tool_label orelse return error.MissingToolActivityLabel;
                _ = try paintPlannedActivityRow(surface, .{
                    .label = tool_label,
                    .shimmer_pos = input.shimmer_pos,
                    .style = .tool_marker,
                }, tool_row, false);
            }
            const primary = if (activity.tool_row == null) if (input.tool_label) |tool_label|
                ActivityPaintInput{
                    .label = tool_label,
                    .shimmer_pos = input.shimmer_pos,
                    .style = .tool_marker,
                }
            else
                input else input;
            break :blk try paintPlannedActivityRow(surface, primary, activity.row, false);
        },
        .overlay_entry => |row| try paintPlannedActivityRow(surface, input, row, true),
    };
}

fn paintPlannedActivityRow(
    surface: *frame_surface.FrameSurface,
    input: ActivityPaintInput,
    row: u16,
    overlay: bool,
) !paint_plan.ActivityPaintResult {
    if (overlay) {
        if (!surface.plan.transcript_band.containsRow(row)) return error.WriteOutsideBand;
    } else {
        if (!surface.plan.activity_band.containsRow(row)) return error.WriteOutsideBand;
    }

    traceSurfaceShimmerPaint(surface, row, input.label);

    const max_rows = if (overlay)
        @as(u16, 1)
    else
        surface.plan.activity_band.bottom -| row +| 1;
    const static_status = switch (input.style) {
        .live, .neutral, .warning, .success, .danger => true,
        .thinking, .tool_marker => false,
    };
    const preserve_trailing_context = switch (input.style) {
        .warning, .danger => true,
        .thinking, .live, .tool_marker, .neutral, .success => false,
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
        try previewActivityRowLabel(surface.alloc, input.label, surface.cols);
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
            if (overlay) .activity_over_transcript else .same_owner,
        )
    else
        try surface.writeAnsiBandNoWrap(
            row,
            1,
            text,
            .activity,
            if (overlay) .activity_over_transcript else .same_owner,
        );
    std.debug.assert(result.rows_touched <= max_rows);

    return .{
        .painted = true,
        .row = row,
        .overlay = overlay,
    };
}

fn writeThinkingBlinkText(out: []u8, label: []const u8, marker_visible: bool) []const u8 {
    const marker = "•";
    if (!std.mem.startsWith(u8, label, marker)) {
        return writeStaticStyledText(out, label, ui_render.dim_style);
    }
    var w: std.Io.Writer = .fixed(out);
    if (marker_visible) {
        w.print("{s}{s}{s}", .{ ui_render.accent_style, marker, ui_render.reset_style }) catch return label;
    } else {
        w.writeAll(" ") catch return label;
    }
    const rest = label[marker.len..];
    // The token suffix recedes into the muted gray; the verb and elapsed
    // counter keep the brighter label gray.
    if (std.mem.find(u8, rest, " (↑")) |token_suffix| {
        w.print("{s}{s}{s}{s}{s}", .{
            ui_render.permission_auto_style,
            rest[0..token_suffix],
            ui_render.dim_style,
            rest[token_suffix..],
            ui_render.reset_style,
        }) catch return label;
    } else {
        w.print("{s}{s}{s}", .{
            ui_render.permission_auto_style,
            rest,
            ui_render.reset_style,
        }) catch return label;
    }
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
    if (render_request.markerBlinkVisible(shimmer_pos)) {
        marker_writer.print("{s}{s}{s}", .{
            ui_render.accent_style,
            label[marker_start..marker_end],
            ui_render.reset_style,
        }) catch return label;
    } else {
        marker_writer.writeAll(" ") catch return label;
    }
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
            .divider_bottom_row = 5,
            .hint_row = 6,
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
        .bottom_reserved_rows = 0,
        .preserve_scrollback = true,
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
    try std.testing.expectEqual(@as(u16, 4), result.row);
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
    try std.testing.expectEqual(@as(u16, 4), result.row);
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
    try std.testing.expectEqual(@as(u16, 3), result.row);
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
    // are out of it. The kept end is still inside the link, so it opens again.
    const trailing = try wrappedStaticActivityLabel(alloc, "\u{26a0} " ++ link ++ "aaaa bbbb cccc dddd eeee ffff", 10, 2, true);
    defer trailing.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} " ++ link ++ "aaaa" ++ close ++ "\n  ..." ++ link ++ " ffff", trailing.bytes);

    // The link closes in the kept end, so the end opens it again up to there.
    const closes_in_end = try wrappedStaticActivityLabel(alloc, "\u{26a0} " ++ link ++ "aaaa bbbb cccc dddd eeee ff" ++ close ++ "ff", 10, 2, true);
    defer closes_in_end.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} " ++ link ++ "aaaa" ++ close ++ "\n  ..." ++ link ++ " ff" ++ close ++ "ff", closes_in_end.bytes);

    // A link that opens in the kept end opens there, as in the label.
    const opens_in_end = try wrappedStaticActivityLabel(alloc, "\u{26a0} aaaa bbbb cccc dddd eeee f" ++ link ++ "fff", 10, 2, true);
    defer opens_in_end.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} aaaa\n  ... f" ++ link ++ "fff", opens_in_end.bytes);

    // The link the kept end opens is the one open where it starts, in the
    // label: here one that opens in the part the cut leaves out...
    const opens_in_middle = try wrappedStaticActivityLabel(alloc, "\u{26a0} aaaa bbbb " ++ link ++ "cccc dddd eeee ffff", 10, 2, true);
    defer opens_in_middle.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} aaaa\n  ..." ++ link ++ " ffff", opens_in_middle.bytes);
    // ...and one that takes the place of the drawn row's link there.
    const other = "\x1b]8;;https://other.example\x1b\\";
    const replaced_in_middle = try wrappedStaticActivityLabel(alloc, "\u{26a0} " ++ link ++ "aaaa bbbb " ++ other ++ "cccc dddd eeee ffff", 10, 2, true);
    defer replaced_in_middle.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} " ++ link ++ "aaaa" ++ close ++ "\n  ..." ++ other ++ " ffff", replaced_in_middle.bytes);

    // The link opens again with its own parameters and terminator.
    const bel_trailing_link = "\x1b]8;id=1;https://example.com\x07";
    const bel_trailing = try wrappedStaticActivityLabel(alloc, "\u{26a0} " ++ bel_trailing_link ++ "aaaa bbbb cccc dddd eeee ffff", 10, 2, true);
    defer bel_trailing.deinit(alloc);
    try std.testing.expectEqualStrings("\u{26a0} " ++ bel_trailing_link ++ "aaaa" ++ close ++ "\n  ..." ++ bel_trailing_link ++ " ffff", bel_trailing.bytes);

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
    try std.testing.expectEqualStrings("\u{26a0} aaaa\n  ..." ++ link ++ " dddd", opens_at_break.bytes);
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
    // From FXC-3368: at 4 columns, a label that starts with a wide character
    // drew rows one column too wide.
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

// From FXC-3741: at 1 column a wrapped label broke at a tab, which draws no
// cell, before the row drew one, and an empty row came first; and what the
// label held after its last break, a tab, a zero-width joiner, or only
// sequences, started a row that drew nothing.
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

test "a last activity row that draws only its marker keeps the row above's style and link out of it" {
    // From #4670's deep review: for a label that keeps its start, the row
    // above wrote a style that opens for the text after its break, and left a
    // link open, so the indent and the marker took them.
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
    // From #4700's and #4663's deep reviews: a continuation row's indent, and
    // the marker after it, took the reverse video and the link that the row
    // above left on.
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
    // From #4752's review: the wrapped rows' marker drew outside the text's
    // blank-cell styles, but the one-row cut's still drew in reverse video.
    const alloc = std.testing.allocator;
    const preview = try previewActivityRowLabel(alloc, "\u{25cf} \x1b[7mfirst word second word", 10);
    defer preview.deinit(alloc);
    try expectPlainMarker(alloc, preview.bytes, 10, 1);
}

test "a style that ends right before an activity cut stays ended over the marker" {
    // From #4752's review and FXC-3392: the cut took every sequence off the
    // end of the text before it, so it dropped a `22` that ended bold there,
    // and the marker after it drew bold.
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
    // From #4839's review: the one-row cut kept none of the sequences right
    // before it, so a 22, a 23, or a 0 there was lost, and the marker drew
    // bold, italic, or in the text's color. An end after a zero-width mark
    // was lost on every row too.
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
    // From #4839's review: the scan of the sequences that the cut takes off
    // stopped at the first zero-width mark, so a 22 after it was lost and
    // the marker drew bold.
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
    // From #5300's deep review: no test fed these through expectPlainMarker,
    // so a helper that checked only reverse, bold, italic, and the
    // foreground still passed every test.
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
        // the cut that keeps it (#5308's review), so both labels take both cuts.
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
    // From #5300's deep review: pins the helper itself, so a check that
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
    // From #5258's deep review (FXC-3631): the scan of the sequences that the
    // cut takes off crossed a tab, which moves the cursor as a character
    // does, so the 22 after it, which is for the text after the tab, ended
    // the bold of the text before the cut, and the marker drew outside it.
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
    // From #5168's deep review (FXC-3631): with no column drawn, the label
    // opened no style for the end to end, so it ended the color the painter
    // puts around the label, and the marker drew outside it.
    const alloc = std.testing.allocator;
    const preview = try previewActivityRowLabel(alloc, "\x1b[39mhello world", 3);
    defer preview.deinit(alloc);
    try std.testing.expectEqualStrings("...", preview.bytes);
}

test "a wrapped activity row opens no link that closes before its text" {
    // From #4752's ship gate: a link that closes right after the space where
    // the row breaks opened again after the next row's indent, and closed at
    // once, with no text.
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
    // From #5305's deep review (FXC-3693): a row took the label's link back
    // when only the sequences at its start left it open, so a zero-width
    // character before a close or another link opened it with no cell in
    // it, and a row that drew nothing wrote its close with no link open.
    const alloc = std.testing.allocator;
    for (link_rows.test_texts ++ link_rows.test_cut_mark_texts) |case| {
        const text = case.text;
        // A label draws only its text before the first line break, so a
        // link that opens right before the break opens for no cell there
        // (FXC-3739).
        if (std.mem.findScalar(u8, text, '\t') != null) continue;
        // One row is the cut `previewActivityRowLabel` draws (#5352's deep
        // review).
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
    try std.testing.expectEqual(@as(u16, 4), result.row);
    try std.testing.expectEqual(@as(u21, 'c'), fixtures.surface.cellAt(4, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, '.'), fixtures.surface.cellAt(4, 12).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(5, 1).?.codepoint);
    try std.testing.expectEqual(paint_plan.CellOwner.footer, fixtures.surface.cellAt(5, 1).?.owner);
}

test "activity surface painter overlays planned transcript row" {
    var fixtures = try testSurface(testPlan(
        .{ .overlay_entry = 3 },
        paint_plan.FrameBand.empty(.activity),
    ));
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();

    _ = try fixtures.surface.writeAnsiBand(3, 1, "body", .transcript, .same_owner);
    try std.testing.expectEqual(@as(u21, 'b'), fixtures.surface.cellAt(3, 1).?.codepoint);
    try std.testing.expectEqual(paint_plan.CellOwner.transcript, fixtures.surface.cellAt(3, 1).?.owner);

    const result = try paintActivityIntoSurface(&fixtures.surface, .{ .label = "go", .shimmer_pos = 0 });

    try std.testing.expect(result.painted);
    try std.testing.expect(result.overlay);
    try std.testing.expectEqual(@as(u16, 3), result.row);
    try std.testing.expectEqual(@as(u21, 'g'), fixtures.surface.cellAt(3, 1).?.codepoint);
    try std.testing.expectEqual(paint_plan.CellOwner.activity, fixtures.surface.cellAt(3, 1).?.owner);
    try fixtures.surface.validate();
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

test "activity surface painter rejects activity over footer" {
    var fixtures = try testSurface(testPlan(
        .{ .overlay_entry = 5 },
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
    try std.testing.expectEqual(@as(u16, 0), result.row);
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
