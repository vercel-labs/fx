const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const model_cache_runtime = @import("../../core/app/model_cache_runtime.zig");
const settings_catalog = @import("../../core/config/settings_catalog.zig");
const model_menu_presentation = @import("model_menu_presentation.zig");
const picker_presentation = @import("picker_presentation.zig");
const render_input = @import("render_input.zig");
const row_text = @import("row_text.zig");
const ui_render = @import("../render.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;
const SettingsMenuProjection = render_input.SettingsMenuProjection;
const roomy_header_rows: u16 = 2;
const max_inline_model_rows: u16 = 6;
pub const max_inline_rows: u16 = roomy_header_rows + @typeInfo(settings_catalog.SettingId).@"enum".field_names.len;

fn inlineModelRowCount(projection: SettingsMenuProjection) u16 {
    if (!projection.models.active) return 0;
    if (projection.models.load_state != .ready) return 1;
    return inlineModelRowCountFromMatches(projection, projection.models.filteredItemCount());
}

fn inlineModelRowCountFromMatches(projection: SettingsMenuProjection, match_count: usize) u16 {
    if (!projection.models.active) return 0;
    if (projection.models.load_state != .ready or match_count == 0) return 1;
    return @intCast(@min(match_count, max_inline_model_rows));
}

const BodyRow = union(enum) {
    none,
    item: struct {
        item: settings_catalog.Item,
        selected: bool,
    },
    model: usize,
};

const Layout = struct {
    match_count: usize = 0,
    selected: usize = 0,
    first_item: usize = 0,
    visible_items: u16 = 0,
    body_start_row: u16 = 0,
    row_count: u16 = 0,
    model_only: bool = false,
};

pub fn menuRowCount(projection: SettingsMenuProjection, width: u16, max_rows: u16) u16 {
    return buildBrowseLayout(projection, width, max_rows, inlineModelRowCount(projection)).row_count;
}

pub fn visibleNavigationItemsForBudget(
    projection: SettingsMenuProjection,
    width: u16,
    row_budget: u16,
) u16 {
    return @max(buildBrowseLayout(projection, width, row_budget, inlineModelRowCount(projection)).visible_items, 1);
}

pub fn visibleModelItemsForBudget(
    projection: SettingsMenuProjection,
    width: u16,
    row_budget: u16,
) u16 {
    const model_rows = inlineModelRowCount(projection);
    const layout = buildBrowseLayout(projection, width, row_budget, model_rows);
    return countVisibleModelRows(projection, layout, model_rows);
}

fn countVisibleModelRows(projection: SettingsMenuProjection, layout: Layout, model_rows: u16) u16 {
    var visible: u16 = 0;
    var row_index = layout.body_start_row;
    while (row_index < layout.row_count) : (row_index += 1) {
        switch (browseBodyRowAt(
            projection,
            layout,
            row_index - layout.body_start_row,
            model_rows,
        )) {
            .model => visible += 1,
            else => {},
        }
    }
    return visible;
}

/// Per-frame snapshot of the `/settings` menu and any open inline model list,
/// prepared once before composing rows without allocating.
const PreparedSettingsMenu = struct {
    projection: SettingsMenuProjection,
    width: u16,
    row_count: u16,
    layout: Layout = .{},
    value_col: usize = 0,
    model_rows: u16 = 0,
    visible_model_rows: u16 = 0,
    model_match_count: usize = 0,
    model_selected: usize = 0,
    model_window_start: usize = 0,
    visible_model_indices: [max_inline_model_rows]usize = undefined,
    visible_model_len: usize = 0,
    active_provider_label: []const u8 = "All",

    fn visibleModelAt(self: *const PreparedSettingsMenu, visible_offset: usize) ?*const model_cache_runtime.ModelMenuItem {
        if (visible_offset >= self.visible_model_len) return null;
        return &self.projection.models.items[self.visible_model_indices[visible_offset]];
    }
};

pub fn prepareSettingsMenu(
    projection: SettingsMenuProjection,
    width: u16,
    row_count: u16,
) PreparedSettingsMenu {
    var prepared: PreparedSettingsMenu = .{
        .projection = projection,
        .width = width,
        .row_count = row_count,
    };
    if (width == 0 or row_count == 0) return prepared;

    if (projection.models.active) {
        prepared.active_provider_label = model_menu_presentation.activeProviderLabel(projection.models);
        if (projection.models.load_state == .ready) {
            const filter = projection.models.providerFilter();
            const scan = model_cache_runtime.modelMenuScanTop(
                max_inline_model_rows,
                projection.models.items,
                filter,
                projection.models.query,
                projection.models.shows_display_names,
            );
            prepared.model_match_count = scan.total;
            prepared.model_rows = inlineModelRowCountFromMatches(projection, scan.total);
            prepared.layout = buildBrowseLayout(projection, width, row_count, prepared.model_rows);
            prepared.value_col = valueColumn(projection, width);
            prepared.visible_model_rows = countVisibleModelRows(projection, prepared.layout, prepared.model_rows);
            if (scan.total > 0 and prepared.visible_model_rows > 0) {
                prepared.model_selected = projection.models.selected_index % scan.total;
                const visible_count: usize = @min(scan.total, @max(prepared.visible_model_rows, 1));
                var window_start = projection.models.window_start;
                if (prepared.model_selected < window_start) window_start = prepared.model_selected;
                if (prepared.model_selected >= window_start + visible_count) window_start = prepared.model_selected + 1 - visible_count;
                window_start = @min(window_start, scan.total - visible_count);
                prepared.model_window_start = window_start;
                prepared.visible_model_len = model_cache_runtime.modelMenuCollectWindow(
                    max_inline_model_rows,
                    projection.models.items,
                    filter,
                    projection.models.query,
                    projection.models.shows_display_names,
                    &scan,
                    window_start,
                    prepared.visible_model_indices[0..@min(visible_count, max_inline_model_rows)],
                );
            }
            return prepared;
        }
        prepared.model_rows = 1;
    }

    prepared.layout = buildBrowseLayout(projection, width, row_count, prepared.model_rows);
    prepared.value_col = valueColumn(projection, width);
    return prepared;
}

pub fn composeSettingsMenuRow(
    alloc: Allocator,
    prepared: *const PreparedSettingsMenu,
    row_index: u16,
) !std.ArrayList(u8) {
    const empty: std.ArrayList(u8) = .empty;
    const width = prepared.width;
    if (width == 0 or row_index >= prepared.row_count) return empty;

    const projection = prepared.projection;
    const layout = prepared.layout;
    if (row_index < layout.body_start_row) {
        if (row_index == 0) return composeBrowseHeader(alloc, projection, width, prepared.active_provider_label);
        return empty;
    }
    if (layout.match_count == 0) return composeEmptyRow(alloc, width);
    return switch (browseBodyRowAt(projection, layout, row_index - layout.body_start_row, prepared.model_rows)) {
        .none => empty,
        .item => |body| composeItemRow(alloc, projection.snapshot, body.item, body.selected, width, prepared.value_col),
        .model => |visible_offset| composePreparedModelRow(alloc, prepared, visible_offset),
    };
}

fn buildBrowseLayout(projection: SettingsMenuProjection, width: u16, max_rows: u16, model_rows: u16) Layout {
    // A menu with no columns draws nothing (`composeSettingsMenuRow`), so it
    // needs no rows.
    if (max_rows == 0 or width == 0) return .{};
    const match_count = projection.filteredItemCount();
    const selected = if (match_count == 0) 0 else projection.selected_index % match_count;
    const show_header = max_rows > 2;
    const body_start_row: u16 = if (show_header) roomy_header_rows else 0;
    if (match_count == 0) {
        return .{
            .body_start_row = body_start_row,
            .row_count = @min(max_rows, body_start_row + 1),
        };
    }

    const body_budget = max_rows - body_start_row;
    var first_item = if (projection.models.active)
        selected
    else
        @min(projection.window_start, match_count - 1);
    if (selected < first_item) first_item = selected;
    var body = measureBrowseBody(projection, first_item, body_budget, model_rows);
    while (selected >= first_item + body.visible_items and first_item < selected) {
        first_item += 1;
        body = measureBrowseBody(projection, first_item, body_budget, model_rows);
    }
    if (body.visible_items == 0) {
        first_item = selected;
        body = measureBrowseBody(projection, first_item, body_budget, model_rows);
    }
    return .{
        .match_count = match_count,
        .selected = selected,
        .first_item = first_item,
        .visible_items = body.visible_items,
        .body_start_row = body_start_row,
        .model_only = projection.models.active and body_budget == 1,
        .row_count = body_start_row + body.rows,
    };
}

const Measurement = struct {
    visible_items: u16 = 0,
    rows: u16 = 0,
};

fn measureBrowseBody(projection: SettingsMenuProjection, first_item: usize, row_budget: u16, inline_model_rows: u16) Measurement {
    var result: Measurement = .{};
    var display_index = first_item;
    while (projection.itemAt(display_index)) |item| : (display_index += 1) {
        const required: u16 = 1;
        if (result.rows + required > row_budget) break;
        const model_rows: u16 = if (item.id == .model)
            @min(inline_model_rows, row_budget - result.rows - required)
        else
            0;
        result.rows += required + model_rows;
        result.visible_items += 1;
    }
    if (projection.models.active and row_budget == 1 and result.visible_items > 0) {
        result.rows = 1;
    }
    return result;
}

fn browseBodyRowAt(projection: SettingsMenuProjection, layout: Layout, target: u16, model_count: u16) BodyRow {
    if (layout.model_only) return if (target == 0) .{ .model = 0 } else .none;
    var row: u16 = 0;
    var offset: usize = 0;
    while (offset < layout.visible_items) : (offset += 1) {
        const display_index = layout.first_item + offset;
        const item = projection.itemAt(display_index) orelse return .none;
        if (row == target) return .{ .item = .{
            .item = item,
            .selected = display_index == layout.selected,
        } };
        row += 1;
        if (item.id == .model and projection.models.active) {
            var model_offset: u16 = 0;
            while (model_offset < model_count) : (model_offset += 1) {
                if (row == target) return .{ .model = model_offset };
                row += 1;
            }
        }
    }
    return .none;
}

fn composeBrowseHeader(alloc: Allocator, projection: SettingsMenuProjection, width: u16, provider_label: []const u8) !std.ArrayList(u8) {
    if (projection.models.active) return composeModelListHeader(alloc, projection, width, provider_label);
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(alloc);
    try appendHeaderTitle(alloc, &wide, projection.filteredItemCount());
    inline for (@typeInfo(settings_catalog.Category).@"enum".field_values) |field_value| {
        const category: settings_catalog.Category = @fromBackingInt(@intCast(field_value));
        try wide.appendSlice(alloc, "  ");
        try appendCategoryTab(alloc, &wide, category, category == projection.category);
    }
    if (display_width.visibleWidthIgnoringAnsi(wide.items) <= width) {
        return cloneClipped(alloc, wide.items, width);
    }

    var compact: std.ArrayList(u8) = .empty;
    defer compact.deinit(alloc);
    try appendHeaderTitle(alloc, &compact, projection.filteredItemCount());
    try compact.appendSlice(alloc, "  ");
    try appendCategoryTab(alloc, &compact, projection.category, true);
    if (display_width.visibleWidthIgnoringAnsi(compact.items) <= width) {
        return cloneClipped(alloc, compact.items, width);
    }

    compact.clearRetainingCapacity();
    try appendCategoryTab(alloc, &compact, projection.category, true);
    return cloneClipped(alloc, compact.items, width);
}

/// While the model list is open, Tab changes its provider tab, so the
/// header names that tab where the categories were.
fn composeModelListHeader(alloc: Allocator, projection: SettingsMenuProjection, width: u16, provider_label: []const u8) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try appendHeaderTitle(alloc, &row, projection.filteredItemCount());
    try row.appendSlice(alloc, "  ");
    try appendCategoryTab(alloc, &row, projection.category, true);
    try row.appendSlice(alloc, "  ");
    try row.appendSlice(alloc, ui_render.dim_style);
    try row.appendSlice(alloc, "models  ");
    try row.appendSlice(alloc, ui_render.reset_style);
    try row.appendSlice(alloc, ui_render.selected_completion_style);
    try row.appendSlice(alloc, "< ");
    try row.appendSlice(alloc, provider_label);
    try row.appendSlice(alloc, " >");
    try row.appendSlice(alloc, ui_render.reset_style);
    return cloneClipped(alloc, row.items, width);
}

fn appendHeaderTitle(alloc: Allocator, row: *std.ArrayList(u8), count: usize) !void {
    try row.appendSlice(alloc, ui_render.selected_completion_style);
    var buf: [48]u8 = undefined;
    const title = std.mem.print(&buf, "Settings {d}", .{count}) catch "Settings";
    try row.appendSlice(alloc, title);
    try row.appendSlice(alloc, ui_render.reset_style);
}

fn appendCategoryTab(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    category: settings_catalog.Category,
    active: bool,
) !void {
    try row.appendSlice(alloc, if (active) ui_render.selected_completion_style else ui_render.dim_style);
    if (active) try row.append(alloc, '[');
    try row.appendSlice(alloc, category.label());
    if (active) try row.append(alloc, ']');
    try row.appendSlice(alloc, ui_render.reset_style);
}

fn composeItemRow(
    alloc: Allocator,
    snapshot: settings_catalog.Snapshot,
    item: settings_catalog.Item,
    selected: bool,
    width: u16,
    value_col: usize,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const indent: usize = if (width <= 2) 0 else 2;
    if (indent > 0) try row.appendSlice(alloc, "  ");
    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    try row_text.appendSingleLineEllipsized(
        alloc,
        &row,
        item.label,
        value_col -| indent,
    );
    try row.appendSlice(alloc, ui_render.reset_style);
    try row_text.appendSpacesToColumn(alloc, &row, value_col);

    const option_count = settings_catalog.optionCount(&snapshot, item.id);
    if (option_count == 0) {
        // A value with no options is free text, such as the active model id,
        // which can come from an outside catalog (RULES S8).
        try row.appendSlice(alloc, ui_render.selected_completion_style);
        try row_text.appendTerminalSafeSingleLine(alloc, &row, item.value, @as(usize, width) -| value_col);
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }

    var option_index: usize = 0;
    while (option_index < option_count) : (option_index += 1) {
        // The gap before an option stops at the row's edge, as in the
        // compact command menu's options.
        const before_option = display_width.visibleWidthIgnoringAnsi(row.items);
        if (before_option >= width) break;
        if (option_index > 0) try row.appendNTimes(alloc, ' ', @min(@as(usize, 2), @as(usize, width) - before_option));
        const option = settings_catalog.optionAt(&snapshot, item.id, option_index) orelse continue;
        const current = std.ascii.eqlIgnoreCase(option, item.value);
        try row.appendSlice(alloc, if (current) ui_render.selected_completion_style else ui_render.dim_style);
        const used = display_width.visibleWidthIgnoringAnsi(row.items);
        try row_text.appendSingleLineEllipsized(alloc, &row, option, @as(usize, width) -| used);
        try row.appendSlice(alloc, ui_render.reset_style);
        if (display_width.visibleWidthIgnoringAnsi(row.items) >= width) break;
    }
    return row;
}

fn composePreparedModelRow(
    alloc: Allocator,
    prepared: *const PreparedSettingsMenu,
    visible_offset: usize,
) !std.ArrayList(u8) {
    const projection = prepared.projection;
    const width = prepared.width;
    if (projection.models.load_state != .ready or prepared.model_match_count == 0) {
        const label = switch (projection.models.load_state) {
            .loading => "Loading models…",
            .ready => "No models found",
            .failed => "Models unavailable",
        };
        return composeStyledText(alloc, label, width, ui_render.dim_style, 4);
    }

    const display_index = prepared.model_window_start + visible_offset;
    const model = prepared.visibleModelAt(visible_offset) orelse return .empty;

    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row_text.appendSpacesToColumn(alloc, &row, prepared.value_col);
    try row.appendSlice(alloc, if (display_index == prepared.model_selected) ui_render.selected_completion_style else ui_render.dim_style);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, model.id, @as(usize, width) -| prepared.value_col);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn valueColumn(projection: SettingsMenuProjection, width: u16) usize {
    const indent: usize = if (width <= 2) 0 else 2;
    var widest_label_width: usize = 0;
    var display_index: usize = 0;
    while (projection.itemAt(display_index)) |item| : (display_index += 1) {
        widest_label_width = @max(widest_label_width, display_width.visibleWidth(item.label));
    }
    return @min(indent + widest_label_width + picker_presentation.inline_picker_column_gap_width, width);
}

fn composeEmptyRow(alloc: Allocator, width: u16) !std.ArrayList(u8) {
    return composeStyledText(alloc, "No settings found.", width, ui_render.dim_style, 0);
}

fn composeStyledText(alloc: Allocator, text: []const u8, width: u16, style: []const u8, indent: usize) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    var spaces = indent;
    while (spaces > 0 and row.items.len < width) : (spaces -= 1) try row.append(alloc, ' ');
    try row.appendSlice(alloc, style);
    try row_text.appendSingleLineEllipsized(alloc, &row, text, @as(usize, width) -| indent);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn cloneClipped(alloc: Allocator, text: []const u8, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row_text.appendClipped(alloc, &row, text, width);
    // A cut can leave a tab's style open; the next row must not draw in it.
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

const test_snapshot: settings_catalog.Snapshot = .{
    .model = "zai/glm-5.2",
    .effort = "default",
    .fast_mode = true,
    .permission_mode = "ask",
    .statusline_context = true,
    .statusline_session = false,
    .statusline_workspace = false,
    .prompt_history = true,
    .sound_level = "on",
};

test "the settings header names the model list's provider tab while the list is open" {
    const alloc = std.testing.allocator;
    const models = [_]model_cache_runtime.ModelMenuItem{
        .{ .id = @constCast("anthropic/one"), .provider = "anthropic", .capabilities = .{} },
    };
    const projection: render_input.SettingsMenuProjection = .{
        .active = true,
        .snapshot = test_snapshot,
        .models = .{ .active = true, .load_state = .ready, .items = &models },
    };
    const prepared_header = prepareSettingsMenu(projection, 100, menuRowCount(projection, 100, 40));
    var header = try composeSettingsMenuRow(alloc, &prepared_header, 0);
    defer header.deinit(alloc);
    var grid = try vt_emulator.Grid.init(alloc, 100, 1);
    defer grid.deinit();
    try grid.feed(header.items);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try grid.rowTextTrimmed(1, &text);
    try std.testing.expect(std.mem.find(u8, text.items, "[All]  models  < All >") != null);
}

test "settings menu renders each setting on one row at wide and narrow widths" {
    const alloc = std.testing.allocator;
    const projection: render_input.SettingsMenuProjection = .{
        .active = true,
        .snapshot = test_snapshot,
    };
    const wide_rows = menuRowCount(projection, 100, 40);
    try std.testing.expectEqual(@as(u16, 17), wide_rows);

    const wide_prepared = prepareSettingsMenu(projection, 100, wide_rows);
    var header = try composeSettingsMenuRow(alloc, &wide_prepared, 0);
    defer header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, header.items, "Settings") != null);

    var item = try composeSettingsMenuRow(alloc, &wide_prepared, 2);
    defer item.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, item.items, "Status line context") != null);
    try std.testing.expect(std.mem.find(u8, item.items, "on") != null);
    try std.testing.expect(std.mem.find(u8, item.items, "Show context usage") == null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, item.items, '\n'));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(item.items) <= 100);

    const compact_rows = menuRowCount(projection, 100, 4);
    const compact_prepared = prepareSettingsMenu(projection, 100, compact_rows);
    var compact_item = try composeSettingsMenuRow(alloc, &compact_prepared, 2);
    defer compact_item.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, compact_item.items, "Status line context") != null);
    try std.testing.expect(std.mem.find(u8, compact_item.items, "on") != null);

    const narrow_rows = menuRowCount(projection, 24, 40);
    try std.testing.expectEqual(@as(u16, 17), narrow_rows);
    const narrow_prepared = prepareSettingsMenu(projection, 24, narrow_rows);
    var narrow_item = try composeSettingsMenuRow(alloc, &narrow_prepared, 2);
    defer narrow_item.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, narrow_item.items, "Status line") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(narrow_item.items) <= 24);
}

test "settings menu values follow the widest matching setting label" {
    const alloc = std.testing.allocator;
    const projection: render_input.SettingsMenuProjection = .{
        .active = true,
        .snapshot = test_snapshot,
    };
    const rows = menuRowCount(projection, 100, 40);
    const prepared = prepareSettingsMenu(projection, 100, rows);

    var short = try composeSettingsMenuRow(alloc, &prepared, 3);
    defer short.deinit(alloc);
    var long = try composeSettingsMenuRow(alloc, &prepared, 8);
    defer long.deinit(alloc);

    const short_start = std.mem.find(u8, short.items, "off") orelse
        return error.ExpectedStatuslineValue;
    const long_start = std.mem.find(u8, long.items, "zai/glm-5.2") orelse
        return error.ExpectedModelValue;
    const short_column = display_width.visibleWidthIgnoringAnsi(short.items[0..short_start]);
    const long_column = display_width.visibleWidthIgnoringAnsi(long.items[0..long_start]);
    try std.testing.expectEqual(
        short_column,
        long_column,
    );

    try std.testing.expectEqual(@as(usize, 27), long_column);

    const filtered_projection: render_input.SettingsMenuProjection = .{
        .active = true,
        .snapshot = test_snapshot,
        .query = "sound",
    };
    const filtered_rows = menuRowCount(filtered_projection, 100, 40);
    const filtered_prepared = prepareSettingsMenu(filtered_projection, 100, filtered_rows);
    var filtered = try composeSettingsMenuRow(alloc, &filtered_prepared, 2);
    defer filtered.deinit(alloc);
    const filtered_start = std.mem.find(u8, filtered.items, "off") orelse
        return error.ExpectedSoundValue;
    try std.testing.expectEqual(
        @as(usize, 17),
        display_width.visibleWidthIgnoringAnsi(filtered.items[0..filtered_start]),
    );
}

test "settings model choices remain visible within the inline row budget" {
    const alloc = std.testing.allocator;
    const models = [_]model_cache_runtime.ModelMenuItem{
        .{ .id = @constCast("provider/one"), .provider = "provider", .capabilities = .{} },
        .{ .id = @constCast("provider/two"), .provider = "provider", .capabilities = .{} },
        .{ .id = @constCast("provider/three"), .provider = "provider", .capabilities = .{} },
    };
    const projection: render_input.SettingsMenuProjection = .{
        .active = true,
        .selected_index = 4,
        .snapshot = test_snapshot,
        .models = .{
            .active = true,
            .load_state = .ready,
            .items = &models,
        },
    };
    const row_budget: u16 = 8;
    const rows = menuRowCount(projection, 100, row_budget);
    const prepared = prepareSettingsMenu(projection, 100, rows);
    var found_model = false;
    var row_index: u16 = 0;
    while (row_index < rows) : (row_index += 1) {
        var row = try composeSettingsMenuRow(alloc, &prepared, row_index);
        defer row.deinit(alloc);
        if (std.mem.find(u8, row.items, "provider/one") != null) found_model = true;
    }
    try std.testing.expect(found_model);
}

test "settings model choices on a short terminal draw the highlighted model" {
    const alloc = std.testing.allocator;
    const models = [_]model_cache_runtime.ModelMenuItem{
        .{ .id = @constCast("provider/m0"), .provider = "provider", .capabilities = .{} },
        .{ .id = @constCast("provider/m1"), .provider = "provider", .capabilities = .{} },
        .{ .id = @constCast("provider/m2"), .provider = "provider", .capabilities = .{} },
        .{ .id = @constCast("provider/m3"), .provider = "provider", .capabilities = .{} },
        .{ .id = @constCast("provider/m4"), .provider = "provider", .capabilities = .{} },
        .{ .id = @constCast("provider/m5"), .provider = "provider", .capabilities = .{} },
        .{ .id = @constCast("provider/m6"), .provider = "provider", .capabilities = .{} },
        .{ .id = @constCast("provider/m7"), .provider = "provider", .capabilities = .{} },
    };
    // Model open, as a tall terminal left it: the fifth model highlighted
    // with the list at its first. This one has room for fewer model rows.
    const projection: render_input.SettingsMenuProjection = .{
        .active = true,
        .selected_index = 6,
        .snapshot = test_snapshot,
        .models = .{ .active = true, .load_state = .ready, .items = &models, .selected_index = 4 },
    };
    const rows = menuRowCount(projection, 100, 5);
    const drawn = visibleModelItemsForBudget(projection, 100, rows);
    try std.testing.expect(drawn > 0 and drawn < 5);

    const prepared = prepareSettingsMenu(projection, 100, rows);
    var model_rows: u16 = 0;
    var found_selected = false;
    var row_index: u16 = 0;
    while (row_index < rows) : (row_index += 1) {
        var row = try composeSettingsMenuRow(alloc, &prepared, row_index);
        defer row.deinit(alloc);
        if (std.mem.find(u8, row.items, "provider/m") != null) model_rows += 1;
        if (std.mem.find(u8, row.items, "provider/m4") != null) found_selected = true;
    }
    try std.testing.expectEqual(drawn, model_rows);
    try std.testing.expect(found_selected);
}

test "the settings Model row draws the active model's escape bytes as text" {
    const alloc = std.testing.allocator;
    var snapshot = test_snapshot;
    snapshot.model = "acme/\x1b[31mred\x1b]0;owned\x07";
    // Model, collapsed, so its row draws the active value.
    const projection: render_input.SettingsMenuProjection = .{ .active = true, .selected_index = 6, .snapshot = snapshot };
    const rows = menuRowCount(projection, 100, 8);
    const prepared = prepareSettingsMenu(projection, 100, rows);
    var found_model = false;
    var row_index: u16 = 0;
    while (row_index < rows) : (row_index += 1) {
        var row = try composeSettingsMenuRow(alloc, &prepared, row_index);
        defer row.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, row.items, "\x1b[31m") == null);
        try std.testing.expect(std.mem.find(u8, row.items, "\x1b]0;") == null);
        try std.testing.expect(std.mem.find(u8, row.items, "\x07") == null);
        if (std.mem.find(u8, row.items, "acme/\\x1b[31mred") != null) found_model = true;
    }
    try std.testing.expect(found_model);
}

test "settings model choices draw a catalog's escape bytes as text" {
    const alloc = std.testing.allocator;
    const models = [_]model_cache_runtime.ModelMenuItem{
        .{ .id = @constCast("acme/\x1b[31mred\x1b]0;owned\x07"), .provider = "acme", .capabilities = .{} },
    };
    const projection: render_input.SettingsMenuProjection = .{
        .active = true,
        .selected_index = 4,
        .snapshot = test_snapshot,
        .models = .{ .active = true, .load_state = .ready, .items = &models },
    };
    const rows = menuRowCount(projection, 100, 8);
    const prepared = prepareSettingsMenu(projection, 100, rows);
    var found_model = false;
    var row_index: u16 = 0;
    while (row_index < rows) : (row_index += 1) {
        var row = try composeSettingsMenuRow(alloc, &prepared, row_index);
        defer row.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, row.items, "\x1b[31m") == null);
        try std.testing.expect(std.mem.find(u8, row.items, "\x07") == null);
        if (std.mem.find(u8, row.items, "acme/\\x1b[31mred") != null) found_model = true;
    }
    try std.testing.expect(found_model);
}

test "settings menu renders category tabs and a flat full list through the VT" {
    const alloc = std.testing.allocator;
    const width: u16 = 120;
    const projection: render_input.SettingsMenuProjection = .{
        .active = true,
        .snapshot = test_snapshot,
    };
    const row_budget: u16 = 17;
    const rows = menuRowCount(projection, width, row_budget);
    try std.testing.expectEqual(row_budget, rows);

    const prepared = prepareSettingsMenu(projection, width, rows);
    var grid = try vt_emulator.Grid.init(alloc, width, rows);
    defer grid.deinit();
    var row_index: u16 = 0;
    while (row_index < rows) : (row_index += 1) {
        var row = try composeSettingsMenuRow(alloc, &prepared, row_index);
        defer row.deinit(alloc);
        var cursor_buf: [32]u8 = undefined;
        const cursor = try std.mem.print(&cursor_buf, "\x1b[{d};1H", .{row_index + 1});
        try grid.feed(cursor);
        try grid.feed(row.items);
    }

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try grid.rowTextTrimmed(1, &text);
    try std.testing.expect(std.mem.find(u8, text.items, "Settings 15") != null);
    try std.testing.expect(std.mem.find(u8, text.items, "[All]") != null);
    try std.testing.expect(std.mem.find(u8, text.items, "Interface") != null);
    text.clearRetainingCapacity();
    try grid.rowTextTrimmed(3, &text);
    try std.testing.expect(std.mem.find(u8, text.items, "Status line context") != null);
    try std.testing.expect(std.mem.find(u8, text.items, "Interface") == null);
    text.clearRetainingCapacity();
    try grid.rowTextTrimmed(8, &text);
    try std.testing.expect(std.mem.find(u8, text.items, "Message background") != null);
    try std.testing.expect(std.mem.find(u8, text.items, "off") != null);
    text.clearRetainingCapacity();
    try grid.rowTextTrimmed(16, &text);
    try std.testing.expect(std.mem.find(u8, text.items, "Prompt history") != null);
    text.clearRetainingCapacity();
    try grid.rowTextTrimmed(17, &text);
    try std.testing.expect(std.mem.find(u8, text.items, "Rex session names") != null);
}

test "a settings row's options never pass the row's edge" {
    // The gap before an option counts against the row's edge, so a row whose
    // first option ends one column before the edge is never a column too wide.
    const alloc = std.testing.allocator;
    const projection: render_input.SettingsMenuProjection = .{ .active = true, .snapshot = test_snapshot };
    var width: u16 = 1;
    while (width <= 100) : (width += 1) {
        const rows = menuRowCount(projection, width, 40);
        const prepared = prepareSettingsMenu(projection, width, rows);
        var row_index: u16 = 0;
        while (row_index < rows) : (row_index += 1) {
            var row = try composeSettingsMenuRow(alloc, &prepared, row_index);
            defer row.deinit(alloc);
            errdefer std.debug.print("width {d} row {d}: {s}\n", .{ width, row_index, row.items });
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        }
    }
}

test "a settings menu with no columns needs no rows" {
    const projection: render_input.SettingsMenuProjection = .{ .active = true, .snapshot = test_snapshot };
    try std.testing.expect(menuRowCount(projection, 40, 40) > 0);
    try std.testing.expectEqual(@as(u16, 0), menuRowCount(projection, 0, 40));
    try std.testing.expectEqual(@as(u16, 0), visibleModelItemsForBudget(projection, 0, 40));
}

test "a settings menu header cut at the row's edge leaves no style open" {
    // A header cut inside a tab's style ends with a reset, so on a narrow row
    // the next row never draws in that style.
    const alloc = std.testing.allocator;
    for (std.enums.values(settings_catalog.Category)) |category| {
        const projection: render_input.SettingsMenuProjection = .{ .active = true, .category = category, .snapshot = test_snapshot };
        var width: u16 = 1;
        while (width <= 60) : (width += 1) {
            errdefer std.debug.print("category {t} at {d} columns\n", .{ category, width });
            const prepared = prepareSettingsMenu(projection, width, menuRowCount(projection, width, 17));
            var row = try composeSettingsMenuRow(alloc, &prepared, 0);
            defer row.deinit(alloc);
            var grid = try vt_emulator.Grid.init(alloc, width, 1);
            defer grid.deinit();
            try grid.feed(row.items);
            try std.testing.expect(grid.current_style.eql(.{}));
        }
    }
}

test "prepareSettingsMenu renders the same inline model rows as itemAt when scrolled or filtered" {
    const alloc = std.testing.allocator;
    const providers = [_][]const u8{ "anthropic", "openai", "xai" };
    const count = 60;
    var models: std.ArrayList(model_cache_runtime.ModelMenuItem) = .empty;
    defer {
        for (models.items) |item| alloc.free(item.id);
        models.deinit(alloc);
    }
    try models.ensureTotalCapacity(alloc, count);
    for (0..count) |i| {
        const provider = providers[i % providers.len];
        models.appendAssumeCapacity(.{
            .id = try alloc.print("{s}/model-{d:0>3}", .{ provider, i }),
            .provider = provider,
            .capabilities = .{},
        });
    }

    for ([_]struct { query: []const u8, provider: usize, selected: usize, window_start: usize }{
        .{ .query = "", .provider = 0, .selected = 0, .window_start = 0 },
        .{ .query = "", .provider = 0, .selected = 25, .window_start = 20 },
        .{ .query = "model", .provider = 0, .selected = 14, .window_start = 10 },
        .{ .query = "03", .provider = 1, .selected = 1, .window_start = 0 },
        .{ .query = "nomatch", .provider = 0, .selected = 0, .window_start = 0 },
    }) |c| {
        const projection: render_input.SettingsMenuProjection = .{
            .active = true,
            .snapshot = test_snapshot,
            .models = .{
                .active = true,
                .load_state = .ready,
                .items = models.items,
                .provider_index = c.provider,
                .selected_index = c.selected,
                .window_start = c.window_start,
                .query = c.query,
            },
        };
        const rows = menuRowCount(projection, 100, 20);
        const prepared = prepareSettingsMenu(projection, 100, rows);
        try std.testing.expectEqual(projection.models.filteredItemCount(), prepared.model_match_count);
        for (0..prepared.visible_model_len) |offset| {
            const expected = model_cache_runtime.modelMenuItemAt(projection.models.items, projection.models.providerFilter(), projection.models.query, projection.models.shows_display_names, prepared.model_window_start + offset).?;
            try std.testing.expectEqualStrings(expected.id, prepared.visibleModelAt(offset).?.id);
        }
        for (0..rows) |row_idx| {
            var row = try composeSettingsMenuRow(alloc, &prepared, @intCast(row_idx));
            row.deinit(alloc);
        }
    }
}
