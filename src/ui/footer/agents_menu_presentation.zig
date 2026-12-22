//! Activity shows a tree on Agents and All. Searches, Shells and Monitors are flat.

const std = @import("std");
const monitor_supported = @import("../../core/monitor/monitor.zig").supported;
const display_width = @import("../../core/shared/display_width.zig");
const picker_presentation = @import("picker_presentation.zig");
const render_input = @import("render_input.zig");
const row_text = @import("row_text.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const ui_render = @import("../render.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;
const AgentsMenuProjection = render_input.AgentsMenuProjection;
const AgentsMenuRow = render_input.AgentsMenuRow;
const ActivityPreview = render_input.ActivityPreview;
const ActivityWork = render_input.ActivityWork;
const preview_supported = @import("../../core/hosts/runtime_profile.zig").host.tools;
const preview_output_lines = 4;
const preview_command_lines = 3;
const preview_frame_rows = 2; // Labeled rule and status.
const preview_max_rows = preview_frame_rows + 2 + preview_command_lines + 1 + preview_output_lines;

/// The count and the blank row under it.
const heading_rows: u16 = 2;
/// The most agents shown before the list scrolls.
const max_agent_rows: u16 = 10;
/// The most rows the list takes.
pub const max_inline_rows: u16 = heading_rows + max_agent_rows;
pub const max_picker_rows: u16 = max_inline_rows + preview_max_rows;
/// The heading shows once the list also has room for this many agents, or
/// for all of them.
const agents_beside_heading: usize = 3;

const untitled = "new session";

/// The columns a subagent's row gives its branch.
fn branchWidth(projection: AgentsMenuProjection, row: AgentsMenuRow) usize {
    if (projection.search.len > 0 or (projection.tab != .all and projection.tab != .agents)) return 0;
    if (!row.subagent) return 0;
    return if (row.nested) 2 * branch_width else branch_width;
}

/// Whether no later row of `rows[index]`'s branch follows: the next one on
/// it, past any of its own subagents, before the branch it hangs off ends.
fn lastOnBranch(rows: []const AgentsMenuRow, index: usize) bool {
    const nested = rows[index].nested;
    for (rows[index + 1 ..]) |next| {
        if (!next.subagent) return true;
        if (next.nested == nested) return false;
        if (nested) return true;
    }
    return true;
}

/// The row of the subagent nested row `index` hangs off.
fn parentRow(rows: []const AgentsMenuRow, index: usize) usize {
    var at = index;
    while (at > 0 and rows[at].nested) at -= 1;
    return at;
}
const column_gap: usize = 2;
const branch_width: usize = 2;
const min_title_width: usize = 8;

fn indentWidth(width: u16) usize {
    return if (width > 4) 2 else 0;
}

fn valueStart(label: []const u8, width: u16) usize {
    return indentWidth(width) + display_width.visibleWidth(label) + 2;
}

/// Only the selected row is wrapped. One extra line tells us to ellipsize
/// the final visible command line. The snapshot arena owns all slices.
pub fn preparePreview(arena: Allocator, work: ActivityWork, width: u16) !ActivityPreview {
    const cols = @max(1, width -| valueStart(work.command_label, width));
    const commands = try @import("monitor_menu_presentation.zig").wrapTerminalSafeLines(arena, work.command, cols, preview_command_lines + 1);
    var tail: std.ArrayList([]const u8) = .empty;
    if (work.output) |output| if (output.len != 0) {
        var lines = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, output, "\r\n"), '\n');
        while (tail.items.len < preview_output_lines) {
            const line = lines.next() orelse break;
            try tail.append(arena, line);
        }
        std.mem.reverse([]const u8, tail.items);
    };
    return .{ .work = work, .command_lines = commands, .output_lines = tail.items };
}

/// Navigation and painting must use the same window, including on a move
/// that adds or removes a preview after a resize.
pub const RowBudget = struct {
    list: u16,
    preview: u16,

    pub fn init(terminal_rows: u16, input_extra: u16, banner_rows: u16) RowBudget {
        return .{
            .list = picker_presentation.inlinePickerRowBudgetCapped(terminal_rows, input_extra, banner_rows, max_inline_rows),
            .preview = picker_presentation.previewPickerRowBudget(terminal_rows, input_extra, banner_rows, max_picker_rows),
        };
    }

    pub fn forMenu(self: RowBudget, projection: AgentsMenuProjection) u16 {
        return if (projection.preview != null) self.preview else self.list;
    }
};

const PreviewLayout = struct {
    rows: u16 = 0,
    facts: u16 = 0,
    commands: u16 = 0,
    output_lines: u16 = 0,

    fn fit(projection: AgentsMenuProjection, budget: u16) PreviewLayout {
        if (comptime !preview_supported) return .{};
        const preview = projection.preview orelse return .{};
        if (projection.selected >= projection.rows.len or projection.rows[projection.selected].kind == .agent) return .{};
        const minimum_list: u16 = heading_rows + @as(u16, @intCast(@min(agents_beside_heading, projection.rows.len)));
        const room = budget -| minimum_list;
        if (room < preview_frame_rows) return .{};
        // Reserve one command line first. Extra height restores facts, the
        // output label, command continuations, then the newest output.
        var left = room - preview_frame_rows;
        const optional_facts = preview.work.facts.len + @intFromBool(preview.work.monitor_kind != null);
        const facts: u16 = @intCast(@min(optional_facts, left -| 1));
        left -= facts;
        const output_label: u16 = @intFromBool(left > 1 and preview.work.output != null);
        left -= output_label;
        const commands: u16 = @intCast(@min(left, preview_command_lines, preview.command_lines.len));
        left -= commands;
        const output_lines: u16 = @intCast(@min(left, preview.output_lines.len));
        return .{
            .rows = preview_frame_rows + facts + commands + output_label + output_lines,
            .facts = facts,
            .commands = commands,
            .output_lines = output_lines,
        };
    }
};

pub fn composeTopRule(alloc: Allocator, projection: AgentsMenuProjection, width: u16, budget: u16) !std.ArrayList(u8) {
    const indent = indentWidth(width);
    if (PreviewLayout.fit(projection, budget).rows == 0) return row_text.composeDividerRow(alloc, width);
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(alloc);
    if (indent > 0) {
        try line.appendSlice(alloc, ui_render.statusline_style);
        for (0..indent - 1) |_| try line.appendSlice(alloc, "─");
        try line.append(alloc, ' ');
        try line.appendSlice(alloc, ui_render.reset_style);
    }
    const selected = projection.rows[projection.selected];
    try appendCell(alloc, &line, indent, selected.preview_name orelse selected.name, width - indent, ui_render.selected_completion_style);
    const used = display_width.visibleWidthIgnoringAnsi(line.items);
    if (used < width) {
        try line.appendSlice(alloc, ui_render.statusline_style);
        try line.append(alloc, ' ');
        for (used + 1..width) |_| try line.appendSlice(alloc, "─");
        try line.appendSlice(alloc, ui_render.reset_style);
    }
    return line;
}

fn emptyMessage(projection: AgentsMenuProjection) ?[]const u8 {
    if (projection.rows.len != 0 or projection.search.len != 0) return null;
    return switch (projection.tab) {
        .shells => "No shells are running.",
        .monitors => if (monitor_supported) "No monitors are running." else null,
        else => null,
    };
}

fn headingRowCount(projection: AgentsMenuProjection, row_budget: u16) u16 {
    if (emptyMessage(projection) != null) return @min(heading_rows, row_budget -| 1);
    if (projection.rows.len == 0) return @min(row_budget, heading_rows);
    const beside = @min(projection.rows.len, agents_beside_heading);
    return if (row_budget >= heading_rows + beside) heading_rows else 0;
}

pub fn menuRowCount(projection: AgentsMenuProjection, row_budget: u16) u16 {
    if (!projection.active()) return 0;
    const card = PreviewLayout.fit(projection, row_budget);
    const list_budget = @min(max_inline_rows, row_budget - card.rows);
    const content_rows = if (emptyMessage(projection) != null) 1 else projection.rows.len;
    return card.rows + @as(u16, @intCast(@min(list_budget, headingRowCount(projection, list_budget) + content_rows)));
}

/// The first agent shown: `projection.window_start`, moved only as far as it
/// takes to show the selected one, so the list scrolls at its edges.
pub fn windowStart(projection: AgentsMenuProjection, row_budget: u16) usize {
    const list_budget = @min(max_inline_rows, row_budget - PreviewLayout.fit(projection, row_budget).rows);
    return picker_presentation.updateEdgeScrollPickerWindowStart(
        projection.window_start,
        projection.rows.len,
        projection.selected,
        list_budget - headingRowCount(projection, list_budget),
    );
}

/// Its session's title, else what a subagent is for, else `untitled`. The
/// purpose is model-written text like the title, and `appendCell` draws both
/// through the same escaping and display-width cut.
fn titleOf(row: AgentsMenuRow) []const u8 {
    if (row.title.len > 0) return row.title;
    return if (row.purpose.len > 0) row.purpose else untitled;
}

const Columns = struct {
    name: usize = 0,
    kind: usize = 0,
    title: usize = 0,
    state: usize = 0,
    duration: usize = 0,

    fn of(projection: AgentsMenuProjection, width: usize, indent: usize) Columns {
        var cols: Columns = .{};
        for (projection.rows) |row| {
            cols.name = @max(cols.name, branchWidth(projection, row) + row_text.terminalSafeSingleLineWidth(row.name));
            cols.kind = @max(cols.kind, @tagName(row.kind).len);
            cols.title = @max(cols.title, row_text.terminalSafeSingleLineWidth(titleOf(row)));
            cols.state = @max(cols.state, row_text.terminalSafeSingleLineWidth(row.state));
            cols.duration = @max(cols.duration, row_text.terminalSafeSingleLineWidth(row.duration));
        }
        // The name and its tree connectors share at most a quarter of the row.
        cols.name = @min(cols.name, width / 4);
        // Leave one cell at the edge and keep a readable job before dropping whole lanes.
        const room = width -| (cols.titleStart(indent) + 1);
        const floor = @min(cols.title, min_title_width);
        if (room < floor + columnRoom(cols.state) + columnRoom(cols.duration)) cols.duration = 0;
        if (room < floor + columnRoom(cols.state)) cols.state = 0;
        cols.title = @min(cols.title, room -| (columnRoom(cols.state) + columnRoom(cols.duration)));
        return cols;
    }

    fn columnRoom(width: usize) usize {
        return if (width > 0) column_gap + width else 0;
    }

    fn kindStart(self: Columns, indent: usize) usize {
        return indent + self.name + column_gap;
    }

    fn titleStart(self: Columns, indent: usize) usize {
        return self.kindStart(indent) + columnRoom(self.kind);
    }

    fn stateStart(self: Columns, indent: usize) usize {
        return self.titleStart(indent) + columnRoom(self.title);
    }

    fn durationStart(self: Columns, indent: usize) usize {
        return self.stateStart(indent) + columnRoom(self.state);
    }
};

/// Pads `line` to column `start`, then adds `text` in `style`, cut to
/// `width` columns. A name or title comes from a prompt, which another agent
/// may have written, so its control bytes show as escapes. Empty text adds
/// nothing, so a row never ends in padding.
fn appendCell(
    alloc: Allocator,
    line: *std.ArrayList(u8),
    start: usize,
    text: []const u8,
    width: usize,
    style: []const u8,
) !void {
    if (text.len == 0 or width == 0) return;
    try row_text.appendSpacesToColumn(alloc, line, start);
    try line.appendSlice(alloc, style);
    try row_text.appendTerminalSafeSingleLine(alloc, line, text, width);
    try line.appendSlice(alloc, ui_render.reset_style);
}

fn tabLabel(tab: render_input.ActivityTab) []const u8 {
    return switch (tab) {
        .agents => "Agents",
        .all => "All",
        .shells => "Shells",
        .monitors => if (monitor_supported) "Monitors" else "",
    };
}

/// The heading as `/help` draws its own (`help_menu_presentation.zig`
/// composeHeaderRow): the title and count in bold, then each tab, the
/// active one bold in brackets and the others dim. A narrow row hides
/// trailing tabs behind `…`, then keeps only the active tab.
fn composeHeadingRow(alloc: Allocator, projection: AgentsMenuProjection, width: u16) !std.ArrayList(u8) {
    const active: usize = @backingInt(projection.tab);
    // Monitors is a tab only while experimental.monitor is on.
    const tab_count = render_input.ActivityTab.count(projection.monitors_enabled or projection.tab == .monitors);
    const indent = indentWidth(width);
    const budget: usize = width - indent;

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    var shown = tab_count;
    while (true) : (shown -= 1) {
        row.clearRetainingCapacity();
        try appendHeadingTitle(alloc, &row, projection.rows.len);
        for (0..shown) |index| {
            try row.appendSlice(alloc, "  ");
            try appendHeadingTab(alloc, &row, tabLabel(@fromBackingInt(@intCast(index))), index == active);
        }
        if (shown < tab_count) {
            try row.appendSlice(alloc, "  ");
            try row.appendSlice(alloc, ui_render.dim_style);
            try row.appendSlice(alloc, "…");
            try row.appendSlice(alloc, ui_render.reset_style);
            if (active >= shown) {
                try row.appendSlice(alloc, "  ");
                try appendHeadingTab(alloc, &row, tabLabel(projection.tab), true);
            }
        }
        if (display_width.visibleWidthIgnoringAnsi(row.items) <= budget or shown == 1) break;
    }
    if (display_width.visibleWidthIgnoringAnsi(row.items) > budget) {
        row.clearRetainingCapacity();
        try appendHeadingTitle(alloc, &row, projection.rows.len);
        try row.appendSlice(alloc, "  ");
        try appendHeadingTab(alloc, &row, tabLabel(projection.tab), true);
    }

    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(alloc);
    try line.appendNTimes(alloc, ' ', indent);
    if (display_width.visibleWidthIgnoringAnsi(row.items) <= budget) {
        try line.appendSlice(alloc, row.items);
    } else {
        if (projection.rows.len == 0) {
            // Keep the zero count before the category on a narrow empty list.
            row.clearRetainingCapacity();
            try appendHeadingTitle(alloc, &row, 0);
            try row_text.appendClipped(alloc, &line, row.items, @intCast(budget));
            try line.appendSlice(alloc, ui_render.reset_style);
            return line;
        }
        // Only the active tab, clipped.
        var label_buf: [16]u8 = undefined;
        const label = std.mem.print(&label_buf, "[{s}]", .{tabLabel(projection.tab)}) catch tabLabel(projection.tab);
        try line.appendSlice(alloc, ui_render.selected_completion_style);
        try row_text.appendClipped(alloc, &line, label, @intCast(budget));
        try line.appendSlice(alloc, ui_render.reset_style);
    }
    return line;
}

fn appendHeadingTitle(alloc: Allocator, row: *std.ArrayList(u8), count: usize) !void {
    try row.appendSlice(alloc, ui_render.selected_completion_style);
    var buf: [32]u8 = undefined;
    try row.appendSlice(alloc, std.mem.print(&buf, "Activities {d}", .{count}) catch "Activities");
    try row.appendSlice(alloc, ui_render.reset_style);
}

fn appendHeadingTab(alloc: Allocator, row: *std.ArrayList(u8), label: []const u8, active: bool) !void {
    try row.appendSlice(alloc, if (active) ui_render.selected_completion_style else ui_render.dim_style);
    if (active) try row.append(alloc, '[');
    try row.appendSlice(alloc, label);
    if (active) try row.append(alloc, ']');
    try row.appendSlice(alloc, ui_render.reset_style);
}

fn composeAgentRow(alloc: Allocator, projection: AgentsMenuProjection, index: usize, width: u16) !std.ArrayList(u8) {
    const rows = projection.rows;
    const row = rows[index];
    const selected = index == projection.selected;
    const indent = indentWidth(width);
    const columns: Columns = .of(projection, width, indent);
    // Selection is the whole row bold and bright, as in the session list.
    // Only the name can take an agent color on an unselected row.
    const armed = selected and projection.close_armed;
    const warning = if (armed) try std.mem.concat(alloc, u8, &.{ ui_render.red_style, ui_render.bold_style }) else null;
    defer if (warning) |style| alloc.free(style);
    const plain = if (selected) warning orelse ui_render.selected_completion_style else "";
    const dim = if (selected) plain else ui_render.dim_style;
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(alloc);
    try line.appendNTimes(alloc, ' ', indent);
    var name_start = indent;
    var name_width = columns.name;
    if (branchWidth(projection, row) != 0) {
        // The branch runs down a fx's subagents and ends at the last one, and
        // a subagent's own subagents hang off it on a branch of their own. It
        // stays dim through selection, except during a close confirmation.
        try line.appendSlice(alloc, warning orelse ui_render.dim_style);
        if (row.nested) try line.appendSlice(alloc, if (lastOnBranch(rows, parentRow(rows, index))) "  " else "│ ");
        try line.appendSlice(alloc, if (lastOnBranch(rows, index)) "└ " else "├ ");
        try line.appendSlice(alloc, ui_render.reset_style);
        name_start += branchWidth(projection, row);
        name_width -|= branchWidth(projection, row);
    }
    const name_style = if (selected or row.kind != .agent) plain else shared_theme.agentStyle(shared_theme.current(), row.name);
    try appendCell(alloc, &line, name_start, row.name, name_width, name_style);
    try appendCell(alloc, &line, columns.kindStart(indent), @tagName(row.kind), columns.kind, dim);
    try appendCell(alloc, &line, columns.titleStart(indent), titleOf(row), columns.title, dim);
    try appendCell(alloc, &line, columns.stateStart(indent), row.state, columns.state, dim);
    try appendCell(alloc, &line, columns.durationStart(indent), row.duration, columns.duration, dim);
    if (display_width.visibleWidthIgnoringAnsi(line.items) <= width) return line;

    // Too narrow for even the name and type: cut the row at the edge.
    var clipped: std.ArrayList(u8) = .empty;
    errdefer clipped.deinit(alloc);
    try row_text.appendClipped(alloc, &clipped, line.items, width);
    try clipped.appendSlice(alloc, ui_render.reset_style);
    line.deinit(alloc);
    return clipped;
}

fn appendLabel(alloc: Allocator, line: *std.ArrayList(u8), label: []const u8, width: u16) !void {
    const indent = indentWidth(width);
    try line.appendSlice(alloc, ui_render.system_notice_label_style);
    try line.appendNTimes(alloc, ' ', indent);
    try row_text.appendSingleLineEllipsized(alloc, line, label, width -| indent -| 1);
    if (width > indent) try line.append(alloc, ':');
    try line.appendSlice(alloc, ui_render.reset_style);
}

fn appendFact(alloc: Allocator, line: *std.ArrayList(u8), fact: ActivityWork.Fact, width: u16) !void {
    try appendLabel(alloc, line, fact.label, width);
    const col = valueStart(fact.label, width);
    try appendCell(alloc, line, col, fact.value, width -| col, ui_render.dim_style);
}

fn composePreviewRow(alloc: Allocator, projection: AgentsMenuProjection, layout: PreviewLayout, index: u16, width: u16) !std.ArrayList(u8) {
    // The labeled top rule uses the picker's usual divider slot. The last
    // reserved card row is the list's own divider.
    if (index + 1 == layout.rows) return row_text.composeDividerRow(alloc, width);
    const preview = projection.preview.?;
    const work = preview.work;
    const indent = indentWidth(width);
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(alloc);
    const status_index: u16 = @intFromBool(work.monitor_kind != null and layout.facts > 0);
    if (index < status_index) {
        try appendFact(alloc, &line, .{ .label = "kind", .value = work.monitor_kind.? }, width);
    } else if (index == status_index) {
        try appendFact(alloc, &line, .{ .label = "status", .value = work.status }, width);
    } else if (index <= layout.facts) {
        try appendFact(alloc, &line, work.facts[index - status_index - 1], width);
    } else if (index <= layout.facts + layout.commands) {
        const part = index - layout.facts - 1;
        if (part == 0) try appendLabel(alloc, &line, work.command_label, width);
        const col = valueStart(work.command_label, width);
        const cut = part + 1 == layout.commands and layout.commands < preview.command_lines.len;
        const text = preview.command_lines[part];
        const marked = if (cut) try alloc.print("{s}…", .{text}) else null;
        defer if (marked) |bytes| alloc.free(bytes);
        try appendCell(alloc, &line, col, marked orelse text, width -| col, ui_render.dim_style);
    } else if (index == layout.facts + layout.commands + 1) {
        try appendFact(alloc, &line, .{ .label = "output", .value = if (work.output.?.len == 0) "no output yet" else "" }, width);
    } else {
        const tail = preview.output_lines[preview.output_lines.len - layout.output_lines ..];
        try appendCell(alloc, &line, indent, tail[index - layout.facts - layout.commands - 2], width - indent, ui_render.dim_style);
    }
    return line;
}

pub fn composeAgentsMenuRow(
    alloc: Allocator,
    projection: AgentsMenuProjection,
    row_index: u16,
    width: u16,
    row_budget: u16,
) !std.ArrayList(u8) {
    if (width == 0 or row_index >= menuRowCount(projection, row_budget)) return .empty;
    const card = PreviewLayout.fit(projection, row_budget);
    if (preview_supported and row_index < card.rows) return composePreviewRow(alloc, projection, card, row_index, width);
    const list_index = row_index - card.rows;
    const heading = headingRowCount(projection, row_budget - card.rows);
    if (list_index < heading) return if (list_index == 0) composeHeadingRow(alloc, projection, width) else .empty;
    if (emptyMessage(projection)) |message| {
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(alloc);
        const indent = indentWidth(width);
        try appendCell(alloc, &line, indent, message, width - indent, ui_render.dim_style);
        return line;
    }
    const index = windowStart(projection, row_budget) + (list_index - heading);
    if (index >= projection.rows.len) return .empty;
    return composeAgentRow(alloc, projection, index, width);
}

const hint_variants = [_][]const u8{
    "↑↓ preview     tab category     enter switch     esc back",
    "↑↓ preview  tab category  enter switch  esc back",
    "tab category  enter switch  esc back",
    "tab category  enter switch  esc",
    "enter switch  esc back",
};

const closable_hint_variants = [_][]const u8{
    "↑↓ preview     tab category     enter switch     delete close     esc back",
    "↑↓ preview  tab category  enter switch  delete close  esc back",
    "↑↓ preview  enter switch  delete close  esc back",
    "tab category  enter  delete close  esc",
    "tab category  enter switch  esc",
    "enter switch  esc back",
};

const search_hint_variants = [_][]const u8{
    "↑↓ preview     tab category     enter switch     esc clear",
    "↑↓ preview  tab category  enter switch  esc clear",
    "tab category  enter switch  esc clear",
    "↑↓ preview  enter  esc clear",
    "enter switch  esc clear",
};

const armed_hint_variants = [_][]const u8{
    "press delete again to close this subagent",
};

const armed_instance_hint_variants = [_][]const u8{
    "press delete again to close this session",
};

const monitor_hint_variants = [_][]const u8{
    "↑↓ preview     tab category     enter controls     delete stop     esc back",
    "↑↓ preview  tab category  enter controls  delete stop  esc back",
    "tab category  enter controls  delete stop  esc back",
    "enter controls  delete stop  esc back",
    "enter controls  esc back",
    "enter controls",
};

const monitor_search_hint_variants = [_][]const u8{
    "↑↓ preview     tab category     enter controls     esc clear",
    "tab category  enter controls  esc clear",
    "enter controls  esc clear",
    "enter controls",
};

pub fn hintVariants(projection: AgentsMenuProjection) []const []const u8 {
    if (projection.rows.len == 0) return if (projection.search.len > 0) &.{ "tab category     esc clear", "esc clear" } else &.{ "tab category     esc back", "esc back" };
    const kind = projection.rows[projection.selected].kind;
    if (projection.close_armed) return switch (kind) {
        .agent => if (projection.selected_instance) &armed_instance_hint_variants else &armed_hint_variants,
        .shell => &.{"press delete again to stop this shell"},
        .monitor => if (monitor_supported) &.{"press delete again to stop this monitor"} else &.{"esc back"},
    };
    if (monitor_supported and kind == .monitor) {
        if (projection.search.len > 0) return &monitor_search_hint_variants;
        return &monitor_hint_variants;
    }
    if (kind != .agent) {
        if (projection.search.len > 0) return &.{ "↑↓ preview     tab category     esc clear", "tab category  esc clear", "esc clear" };
        if (!projection.selected_closable) return &.{ "↑↓ preview     tab category     esc back", "tab category  esc back", "esc back" };
        return &.{ "↑↓ preview     tab category     delete stop     esc back", "↑↓ preview  tab category  delete stop  esc back", "↑↓ preview  delete stop  esc back", "delete stop  esc back", "esc back" };
    }
    if (projection.search.len > 0) return &search_hint_variants;
    if (projection.selected_closable) return &closable_hint_variants;
    return &hint_variants;
}

test "agents menu hints run strictly widest to narrowest, so every variant can show" {
    // The footer shows the first variant that fits, so a variant no narrower
    // than the one before it never shows.
    for ([_][]const []const u8{ &hint_variants, &closable_hint_variants, &search_hint_variants, &monitor_hint_variants, &monitor_search_hint_variants }) |variants| {
        for (variants[1..], 0..) |variant, index| {
            try std.testing.expect(display_width.visibleWidth(variant) < display_width.visibleWidth(variants[index]));
        }
    }
    // At 32 columns the plain list still says what Enter does.
    const at_32 = for (hint_variants) |variant| {
        if (display_width.visibleWidth(variant) <= 32) break variant;
    } else hint_variants[hint_variants.len - 1];
    try std.testing.expect(std.mem.find(u8, at_32, "enter switch") != null);
}

/// The visible text of row `row_index`, and whether it is drawn selected.
/// Caller owns the text.
fn testRow(projection: AgentsMenuProjection, row_index: u16, width: u16, row_budget: u16) !struct { text: []u8, selected: bool } {
    const alloc = std.testing.allocator;
    var row = try composeAgentsMenuRow(alloc, projection, row_index, width, row_budget);
    defer row.deinit(alloc);
    const selected = std.mem.find(u8, row.items, ui_render.selected_completion_style) != null;
    // The row as a terminal shows it.
    var grid = try vt_emulator.Grid.init(alloc, width, 1);
    defer grid.deinit();
    try grid.feed(row.items);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    try grid.rowTextTrimmed(1, &text);
    return .{ .text = try text.toOwnedSlice(alloc), .selected = selected };
}

fn expectRows(projection: AgentsMenuProjection, width: u16, row_budget: u16, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, menuRowCount(projection, row_budget));
    for (expected, 0..) |text, row_index| {
        const row = try testRow(projection, @intCast(row_index), width, row_budget);
        defer std.testing.allocator.free(row.text);
        try std.testing.expectEqualStrings(text, row.text);
    }
}

const test_team = [_]AgentsMenuRow{
    .{ .name = "main", .title = "Fix the login bug", .state = "working", .duration = "12s" },
    .{ .name = "tester", .subagent = true, .title = "Run the auth tests", .state = "needs approval", .duration = "32s" },
    .{ .name = "docs", .subagent = true, .title = "", .state = "idle" },
};

test "Activity aligns name, type, job, state and duration" {
    const projection: AgentsMenuProjection = .{ .tab = .all, .rows = &test_team, .selected = 1 };
    try expectRows(projection, 80, max_inline_rows, &.{
        "  Activities 3  [All]  Agents  Shells",
        "",
        "  main      agent  Fix the login bug   working         12s",
        "  ├ tester  agent  Run the auth tests  needs approval  32s",
        "  └ docs    agent  new session         idle",
    });
    for ([_]u16{ 2, 3, 4 }) |row_index| {
        const row = try testRow(projection, row_index, 80, max_inline_rows);
        defer std.testing.allocator.free(row.text);
        try std.testing.expectEqual(row_index == 3, row.selected);
    }
}

test "a working subagent's row keeps its title, and shows its turn's time with its state" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "working", .duration = "12s" },
        .{ .name = "worker", .subagent = true, .title = "Run the auth tests", .state = "working", .duration = "4m12s" },
    };
    try expectRows(.{ .tab = .all, .rows = &rows }, 80, max_inline_rows, &.{
        "  Activities 2  [All]  Agents  Shells",
        "",
        "  main      agent  Fix the login bug   working  12s",
        "  └ worker  agent  Run the auth tests  working  4m12s",
    });
}

test "a search counts what it matched, and keeps the list open when nothing does" {
    const matched: AgentsMenuProjection = .{ .tab = .all, .rows = test_team[1..2], .search = "TEST" };
    const heading = try testRow(matched, 0, 80, max_inline_rows);
    defer std.testing.allocator.free(heading.text);
    try std.testing.expectEqualStrings("  Activities 1  [All]  Agents  Shells", heading.text);
    try std.testing.expectEqual(@as(u16, 3), menuRowCount(matched, max_inline_rows));
    try std.testing.expectEqualStrings("↑↓ preview     tab category     enter switch     esc clear", hintVariants(matched)[0]);

    try expectRows(.{ .tab = .all, .search = "nobody" }, 80, max_inline_rows, &.{ "  Activities 0  [All]  Agents  Shells", "" });
    try std.testing.expect(!(AgentsMenuProjection{}).active());
}

test "agents menu empty search keeps the zero count row in a one-row budget" {
    const empty_search: AgentsMenuProjection = .{ .search = "nobody" };
    try std.testing.expectEqual(@as(u16, 0), menuRowCount(empty_search, 0));
    try expectRows(empty_search, 80, 1, &.{"  Activities 0  [All]  Agents  Shells"});
    try expectRows(empty_search, 80, 2, &.{ "  Activities 0  [All]  Agents  Shells", "" });
    try std.testing.expectEqual(@as(usize, 0), windowStart(empty_search, 1));
}

test "the agent list draws an unselected row dim, including its status, with its name plain" {
    const alloc = std.testing.allocator;
    const projection: AgentsMenuProjection = .{ .rows = &test_team, .selected = 0 };
    var waiting = try composeAgentsMenuRow(alloc, projection, 3, 80, max_inline_rows);
    defer waiting.deinit(alloc);
    const dim = ui_render.dim_style;
    const reset = ui_render.reset_style;
    const expected_waiting = try alloc.print(
        "  {[dim]s}├ {[reset]s}tester{[reset]s}  {[dim]s}agent{[reset]s}  {[dim]s}Run the auth tests{[reset]s}" ++
            "  {[dim]s}needs approval{[reset]s}  {[dim]s}32s{[reset]s}",
        .{ .dim = dim, .reset = reset },
    );
    defer alloc.free(expected_waiting);
    try std.testing.expectEqualStrings(expected_waiting, waiting.items);

    // The branch stays dim on the selected row.
    const chosen: AgentsMenuProjection = .{ .rows = &test_team, .selected = 2 };
    var last = try composeAgentsMenuRow(alloc, chosen, 4, 80, max_inline_rows);
    defer last.deinit(alloc);
    const expected_last = try alloc.print(
        "  {[dim]s}└ {[reset]s}{[bold]s}docs{[reset]s}    {[bold]s}agent{[reset]s}  {[bold]s}new session{[reset]s}" ++
            "         {[bold]s}idle{[reset]s}",
        .{ .dim = dim, .reset = reset, .bold = ui_render.selected_completion_style },
    );
    defer alloc.free(expected_last);
    try std.testing.expectEqualStrings(expected_last, last.items);
}

test "Activity dims type, job, status and duration equally on unselected rows" {
    const alloc = std.testing.allocator;
    const width: u16 = 80;
    const projection: AgentsMenuProjection = .{ .rows = &test_team };
    const rows = menuRowCount(projection, max_inline_rows);
    var grid = try vt_emulator.Grid.init(alloc, width, rows);
    defer grid.deinit();
    var row_index: u16 = 0;
    while (row_index < rows) : (row_index += 1) {
        var row = try composeAgentsMenuRow(alloc, projection, row_index, width, max_inline_rows);
        defer row.deinit(alloc);
        var cursor_buf: [32]u8 = undefined;
        try grid.feed(try std.mem.print(&cursor_buf, "\x1b[{d};1H", .{row_index + 1}));
        try grid.feed(row.items);
    }
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try grid.rowTextTrimmed(3, &text);
    try std.testing.expectEqualStrings("  main      agent  Fix the login bug   working         12s", text.items);
    text.clearRetainingCapacity();
    try grid.rowTextTrimmed(4, &text);
    try std.testing.expectEqualStrings("  ├ tester  agent  Run the auth tests  needs approval  32s", text.items);
    const kind = grid.cellAt(4, 13).?;
    const title = grid.cellAt(4, 20).?;
    const state = grid.cellAt(4, 40).?;
    const duration = grid.cellAt(4, 56).?;
    try std.testing.expectEqual(@as(u21, 'a'), kind.codepoint);
    try std.testing.expectEqual(@as(u21, 'R'), title.codepoint);
    try std.testing.expectEqual(@as(u21, 'n'), state.codepoint);
    try std.testing.expectEqual(@as(u21, '3'), duration.codepoint);
    try std.testing.expect(kind.style.eql(title.style));
    try std.testing.expect(duration.style.eql(title.style));
    try std.testing.expect(state.style.eql(title.style));
    try std.testing.expect(!grid.cellAt(3, 40).?.style.eql(state.style));
    try std.testing.expect(grid.cellAt(5, 40).?.style.eql(state.style));
}

test "the agent list puts each fx's subagents under it on a branch that ends at the last one" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "fx 1", .title = "Plan the parser work", .state = "idle" },
        .{ .name = "reviewer", .subagent = true, .title = "Review the parser", .state = "working" },
        .{ .name = "tester", .subagent = true, .title = "Run the auth tests", .state = "idle" },
        .{ .name = "fx 2", .title = "Trace the resize flake", .state = "has a question" },
        .{ .name = "scout", .subagent = true, .title = "Map the session store", .state = "working" },
        .{ .name = "fx 3", .title = "", .state = "idle" },
    };
    try expectRows(.{ .tab = .all, .rows = &rows }, 80, max_inline_rows, &.{
        "  Activities 6  [All]  Agents  Shells",
        "",
        "  fx 1        agent  Plan the parser work    idle",
        "  ├ reviewer  agent  Review the parser       working",
        "  └ tester    agent  Run the auth tests      idle",
        "  fx 2        agent  Trace the resize flake  has a question",
        "  └ scout     agent  Map the session store   working",
        "  fx 3        agent  new session             idle",
    });
}

test "a subagent's own subagents hang off its branch, which goes on past them to its next sibling" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "working" },
        .{ .name = "lead", .subagent = true, .title = "Plan the fix", .state = "idle" },
        .{ .name = "helper", .subagent = true, .nested = true, .title = "Check one fix", .state = "working" },
        .{ .name = "checker", .subagent = true, .nested = true, .title = "Run the tests", .state = "idle" },
        .{ .name = "tester", .subagent = true, .title = "Run the auth tests", .state = "idle" },
        .{ .name = "scout", .subagent = true, .nested = true, .title = "Map the store", .state = "idle" },
    };
    try expectRows(.{ .tab = .all, .rows = &rows }, 80, max_inline_rows, &.{
        "  Activities 6  [All]  Agents  Shells",
        "",
        "  main         agent  Fix the login bug   working",
        "  ├ lead       agent  Plan the fix        idle",
        "  │ ├ helper   agent  Check one fix       working",
        "  │ └ checker  agent  Run the tests       idle",
        "  └ tester     agent  Run the auth tests  idle",
        "    └ scout    agent  Map the store       idle",
    });
}

test "the duration follows short states closely" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "idle", .duration = "12s" },
        .{ .name = "scout", .subagent = true, .title = "List the open items", .state = "idle", .duration = "12s" },
    };
    try expectRows(.{ .tab = .all, .rows = &rows }, 80, max_inline_rows, &.{
        "  Activities 2  [All]  Agents  Shells",
        "",
        "  main     agent  Fix the login bug    idle  12s",
        "  └ scout  agent  List the open items  idle  12s",
    });
}

test "a failed or stopped subagent's state fits the state column, wide and narrow" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "working" },
        .{ .name = "builder", .subagent = true, .title = "Build the parser", .state = "failed", .duration = "12s" },
        .{ .name = "tester", .subagent = true, .title = "Run the auth tests", .state = "stopped", .duration = "32s" },
        .{ .name = "docs", .subagent = true, .title = "", .state = "idle" },
    };
    const projection: AgentsMenuProjection = .{ .tab = .all, .rows = &rows };
    // The column is as wide as the widest state shown, "stopped".
    try expectRows(projection, 80, max_inline_rows, &.{
        "  Activities 4  [All]  Agents  Shells",
        "",
        "  main       agent  Fix the login bug   working",
        "  ├ builder  agent  Build the parser    failed   12s",
        "  ├ tester   agent  Run the auth tests  stopped  32s",
        "  └ docs     agent  new session         idle",
    });
    // The duration disappears for every row, even those with a short state.
    try expectRows(projection, 42, max_inline_rows, &.{
        "  Activities 4  [All]  Agents  Shells",
        "",
        "  main       agent  Fix the log…  working",
        "  ├ builder  agent  Build the p…  failed",
        "  ├ tester   agent  Run the aut…  stopped",
        "  └ docs     agent  new session   idle",
    });
    try expectRows(projection, 41, max_inline_rows, &.{
        "  Activities 4  [All]  Agents  Shells",
        "",
        "  main       agent  Fix the lo…  working",
        "  ├ builder  agent  Build the …  failed",
        "  ├ tester   agent  Run the au…  stopped",
        "  └ docs     agent  new session  idle",
    });
}

test "a stopped row that shows what its subagent is for keeps the state column, wide and narrow" {
    // After a quit and a resume, a subagent whose turn the quit cut short has
    // no title yet, so its row shows its purpose and says `stopped`.
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "idle" },
        .{ .name = "scout", .subagent = true, .title = "", .purpose = "日本語日本語日本語日本語", .state = "stopped" },
        .{ .name = "docs", .subagent = true, .title = "", .purpose = "Write the docs.", .state = "idle" },
    };
    const projection: AgentsMenuProjection = .{ .tab = .all, .rows = &rows };
    for ([_]u16{ 80, 55 }) |width| {
        try expectRows(projection, width, max_inline_rows, &.{
            "  Activities 3  [All]  Agents  Shells",
            "",
            "  main     agent  Fix the login bug         idle",
            "  ├ scout  agent  日本語日本語日本語日本語  stopped",
            "  └ docs   agent  Write the docs.           idle",
        });
    }
    // Narrower, the title cell takes what is left: a cut keeps whole wide
    // characters, and the state column stays under one column on every row.
    try expectRows(projection, 47, max_inline_rows, &.{
        "  Activities 3  [All]  Agents  Shells",
        "",
        "  main     agent  Fix the login bug    idle",
        "  ├ scout  agent  日本語日本語日本語…  stopped",
        "  └ docs   agent  Write the docs.      idle",
    });
    try expectRows(projection, 41, max_inline_rows, &.{
        "  Activities 3  [All]  Agents  Shells",
        "",
        "  main     agent  Fix the logi…  idle",
        "  ├ scout  agent  日本語日本語…  stopped",
        "  └ docs   agent  Write the do…  idle",
    });
}

test "Activity clips jobs before dropping whole duration and state lanes" {
    const view: AgentsMenuProjection = .{ .rows = &test_team, .selected = 1 };
    for ([_]u16{ 49, 48, 44, 43 }, [_][]const u8{
        "  ├ tester  agent  Run the…  needs approval  32s",
        "  ├ tester  agent  Run the aut…  needs approval",
        "  ├ tester  agent  Run the…  needs approval",
        "  ├ tester  agent  Run the auth tests",
    }) |width, expected| try expectPreviewText(view, width, 1, 0, expected);
}

test "a row's title comes before what the subagent is for, which comes before new session, whether the subagent works or not" {
    try std.testing.expectEqualStrings("Review the parser", titleOf(.{ .name = "a", .title = "Review the parser", .purpose = "You review the parser.", .state = "working" }));
    try std.testing.expectEqualStrings("You review the parser.", titleOf(.{ .name = "a", .title = "", .purpose = "You review the parser.", .state = "working" }));
    try std.testing.expectEqualStrings("Review the parser", titleOf(.{ .name = "a", .title = "Review the parser", .purpose = "You review the parser.", .state = "idle" }));
    try std.testing.expectEqualStrings("You review the parser.", titleOf(.{ .name = "a", .title = "", .purpose = "You review the parser.", .state = "idle" }));
    try std.testing.expectEqualStrings(untitled, titleOf(.{ .name = "a", .title = "", .purpose = "", .state = "idle" }));
}

test "a subagent with no title shows what it is for in the title's place, and a row with a title or none keeps its text" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "", .state = "idle" },
        .{ .name = "auditor", .subagent = true, .title = "", .purpose = "You audit the parser.", .state = "working" },
        .{ .name = "writer", .subagent = true, .title = "Write the docs", .purpose = "You write the docs.", .state = "idle" },
        .{ .name = "scout", .subagent = true, .title = "", .purpose = "", .state = "idle" },
    };
    try expectRows(.{ .tab = .all, .rows = &rows }, 80, max_inline_rows, &.{
        "  Activities 4  [All]  Agents  Shells",
        "",
        "  main       agent  new session            idle",
        "  ├ auditor  agent  You audit the parser.  working",
        "  ├ writer   agent  Write the docs         idle",
        "  └ scout    agent  new session            idle",
    });
}

test "a purpose is drawn as a title is: control bytes, bidi overrides, and wide characters are escaped or counted, and a cut keeps whole characters" {
    // An escape sequence, a right-to-left override, CJK, and an emoji.
    const wide = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "idle" },
        .{ .name = "scout", .subagent = true, .title = "", .purpose = "Audit \x1b[2J\u{202e}日本語 \u{1F642} logic", .state = "working" },
        .{ .name = "docs", .subagent = true, .title = "", .purpose = "Write", .state = "idle" },
    };
    // The state column starts under the same column on every row, so the wide
    // characters count as the columns they take.
    try expectRows(.{ .tab = .all, .rows = &wide }, 80, max_inline_rows, &.{
        "  Activities 3  [All]  Agents  Shells",
        "",
        "  main     agent  Fix the login bug                     idle",
        "  ├ scout  agent  Audit \\x1b[2J\\u{202e}日本語 \u{1F642} logic  working",
        "  └ docs   agent  Write                                 idle",
    });
    for ([_]u16{ 2, 3, 4 }) |row_index| {
        const row = try testRow(.{ .tab = .all, .rows = &wide }, row_index, 80, max_inline_rows);
        defer std.testing.allocator.free(row.text);
        try std.testing.expect(text_utils.isTerminalSafe(row.text));
    }

    // Too narrow for all of it: the cut lands between whole wide characters.
    const long = [_]AgentsMenuRow{.{ .name = "scout", .subagent = true, .title = "", .purpose = "日本語日本語日本語日本語", .state = "idle" }};
    try expectRows(.{ .tab = .all, .rows = &long }, 37, 1, &.{
        "  └ scout  agent  日本語日本…   idle",
    });
}

test "the agent list's columns count emoji sequences and flattened whitespace as a row draws them" {
    // A heart with its emoji variation selector takes two columns, and a run
    // of tabs and line breaks draws as one space.
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Ship it \u{2764}\u{fe0f}", .state = "idle" },
        .{ .name = "docs", .subagent = true, .title = "Fix\t\tthe\nbug", .state = "working" },
    };
    try expectRows(.{ .tab = .all, .rows = &rows }, 80, max_inline_rows, &.{
        "  Activities 2  [All]  Agents  Shells",
        "",
        "  main    agent  Ship it \u{2764}\u{fe0f}   idle",
        "  └ docs  agent  Fix the bug  working",
    });
}

test "an agent's row shows its name's and title's control bytes as escapes" {
    const rows = [_]AgentsMenuRow{.{
        .name = "re\x1b[2Jview",
        .subagent = true,
        .title = "task \x1b]2;pwned\x07 \xc2\x9b2J",
        .state = "idle",
    }};
    const row = try testRow(.{ .rows = &rows }, 0, 120, 1);
    defer std.testing.allocator.free(row.text);
    try std.testing.expectEqualStrings("  └ re\\x1b[2Jview  agent  task \\x1b]2;pwned\\x07 \\u{009b}2J  idle", row.text);
    try std.testing.expect(text_utils.isTerminalSafe(row.text));
}

test "the agent list scrolls to keep the selected agent in view, and a branch that goes on below the last row stays open" {
    const names = "abcdef";
    var rows: [names.len]AgentsMenuRow = undefined;
    rows[0] = .{ .name = "main", .title = "t", .state = "idle" };
    for (rows[1..], 1..) |*row, at| row.* = .{ .name = names[at..][0..1], .subagent = true, .title = "t", .state = "idle" };
    var projection: AgentsMenuProjection = .{ .tab = .all, .rows = &rows, .selected = 0 };
    // Two rows hold no heading: both go to agents.
    try expectRows(projection, 80, 2, &.{
        "  main  agent  t  idle",
        "  ├ b   agent  t  idle",
    });
    projection.selected = 3;
    projection.window_start = windowStart(projection, 2);
    try expectRows(projection, 80, 2, &.{
        "  ├ c   agent  t  idle",
        "  ├ d   agent  t  idle",
    });
    const bottom = try testRow(projection, 1, 80, 2);
    defer std.testing.allocator.free(bottom.text);
    try std.testing.expect(bottom.selected);

    // Five rows hold the heading and three agents.
    projection.selected = 5;
    projection.window_start = windowStart(projection, 5);
    try expectRows(projection, 80, 5, &.{
        "  Activities 6  [All]  Agents  Shells",
        "",
        "  ├ d   agent  t  idle",
        "  ├ e   agent  t  idle",
        "  └ f   agent  t  idle",
    });
}

/// fx_dark with three agent colors set, for tests that color agent names.
fn agentColorTheme() shared_theme.Theme {
    var theme = shared_theme.fx_dark;
    theme.agent_1_style = "\x1b[38;2;255;0;0m";
    theme.agent_2_style = "\x1b[1;38;2;0;255;0m";
    theme.agent_3_style = "\x1b[38;2;0;0;255;48;2;9;9;9m";
    return theme;
}

test "an unselected agent's name takes its theme color, and the selected row keeps the selection style" {
    const alloc = std.testing.allocator;
    const projection: AgentsMenuProjection = .{ .rows = &test_team, .selected = 2 };
    // Each row as a builtin theme draws it.
    var builtin: [3][]u8 = undefined;
    for (&builtin, 2..) |*bytes, row_index| {
        var row = try composeAgentsMenuRow(alloc, projection, @intCast(row_index), 80, max_inline_rows);
        bytes.* = try row.toOwnedSlice(alloc);
    }
    defer for (builtin) |bytes| alloc.free(bytes);

    const theme = agentColorTheme();
    shared_theme.activate(theme);
    defer shared_theme.activate(shared_theme.fx_dark);

    // An unselected subagent's name is in its color, and the reset that ends
    // the cell gives the title its own style back.
    var waiting = try composeAgentsMenuRow(alloc, projection, 3, 80, max_inline_rows);
    defer waiting.deinit(alloc);
    const tester = shared_theme.agentStyle(theme, "tester");
    try std.testing.expect(tester.len > 0);
    const dim = ui_render.dim_style;
    const reset = ui_render.reset_style;
    const expected_waiting = try alloc.print(
        "  {[dim]s}├ {[reset]s}{[agent]s}tester{[reset]s}  {[dim]s}agent{[reset]s}  {[dim]s}Run the auth tests{[reset]s}" ++
            "  {[dim]s}needs approval{[reset]s}  {[dim]s}32s{[reset]s}",
        .{ .dim = dim, .reset = reset, .agent = tester },
    );
    defer alloc.free(expected_waiting);
    try std.testing.expectEqualStrings(expected_waiting, waiting.items);

    // An unselected fx's name takes its color too.
    var main_row = try composeAgentsMenuRow(alloc, projection, 2, 80, max_inline_rows);
    defer main_row.deinit(alloc);
    const main_name = try std.mem.concat(alloc, u8, &.{ "  ", shared_theme.agentStyle(theme, "main"), "main", reset });
    defer alloc.free(main_name);
    try std.testing.expect(std.mem.startsWith(u8, main_row.items, main_name));

    // The selected row is the selection style throughout, as without agent
    // colors.
    var chosen = try composeAgentsMenuRow(alloc, projection, 4, 80, max_inline_rows);
    defer chosen.deinit(alloc);
    try std.testing.expectEqualStrings(builtin[2], chosen.items);
    try std.testing.expect(std.mem.find(u8, chosen.items, shared_theme.agentStyle(theme, "docs")) == null);

    // Colored rows take the same columns as plain ones.
    for (builtin[0..2], [_][]const u8{ main_row.items, waiting.items }) |plain_bytes, colored| {
        try std.testing.expectEqual(display_width.visibleWidthIgnoringAnsi(plain_bytes), display_width.visibleWidthIgnoringAnsi(colored));
    }
}

test "agent colors keep the agent list's columns at every width" {
    shared_theme.activate(agentColorTheme());
    defer shared_theme.activate(shared_theme.fx_dark);
    const projection: AgentsMenuProjection = .{ .tab = .all, .rows = &test_team, .selected = 1 };
    try expectRows(projection, 80, max_inline_rows, &.{
        "  Activities 3  [All]  Agents  Shells",
        "",
        "  main      agent  Fix the login bug   working         12s",
        "  ├ tester  agent  Run the auth tests  needs approval  32s",
        "  └ docs    agent  new session         idle",
    });
    try expectRows(projection, 47, max_inline_rows, &.{
        "  Activities 3  [All]  Agents  Shells",
        "",
        "  main      agent  Fix the lo…  working",
        "  ├ tester  agent  Run the au…  needs approval",
        "  └ docs    agent  new session  idle",
    });
    // A row too narrow even for its name and state is cut at the edge, and
    // its color ends there.
    var row = try composeAgentsMenuRow(std.testing.allocator, projection, 2, 6, max_inline_rows);
    defer row.deinit(std.testing.allocator);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 6);
    try std.testing.expect(std.mem.endsWith(u8, row.items, ui_render.reset_style));
}

test "a builtin theme leaves agent names plain in the agent list" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings("", shared_theme.agentStyle(shared_theme.current(), "tester"));
    const projection: AgentsMenuProjection = .{ .rows = &test_team, .selected = 0 };
    var row = try composeAgentsMenuRow(alloc, projection, 3, 80, max_inline_rows);
    defer row.deinit(alloc);
    const plain_name = try std.mem.concat(alloc, u8, &.{ ui_render.reset_style, "tester", ui_render.reset_style });
    defer alloc.free(plain_name);
    try std.testing.expect(std.mem.find(u8, row.items, plain_name) != null);
}

test "Activity search hides orphan branches" {
    const row = try testRow(.{ .rows = test_team[1..2], .search = "tester" }, 0, 80, 1);
    defer std.testing.allocator.free(row.text);
    try std.testing.expect(std.mem.find(u8, row.text, "└") == null);
}

test "Activity heading styles tabs as /help does: active bold in brackets, others dim" {
    const alloc = std.testing.allocator;
    var line = try composeHeadingRow(alloc, .{ .rows = test_team[0..1], .tab = .shells, .monitors_enabled = true }, 80);
    defer line.deinit(alloc);
    const bold = ui_render.selected_completion_style;
    const dim = ui_render.dim_style;
    const reset = ui_render.reset_style;
    const expected = try std.mem.concat(alloc, u8, &.{
        "  ", bold, "Activities 1", reset,
        "  ", dim,  "All",          reset,
        "  ", dim,  "Agents",       reset,
        "  ", bold, "[Shells]",     reset,
        "  ", dim,  "Monitors",     reset,
    });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, line.items);

    // Narrow: trailing tabs fold behind a dim ellipsis, keeping the active one.
    var narrow = try composeHeadingRow(alloc, .{ .rows = test_team[0..1], .tab = .monitors, .monitors_enabled = true }, 40);
    defer narrow.deinit(alloc);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(narrow.items) <= 40);
    const ellipsis = try std.mem.concat(alloc, u8, &.{ dim, "…", reset });
    defer alloc.free(ellipsis);
    try std.testing.expect(std.mem.find(u8, narrow.items, ellipsis) != null);
    const active = try std.mem.concat(alloc, u8, &.{ bold, "[Monitors]", reset });
    defer alloc.free(active);
    try std.testing.expect(std.mem.endsWith(u8, narrow.items, active));
}

test "Activity tabs count their own rows and flatten only shells and monitors" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "worker", .subagent = true, .title = "task", .state = "idle" },
        .{ .kind = .shell, .name = "shell-1", .subagent = true, .nested = true, .title = "top", .state = "running", .duration = "4m0s" },
        .{ .kind = .monitor, .name = "monitor-1", .subagent = true, .title = "check", .state = "running", .duration = "30s" },
    };
    try expectRows(.{ .tab = .all, .rows = &rows, .monitors_enabled = true }, 80, 10, &.{ "  Activities 3  [All]  Agents  Shells  Monitors", "", "  ├ worker     agent    task   idle", "  │ └ shell-1  shell    top    running  4m0s", "  └ monitor-1  monitor  check  running  30s" });
    for ([_]render_input.ActivityTab{ .agents, .shells, .monitors }, [_][]const u8{ "All  [Agents]  Shells  Monitors", "All  Agents  [Shells]  Monitors", "All  Agents  Shells  [Monitors]" }, [_][]const u8{ "  └ worker  agent  task  idle", "  shell-1  shell  top  running  4m0s", "  monitor-1  monitor  check  running  30s" }, [_][]const u8{ "subagent", "shell", "monitor" }, 0..) |tab, tabs, text, kind, i| {
        var view: AgentsMenuProjection = .{ .rows = rows[i..][0..1], .tab = tab, .monitors_enabled = true, .selected_closable = true };
        const heading = try testRow(view, 0, 80, 10);
        defer std.testing.allocator.free(heading.text);
        try std.testing.expectEqualStrings("  Activities 1  ", heading.text[0.."  Activities 1  ".len]);
        try std.testing.expectEqualStrings(tabs, heading.text["  Activities 1  ".len..]);
        try expectRows(view, 80, 1, &.{text});
        try std.testing.expect(std.mem.find(u8, hintVariants(view)[0], if (i == 0) "enter switch" else "delete stop") != null);
        view.close_armed = true;
        try std.testing.expect(std.mem.endsWith(u8, hintVariants(view)[0], kind));
        for (1..42) |width| {
            var line = try composeAgentsMenuRow(std.testing.allocator, view, 0, @intCast(width), 1);
            defer line.deinit(std.testing.allocator);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line.items) <= width);
        }
    }
}

test "Activity monitor Enter opens controls while search hides stop" {
    var view: AgentsMenuProjection = .{ .rows = &preview_test_rows, .selected = 2, .selected_closable = true };
    try std.testing.expectEqualStrings("↑↓ preview     tab category     enter controls     delete stop     esc back", hintVariants(view)[0]);
    view.search = "log";
    try std.testing.expectEqualStrings("↑↓ preview     tab category     enter controls     esc clear", hintVariants(view)[0]);
}

test "Activity tty hints omit stop and Enter" {
    const view: AgentsMenuProjection = .{ .rows = &.{.{ .kind = .shell, .title = "top", .name = "tty", .state = "running" }} };
    for (hintVariants(view)) |hint| {
        try std.testing.expect(std.mem.find(u8, hint, "delete") == null);
        try std.testing.expect(std.mem.find(u8, hint, "enter") == null);
    }
}

test "Activity empty tabs explain what is missing except during search" {
    for ([_]render_input.ActivityTab{ .shells, .monitors }, [_][]const u8{ "No shells are running.", "No monitors are running." }) |tab, message| {
        var view: AgentsMenuProjection = .{ .tab = tab, .monitors_enabled = true };
        try std.testing.expectEqual(3, menuRowCount(view, max_inline_rows));
        const row = try testRow(view, 2, 80, max_inline_rows);
        defer std.testing.allocator.free(row.text);
        try std.testing.expectEqualStrings(message, std.mem.trimStart(u8, row.text, " "));
        for ([_]u16{ 1, 10, 40 }) |width| {
            var line = try composeAgentsMenuRow(std.testing.allocator, view, 2, width, max_inline_rows);
            defer line.deinit(std.testing.allocator);
            try std.testing.expect(std.mem.find(u8, line.items, ui_render.dim_style) != null);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line.items) <= width);
        }
        view.search = "no match";
        try std.testing.expectEqual(2, menuRowCount(view, max_inline_rows));
    }
}

test "Activity close confirmation colors every selected cell and its hint until disarmed" {
    const alloc = std.testing.allocator;
    const input = @import("input_presentation.zig");
    const rows = [_]AgentsMenuRow{
        .{ .name = "fx 2", .title = "task", .state = "idle", .duration = "1s" },
        .{ .name = "worker", .title = "task", .state = "idle", .duration = "1s", .subagent = true },
        .{ .name = "shell-1", .title = "top", .state = "running 1s", .kind = .shell },
        .{ .name = "mon-1", .title = "run", .state = "running", .duration = "1m", .kind = .monitor },
    };
    const style = try std.mem.concat(alloc, u8, &.{ ui_render.red_style, ui_render.bold_style });
    defer alloc.free(style);
    for (rows, 0..) |row, index| {
        for ([_]u16{ 16, 100 }) |width| {
            var view: AgentsMenuProjection = .{ .rows = &rows, .selected = index, .selected_closable = true, .selected_instance = index == 0 };
            for ([_]bool{ true, false }) |armed| {
                view.close_armed = armed;
                var line = try composeAgentRow(alloc, view, index, width);
                defer line.deinit(alloc);
                var hint = try input.composeActivityHintRow(alloc, width, false, view);
                defer hint.deinit(alloc);
                try std.testing.expectEqual(armed, std.mem.startsWith(u8, hint.items, ui_render.red_style));
                try std.testing.expectEqual(armed, std.mem.find(u8, line.items, ui_render.red_style) != null);
                if (armed) {
                    try std.testing.expect(std.mem.find(u8, line.items, style) != null);
                    if (width == 100) {
                        for ([_][]const u8{ row.name, row.title, row.state, @tagName(row.kind), row.duration }) |cell| {
                            if (cell.len == 0) continue;
                            const styled = try std.mem.concat(alloc, u8, &.{ style, cell });
                            defer alloc.free(styled);
                            try std.testing.expect(std.mem.find(u8, line.items, styled) != null);
                        }
                    }
                    var other = try composeAgentRow(alloc, view, (index + 1) % rows.len, width);
                    defer other.deinit(alloc);
                    try std.testing.expect(std.mem.find(u8, other.items, ui_render.red_style) == null);
                }
            }
        }
    }
}

const preview_test_rows = [_]AgentsMenuRow{
    .{ .name = "main", .title = "sample", .state = "idle" },
    .{ .kind = .shell, .name = "shell-1", .title = "job", .state = "running" },
    .{ .kind = .monitor, .name = "log-watch", .preview_name = "monitor-3", .title = "check", .state = "running" },
};

fn expectPreviewText(view: AgentsMenuProjection, width: u16, budget: u16, row: u16, expected: []const u8) !void {
    const shown = try testRow(view, row, width, budget);
    defer std.testing.allocator.free(shown.text);
    try std.testing.expectEqualStrings(expected, shown.text);
}

test "Activity preview rule uses the monitor ID or shell name and clips narrow IDs" {
    const alloc = std.testing.allocator;
    var storage = std.heap.ArenaAllocator.init(alloc);
    defer storage.deinit();
    const work: ActivityWork = .{ .status = "running 1s", .facts = &.{}, .command = "top" };
    for ([_]usize{ 1, 2 }) |selected| {
        const view: AgentsMenuProjection = .{ .rows = &preview_test_rows, .selected = selected, .preview = try preparePreview(storage.allocator(), work, 60) };
        var row = try composeAgentRow(alloc, view, selected, 60);
        defer row.deinit(alloc);
        const name = preview_test_rows[selected].name;
        const identity = try std.mem.concat(alloc, u8, &.{ ui_render.selected_completion_style, name, ui_render.reset_style });
        defer alloc.free(identity);
        try std.testing.expect(std.mem.startsWith(u8, row.items[indentWidth(60)..], identity));
        const id: []const u8 = if (selected == 1) "shell-1" else "monitor-3";
        const prefix = try std.mem.concat(alloc, u8, &.{ ui_render.statusline_style, "─ ", ui_render.reset_style, ui_render.selected_completion_style, id, ui_render.reset_style, ui_render.statusline_style, " ─" });
        defer alloc.free(prefix);
        var rule = try composeTopRule(alloc, view, 60, max_picker_rows);
        defer rule.deinit(alloc);
        try std.testing.expect(std.mem.startsWith(u8, rule.items, prefix));
        try std.testing.expect(std.mem.find(u8, rule.items, "preview") == null);
        for (0..25) |w| {
            var narrow = try composeTopRule(alloc, view, @intCast(w), max_picker_rows);
            defer narrow.deinit(alloc);
            try std.testing.expectEqual(w, display_width.visibleWidthIgnoringAnsi(narrow.items));
            if (w == 6) try std.testing.expect(std.mem.find(u8, narrow.items, if (selected == 1) "she…" else "mon…") != null);
            if (w > 0) {
                const name_at = std.mem.find(u8, narrow.items, ui_render.selected_completion_style) orelse return error.MissingName;
                const fact = try testRow(view, 0, @intCast(w), max_picker_rows);
                defer alloc.free(fact.text);
                const key_col = fact.text.len - std.mem.trimStart(u8, fact.text, " ").len;
                try std.testing.expectEqual(key_col, display_width.visibleWidthIgnoringAnsi(narrow.items[0..name_at]));
            }
        }
    }
}

test "Activity preview leaves space for the list, drops old output first and shortens the command" {
    const alloc = std.testing.allocator;
    var storage = std.heap.ArenaAllocator.init(alloc);
    defer storage.deinit();
    const work: ActivityWork = .{
        .status = "running 12m4s",
        .facts = &.{ .{ .label = "folder", .value = "/web" }, .{ .label = "quiet", .value = "1s" } },
        .command = "first\nsecond\nthird\nfourth",
        .output = "old\nok 361\nok 362\nok 363\nok 364\n",
    };
    var view: AgentsMenuProjection = .{ .rows = &preview_test_rows, .selected = 1, .selected_closable = true, .preview = try preparePreview(storage.allocator(), work, 60) };
    const full = menuRowCount(view, max_picker_rows);
    try std.testing.expectEqual(17, full);
    var rule = try composeTopRule(alloc, view, 60, full);
    defer rule.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, rule.items, "shell-1") != null);
    try std.testing.expectEqual(60, display_width.visibleWidthIgnoringAnsi(rule.items));
    for ([_][]const u8{ "  status: running 12m4s", "  folder: /web", "  quiet: 1s", "  command: first", "           second", "           third…", "  output:", "  ok 361", "  ok 362", "  ok 363", "  ok 364" }, 0..) |text, i| {
        try expectPreviewText(view, 60, full, @intCast(i), text);
    }
    const styled = try std.mem.concat(alloc, u8, &.{ ui_render.system_notice_label_style, "  status:", ui_render.reset_style, " ", ui_render.dim_style, work.status, ui_render.reset_style });
    defer alloc.free(styled);
    var header = try composeAgentsMenuRow(alloc, view, 0, 60, full);
    defer header.deinit(alloc);
    try std.testing.expectEqualStrings(styled, header.items);
    for ([_]u16{ 3, 4, 7, 10 }) |index| {
        var line = try composeAgentsMenuRow(alloc, view, index, 60, full);
        defer line.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, line.items, ui_render.dim_style) != null);
        try std.testing.expectEqual(index == 3, std.mem.find(u8, line.items, ui_render.system_notice_label_style) != null);
    }
    try expectPreviewText(view, 60, 7, 0, "  status: running 12m4s");
    try expectPreviewText(view, 60, 14, 7, "  ok 364");
    try expectPreviewText(view, 60, 13, 6, "  output:");
    try expectPreviewText(view, 60, 11, 3, "  command: first…");
    try expectPreviewText(view, 60, 10, 3, "  command: first…");
    try expectPreviewText(view, 60, 9, 2, "  command: first…");
    for (1..25) |height| {
        const budget: u16 = @intCast(height);
        const actual = menuRowCount(view, budget);
        const layout = PreviewLayout.fit(view, actual);
        try std.testing.expect(actual <= budget);
        const without_card = menuRowCount(.{ .rows = &preview_test_rows }, budget);
        try std.testing.expectEqual(without_card, actual - layout.rows);
        try std.testing.expectEqual(PreviewLayout.fit(view, budget).rows, layout.rows);
    }
    try std.testing.expectEqualStrings("↑↓ preview     tab category     delete stop     esc back", hintVariants(view)[0]);
    view.close_armed = true;
    try std.testing.expectEqualStrings("press delete again to stop this shell", hintVariants(view)[0]);
    view.selected = 0;
    try std.testing.expectEqual(0, PreviewLayout.fit(view, full).rows);
}

test "Activity preview wraps dim commands under their values and keeps silent output last" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const work: ActivityWork = .{ .status = "running 3m29s", .facts = &.{.{ .label = "folder", .value = "file\x1b[2J" }}, .command = "gh api repos/example/project --paginate", .output = "" };
    var view: AgentsMenuProjection = .{ .rows = &preview_test_rows, .selected = 1, .preview = try preparePreview(storage.allocator(), work, 23) };
    try expectPreviewText(view, 23, max_picker_rows, 1, "  folder: file\\x1b[2J");
    try expectPreviewText(view, 23, max_picker_rows, 2, "  command: gh api");
    try expectPreviewText(view, 23, max_picker_rows, 3, "           repos/exampl");
    try expectPreviewText(view, 23, max_picker_rows, 4, "           e/project…");
    try expectPreviewText(view, 23, max_picker_rows, 5, "  output: no output yet");
    view.preview = try preparePreview(storage.allocator(), work, 88);
    try expectPreviewText(view, 88, max_picker_rows, 2, "  command: gh api repos/example/project --paginate");
    try expectPreviewText(view, 88, max_picker_rows, 3, "  output: no output yet");
}

test "Activity monitor preview has a prompt, no output, and terminal-safe values at narrow widths" {
    const alloc = std.testing.allocator;
    var storage = std.heap.ArenaAllocator.init(alloc);
    defer storage.deinit();
    const work: ActivityWork = .{ .monitor_kind = "reminder", .status = "next in 1s", .facts = &.{.{ .label = "events", .value = "0/100" }}, .command_label = "prompt", .command = "界界e\u{301}界\n\x1b[2J" };
    var view: AgentsMenuProjection = .{ .rows = &preview_test_rows, .selected = 2, .selected_closable = true };
    for (1..90) |w| {
        const width: u16 = @intCast(w);
        view.preview = try preparePreview(storage.allocator(), work, width);
        const layout = PreviewLayout.fit(view, max_picker_rows);
        try std.testing.expectEqual(0, layout.output_lines);
        for (0..layout.rows) |i| {
            var line = try composeAgentsMenuRow(alloc, view, @intCast(i), width, max_picker_rows);
            defer line.deinit(alloc);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line.items) <= width);
        }
    }
    try expectPreviewText(view, 80, max_picker_rows, 0, "  kind: reminder");
    try expectPreviewText(view, 80, max_picker_rows, 1, "  status: next in 1s");
    try expectPreviewText(view, 80, max_picker_rows, 2, "  events: 0/100");
    try expectPreviewText(view, 80, max_picker_rows, 3, "  prompt: 界界e\u{301}界");
    try expectPreviewText(view, 80, max_picker_rows, 4, "          \\x1b[2J");
    try expectPreviewText(view, 13, max_picker_rows, 2, "  events: 0/…");
    try expectPreviewText(view, 80, 7, 0, "  status: next in 1s");
    var fact = try composeAgentsMenuRow(alloc, view, 1, 80, max_picker_rows);
    defer fact.deinit(alloc);
    const expected = try std.mem.concat(alloc, u8, &.{ ui_render.system_notice_label_style, "  status:", ui_render.reset_style, " ", ui_render.dim_style, "next in 1s", ui_render.reset_style });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, fact.items);
    view.close_armed = true;
    try std.testing.expectEqualStrings("press delete again to stop this monitor", hintVariants(view)[0]);
}

test "Activity never clips long states or durations" {
    const view: AgentsMenuProjection = .{ .rows = &.{.{ .name = "builder", .title = "Build the parser", .state = "waiting for input", .duration = "1h12m30s" }} };
    for (1..81) |w| {
        const row = try testRow(view, 0, @intCast(w), 1);
        defer std.testing.allocator.free(row.text);
        const state = std.mem.find(u8, row.text, "waiting for input");
        const duration = std.mem.find(u8, row.text, "1h12m30s");
        try std.testing.expectEqual(w >= 46, state != null);
        try std.testing.expectEqual(w >= 56, duration != null);
        if (duration == null and state != null) try std.testing.expect(std.mem.endsWith(u8, row.text, "waiting for input"));
        if (state == null) try std.testing.expect(std.mem.find(u8, row.text, "  w") == null);
    }
}

test "Activity movement keeps the drawn window after a shrink without a preview" {
    const rows: [6]AgentsMenuRow = @splat(test_team[0]);
    var view: AgentsMenuProjection = .{ .rows = &rows, .selected = 4 };
    const budget = RowBudget.init(15, 0, 0);
    try std.testing.expectEqual(5, budget.forMenu(view));
    view.window_start = windowStart(view, budget.forMenu(view));
    try std.testing.expectEqual(2, view.window_start);
    view.selected -= 1;
    try std.testing.expectEqual(2, windowStart(view, budget.forMenu(view)));
    view.preview = .{ .work = .{ .status = "running 1s", .facts = &.{}, .command = "top" }, .command_lines = &.{"top"}, .output_lines = &.{} };
    try std.testing.expectEqual(9, budget.forMenu(view));
}

test "Activity Agents and All keep connectors except during search" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "root", .title = "plan", .state = "idle" },
        .{ .name = "lead", .title = "task", .state = "idle", .subagent = true },
        .{ .name = "helper", .title = "work", .state = "idle", .subagent = true, .nested = true },
    };
    for ([_]render_input.ActivityTab{ .agents, .all }) |tab| {
        try expectRows(.{ .rows = &rows, .tab = tab }, 40, 3, &.{ "  root        agent  plan  idle", "  └ lead      agent  task  idle", "    └ helper  agent  work  idle" });
        try expectRows(.{ .rows = rows[2..], .tab = tab, .search = "help" }, 40, 1, &.{"  helper  agent  work  idle"});
    }
}

test "Activity All aligns five lanes at 80 and 60 columns" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Investigate intermittent test failures", .state = "idle" },
        .{ .name = "builder", .subagent = true, .title = "Build the release binary", .state = "working", .duration = "45s" },
        .{ .name = "shell-2", .subagent = true, .kind = .shell, .title = "zig build test-fx", .state = "running", .duration = "4m49s" },
        .{ .name = "reminder", .subagent = true, .kind = .monitor, .title = "date", .state = "waiting", .duration = "every 30s" },
        .{ .name = "monitor-2", .subagent = true, .kind = .monitor, .title = "Review the overnight build results", .state = "waiting", .duration = "every 1d" },
        .{ .name = "log-watch", .subagent = true, .kind = .monitor, .title = "tail -f app.log", .state = "running", .duration = "4m49s" },
    };
    const view: AgentsMenuProjection = .{ .rows = &rows, .tab = .all, .monitors_enabled = true };
    try expectRows(view, 80, max_inline_rows, &.{
        "  Activities 6  [All]  Agents  Shells  Monitors",
        "",
        "  main         agent    Investigate intermittent test fail…  idle",
        "  ├ builder    agent    Build the release binary             working  45s",
        "  ├ shell-2    shell    zig build test-fx                    running  4m49s",
        "  ├ reminder   monitor  date                                 waiting  every 30s",
        "  ├ monitor-2  monitor  Review the overnight build results   waiting  every 1d",
        "  └ log-watch  monitor  tail -f app.log                      running  4m49s",
    });
    try expectRows(view, 60, max_inline_rows, &.{
        "  Activities 6  [All]  Agents  Shells  Monitors",
        "",
        "  main         agent    Investigate in…  idle",
        "  ├ builder    agent    Build the rele…  working  45s",
        "  ├ shell-2    shell    zig build test…  running  4m49s",
        "  ├ reminder   monitor  date             waiting  every 30s",
        "  ├ monitor-2  monitor  Review the ove…  waiting  every 1d",
        "  └ log-watch  monitor  tail -f app.log  running  4m49s",
    });
}

test "Activity names share a quarter of the row with their tree connectors" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Plan", .state = "idle" },
        .{ .name = "integration-test-coordinator-east", .subagent = true, .title = "Review tests", .state = "working", .duration = "45s" },
        .{ .name = "shell-abcdefghijklmnopqrstuv", .subagent = true, .kind = .shell, .title = "sleep 300", .state = "running", .duration = "3s" },
    };
    const view: AgentsMenuProjection = .{ .rows = &rows, .tab = .all };
    try expectRows(view, 120, 3, &.{
        "  main                            agent  Plan          idle",
        "  ├ integration-test-coordinato…  agent  Review tests  working  45s",
        "  └ shell-abcdefghijklmnopqrstuv  shell  sleep 300     running  3s",
    });
    try expectRows(view, 80, 3, &.{
        "  main                  agent  Plan          idle",
        "  ├ integration-test-…  agent  Review tests  working  45s",
        "  └ shell-abcdefghijk…  shell  sleep 300     running  3s",
    });
    try expectRows(view, 60, 3, &.{
        "  main             agent  Plan          idle",
        "  ├ integration-…  agent  Review tests  working  45s",
        "  └ shell-abcdef…  shell  sleep 300     running  3s",
    });
}

test "Activities uses natural widths on wide terminals without expanding past the name cap" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "integration-test-coordinator-east-and-west", .subagent = true, .title = "Review tests", .state = "needs approval", .duration = "1h12m34s" },
    };
    const view: AgentsMenuProjection = .{ .rows = &rows, .tab = .all };
    const columns = Columns.of(view, 120, indentWidth(120));
    try std.testing.expectEqual(30, columns.name);
    try std.testing.expectEqual("Review tests".len, columns.title);
    try std.testing.expectEqual("needs approval".len, columns.state);
    try std.testing.expectEqual("1h12m34s".len, columns.duration);
    try std.testing.expect(columns.durationStart(indentWidth(120)) + columns.duration < 120);
}
