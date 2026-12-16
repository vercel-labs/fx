const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const list_window = @import("../../core/shared/list_window.zig");
const picker_presentation = @import("picker_presentation.zig");
const session_catalog = @import("../../core/session/session_catalog.zig");
const session_store = @import("../../core/session/session_store.zig");
const ui_render = @import("../render.zig");
const render_input = @import("render_input.zig");
const row_text = @import("row_text.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const render_request = @import("../render_request.zig");
const text_utils = @import("../../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const SessionMenuProjection = render_input.SessionMenuProjection;

const header_rows: u16 = 1;
const roomy_top_gap_rows: u16 = 1;
const title_rows: u16 = 1;
pub const max_visible_items: u16 = 20;
pub const max_inline_rows: u16 = header_rows + roomy_top_gap_rows + max_visible_items;
const minimum_title_column_width: usize = 12;
const maximum_title_column_width: usize = 60;
// Each session is a single line now: the workspace, age, and turn count live
// in the title row's right cluster, so there is no separate path row or gap.
const path_rows: u16 = 0;
const item_gap_rows: u16 = 0;

const compact_retry_text = " · retry";
const compact_question_text = " · restart there?";

/// The mark of a session another fx has open: before its row's title, and
/// before the footer's error once its open failed.
pub const busy_glyph = "◷";
const busy_glyph_prefix = busy_glyph ++ " ";

/// The keys the footer shows while the selected session is open elsewhere,
/// widest first, each with the columns between its keys.
const BusyKeys = struct { text: []const u8, gap: usize };
const busy_row_keys = [_]BusyKeys{
    .{ .text = "enter retry     f fork     esc back", .gap = 5 },
    .{ .text = "enter retry  f fork  esc back", .gap = 2 },
    .{ .text = "enter f esc", .gap = 1 },
};
/// The fewest columns the footer's error takes beside the keys; with less
/// room it gives way, and the row's glyph still says why.
const min_busy_error_columns: usize = 16;
const busy_error_cut = "…";

/// The keys the folder question takes, widest first (D112).
pub const folder_question_hint_variants = [_][]const u8{
    "enter restart there     n open here     esc back",
    "enter restart there  n open here  esc back",
    "enter restart  n here  esc back",
    "enter n esc",
};

const SessionMenuLayout = struct {
    session_count: usize = 0,
    navigation_count: usize = 0,
    selected: usize = 0,
    visible_items: u16 = 0,
    visible_session_items: u16 = 0,
    first_item_row: u16 = header_rows,
    item_stride: u16 = title_rows,
    load_more_row: ?u16 = null,
    feedback_row: ?u16 = null,
    feedback_inline: bool = false,
    show_header: bool = true,
    row_count: u16 = 0,

    fn build(projection: SessionMenuProjection, row_budget: u16) SessionMenuLayout {
        if (row_budget == 0) return .{};

        const session_count = projection.filteredItemCount();
        const navigation_count = projection.navigationItemCount();
        const selected = if (navigation_count > 0) projection.selected_index % navigation_count else 0;
        if (projection.load_state != .ready or navigation_count == 0) {
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .show_header = row_budget > 1,
                .row_count = @min(row_budget, header_rows + roomy_top_gap_rows + 1),
            };
        }
        if (row_budget == 1) {
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 1,
                .visible_session_items = @intFromBool(session_count > 0),
                .first_item_row = 0,
                .show_header = false,
                .row_count = 1,
            };
        }
        if (projection.hasFeedback() and row_budget == 2) {
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 1,
                .visible_session_items = 1,
                .first_item_row = 1,
                .feedback_inline = true,
                .row_count = 2,
            };
        }
        if (projection.hasFeedback() and row_budget == 3) {
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 1,
                .visible_session_items = 1,
                .first_item_row = 1,
                .feedback_row = 2,
                .row_count = 3,
            };
        }
        if (projection.hasFeedback() and projection.has_more and row_budget <= 5) {
            const compact_item_stride: u16 = if (row_budget == 4)
                title_rows
            else
                title_rows + path_rows;
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 2,
                .visible_session_items = 1,
                .first_item_row = 2,
                .item_stride = compact_item_stride,
                .load_more_row = row_budget - 1,
                .feedback_row = 1,
                .row_count = row_budget,
            };
        }
        if (projection.has_more) {
            var layout = buildPaged(session_count, navigation_count, selected, row_budget);
            if (projection.hasFeedback()) layout.feedback_row = 1;
            return layout;
        }
        if (row_budget == 2) {
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 1,
                .visible_session_items = 1,
                .first_item_row = 1,
                .row_count = 2,
            };
        }
        if (row_budget < header_rows + roomy_top_gap_rows + title_rows + path_rows) {
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 1,
                .visible_session_items = 1,
                .first_item_row = 1,
                .item_stride = title_rows + path_rows,
                .row_count = 3,
            };
        }

        const first_item_row = header_rows + roomy_top_gap_rows;
        const item_stride = title_rows + path_rows + item_gap_rows;
        const item_budget = (row_budget - first_item_row +| item_gap_rows) / item_stride;
        const visible_items: u16 = @intCast(@min(session_count, @max(item_budget, 1), max_visible_items));
        return .{
            .session_count = session_count,
            .navigation_count = navigation_count,
            .selected = selected,
            .visible_items = visible_items,
            .visible_session_items = visible_items,
            .first_item_row = first_item_row,
            .item_stride = item_stride,
            .feedback_row = if (projection.hasFeedback()) 1 else null,
            .row_count = first_item_row + visible_items * item_stride - item_gap_rows,
        };
    }

    fn buildPaged(
        session_count: usize,
        navigation_count: usize,
        selected: usize,
        row_budget: u16,
    ) SessionMenuLayout {
        if (row_budget == 2) {
            const selected_load_more = selected >= session_count;
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 1,
                .visible_session_items = @intFromBool(!selected_load_more),
                .first_item_row = 1,
                .load_more_row = if (selected_load_more) 1 else null,
                .row_count = 2,
            };
        }

        const first_item_row = header_rows + roomy_top_gap_rows;
        const item_stride = title_rows + path_rows + item_gap_rows;
        const available_session_rows = row_budget -| first_item_row -| 1;
        const session_budget = available_session_rows / item_stride;
        const visible_sessions: u16 = @intCast(@min(session_count, session_budget, max_visible_items - 1));
        const load_more_row = first_item_row + visible_sessions * item_stride;
        return .{
            .session_count = session_count,
            .navigation_count = navigation_count,
            .selected = selected,
            .visible_items = visible_sessions + 1,
            .visible_session_items = visible_sessions,
            .first_item_row = first_item_row,
            .item_stride = item_stride,
            .load_more_row = load_more_row,
            .row_count = @min(row_budget, load_more_row + 1),
        };
    }
};

pub fn menuRowCount(projection: SessionMenuProjection, _: u16, max_rows: u16) u16 {
    return SessionMenuLayout.build(projection, max_rows).row_count;
}

pub fn visibleNavigationItemsForBudget(projection: SessionMenuProjection, row_budget: u16) u16 {
    return SessionMenuLayout.build(projection, row_budget).visible_items;
}

pub fn composeSessionMenuRow(
    alloc: Allocator,
    projection: SessionMenuProjection,
    row_index: u16,
    width: u16,
    row_budget: u16,
) !std.ArrayList(u8) {
    const row: std.ArrayList(u8) = .empty;
    if (width == 0 or row_index >= row_budget) return row;

    const layout = SessionMenuLayout.build(projection, row_budget);
    if (row_index >= layout.row_count) return row;
    if (layout.show_header and row_index == 0) return composeHeaderRow(alloc, projection, width);
    if (layout.feedback_row == row_index) {
        if (projection.folder_question) |question| return composeFolderQuestionRow(alloc, question, width);
        return composeSelectionFailureRow(alloc, projection.selection_failure.?, width);
    }
    if (projection.load_state != .ready or layout.navigation_count == 0) {
        if (row_index < layout.row_count -| 1) return row;
        return composeStateRow(alloc, projection, width);
    }
    if (layout.load_more_row == row_index) {
        return composeLoadMoreRow(
            alloc,
            projection.isLoadMoreIndex(layout.selected),
            projection.loading_more,
            width,
        );
    }
    if (row_index < layout.first_item_row) return row;
    if (layout.visible_session_items == 0) return row;

    const body_offset = row_index - layout.first_item_row;
    const visible_offset = body_offset / layout.item_stride;
    if (visible_offset >= layout.visible_session_items) return row;
    const window_start = sessionWindowStart(projection, layout);
    const display_index = window_start + visible_offset;
    var summary = (projection.itemAt(display_index) orelse return row).*;
    summary.busy = rowBusy(projection, display_index, summary);

    // item_stride is 1: every session is a single row.
    const columns = matchingColumns(projection);
    if (layout.feedback_inline) {
        return composeCompactFailureTitleRow(
            alloc,
            summary,
            display_index == layout.selected,
            projection.now_ms,
            columns,
            width,
            compactFeedbackText(projection),
        );
    }
    const opening: ?OpeningMark = if (projection.isOpening(summary)) .{ .marker_phase = projection.marker_phase } else null;
    return composeTitleRowOpening(alloc, summary, display_index == layout.selected, projection.now_ms, columns, width, opening);
}

/// Whether the row at `display_index` shows the busy glyph: the listing found
/// its session open elsewhere, or the selected row's open just said so.
fn rowBusy(projection: SessionMenuProjection, display_index: usize, summary: session_store.SessionSummary) bool {
    if (summary.busy) return true;
    const count = projection.navigationItemCount();
    if (count == 0 or projection.selection_failure != .open_elsewhere) return false;
    return projection.selected_index % count == display_index;
}

fn compactFeedbackText(projection: SessionMenuProjection) []const u8 {
    if (projection.folder_question != null) return compact_question_text;
    return compact_retry_text;
}

/// The footer while the selected session is open elsewhere: the widest keys
/// that fit on the left, and the error on the right in the error color. A
/// cut error ends in "…" one key gap after the keys.
pub fn composeBusyHintRow(alloc: Allocator, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const keys = for (busy_row_keys) |candidate| {
        if (display_width.visibleWidth(candidate.text) <= width) break candidate;
    } else busy_row_keys[busy_row_keys.len - 1];
    try row.appendSlice(alloc, ui_render.dim_style);
    try row_text.appendClipped(alloc, &row, keys.text, width);
    try row.appendSlice(alloc, ui_render.reset_style);

    const keys_width = display_width.visibleWidth(keys.text);
    const room = @as(usize, width) -| keys_width -| keys.gap;
    if (keys_width + keys.gap > width or room < min_busy_error_columns) return row;
    const message = session_catalog.resumeFailureText(.open_elsewhere);
    const whole_width = display_width.visibleWidth(busy_glyph_prefix) + display_width.visibleWidth(message);
    const shown_width = @min(whole_width, room);
    try row.appendNTimes(alloc, ' ', @as(usize, width) - keys_width - shown_width);
    try row.appendSlice(alloc, ui_render.red_style);
    try row.appendSlice(alloc, busy_glyph_prefix);
    if (whole_width <= room) {
        try row.appendSlice(alloc, message);
    } else {
        const kept = room - display_width.visibleWidth(busy_glyph_prefix) - display_width.visibleWidth(busy_error_cut);
        try row.appendSlice(alloc, display_width.prefixByWidth(message, kept));
        try row.appendSlice(alloc, busy_error_cut);
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// A row whose session opens: its right cluster says so, after fx's
/// loading marker, which blinks while the open runs.
const OpeningMark = struct {
    marker_phase: i16,

    const label = "Opening…";
    /// `row_text.appendLoadingMarker`'s two columns.
    const marker_width = row_text.loading_marker_width;

    fn width() usize {
        return marker_width + display_width.visibleWidth(label);
    }
};

fn sessionWindowStart(projection: SessionMenuProjection, layout: SessionMenuLayout) usize {
    if (layout.session_count == 0 or layout.visible_session_items == 0) return 0;
    if (layout.selected >= layout.session_count) {
        return layout.session_count -| layout.visible_session_items;
    }
    return list_window.updateEdgeStart(
        projection.window_start,
        layout.session_count,
        layout.selected,
        layout.visible_session_items,
    );
}

fn composeHeaderRow(alloc: Allocator, projection: SessionMenuProjection, width: u16) !std.ArrayList(u8) {
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(alloc);
    try appendHeaderTitle(alloc, &wide, projection.filteredItemCount());
    inline for (@typeInfo(session_catalog.Scope).@"enum".field_values) |field_value| {
        const scope: session_catalog.Scope = @fromBackingInt(@intCast(field_value));
        try wide.appendSlice(alloc, "  ");
        try appendScopeTab(alloc, &wide, scope, scope == projection.scope);
    }
    if (display_width.visibleWidthIgnoringAnsi(wide.items) <= width) {
        return cloneClippedRow(alloc, wide.items, width);
    }

    var compact: std.ArrayList(u8) = .empty;
    defer compact.deinit(alloc);
    try appendHeaderTitle(alloc, &compact, projection.filteredItemCount());
    try compact.appendSlice(alloc, "  ");
    try appendScopeTab(alloc, &compact, projection.scope, true);
    return cloneClippedRow(alloc, compact.items, width);
}

fn appendHeaderTitle(alloc: Allocator, row: *std.ArrayList(u8), count: usize) !void {
    try row.appendSlice(alloc, ui_render.selected_completion_style);
    var buf: [48]u8 = undefined;
    const title = std.mem.print(&buf, "Sessions {d}", .{count}) catch "Sessions";
    try row.appendSlice(alloc, title);
    try row.appendSlice(alloc, ui_render.reset_style);
}

fn appendScopeTab(alloc: Allocator, row: *std.ArrayList(u8), scope: session_catalog.Scope, active: bool) !void {
    try row.appendSlice(alloc, if (active) ui_render.selected_completion_style else ui_render.dim_style);
    if (active) try row.append(alloc, '[');
    try row.appendSlice(alloc, switch (scope) {
        .current_workspace => "Current workspace",
        .all_workspaces => "All workspaces",
    });
    if (active) try row.append(alloc, ']');
    try row.appendSlice(alloc, ui_render.reset_style);
}

// Measure every matching row so navigation never shifts a column.
const MetadataColumns = struct {
    title: usize = 0,
    workspace: usize = 0,
    age: usize = 0,
    turns: usize = 0,

    const separator_width: usize = 3; // " · "
};

/// The columns the busy glyph and its space take before a title.
fn busyMarkWidth(summary: session_store.SessionSummary) usize {
    return if (summary.busy) display_width.visibleWidth(busy_glyph_prefix) else 0;
}

/// A row's title column: its glyph, when it has one, and its title.
fn titleWidth(summary: session_store.SessionSummary) usize {
    return busyMarkWidth(summary) + row_text.terminalSafeSingleLineWidth(session_catalog.displayTitle(summary));
}

fn sessionWorkspaceLabel(summary: session_store.SessionSummary) []const u8 {
    return std.Io.Dir.path.basename(session_catalog.workspacePath(summary));
}

fn sessionTurnsText(buf: []u8, history_len: usize) []const u8 {
    return std.mem.print(
        buf,
        "{d} {s}",
        .{ history_len, if (history_len == 1) "turn" else "turns" },
    ) catch "";
}

fn matchingColumns(projection: SessionMenuProjection) MetadataColumns {
    var cols: MetadataColumns = .{};
    var display_index: usize = 0;
    while (projection.itemAt(display_index)) |summary_ptr| : (display_index += 1) {
        var summary = summary_ptr.*;
        summary.busy = rowBusy(projection, display_index, summary);
        var age_buf: [32]u8 = undefined;
        const age = session_catalog.relativeActivityAgeCompact(&age_buf, summary.updated_at_ms, projection.now_ms);
        var turns_buf: [32]u8 = undefined;
        const turns = sessionTurnsText(&turns_buf, summary.history_len);
        cols.title = @max(cols.title, titleWidth(summary));
        cols.workspace = @max(cols.workspace, row_text.terminalSafeSingleLineWidth(sessionWorkspaceLabel(summary)));
        cols.age = @max(cols.age, display_width.visibleWidth(age));
        cols.turns = @max(cols.turns, display_width.visibleWidth(turns));
    }
    cols.title = @min(cols.title, maximum_title_column_width);
    return cols;
}

fn composeTitleRow(
    alloc: Allocator,
    summary: session_store.SessionSummary,
    selected: bool,
    now_ms: i64,
    columns: MetadataColumns,
    width: u16,
) !std.ArrayList(u8) {
    return composeTitleRowOpening(alloc, summary, selected, now_ms, columns, width, null);
}

fn composeTitleRowOpening(
    alloc: Allocator,
    summary: session_store.SessionSummary,
    selected: bool,
    now_ms: i64,
    columns: MetadataColumns,
    width: u16,
    opening: ?OpeningMark,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);

    const indent_width: usize = if (width <= 4) 0 else 2;
    if (indent_width > 0) try row.appendSlice(alloc, "  ");

    // Right cluster: "<workspace> · <age> · N turns", all dim, laid out in
    // fixed columns. @max with the row's own widths keeps it self-sizing when
    // no shared columns are supplied.
    var age_buf: [32]u8 = undefined;
    const age = session_catalog.relativeActivityAgeCompact(&age_buf, summary.updated_at_ms, now_ms);
    const workspace = sessionWorkspaceLabel(summary);
    var turns_buf: [32]u8 = undefined;
    const turns = sessionTurnsText(&turns_buf, summary.history_len);
    const workspace_col = @max(columns.workspace, row_text.terminalSafeSingleLineWidth(workspace));
    const age_col = @max(columns.age, display_width.visibleWidth(age));
    const turns_col = @max(columns.turns, display_width.visibleWidth(turns));
    const cluster_width = workspace_col + MetadataColumns.separator_width + age_col + MetadataColumns.separator_width + turns_col;
    // The opening row keeps the title column where the other rows have it,
    // and still fits its mark where they drop their cluster.
    const metadata_width = if (opening != null) @max(cluster_width, OpeningMark.width()) else cluster_width;

    const prefix_width = display_width.visibleWidthIgnoringAnsi(row.items);
    const content_width: usize = @as(usize, width) -| 1;
    const metadata_overhead = prefix_width + picker_presentation.inline_picker_column_gap_width + metadata_width;
    const available_title_width = content_width -| metadata_overhead;
    const show_metadata = metadata_width > 0 and available_title_width >= minimum_title_column_width;
    const measured_title_width = @min(
        @max(columns.title, titleWidth(summary)),
        maximum_title_column_width,
    );
    const title_col = if (show_metadata)
        @min(measured_title_width, available_title_width)
    else
        @as(usize, width) -| prefix_width;
    const metadata_start = prefix_width + title_col + picker_presentation.inline_picker_column_gap_width;
    // Where the cluster drops, the opening mark still follows the title
    // when the row has room for it.
    const mark_fits = opening != null and @as(usize, width) >= prefix_width + 1 + OpeningMark.width();
    const title_budget = if (show_metadata)
        title_col
    else if (mark_fits)
        @as(usize, width) -| prefix_width -| (1 + OpeningMark.width())
    else
        @as(usize, width) -| prefix_width;

    // Selection is signaled by brightness: bold bright white when selected,
    // dim gray otherwise, so the two are clearly distinct. A session open
    // elsewhere starts with its glyph, in the title's style.
    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    const mark_width = busyMarkWidth(summary);
    if (mark_width > 0 and title_budget >= mark_width) try row.appendSlice(alloc, busy_glyph_prefix);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, session_catalog.displayTitle(summary), title_budget -| mark_width);
    try row.appendSlice(alloc, ui_render.reset_style);

    if (opening) |mark| {
        if (!show_metadata and !mark_fits) return row;
        if (show_metadata) try row_text.appendSpacesToColumn(alloc, &row, metadata_start) else try row.append(alloc, ' ');
        _ = try row_text.appendLoadingMarker(alloc, &row, mark.marker_phase, OpeningMark.width());
        try row.appendSlice(alloc, ui_render.selected_completion_style);
        try row.appendSlice(alloc, OpeningMark.label);
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }
    if (show_metadata) {
        try row_text.appendSpacesToColumn(alloc, &row, metadata_start);
        // The metadata cluster tracks the row's selection: bold bright with the
        // selected title, dim gray otherwise, so the whole selected row stands out.
        try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
        // Workspace and turn count left-aligned, age right-aligned: each column
        // keeps its own digits in line. The turn count closes the row, so it
        // needs no trailing padding.
        try row_text.appendTerminalSafeSingleLine(alloc, &row, workspace, workspace_col);
        try row_text.appendSpacesToColumn(alloc, &row, metadata_start + workspace_col);
        try row.appendSlice(alloc, " · ");
        try row.appendNTimes(alloc, ' ', age_col - display_width.visibleWidth(age));
        try row.appendSlice(alloc, age);
        try row.appendSlice(alloc, " · ");
        try row.appendSlice(alloc, turns);
        try row.appendSlice(alloc, ui_render.reset_style);
    }
    return row;
}

fn composeLoadMoreRow(
    alloc: Allocator,
    selected: bool,
    loading: bool,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const indent_width: usize = if (width <= 4) 0 else 2;
    if (indent_width > 0) try row.appendSlice(alloc, "  ");
    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    try row_text.appendSingleLineEllipsized(
        alloc,
        &row,
        if (loading) "↓ Loading more…" else "↓ Load more",
        @as(usize, width) -| indent_width,
    );
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn composeStateRow(alloc: Allocator, projection: SessionMenuProjection, width: u16) !std.ArrayList(u8) {
    const message = switch (projection.load_state) {
        .loading => "Loading sessions…",
        .failed => "Unable to load sessions.",
        // The first part has no match yet; the rest may have one.
        .ready => if (projection.rest_loading) "Loading sessions…" else "No sessions found.",
    };
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width > 4) try row.appendSlice(alloc, "  ");
    try row.appendSlice(alloc, ui_render.dim_style);
    try row_text.appendClipped(alloc, &row, message, width -| 2);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn composeSelectionFailureRow(
    alloc: Allocator,
    failure: session_catalog.ResumeFailure,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const indent_width: usize = if (width > 4) 2 else 0;
    if (indent_width > 0) try row.appendSlice(alloc, "  ");
    try row.appendSlice(alloc, ui_render.red_style);
    const message = session_catalog.resumeFailureText(failure);
    try row_text.appendSingleLineEllipsized(
        alloc,
        &row,
        message,
        @as(usize, width) -| indent_width,
    );
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// The row that asks where the picked session works: restart fx in its own
/// folder, or open it here. While the restart would stop other work, it
/// says what to do instead.
fn composeFolderQuestionRow(
    alloc: Allocator,
    question: SessionMenuProjection.FolderQuestion,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const indent_width: usize = if (width > 4) 2 else 0;
    if (indent_width > 0) try row.appendSlice(alloc, "  ");
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    const folder = text_utils.terminalSafe(question.folder);
    if (question.refused) {
        try text.writer.print("A restart would stop the other agents. Close them, or run fx --resume {f} in {f}.", .{ text_utils.terminalSafe(question.session_id), folder });
        try row.appendSlice(alloc, ui_render.red_style);
    } else {
        try text.writer.print("This session works in {f}. Restart fx there?", .{folder});
    }
    try row_text.appendSingleLineEllipsized(alloc, &row, text.written(), @as(usize, width) -| indent_width);
    if (question.refused) try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn composeCompactFailureTitleRow(
    alloc: Allocator,
    summary: session_store.SessionSummary,
    selected: bool,
    now_ms: i64,
    columns: MetadataColumns,
    width: u16,
    retry_text: []const u8,
) !std.ArrayList(u8) {
    const retry_width: u16 = @intCast(display_width.visibleWidth(retry_text));
    const suffix_width = @min(width, retry_width);
    var row = try composeTitleRow(
        alloc,
        summary,
        selected,
        now_ms,
        columns,
        width -| suffix_width,
    );
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, ui_render.red_style);
    try row_text.appendClipped(alloc, &row, retry_text, suffix_width);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn cloneClippedRow(alloc: Allocator, bytes: []const u8, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row_text.appendClipped(alloc, &row, bytes, width);
    // A cut can leave a tab's style open; the next row must not draw in it.
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

test "resume menu starts every turn count in the same column" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{
        .{
            .id = @constCast("one"),
            .workspace_root = @constCast("/tmp/resume-catalog"),
            .title = @constCast("single turn"),
            .created_at_ms = 1,
            .updated_at_ms = 1_000,
            .conversation_language = .literal("en"),
            .history_len = 1,
        },
        .{
            .id = @constCast("two"),
            .workspace_root = @constCast("/tmp/resume-catalog"),
            .title = @constCast("many turns"),
            .created_at_ms = 1,
            .updated_at_ms = 1_000,
            .conversation_language = .literal("en"),
            .history_len = 12,
        },
    };
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .scope = .current_workspace,
        .now_ms = 1_000 + 8 * std.time.ms_per_min,
    };

    var first = try composeSessionMenuRow(alloc, projection, 2, 120, 5);
    defer first.deinit(alloc);
    var second = try composeSessionMenuRow(alloc, projection, 3, 120, 5);
    defer second.deinit(alloc);

    const first_turns = std.mem.find(u8, first.items, "1 turn") orelse return error.TestMissingTurnCount;
    const second_turns = std.mem.find(u8, second.items, "12 turns") orelse return error.TestMissingTurnCount;
    try std.testing.expectEqual(
        display_width.visibleWidthIgnoringAnsi(first.items[0..first_turns]),
        display_width.visibleWidthIgnoringAnsi(second.items[0..second_turns]),
    );
}

test "resume menu renders each session on one line with a right metadata cluster" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .workspace_root = @constCast("/Users/example/Developer/Fx/worktrees/resume-catalog"),
        .title = @constCast("Redesign resume menu"),
        .created_at_ms = 1,
        .updated_at_ms = 1_000,
        .conversation_language = .literal("en"),
        .history_len = 24,
    }};
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .scope = .current_workspace,
        .now_ms = 1_000 + 8 * std.time.ms_per_min,
    };

    var header = try composeSessionMenuRow(alloc, projection, 0, 120, 4);
    defer header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, header.items, "Sessions 1") != null);
    try std.testing.expect(std.mem.find(u8, header.items, "[Current workspace]") != null);
    try std.testing.expect(std.mem.find(u8, header.items, "All workspaces") != null);

    var title = try composeSessionMenuRow(alloc, projection, 2, 120, 4);
    defer title.deinit(alloc);
    // Single line, no selection marker: title plus the dim right cluster
    // "<workspace> · <age> · N turns" using the workspace basename.
    try std.testing.expect(std.mem.find(u8, title.items, "Redesign resume menu") != null);
    try std.testing.expect(std.mem.find(u8, title.items, "resume-catalog · 8m · 24 turns") != null);
    try std.testing.expect(std.mem.find(u8, title.items, "●") == null);
    try std.testing.expect(std.mem.find(u8, title.items, "○") == null);
}

/// `bytes` without its CSI sequences, for tests that read a row as a person
/// sees it. Caller owns the result.
fn testPlainText(alloc: Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < bytes.len) {
        if (bytes[index] == 0x1b and index + 1 < bytes.len and bytes[index + 1] == '[') {
            index += 2;
            while (index < bytes.len and (bytes[index] < 0x40 or bytes[index] > 0x7e)) index += 1;
            index += 1;
            continue;
        }
        try out.append(alloc, bytes[index]);
        index += 1;
    }
    return out.toOwnedSlice(alloc);
}

const test_busy_summaries = [_]session_store.SessionSummary{
    .{
        .id = @constCast("held"),
        .workspace_root = @constCast("/Users/example/resume-catalog"),
        .title = @constCast("Held elsewhere"),
        .created_at_ms = 1,
        .updated_at_ms = 1_000,
        .conversation_language = .literal("en"),
        .history_len = 3,
        .busy = true,
    },
    .{
        .id = @constCast("free"),
        .workspace_root = @constCast("/Users/example/resume-catalog"),
        .title = @constCast("Free session"),
        .created_at_ms = 1,
        .updated_at_ms = 1_000,
        .conversation_language = .literal("en"),
        .history_len = 12,
    },
};

test "resume menu marks a session open elsewhere with a glyph before its title" {
    const alloc = std.testing.allocator;
    var projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &test_busy_summaries,
        .scope = .current_workspace,
        .selected_index = 1,
        .now_ms = 1_000 + 8 * std.time.ms_per_min,
    };

    var held = try composeSessionMenuRow(alloc, projection, 2, 120, 5);
    defer held.deinit(alloc);
    var free = try composeSessionMenuRow(alloc, projection, 3, 120, 5);
    defer free.deinit(alloc);
    const held_text = try testPlainText(alloc, held.items);
    defer alloc.free(held_text);
    const free_text = try testPlainText(alloc, free.items);
    defer alloc.free(free_text);
    // The glyph takes the title's place and pushes it right; a free row's
    // title stays where it was.
    try std.testing.expect(std.mem.startsWith(u8, held_text, "  " ++ busy_glyph ++ " Held elsewhere"));
    try std.testing.expect(std.mem.startsWith(u8, free_text, "  Free session"));
    const dim_glyph = try std.mem.concat(alloc, u8, &.{ "  ", ui_render.dim_style, busy_glyph });
    defer alloc.free(dim_glyph);
    try std.testing.expect(std.mem.startsWith(u8, held.items, dim_glyph));
    try std.testing.expect(std.mem.find(u8, held_text, "another fx") == null);
    // The glyph counts in the title column, so the other columns stay in line.
    const held_turns = std.mem.find(u8, held_text, "3 turns") orelse return error.TestMissingTurnCount;
    const free_turns = std.mem.find(u8, free_text, "12 turns") orelse return error.TestMissingTurnCount;
    try std.testing.expectEqual(
        display_width.visibleWidth(held_text[0..held_turns]),
        display_width.visibleWidth(free_text[0..free_turns]),
    );
    try std.testing.expect(std.mem.endsWith(u8, held_text, "3 turns"));

    // Selected, the glyph turns bold with the title.
    projection.selected_index = 0;
    var selected = try composeSessionMenuRow(alloc, projection, 2, 120, 5);
    defer selected.deinit(alloc);
    const glyph_then_title = try std.mem.concat(alloc, u8, &.{ "  ", ui_render.selected_completion_style, busy_glyph ++ " Held elsewhere" });
    defer alloc.free(glyph_then_title);
    try std.testing.expect(std.mem.startsWith(u8, selected.items, glyph_then_title));

    // Too narrow for the cluster: the glyph and title keep the row.
    var narrow = try composeSessionMenuRow(alloc, projection, 2, 20, 5);
    defer narrow.deinit(alloc);
    const narrow_text = try testPlainText(alloc, narrow.items);
    defer alloc.free(narrow_text);
    try std.testing.expect(std.mem.startsWith(u8, narrow_text, "  " ++ busy_glyph ++ " Held"));
    try std.testing.expect(display_width.visibleWidth(narrow_text) <= 20);
}

test "resume menu shows a failed open of a busy session in the footer, not under the list" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .title = @constCast("Selected session"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    }};
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .selection_failure = .open_elsewhere,
    };
    for ([_]u16{ 2, 3, 4 }) |row_budget| {
        var saw_title = false;
        var row_index: u16 = 0;
        while (row_index < row_budget) : (row_index += 1) {
            var row = try composeSessionMenuRow(alloc, projection, row_index, 100, row_budget);
            defer row.deinit(alloc);
            const text = try testPlainText(alloc, row.items);
            defer alloc.free(text);
            try std.testing.expect(std.mem.find(u8, text, "elsewhere") == null);
            try std.testing.expect(std.mem.find(u8, text, "another fx") == null);
            try std.testing.expect(std.mem.find(u8, text, "busy") == null);
            // The open's own answer marks the row, whatever the listing said.
            if (std.mem.find(u8, text, "Selected session") != null) {
                saw_title = true;
                try std.testing.expect(std.mem.find(u8, text, busy_glyph ++ " Selected session") != null);
            }
        }
        try std.testing.expect(saw_title);
    }
}

test "resume menu footer keeps the busy row's keys left and its error right, cut with the keys' own gap" {
    const alloc = std.testing.allocator;
    const keys = "enter retry     f fork     esc back";
    const message = session_catalog.resumeFailureText(.open_elsewhere);
    try std.testing.expectEqualStrings("Session is open elsewhere. Close it first, or fork it.", message);

    var wide = try composeBusyHintRow(alloc, 120);
    defer wide.deinit(alloc);
    const wide_text = try testPlainText(alloc, wide.items);
    defer alloc.free(wide_text);
    try std.testing.expect(std.mem.startsWith(u8, wide_text, keys ++ "     "));
    try std.testing.expect(std.mem.endsWith(u8, wide_text, message));
    try std.testing.expect(std.mem.endsWith(u8, wide_text[0 .. wide_text.len - message.len], busy_glyph ++ " "));
    try std.testing.expectEqual(@as(usize, 120), display_width.visibleWidth(wide_text));
    const error_at = std.mem.find(u8, wide.items, busy_glyph) orelse return error.TestMissingGlyph;
    try std.testing.expect(std.mem.endsWith(u8, wide.items[0..error_at], ui_render.red_style));

    // The mockup's narrow width: the error starts one key gap after the
    // keys and ends at the edge in "…".
    var narrow = try composeBusyHintRow(alloc, 80);
    defer narrow.deinit(alloc);
    const narrow_text = try testPlainText(alloc, narrow.items);
    defer alloc.free(narrow_text);
    try std.testing.expect(std.mem.startsWith(u8, narrow_text, keys ++ "     " ++ busy_glyph ++ " Session is open elsewhere."));
    try std.testing.expect(std.mem.endsWith(u8, narrow_text, "…"));
    try std.testing.expect(std.mem.find(u8, narrow_text, "...") == null);
    try std.testing.expectEqual(@as(usize, 80), display_width.visibleWidth(narrow_text));

    // No room for a readable error: the widest keys that fit, alone.
    var tight = try composeBusyHintRow(alloc, 40);
    defer tight.deinit(alloc);
    const tight_text = try testPlainText(alloc, tight.items);
    defer alloc.free(tight_text);
    try std.testing.expectEqualStrings(keys, tight_text);
}

test "resume menu renders loading empty and failure states" {
    const alloc = std.testing.allocator;
    const states = [_]struct { state: session_catalog.LoadState, text: []const u8 }{
        .{ .state = .loading, .text = "Loading sessions…" },
        .{ .state = .ready, .text = "No sessions found." },
        .{ .state = .failed, .text = "Unable to load sessions." },
    };
    for (states) |state| {
        const projection: SessionMenuProjection = .{ .active = true, .load_state = state.state };
        var row = try composeSessionMenuRow(alloc, projection, 2, 80, 3);
        defer row.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, row.items, state.text) != null);
    }
}

test "resume menu explains retryable selected session contention" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .title = @constCast("Selected session"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    }};
    const cases = [_]struct {
        failure: session_catalog.ResumeFailure,
        message: []const u8,
    }{
        .{
            .failure = .being_updated,
            .message = "This session is being updated. Wait a moment, then press enter to retry.",
        },
        .{
            .failure = .unavailable,
            .message = "Unable to resume this session.",
        },
    };

    for (cases) |case| {
        const projection: SessionMenuProjection = .{
            .active = true,
            .load_state = .ready,
            .summaries = &summaries,
            .selection_failure = case.failure,
        };
        var row = try composeSessionMenuRow(alloc, projection, 1, 100, 4);
        defer row.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, row.items, case.message) != null);
        try std.testing.expect(std.mem.find(u8, row.items, "SessionCommitBoundaryUnavailable") == null);
    }
}

test "resume menu keeps selected title and retry feedback in compact layouts" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .workspace_root = @constCast("/workspace"),
        .title = @constCast("Selected session"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    }};
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .selection_failure = .being_updated,
    };

    try std.testing.expectEqual(@as(u16, 1), visibleNavigationItemsForBudget(projection, 2));
    var two_row = try composeSessionMenuRow(alloc, projection, 1, 100, 2);
    defer two_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, two_row.items, "Selected session") != null);
    try std.testing.expect(std.mem.find(u8, two_row.items, "retry") != null);

    try std.testing.expectEqual(@as(u16, 1), visibleNavigationItemsForBudget(projection, 3));
    var three_row_title = try composeSessionMenuRow(alloc, projection, 1, 100, 3);
    defer three_row_title.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, three_row_title.items, "Selected session") != null);
    var three_row_feedback = try composeSessionMenuRow(alloc, projection, 2, 100, 3);
    defer three_row_feedback.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, three_row_feedback.items, "press enter to retry") != null);

    var paged_projection = projection;
    paged_projection.has_more = true;
    for ([_]u16{ 4, 5 }) |row_budget| {
        try std.testing.expectEqual(
            @as(u16, 2),
            visibleNavigationItemsForBudget(paged_projection, row_budget),
        );
        var paged_feedback = try composeSessionMenuRow(
            alloc,
            paged_projection,
            1,
            100,
            row_budget,
        );
        defer paged_feedback.deinit(alloc);
        try std.testing.expect(
            std.mem.find(u8, paged_feedback.items, "press enter to retry") != null,
        );
        var paged_title = try composeSessionMenuRow(
            alloc,
            paged_projection,
            2,
            100,
            row_budget,
        );
        defer paged_title.deinit(alloc);
        try std.testing.expect(
            std.mem.find(u8, paged_title.items, "Selected session") != null,
        );
        var load_more = try composeSessionMenuRow(
            alloc,
            paged_projection,
            row_budget - 1,
            100,
            row_budget,
        );
        defer load_more.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, load_more.items, "Load more") != null);
    }
}

test "resume menu keeps long titles on one narrow row without a workspace spill row" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .workspace_root = @constCast("/Users/example/Developer/Fx/worktrees/a-very-long-session-catalog-worktree"),
        .title = @constCast("Investigate a very long session catalog rendering issue"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    }};
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
    };

    var title = try composeSessionMenuRow(alloc, projection, 2, 32, 4);
    defer title.deinit(alloc);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(title.items) <= 32);
    try std.testing.expect(std.mem.find(u8, title.items, "…") != null);
    try std.testing.expect(std.mem.findScalar(u8, title.items, '\n') == null);

    var next_row = try composeSessionMenuRow(alloc, projection, 3, 32, 4);
    defer next_row.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), next_row.items.len);
}

test "resume menu cuts long titles with trailing ellipsis when narrow" {
    const alloc = std.testing.allocator;
    const session = session_store.SessionSummary{
        .id = @constCast("alpha"),
        .workspace_root = @constCast("/workspace"),
        .title = @constCast("Shared production composer regression investigation session alpha"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    };

    var row = try composeTitleRow(alloc, session, true, 1, .{}, 64);
    defer row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row.items, "Shared production composer") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "…") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "session alpha") == null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 64);
}

test "resume menu metadata follows the widest matching title across windows" {
    const alloc = std.testing.allocator;
    const now_ms = 2 * std.time.ms_per_min;
    const summaries = [_]session_store.SessionSummary{
        .{
            .id = @constCast("alpha"),
            .workspace_root = @constCast("/workspace/alpha-worktree"),
            .title = @constCast("A"),
            .created_at_ms = 1,
            .updated_at_ms = std.time.ms_per_min,
            .conversation_language = .literal("en"),
            .history_len = 1,
        },
        .{
            .id = @constCast("long"),
            .workspace_root = @constCast("/workspace/long-worktree"),
            .title = @constCast("Longest title"),
            .created_at_ms = 1,
            .updated_at_ms = std.time.ms_per_min,
            .conversation_language = .literal("en"),
            .history_len = 100,
        },
    };
    const first_projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .selected_index = 0,
        .now_ms = now_ms,
    };
    var first = try composeSessionMenuRow(alloc, first_projection, 2, 100, 3);
    defer first.deinit(alloc);
    const first_workspace = std.mem.find(u8, first.items, "alpha-worktree") orelse
        return error.ExpectedFirstWorkspace;
    const first_turns = std.mem.find(u8, first.items, "1 turn") orelse
        return error.ExpectedFirstTurnCount;

    var second_projection = first_projection;
    second_projection.selected_index = 1;
    var second = try composeSessionMenuRow(alloc, second_projection, 2, 100, 3);
    defer second.deinit(alloc);
    const second_workspace = std.mem.find(u8, second.items, "long-worktree") orelse
        return error.ExpectedSecondWorkspace;
    const second_turns = std.mem.find(u8, second.items, "100 turns") orelse
        return error.ExpectedSecondTurnCount;

    try std.testing.expectEqual(
        @as(usize, 19),
        display_width.visibleWidthIgnoringAnsi(first.items[0..first_workspace]),
    );
    try std.testing.expectEqual(
        display_width.visibleWidthIgnoringAnsi(first.items[0..first_workspace]),
        display_width.visibleWidthIgnoringAnsi(second.items[0..second_workspace]),
    );
    try std.testing.expectEqual(
        display_width.visibleWidthIgnoringAnsi(first.items[0..first_turns]),
        display_width.visibleWidthIgnoringAnsi(second.items[0..second_turns]),
    );
}

test "resume menu keeps a complete compact item within a three row budget" {
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .workspace_root = @constCast("/workspace"),
        .title = @constCast("Compact session"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    }};
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
    };

    try std.testing.expectEqual(@as(u16, 3), menuRowCount(projection, 80, 3));
    try std.testing.expectEqual(@as(u16, 1), visibleNavigationItemsForBudget(projection, 3));
}

test "resume menu prioritizes content within a one row budget" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .workspace_root = @constCast("/workspace"),
        .title = @constCast("Selected session"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    }};
    const selected_projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
    };
    var selected = try composeSessionMenuRow(alloc, selected_projection, 0, 80, 1);
    defer selected.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, selected.items, "Selected session") != null);
    try std.testing.expect(std.mem.find(u8, selected.items, "Sessions 1") == null);

    const empty_projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
    };
    var empty = try composeSessionMenuRow(alloc, empty_projection, 0, 80, 1);
    defer empty.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, empty.items, "No sessions found.") != null);
    try std.testing.expect(std.mem.find(u8, empty.items, "Sessions 0") == null);
}

test "resume menu clips long titles before metadata across VT widths" {
    const alloc = std.testing.allocator;
    const long_title = "Investigate an extremely long terminal rendering regression while preserving the session metadata columns at every supported width";
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .workspace_root = @constCast("/workspace/inline-core-menus"),
        .title = @constCast(long_title),
        .created_at_ms = 1,
        .updated_at_ms = std.time.ms_per_min,
        .conversation_language = .literal("en"),
        .history_len = 100,
    }};
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .now_ms = 2 * std.time.ms_per_min,
    };
    const cases = [_]struct {
        width: u16,
        expect_metadata: bool,
        expect_full_title: bool,
    }{
        .{ .width = 40, .expect_metadata = false, .expect_full_title = false },
        .{ .width = 80, .expect_metadata = true, .expect_full_title = false },
        .{ .width = 120, .expect_metadata = true, .expect_full_title = false },
        .{ .width = 220, .expect_metadata = true, .expect_full_title = false },
    };

    for (cases) |case| {
        var row = try composeSessionMenuRow(alloc, projection, 2, case.width, 3);
        defer row.deinit(alloc);
        var grid = try vt_emulator.Grid.init(alloc, case.width, 1);
        defer grid.deinit();
        try grid.feed(row.items);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        try grid.rowTextTrimmed(1, &text);
        try std.testing.expectEqual(
            case.expect_metadata,
            std.mem.find(u8, text.items, "inline-core-menus") != null,
        );
        try std.testing.expectEqual(
            case.expect_full_title,
            std.mem.find(u8, text.items, long_title) != null,
        );
        if (!case.expect_full_title) {
            try std.testing.expect(std.mem.find(u8, text.items, "…") != null);
        }
    }
}

test "resume menu renders a navigable load more action" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .workspace_root = @constCast("/workspace"),
        .title = @constCast("First page"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    }};
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .has_more = true,
        .selected_index = 1,
    };

    try std.testing.expectEqual(@as(usize, 2), projection.navigationItemCount());
    const row_budget: u16 = 7;
    const row_count = menuRowCount(projection, 80, row_budget);
    var header = try composeSessionMenuRow(alloc, projection, 0, 80, row_budget);
    defer header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, header.items, "Sessions 1") != null);

    var action = try composeSessionMenuRow(alloc, projection, row_count - 1, 80, row_budget);
    defer action.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, action.items, "↓ Load more") != null);

    var loading_projection = projection;
    loading_projection.loading_more = true;
    var loading = try composeSessionMenuRow(
        alloc,
        loading_projection,
        row_count - 1,
        80,
        row_budget,
    );
    defer loading.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, loading.items, "↓ Loading more…") != null);
}

test "resume menu keeps the selected paginated action visible in two rows" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .workspace_root = @constCast("/workspace"),
        .title = @constCast("Selected session"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    }};
    var projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .has_more = true,
    };

    var selected_session = try composeSessionMenuRow(alloc, projection, 1, 80, 2);
    defer selected_session.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, selected_session.items, "Selected session") != null);
    try std.testing.expect(std.mem.find(u8, selected_session.items, "Load more") == null);

    projection.selected_index = 1;
    var selected_load_more = try composeSessionMenuRow(alloc, projection, 1, 80, 2);
    defer selected_load_more.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, selected_load_more.items, "Load more") != null);
}

test "resume menu shows the opening session's row as opening, in the column the cluster starts in" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{
        .{
            .id = @constCast("one"),
            .workspace_root = @constCast("/Users/example/app"),
            .title = @constCast("First session"),
            .created_at_ms = 1,
            .updated_at_ms = 1_000,
            .conversation_language = .literal("en"),
            .history_len = 3,
        },
        .{
            .id = @constCast("two"),
            .workspace_root = @constCast("/Users/example/app"),
            .title = @constCast("Second session"),
            .created_at_ms = 1,
            .updated_at_ms = 1_000,
            .conversation_language = .literal("en"),
            .history_len = 5,
        },
    };
    var projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .selected_index = 1,
        .now_ms = 1_000 + 8 * std.time.ms_per_min,
        .opening_id = "two",
    };
    try std.testing.expect(projection.showsOpening());

    const plain_text = try menuRowText(alloc, projection, 2, 100);
    defer alloc.free(plain_text);
    const opening_text = try menuRowText(alloc, projection, 3, 100);
    defer alloc.free(opening_text);
    try std.testing.expect(std.mem.find(u8, plain_text, "app · 8m · 3 turns") != null);
    try std.testing.expect(std.mem.find(u8, plain_text, "Opening") == null);
    try std.testing.expect(std.mem.find(u8, opening_text, "Second session") != null);
    try std.testing.expect(std.mem.find(u8, opening_text, "5 turns") == null);
    // fx's loading marker, the `•` of `• Thinking`, where the cluster starts.
    try std.testing.expectEqual(std.mem.find(u8, plain_text, "app ·").?, std.mem.find(u8, opening_text, "• Opening…").?);
    var opening = try composeSessionMenuRow(alloc, projection, 3, 100, 5);
    defer opening.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, opening.items, ui_render.permission_auto_style) != null);

    // The blink's off phase keeps the label where it was.
    projection.marker_phase = render_request.blink_half_period_frames - render_request.animation_padding;
    const dark_text = try menuRowText(alloc, projection, 3, 100);
    defer alloc.free(dark_text);
    try std.testing.expect(std.mem.find(u8, dark_text, "•") == null);
    const lit_column = display_width.visibleWidth(opening_text[0..std.mem.find(u8, opening_text, "Opening…").?]);
    const dark_column = display_width.visibleWidth(dark_text[0..std.mem.find(u8, dark_text, "Opening…").?]);
    try std.testing.expectEqual(lit_column, dark_column);

    // Too narrow for the cluster: the mark still follows the title.
    projection.marker_phase = 0;
    const narrow_text = try menuRowText(alloc, projection, 3, 24);
    defer alloc.free(narrow_text);
    try std.testing.expect(std.mem.find(u8, narrow_text, "• Opening…") != null);

    // Once the row is filtered out, or nothing opens, no row shows it.
    projection.opening_id = "three";
    try std.testing.expect(!projection.showsOpening());
    projection.opening_id = null;
    try std.testing.expect(!projection.showsOpening());
}

/// Row `row_index` of the session menu as a terminal shows it. Caller owns.
fn menuRowText(alloc: Allocator, projection: SessionMenuProjection, row_index: u16, width: u16) ![]u8 {
    var row = try composeSessionMenuRow(alloc, projection, row_index, width, 5);
    defer row.deinit(alloc);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
    var grid = try vt_emulator.Grid.init(alloc, width, 1);
    defer grid.deinit();
    try grid.feed(row.items);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    try grid.rowTextTrimmed(1, &text);
    return text.toOwnedSlice(alloc);
}

test "resume menu says sessions still load when a search has no match in the first part of a listing" {
    const alloc = std.testing.allocator;
    var projection: SessionMenuProjection = .{ .active = true, .load_state = .ready, .rest_loading = true };
    var row = try composeSessionMenuRow(alloc, projection, 2, 80, 3);
    defer row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row.items, "Loading sessions…") != null);
    projection.rest_loading = false;
    var done = try composeSessionMenuRow(alloc, projection, 2, 80, 3);
    defer done.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, done.items, "No sessions found.") != null);
}

test "resume menu caps long URL titles at 60 columns with trailing ellipsis on wide terminals" {
    const alloc = std.testing.allocator;
    const long_url = "https://x.com/i/oauth2/authorize?client_id=dGp1WjlNSEx6VUM0TGUwZHZmdkY&redirect_uri=http%3A%2F%2Flocalhost%3A8080%2Fcallback&response_type=code&scope=tweet.read";
    const exact_sixty = "123456789012345678901234567890123456789012345678901234567890";
    const summaries = [_]session_store.SessionSummary{
        .{
            .id = @constCast("short"),
            .workspace_root = @constCast("/Users/example/research"),
            .title = @constCast("Short session"),
            .created_at_ms = 1,
            .updated_at_ms = 1_000,
            .conversation_language = .literal("en"),
            .history_len = 8,
        },
        .{
            .id = @constCast("url"),
            .workspace_root = @constCast("/Users/example/research"),
            .title = @constCast(long_url),
            .created_at_ms = 1,
            .updated_at_ms = 1_000,
            .conversation_language = .literal("en"),
            .history_len = 1,
        },
        .{
            .id = @constCast("sixty"),
            .workspace_root = @constCast("/Users/example/research"),
            .title = @constCast(exact_sixty),
            .created_at_ms = 1,
            .updated_at_ms = 1_000,
            .conversation_language = .literal("en"),
            .history_len = 2,
        },
    };
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .now_ms = 1_000 + 3 * std.time.ms_per_day,
    };

    // The column is the same at every width a person may use: a wide
    // terminal must not let a pasted URL carry the metadata to the edge.
    for ([_]u16{ 120, 200, 320 }) |width| {
        const short_text = try menuRowText(alloc, projection, 2, width);
        defer alloc.free(short_text);
        const url_text = try menuRowText(alloc, projection, 3, width);
        defer alloc.free(url_text);
        const sixty_text = try menuRowText(alloc, projection, 4, width);
        defer alloc.free(sixty_text);

        // 2-cell indent + 60-cell capped title column + 4-cell gap = column 66.
        const expected_metadata_col: usize = 2 + 60 + picker_presentation.inline_picker_column_gap_width;
        const short_meta = std.mem.find(u8, short_text, "research · 3d · 8 turns") orelse return error.MissingShortMetadata;
        const url_meta = std.mem.find(u8, url_text, "research · 3d · 1 turn") orelse return error.MissingUrlMetadata;
        const sixty_meta = std.mem.find(u8, sixty_text, "research · 3d · 2 turns") orelse return error.MissingSixtyMetadata;
        try std.testing.expectEqual(expected_metadata_col, display_width.visibleWidth(short_text[0..short_meta]));
        try std.testing.expectEqual(expected_metadata_col, display_width.visibleWidth(url_text[0..url_meta]));
        try std.testing.expectEqual(expected_metadata_col, display_width.visibleWidth(sixty_text[0..sixty_meta]));

        // Trailing ellipsis keeps the readable URL prefix and drops the query tail.
        try std.testing.expect(std.mem.find(u8, url_text, long_url[0..59] ++ "…") != null);
        try std.testing.expect(std.mem.find(u8, url_text, "response_type") == null);

        // A 60-cell title fits whole without an ellipsis.
        try std.testing.expect(std.mem.find(u8, sixty_text, exact_sixty) != null);
        try std.testing.expect(std.mem.find(u8, sixty_text, "…") == null);
    }
}

test "resume menu escapes terminal control sequences in saved titles" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("esc"),
        .workspace_root = @constCast("/Users/example/research"),
        .title = @constCast("bad\x1b[31mtitle\nnext"),
        .created_at_ms = 1,
        .updated_at_ms = 1_000,
        .conversation_language = .literal("en"),
        .history_len = 1,
    }};
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .now_ms = 1_000 + std.time.ms_per_min,
    };

    const row_text_out = try menuRowText(alloc, projection, 2, 120);
    defer alloc.free(row_text_out);
    try std.testing.expect(std.mem.find(u8, row_text_out, "\\x1b[31m") != null);
    try std.testing.expect(std.mem.find(u8, row_text_out, "research · 1m · 1 turn") != null);
}

test "resume menu escapes terminal control sequences in saved workspace basenames and keeps metadata aligned" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{
        .{
            .id = @constCast("esc-ws"),
            .workspace_root = @constCast("/Users/example/ws\x1b[31mred\nnext"),
            .title = @constCast("Bad workspace"),
            .created_at_ms = 1,
            .updated_at_ms = 1_000,
            .conversation_language = .literal("en"),
            .history_len = 1,
        },
        .{
            .id = @constCast("plain-ws"),
            .workspace_root = @constCast("/Users/example/research"),
            .title = @constCast("Plain workspace"),
            .created_at_ms = 1,
            .updated_at_ms = 1_000,
            .conversation_language = .literal("en"),
            .history_len = 2,
        },
    };
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .now_ms = 1_000 + std.time.ms_per_min,
    };

    var raw_bad = try composeSessionMenuRow(alloc, projection, 2, 120, 5);
    defer raw_bad.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, raw_bad.items, "\x1b[31m") == null);

    const bad_text = try menuRowText(alloc, projection, 2, 120);
    defer alloc.free(bad_text);
    const plain_text = try menuRowText(alloc, projection, 3, 120);
    defer alloc.free(plain_text);

    try std.testing.expect(std.mem.find(u8, bad_text, "ws\\x1b[31mred next · 1m · 1 turn") != null);
    const bad_age = std.mem.find(u8, bad_text, " · 1m · ") orelse return error.MissingBadAge;
    const plain_age = std.mem.find(u8, plain_text, " · 1m · ") orelse return error.MissingPlainAge;
    try std.testing.expectEqual(
        display_width.visibleWidth(bad_text[0..bad_age]),
        display_width.visibleWidth(plain_text[0..plain_age]),
    );
}

test "a resume menu header cut at the row's edge leaves no style open" {
    // From #4803's review: the header was cut inside a tab's style with no
    // reset after it, so on a narrow row the next row drew in that style.
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .workspace_root = @constCast("/workspace/one"),
        .title = @constCast("First session"),
        .created_at_ms = 1,
        .updated_at_ms = std.time.ms_per_min,
        .conversation_language = .literal("en"),
        .history_len = 4,
    }};
    for (std.enums.values(session_catalog.Scope)) |scope| {
        const projection: SessionMenuProjection = .{
            .active = true,
            .load_state = .ready,
            .summaries = &summaries,
            .now_ms = 2 * std.time.ms_per_min,
            .scope = scope,
        };
        var width: u16 = 1;
        while (width <= 60) : (width += 1) {
            errdefer std.debug.print("scope {t} at {d} columns\n", .{ scope, width });
            var row = try composeSessionMenuRow(alloc, projection, 0, width, 10);
            defer row.deinit(alloc);
            var grid = try vt_emulator.Grid.init(alloc, width, 1);
            defer grid.deinit();
            try grid.feed(row.items);
            try std.testing.expect(grid.current_style.eql(.{}));
        }
    }
}
