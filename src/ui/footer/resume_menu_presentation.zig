const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const fuzzy_match = @import("../../core/shared/fuzzy_match.zig");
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
const max_visible_items: u16 = 20;
pub const max_inline_rows: u16 = header_rows + roomy_top_gap_rows + max_visible_items;
const minimum_title_column_width: usize = 12;
const maximum_title_column_width: usize = 60;
// Each session is a single line now: the workspace, age, and turn count live
// in the title row's right cluster, so there is no separate path row or gap.
const path_rows: u16 = 0;
const item_gap_rows: u16 = 0;

const compact_retry_text = " · retry";
const compact_busy_text = " · busy, f fork";
const compact_question_text = " · restart there?";

/// The keys the busy row takes, widest first: the row of a session another
/// fx has open.
pub const busy_row_hint_variants = [_][]const u8{
    "enter retry     f fork     esc back",
    "enter retry  f fork  esc back",
    "enter f esc",
};

/// The keys the folder question takes, widest first (D112).
pub const folder_question_hint_variants = [_][]const u8{
    "enter restart there     n open here     esc back",
    "enter restart there  n open here  esc back",
    "enter restart  n here  esc back",
    "enter n esc",
};

/// Shown on the hint row when Enter was pressed while sessions were still
/// loading, widest first, until the list finishes loading or closes (RULES D9).
pub const loading_enter_hint_variants = [_][]const u8{
    "loading sessions… press enter when the list appears     esc close",
    "loading sessions… enter when the list appears  esc close",
    "loading… enter when listed  esc close",
    "loading…  esc close",
    "esc close",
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
        return buildWithCount(projection, if (row_budget == 0) 0 else projection.filteredItemCount(), row_budget);
    }

    fn buildWithCount(projection: SessionMenuProjection, session_count: usize, row_budget: u16) SessionMenuLayout {
        if (row_budget == 0) return .{};

        const navigation_count = session_count + @intFromBool(projection.has_more);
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

fn composeSessionMenuRow(
    alloc: Allocator,
    projection: SessionMenuProjection,
    row_index: u16,
    width: u16,
    row_budget: u16,
) !std.ArrayList(u8) {
    return composePreparedSessionMenuRow(alloc, &prepareSessionMenu(projection, width, row_budget), row_index);
}

/// Composes one row of a prepared session menu. Caller owns the returned list.
pub fn composePreparedSessionMenuRow(alloc: Allocator, prepared: *const PreparedSessionMenu, row_index: u16) !std.ArrayList(u8) {
    const row: std.ArrayList(u8) = .empty;
    const projection = prepared.projection;
    const width = prepared.width;
    const layout = prepared.layout;
    if (width == 0 or row_index >= layout.row_count) return row;

    if (layout.show_header and row_index == 0) return composeHeaderRow(alloc, projection, layout.session_count, width);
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
            projection.has_more and layout.selected == layout.session_count,
            projection.loading_more,
            width,
        );
    }
    if (row_index < layout.first_item_row) return row;
    if (layout.visible_session_items == 0) return row;

    const body_offset = row_index - layout.first_item_row;
    const visible_offset = body_offset / layout.item_stride;
    if (visible_offset >= prepared.visible_len) return row;
    const display_index = prepared.window_start + visible_offset;
    const summary = &projection.summaries[prepared.visible[visible_offset]];

    // item_stride is 1: every session is a single row.
    const columns = prepared.columns;
    if (layout.feedback_inline) {
        return composeCompactFailureTitleRow(
            alloc,
            summary.*,
            display_index == layout.selected,
            projection.now_ms,
            columns,
            width,
            compactFeedbackText(projection),
        );
    }
    const opening: ?OpeningMark = if (projection.isOpening(summary.*)) .{ .marker_phase = projection.marker_phase } else null;
    return composeTitleRowOpening(alloc, summary.*, display_index == layout.selected, projection.now_ms, columns, width, opening);
}

fn compactFeedbackText(projection: SessionMenuProjection) []const u8 {
    if (projection.folder_question != null) return compact_question_text;
    if (projection.selection_failure == .open_elsewhere) return compact_busy_text;
    return compact_retry_text;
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

fn composeHeaderRow(alloc: Allocator, projection: SessionMenuProjection, session_count: usize, width: u16) !std.ArrayList(u8) {
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(alloc);
    try appendHeaderTitle(alloc, &wide, session_count);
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
    try appendHeaderTitle(alloc, &compact, session_count);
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

const PreparedSessionMenu = struct {
    projection: SessionMenuProjection,
    width: u16,
    layout: SessionMenuLayout = .{},
    window_start: usize = 0,
    visible: [max_visible_items]usize = undefined,
    visible_len: usize = 0,
    columns: MetadataColumns = .{},
    shows_opening: bool = false,
};

/// Prepares layout, visible indices, column widths, and `shows_opening` once
/// per frame without allocating (`shows_opening` is false when `row_budget == 0`).
pub fn prepareSessionMenu(projection: SessionMenuProjection, width: u16, row_budget: u16) PreparedSessionMenu {
    var prepared: PreparedSessionMenu = .{ .projection = projection, .width = width };
    if (row_budget == 0) return prepared;
    const ready = projection.load_state == .ready;
    const filter = if (fuzzy_match.isEmptyQuery(projection.query)) null else session_catalog.pickerFilter(projection.summaries, null, projection.query, .any);
    const scan_len = if (filter != null or (ready and (width > 0 or projection.opening_id != null))) projection.summaries.len else 0;
    var cols: MetadataColumns = .{};
    var matched: usize = 0;
    for (projection.summaries[0..scan_len], 0..) |summary, i| {
        if (filter) |f| if (!f.keeps(i)) continue;
        if (matched < max_visible_items) prepared.visible[matched] = i;
        matched += 1;
        if (!ready) continue;
        if (projection.isOpening(summary)) prepared.shows_opening = true;
        if (width == 0) continue;
        var age_buf: [32]u8 = undefined;
        const age = session_catalog.relativeActivityAgeCompact(&age_buf, summary.updated_at_ms, projection.now_ms);
        var turns_buf: [32]u8 = undefined;
        const turns = sessionTurnsText(&turns_buf, summary.history_len);
        cols.title = @max(cols.title, row_text.terminalSafeSingleLineWidth(session_catalog.displayTitle(summary)));
        cols.workspace = @max(cols.workspace, row_text.terminalSafeSingleLineWidth(sessionWorkspaceLabel(summary)));
        cols.age = @max(cols.age, display_width.visibleWidth(age));
        cols.turns = @max(cols.turns, display_width.visibleWidth(turns));
    }
    cols.title = @min(cols.title, maximum_title_column_width);
    prepared.columns = cols;
    const count = if (scan_len == 0) projection.summaries.len else matched;
    prepared.layout = SessionMenuLayout.buildWithCount(projection, count, row_budget);
    prepared.window_start = sessionWindowStart(projection, prepared.layout);
    const want = if (ready and width > 0) @min(@as(usize, prepared.layout.visible_session_items), count -| prepared.window_start, max_visible_items) else 0;
    prepared.visible_len = want;
    if (want == 0) return prepared;
    if (filter == null) {
        for (0..want) |k| prepared.visible[k] = prepared.window_start + k;
    } else if (prepared.window_start + want <= @min(count, max_visible_items)) {
        @memmove(prepared.visible[0..want], prepared.visible[prepared.window_start..][0..want]);
    } else {
        var seen: usize = 0;
        for (0..projection.summaries.len) |i| if (filter.?.keeps(i)) {
            if (seen >= prepared.window_start) prepared.visible[seen - prepared.window_start] = i;
            seen += 1;
            if (seen == prepared.window_start + want) break;
        };
    }
    return prepared;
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
        @max(columns.title, row_text.terminalSafeSingleLineWidth(session_catalog.displayTitle(summary))),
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
    // dim gray otherwise, so the two are clearly distinct. No marker glyph.
    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, session_catalog.displayTitle(summary), title_budget);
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
            .failure = .open_elsewhere,
            .message = "This session is open in another fx. Fork it, or close it there and retry.",
        },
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

test "resume menu's compact busy row names the fork key" {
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
    var row = try composeSessionMenuRow(alloc, projection, 1, 100, 2);
    defer row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row.items, "Selected session") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "busy, f fork") != null);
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
    try std.testing.expect(prepareSessionMenu(projection, 100, 5).shows_opening);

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
    try std.testing.expect(!prepareSessionMenu(projection, 100, 5).shows_opening);
    projection.opening_id = null;
    try std.testing.expect(!prepareSessionMenu(projection, 100, 5).shows_opening);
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
    // A header cut inside a tab's style ends with a reset, so on a narrow row
    // the next row never draws in that style.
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

test "resume menu empty-query and fuzzy-query frame composition scale linearly with session count" {
    const H = struct {
        fn measureFullMenuFrameNs(
            alloc: Allocator,
            projection: SessionMenuProjection,
            width: u16,
            row_budget: u16,
        ) !struct { ns: i128, bytes: usize } {
            const started = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
            var bytes: usize = 0;
            const rows = menuRowCount(projection, width, row_budget);
            const prepared = prepareSessionMenu(projection, width, row_budget);
            if (prepared.shows_opening) bytes += 1;
            var row_index: u16 = 0;
            while (row_index < rows) : (row_index += 1) {
                var row = try composePreparedSessionMenuRow(alloc, &prepared, row_index);
                bytes += row.items.len;
                row.deinit(alloc);
            }
            const elapsed = std.Io.Clock.awake.now(std.testing.io).toNanoseconds() - started;
            return .{ .ns = elapsed, .bytes = bytes };
        }

        fn buildSyntheticSummaries(
            alloc: Allocator,
            count: usize,
            title_prefix: []const u8,
        ) ![]session_store.SessionSummary {
            const list = try alloc.alloc(session_store.SessionSummary, count);
            var built: usize = 0;
            errdefer {
                for (list[0..built]) |*item| item.deinit(alloc);
                alloc.free(list);
            }
            var id_buf: [32]u8 = undefined;
            var title_buf: [96]u8 = undefined;
            for (0..count) |i| {
                const id_slice = try std.mem.print(&id_buf, "s{d:0>4}", .{i});
                const title_slice = try std.mem.print(&title_buf, "{s}{d:0>4}", .{ title_prefix, i });
                const id = try alloc.dupe(u8, id_slice);
                errdefer alloc.free(id);
                const title = try alloc.dupe(u8, title_slice);
                errdefer alloc.free(title);
                const ws = try alloc.dupe(u8, if (i % 7 == 0) "/workspace/alpha-long" else "/workspace/beta");
                list[i] = .{
                    .id = id,
                    .workspace_root = ws,
                    .title = title,
                    .created_at_ms = 1_000,
                    .updated_at_ms = 1_000 + @as(i64, @intCast(i)) * 1_000,
                    .conversation_language = .literal("en"),
                    .history_len = (i % 15) + 1,
                };
                built += 1;
            }
            return list;
        }
    };
    {
        const alloc = std.testing.allocator;
        const small = try H.buildSyntheticSummaries(alloc, 100, "Fix issue ");
        defer {
            for (small) |*item| item.deinit(alloc);
            alloc.free(small);
        }
        const large = try H.buildSyntheticSummaries(alloc, 1_000, "Fix issue ");
        defer {
            for (large) |*item| item.deinit(alloc);
            alloc.free(large);
        }

        const small_proj: SessionMenuProjection = .{
            .active = true,
            .load_state = .ready,
            .summaries = small,
            .query = "",
            .now_ms = 5_000_000,
            .selected_index = 99,
            .opening_id = "s0099",
        };
        const large_proj: SessionMenuProjection = .{
            .active = true,
            .load_state = .ready,
            .summaries = large,
            .query = "",
            .now_ms = 5_000_000,
            .selected_index = 999,
            .opening_id = "s0999",
        };
        try std.testing.expectEqual(@as(usize, 100), small_proj.filteredItemCount());
        try std.testing.expectEqual(@as(usize, 1_000), large_proj.filteredItemCount());

        // Warm up and take the median of 3 runs for N = 100 to filter scheduler noise.
        _ = try H.measureFullMenuFrameNs(alloc, small_proj, 120, max_inline_rows);
        var small_samples: [3]i128 = undefined;
        for (&small_samples) |*slot| {
            const res = try H.measureFullMenuFrameNs(alloc, small_proj, 120, max_inline_rows);
            try std.testing.expect(res.bytes > 0);
            slot.* = @max(res.ns, 1);
        }
        std.mem.sort(i128, &small_samples, {}, std.sort.asc(i128));
        const small_ns = small_samples[1];

        const large_res = try H.measureFullMenuFrameNs(alloc, large_proj, 120, max_inline_rows);
        try std.testing.expect(large_res.bytes > 0);
        const large_ns = large_res.ns;

        errdefer std.debug.print(
            "empty-query scaling failed: small(100)={d}us large(1000)={d}us ratio={d:.2}x (limit < 25x)\n",
            .{
                @divTrunc(small_ns, std.time.ns_per_us),
                @divTrunc(large_ns, std.time.ns_per_us),
                @as(f64, @floatFromInt(large_ns)) / @as(f64, @floatFromInt(small_ns)),
            },
        );
        try std.testing.expect(large_ns < small_ns * 25);
    }
    {
        const alloc = std.testing.allocator;
        const small = try H.buildSyntheticSummaries(alloc, 100, "Review session ");
        defer {
            for (small) |*item| item.deinit(alloc);
            alloc.free(small);
        }
        const large = try H.buildSyntheticSummaries(alloc, 1_000, "Review session ");
        defer {
            for (large) |*item| item.deinit(alloc);
            alloc.free(large);
        }

        const small_proj: SessionMenuProjection = .{
            .active = true,
            .load_state = .ready,
            .summaries = small,
            .query = "rvw",
            .now_ms = 5_000_000,
            .selected_index = 99,
            .opening_id = "s0099",
        };
        const large_proj: SessionMenuProjection = .{
            .active = true,
            .load_state = .ready,
            .summaries = large,
            .query = "rvw",
            .now_ms = 5_000_000,
            .selected_index = 999,
            .opening_id = "s0999",
        };
        try std.testing.expectEqual(@as(usize, 100), small_proj.filteredItemCount());
        try std.testing.expectEqual(@as(usize, 1_000), large_proj.filteredItemCount());

        var small_samples: [3]i128 = undefined;
        for (&small_samples) |*slot| {
            const res = try H.measureFullMenuFrameNs(alloc, small_proj, 120, max_inline_rows);
            try std.testing.expect(res.bytes > 0);
            slot.* = @max(res.ns, 1);
        }
        std.mem.sort(i128, &small_samples, {}, std.sort.asc(i128));
        const small_ns = small_samples[1];

        const large_res = try H.measureFullMenuFrameNs(alloc, large_proj, 120, max_inline_rows);
        try std.testing.expect(large_res.bytes > 0);
        const large_ns = large_res.ns;

        errdefer std.debug.print(
            "fuzzy-query scaling failed: small(100)={d}us large(1000)={d}us ratio={d:.2}x (limit < 25x)\n",
            .{
                @divTrunc(small_ns, std.time.ns_per_us),
                @divTrunc(large_ns, std.time.ns_per_us),
                @as(f64, @floatFromInt(large_ns)) / @as(f64, @floatFromInt(small_ns)),
            },
        );
        try std.testing.expect(large_ns < small_ns * 25);
    }
}

test "resume menu matches reference oracle across boundary layouts and fixed-seed fuzz" {
    const H = struct {
        fn refSessionMenuLayout(projection: SessionMenuProjection, session_count: usize, row_budget: u16) SessionMenuLayout {
            if (row_budget == 0) return .{};
            const navigation_count = session_count + @intFromBool(projection.has_more);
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
                const compact_item_stride: u16 = if (row_budget == 4) title_rows else title_rows + path_rows;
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
                var layout = if (row_budget == 2) blk: {
                    const selected_load_more = selected >= session_count;
                    break :blk SessionMenuLayout{
                        .session_count = session_count,
                        .navigation_count = navigation_count,
                        .selected = selected,
                        .visible_items = 1,
                        .visible_session_items = @intFromBool(!selected_load_more),
                        .first_item_row = 1,
                        .load_more_row = if (selected_load_more) 1 else null,
                        .row_count = 2,
                    };
                } else blk: {
                    const first_item_row = header_rows + roomy_top_gap_rows;
                    const item_stride = title_rows + path_rows + item_gap_rows;
                    const available_session_rows = row_budget -| first_item_row -| 1;
                    const session_budget = available_session_rows / item_stride;
                    const visible_sessions: u16 = @intCast(@min(session_count, session_budget, max_visible_items - 1));
                    const load_more_row = first_item_row + visible_sessions * item_stride;
                    break :blk SessionMenuLayout{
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
                };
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

        fn refComposeHeaderRow(alloc: Allocator, projection: SessionMenuProjection, session_count: usize, width: u16) !std.ArrayList(u8) {
            var wide: std.ArrayList(u8) = .empty;
            defer wide.deinit(alloc);
            try appendHeaderTitle(alloc, &wide, session_count);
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
            try appendHeaderTitle(alloc, &compact, session_count);
            try compact.appendSlice(alloc, "  ");
            try appendScopeTab(alloc, &compact, projection.scope, true);
            return cloneClippedRow(alloc, compact.items, width);
        }

        fn expectMatchesReferenceOracle(
            alloc: Allocator,
            projection: SessionMenuProjection,
            width: u16,
            row_budget: u16,
        ) !void {
            const filter = session_catalog.pickerFilter(projection.summaries, null, projection.query, .any);
            var matched: std.ArrayList(usize) = .empty;
            defer matched.deinit(alloc);
            var ref_shows_opening = false;
            var ref_columns: MetadataColumns = .{};
            for (projection.summaries, 0..) |summary, idx| {
                if (!filter.keeps(idx)) continue;
                try matched.append(alloc, idx);
                if (projection.load_state == .ready and projection.isOpening(summary)) {
                    ref_shows_opening = true;
                }
                var age_buf: [32]u8 = undefined;
                const age = session_catalog.relativeActivityAgeCompact(&age_buf, summary.updated_at_ms, projection.now_ms);
                var turns_buf: [32]u8 = undefined;
                const turns = sessionTurnsText(&turns_buf, summary.history_len);
                ref_columns.title = @max(ref_columns.title, row_text.terminalSafeSingleLineWidth(session_catalog.displayTitle(summary)));
                ref_columns.workspace = @max(ref_columns.workspace, row_text.terminalSafeSingleLineWidth(sessionWorkspaceLabel(summary)));
                ref_columns.age = @max(ref_columns.age, display_width.visibleWidth(age));
                ref_columns.turns = @max(ref_columns.turns, display_width.visibleWidth(turns));
            }
            ref_columns.title = @min(ref_columns.title, maximum_title_column_width);

            try std.testing.expectEqual(matched.items.len, projection.filteredItemCount());
            try std.testing.expectEqual(row_budget > 0 and ref_shows_opening, prepareSessionMenu(projection, width, row_budget).shows_opening);

            const ref_layout = refSessionMenuLayout(projection, matched.items.len, row_budget);
            try std.testing.expectEqual(ref_layout.row_count, menuRowCount(projection, width, row_budget));
            try std.testing.expectEqual(ref_layout.visible_items, visibleNavigationItemsForBudget(projection, row_budget));

            const ref_window_start: usize = if (ref_layout.session_count == 0 or ref_layout.visible_session_items == 0)
                0
            else if (ref_layout.selected >= ref_layout.session_count)
                ref_layout.session_count -| ref_layout.visible_session_items
            else
                list_window.updateEdgeStart(
                    projection.window_start,
                    ref_layout.session_count,
                    ref_layout.selected,
                    ref_layout.visible_session_items,
                );

            const probe_end = @min(@as(usize, row_budget), @as(usize, max_inline_rows) + 2);
            var row_index_usize: usize = 0;
            while (row_index_usize <= probe_end) : (row_index_usize += 1) {
                const row_index: u16 = @intCast(row_index_usize);
                var actual = try composeSessionMenuRow(alloc, projection, row_index, width, row_budget);
                defer actual.deinit(alloc);

                var expected: std.ArrayList(u8) = .empty;
                defer expected.deinit(alloc);
                if (width > 0 and row_index < row_budget and row_index < ref_layout.row_count) {
                    if (ref_layout.show_header and row_index == 0) {
                        expected = try refComposeHeaderRow(alloc, projection, matched.items.len, width);
                    } else if (ref_layout.feedback_row == row_index) {
                        if (projection.folder_question) |question| {
                            expected = try composeFolderQuestionRow(alloc, question, width);
                        } else {
                            expected = try composeSelectionFailureRow(alloc, projection.selection_failure.?, width);
                        }
                    } else if (projection.load_state != .ready or ref_layout.navigation_count == 0) {
                        if (row_index >= ref_layout.row_count -| 1) {
                            expected = try composeStateRow(alloc, projection, width);
                        }
                    } else if (ref_layout.load_more_row == row_index) {
                        expected = try composeLoadMoreRow(
                            alloc,
                            projection.has_more and ref_layout.selected == matched.items.len,
                            projection.loading_more,
                            width,
                        );
                    } else if (row_index >= ref_layout.first_item_row and ref_layout.visible_session_items > 0) {
                        const visible_offset = (row_index - ref_layout.first_item_row) / ref_layout.item_stride;
                        if (visible_offset < ref_layout.visible_session_items) {
                            const display_index = ref_window_start + visible_offset;
                            if (display_index < matched.items.len) {
                                const summary = projection.summaries[matched.items[display_index]];
                                if (ref_layout.feedback_inline) {
                                    expected = try composeCompactFailureTitleRow(
                                        alloc,
                                        summary,
                                        display_index == ref_layout.selected,
                                        projection.now_ms,
                                        ref_columns,
                                        width,
                                        compactFeedbackText(projection),
                                    );
                                } else {
                                    const opening: ?OpeningMark = if (projection.isOpening(summary))
                                        .{ .marker_phase = projection.marker_phase }
                                    else
                                        null;
                                    expected = try composeTitleRowOpening(
                                        alloc,
                                        summary,
                                        display_index == ref_layout.selected,
                                        projection.now_ms,
                                        ref_columns,
                                        width,
                                        opening,
                                    );
                                }
                            }
                        }
                    }
                }
                try std.testing.expectEqualSlices(u8, expected.items, actual.items);
            }
        }

        fn buildSyntheticSummaries(
            alloc: Allocator,
            count: usize,
            title_prefix: []const u8,
        ) ![]session_store.SessionSummary {
            const list = try alloc.alloc(session_store.SessionSummary, count);
            var built: usize = 0;
            errdefer {
                for (list[0..built]) |*item| item.deinit(alloc);
                alloc.free(list);
            }
            var id_buf: [32]u8 = undefined;
            var title_buf: [96]u8 = undefined;
            for (0..count) |i| {
                const id_slice = try std.mem.print(&id_buf, "s{d:0>4}", .{i});
                const title_slice = try std.mem.print(&title_buf, "{s}{d:0>4}", .{ title_prefix, i });
                const id = try alloc.dupe(u8, id_slice);
                errdefer alloc.free(id);
                const title = try alloc.dupe(u8, title_slice);
                errdefer alloc.free(title);
                const ws = try alloc.dupe(u8, if (i % 7 == 0) "/workspace/alpha-long" else "/workspace/beta");
                list[i] = .{
                    .id = id,
                    .workspace_root = ws,
                    .title = title,
                    .created_at_ms = 1_000,
                    .updated_at_ms = 1_000 + @as(i64, @intCast(i)) * 1_000,
                    .conversation_language = .literal("en"),
                    .history_len = (i % 15) + 1,
                };
                built += 1;
            }
            return list;
        }
    };
    {
        const alloc = std.testing.allocator;
        const summaries = try H.buildSyntheticSummaries(alloc, 40, "Review session ");
        defer {
            for (summaries) |*item| item.deinit(alloc);
            alloc.free(summaries);
        }
        // Widen an off-screen title so column alignment depends on every matching row.
        alloc.free(summaries[35].title.?);
        summaries[35].title = try alloc.dupe(u8, "Very wide off-screen title for alignment check");
        // Give one entry a null workspace_root with an origin_workspace_root fallback,
        // and one entry both null, to verify metadata formatting parity.
        alloc.free(summaries[2].workspace_root.?);
        summaries[2].workspace_root = null;
        summaries[2].origin_workspace_root = try alloc.dupe(u8, "/workspace/origin-only");
        alloc.free(summaries[3].workspace_root.?);
        summaries[3].workspace_root = null;

        const question: SessionMenuProjection.FolderQuestion = .{
            .folder = "/workspace/other-repo",
            .session_id = "s0000",
            .refused = false,
        };
        const refused_question: SessionMenuProjection.FolderQuestion = .{
            .folder = "/workspace/other-repo",
            .session_id = "s0000",
            .refused = true,
        };

        const cases = [_]struct { proj: SessionMenuProjection, width: u16, budget: u16 }{
            // Full 20 visible rows with wide header and off-screen title alignment.
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .selected_index = 4 }, .width = 120, .budget = max_inline_rows },
            // Narrow header fallback and tall/max u16 row budgets.
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .scope = .all_workspaces }, .width = 28, .budget = 100 },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000 }, .width = 120, .budget = std.math.maxInt(u16) },
            // Zero width and zero budget boundaries with an active opening_id.
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .opening_id = "s0039" }, .width = 0, .budget = max_inline_rows },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .opening_id = "s0000" }, .width = 120, .budget = 0 },
            // Load more selected/unselected and loading_more, plus compact budget 2.
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .has_more = true, .selected_index = 40 }, .width = 120, .budget = max_inline_rows },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .has_more = true, .loading_more = true, .selected_index = 40 }, .width = 120, .budget = 2 },
            // Feedback rows: selection failure (inline and separate) and folder questions.
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .selection_failure = .open_elsewhere }, .width = 120, .budget = 2 },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .selection_failure = .being_updated, .has_more = true }, .width = 120, .budget = 4 },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .folder_question = question, .has_more = true }, .width = 120, .budget = 5 },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .folder_question = refused_question }, .width = 80, .budget = max_inline_rows },
            // Opening indicator: visible, off-screen, filtered out, blink-off phase, and narrow.
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .opening_id = "s0001", .marker_phase = 0 }, .width = 120, .budget = max_inline_rows },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .opening_id = "s0001", .marker_phase = render_request.blink_half_period_frames - render_request.animation_padding }, .width = 24, .budget = max_inline_rows },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .opening_id = "s0039", .window_start = 0, .selected_index = 0 }, .width = 120, .budget = max_inline_rows },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .opening_id = "s0001", .query = "s0002" }, .width = 120, .budget = max_inline_rows },
            // Non-ready states with non-empty summaries keep header count while hiding opening.
            .{ .proj = .{ .active = true, .load_state = .loading, .summaries = summaries, .now_ms = 5_000_000, .opening_id = "s0000" }, .width = 120, .budget = max_inline_rows },
            .{ .proj = .{ .active = true, .load_state = .failed, .summaries = summaries, .now_ms = 5_000_000, .opening_id = "s0000" }, .width = 120, .budget = max_inline_rows },
            // Overlapping window shift (window_start + want <= 20) and scrolled past 20.
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries[0..15], .now_ms = 5_000_000, .query = "rvw", .window_start = 5, .selected_index = 8 }, .width = 120, .budget = 10 },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .query = "rvw", .window_start = 25, .selected_index = 35 }, .width = 120, .budget = max_inline_rows },
            // Empty session_count with has_more and hasFeedback at row_budget <= 3.
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = &.{}, .now_ms = 5_000_000, .has_more = true, .selection_failure = .unavailable }, .width = 80, .budget = 2 },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = &.{}, .now_ms = 5_000_000, .has_more = true, .folder_question = question }, .width = 80, .budget = 3 },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .query = "nomatch", .has_more = true, .selection_failure = .open_elsewhere }, .width = 80, .budget = 3 },
            // Whitespace-only query matches everything; form-feed does not trim.
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .query = "   \t\r\n" }, .width = 120, .budget = max_inline_rows },
            .{ .proj = .{ .active = true, .load_state = .ready, .summaries = summaries, .now_ms = 5_000_000, .query = "\x0c", .rest_loading = true }, .width = 120, .budget = max_inline_rows },
        };

        for (cases, 0..) |case, idx| {
            errdefer std.debug.print("boundary oracle case {d} failed (width={d}, budget={d})\n", .{ idx, case.width, case.budget });
            try H.expectMatchesReferenceOracle(alloc, case.proj, case.width, case.budget);
        }

        // Verify exact plain-text column alignment for the wide-title projection.
        const wide_proj = cases[0].proj;
        var row0 = try composeSessionMenuRow(alloc, wide_proj, 0, 120, max_inline_rows);
        defer row0.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, row0.items, "Sessions 40") != null);
        var row2 = try composeSessionMenuRow(alloc, wide_proj, 2, 120, max_inline_rows);
        defer row2.deinit(alloc);
        const meta_pos = std.mem.find(u8, row2.items, "alpha-long") orelse return error.MissingMetadata;
        // 2 indent + 46 (len of wide off-screen title) + 4 gap = 52 columns.
        try std.testing.expectEqual(@as(usize, 52), display_width.visibleWidthIgnoringAnsi(row2.items[0..meta_pos]));
    }
    {
        const alloc = std.testing.allocator;
        var prng = std.Random.DefaultPrng.init(20261229);
        const rng = prng.random();

        const titles = [_]?[]const u8{
            null,
            "",
            "Fix bug",
            "Review session alpha",
            "café résumé naïve",
            "日本語セッション名",
            "ctrl\x1b[31mseq\nline",
            "0123456789012345678901234567890123456789012345678901234567890123456789",
            "short-a",
            "session-beta",
        };
        const previews = [_]?[]const u8{
            null,
            "",
            "inspect footer layout",
            "café notes",
            "alpha beta gamma",
        };
        const workspaces = [_]?[]const u8{
            null,
            "/workspace/a",
            "/workspace/long-project-name",
            "/workspace/ws-日本語",
            "/workspace/ws\x1b[32mgreen",
        };
        const queries = [_][]const u8{
            "",
            "   \t\r\n",
            "\x0c",
            "fix",
            "rvw",
            "zzz-missing",
            "café",
            "日本語",
            "alpha",
            "---",
            "s0005",
        };
        const load_states = [_]session_catalog.LoadState{ .loading, .ready, .failed };
        const scopes = [_]session_catalog.Scope{ .current_workspace, .all_workspaces };
        const failures = [_]?session_catalog.ResumeFailure{ null, .open_elsewhere, .being_updated, .unavailable };
        const question: SessionMenuProjection.FolderQuestion = .{
            .folder = "/workspace/foreign",
            .session_id = "s0000",
            .refused = false,
        };

        const max_n: usize = 200;
        const id_storage = try alloc.alloc([8]u8, max_n);
        defer alloc.free(id_storage);
        for (0..max_n) |i| {
            _ = try std.mem.print(&id_storage[i], "s{d:0>4}   ", .{i});
        }
        const pool = try alloc.alloc(session_store.SessionSummary, max_n);
        defer alloc.free(pool);

        // Explicit boundary sweep covering tiny budgets, huge widths, and zero-match feedback.
        const boundary_ns = [_]usize{ 0, 1, 2, 19, 20, 21, 50, 200 };
        const boundary_budgets = [_]u16{ 0, 1, 2, 3, 4, 5, 22, 100 };
        const boundary_cols = [_]u16{ 0, 1, 4, 12, 40, 120, 200 };
        for (boundary_ns) |n| {
            for (0..n) |i| {
                pool[i] = .{
                    .id = id_storage[i][0..5],
                    .workspace_root = if (workspaces[i % workspaces.len]) |w| @constCast(w) else null,
                    .origin_workspace_root = if (i % 5 == 0) @constCast("/workspace/origin") else null,
                    .title = if (titles[i % titles.len]) |t| @constCast(t) else null,
                    .preview = if (previews[i % previews.len]) |p| @constCast(p) else null,
                    .created_at_ms = 1_000,
                    .updated_at_ms = 1_000 + @as(i64, @intCast(i)) * 60_000,
                    .conversation_language = .literal("en"),
                    .history_len = i % 12,
                };
            }
            const budget = boundary_budgets[n % boundary_budgets.len];
            const cols = boundary_cols[n % boundary_cols.len];
            const proj: SessionMenuProjection = .{
                .active = true,
                .load_state = .ready,
                .summaries = pool[0..n],
                .has_more = n % 2 == 0,
                .selected_index = n + 3,
                .window_start = if (n > 2) n - 2 else 0,
                .query = queries[n % queries.len],
                .now_ms = 50_000_000,
                .opening_id = if (n > 0) id_storage[n - 1][0..5] else "s0000",
                .folder_question = if (n == 0) question else null,
            };
            try H.expectMatchesReferenceOracle(alloc, proj, cols, budget);
        }

        // 320 randomized fixed-seed projections.
        for (0..320) |iter| {
            const n = rng.uintAtMost(usize, max_n);
            for (0..n) |i| {
                const t = titles[rng.uintLessThan(usize, titles.len)];
                const p = previews[rng.uintLessThan(usize, previews.len)];
                const w = workspaces[rng.uintLessThan(usize, workspaces.len)];
                pool[i] = .{
                    .id = id_storage[i][0..5],
                    .workspace_root = if (w) |slice| @constCast(slice) else null,
                    .origin_workspace_root = if (rng.boolean()) @constCast("/workspace/orig") else null,
                    .title = if (t) |slice| @constCast(slice) else null,
                    .preview = if (p) |slice| @constCast(slice) else null,
                    .created_at_ms = 1_000,
                    .updated_at_ms = 1_000 + @as(i64, @intCast(rng.uintAtMost(u32, 10_000))) * 1_000,
                    .conversation_language = .literal("en"),
                    .history_len = rng.uintAtMost(usize, 200),
                };
            }
            const row_budget = rng.uintAtMost(u16, 100);
            const cols = rng.uintAtMost(u16, 200);
            const opening_id: ?[]const u8 = switch (rng.uintAtMost(u8, 3)) {
                0 => null,
                1 => if (n > 0) id_storage[rng.uintLessThan(usize, n)][0..5] else null,
                2 => if (n > 0) id_storage[n - 1][0..5] else null,
                else => "s9999",
            };
            const proj: SessionMenuProjection = .{
                .active = true,
                .load_state = load_states[rng.uintLessThan(usize, load_states.len)],
                .summaries = pool[0..n],
                .has_more = rng.boolean(),
                .loading_more = rng.boolean(),
                .rest_loading = rng.boolean(),
                .scope = scopes[rng.uintLessThan(usize, scopes.len)],
                .selected_index = rng.uintAtMost(usize, n + 5),
                .window_start = rng.uintAtMost(usize, n + 5),
                .query = queries[rng.uintLessThan(usize, queries.len)],
                .now_ms = 50_000_000,
                .selection_failure = failures[rng.uintLessThan(usize, failures.len)],
                .folder_question = if (rng.uintAtMost(u8, 7) == 0) question else null,
                .opening_id = opening_id,
                .marker_phase = if (rng.boolean()) 0 else render_request.blink_half_period_frames - render_request.animation_padding,
            };
            errdefer std.debug.print(
                "fuzz iter={d} n={d} cols={d} budget={d} query={s} load_state={t} has_more={} selected={d} window={d}\n",
                .{ iter, n, cols, row_budget, proj.query, proj.load_state, proj.has_more, proj.selected_index, proj.window_start },
            );
            try H.expectMatchesReferenceOracle(alloc, proj, cols, row_budget);
        }
    }
}
