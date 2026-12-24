//! The agent list ↓, Ctrl+X, and `/agents` open: a count, then one row per
//! open agent, in columns. Each fx comes first, named "main", or "fx 2"
//! while several are open, with its subagents under it on a branch, and a
//! subagent's own subagents under that one. A profile other than main
//! comes last:
//!
//!   Agents 4
//!
//!   main          Fix the login bug   working         opus 4-7 high
//!   ├ reviewer    Review the parser   needs approval  opus 4-7
//!   │ └ checker   Check one fix       working         opus 4-7
//!   └ tester      Run the auth tests  idle            gpt-5.4-mini  tester

const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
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

/// The count and the blank row under it.
const heading_rows: u16 = 2;
/// The most agents shown before the list scrolls.
const max_agent_rows: u16 = 10;
/// The most rows the list takes.
pub const max_inline_rows: u16 = heading_rows + max_agent_rows;
/// The heading shows once the list also has room for this many agents, or
/// for all of them.
const agents_beside_heading: usize = 3;

const untitled = "new session";

/// The columns a subagent's row gives its branch.
fn branchWidth(row: AgentsMenuRow) usize {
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
/// Contested column caps while competing for room with the title; visible
/// columns expand past these into leftover width in `Columns.of`.
const max_state_width: usize = 14;
const max_name_width: usize = 22;
const max_profile_width: usize = 16;
const max_model_width: usize = 24;
const model_label_bytes = 160;
/// The title keeps this much room, or its own width when that is less,
/// before the profile and then the model give up theirs.
const min_title_width: usize = 14;

fn indentWidth(width: u16) usize {
    return if (width > 4) 2 else 0;
}

fn headingRowCountForCount(row_count: usize, row_budget: u16) u16 {
    if (row_count == 0) return @min(row_budget, heading_rows);
    const beside = @min(row_count, agents_beside_heading);
    return if (row_budget >= heading_rows + beside) heading_rows else 0;
}

fn headingRowCount(projection: AgentsMenuProjection, row_budget: u16) u16 {
    return headingRowCountForCount(projection.rows.len, row_budget);
}

pub fn menuRowCount(projection: AgentsMenuProjection, row_budget: u16) u16 {
    if (!projection.active()) return 0;
    return @intCast(@min(row_budget, headingRowCount(projection, row_budget) + projection.rows.len));
}

/// The first row shown for a list of `row_count` rows: `current_start`, moved
/// only as far as it takes to show `selected`, so the list scrolls at its
/// edges without needing a full projection snapshot.
pub fn windowStartForCount(current_start: usize, row_count: usize, selected: usize, row_budget: u16) usize {
    return picker_presentation.updateEdgeScrollPickerWindowStart(
        current_start,
        row_count,
        selected,
        row_budget - headingRowCountForCount(row_count, row_budget),
    );
}

/// The first agent shown: `projection.window_start`, moved only as far as it
/// takes to show the selected one, so the list scrolls at its edges.
pub fn windowStart(projection: AgentsMenuProjection, row_budget: u16) usize {
    return windowStartForCount(projection.window_start, projection.rows.len, projection.selected, row_budget);
}

/// Its session's title, else what a subagent is for, else `untitled` for an
/// agent (empty for a monitor). The purpose is model-written text like the
/// title, and `appendCell` draws both through the same escaping and
/// display-width cut.
fn titleOf(row: AgentsMenuRow) []const u8 {
    if (row.title.len > 0) return row.title;
    if (row.purpose.len > 0) return row.purpose;
    return if (row.kind == .monitor) "" else untitled;
}

/// The fourth column: for an agent, its model and effort (such as
/// "opus 4-7 high"); for a monitor, its explicit `monitor_summary`. May use
/// `buf`.
fn detailColumnLabel(row: AgentsMenuRow, buf: *[model_label_bytes]u8) []const u8 {
    if (row.kind == .monitor) return row.monitor_summary;
    if (row.model.len == 0) return "";
    var compact_buf: [96]u8 = undefined;
    const model = ui_render.compactModelLabel(row.model, &compact_buf);
    const separator = if (row.effort.len > 0) " " else "";
    return fmt_rt.bufPrint(buf, "{s}{s}{s}", .{ model, separator, row.effort }) catch row.model;
}

/// The width of each column, the same for every row of the list. A width of
/// 0 leaves that column out.
const Columns = struct {
    /// A subagent's branch included.
    name: usize,
    title: usize,
    state: usize,
    profile: usize,
    model: usize,

    /// Every column as wide as its widest value in `projection`, in `width`
    /// columns after `indent`. When columns compete for room with the title,
    /// the non-title columns stay within `max_*_width`, and a narrow terminal
    /// leaves out the profile, then the model, so the name, title, and state
    /// always fit. Any room left after the title expands visible capped columns
    /// back toward their natural width in state, name, model, profile order.
    fn of(projection: AgentsMenuProjection, width: usize, indent: usize) Columns {
        var full_name: usize = 0;
        var full_title: usize = 0;
        var full_state: usize = 0;
        var full_profile: usize = 0;
        var full_model: usize = 0;
        for (projection.rows) |row| {
            const branch = branchWidth(row);
            full_name = @max(full_name, branch + row_text.terminalSafeSingleLineWidth(row.name));
            full_title = @max(full_title, row_text.terminalSafeSingleLineWidth(titleOf(row)));
            full_state = @max(full_state, row_text.terminalSafeSingleLineWidth(row.state));
            full_profile = @max(full_profile, row_text.terminalSafeSingleLineWidth(row.profile));
            var model_buf: [model_label_bytes]u8 = undefined;
            full_model = @max(full_model, row_text.terminalSafeSingleLineWidth(detailColumnLabel(row, &model_buf)));
        }
        var name: usize = @min(full_name, max_name_width);
        var state: usize = @min(full_state, max_state_width);
        var profile: usize = @min(full_profile, max_profile_width);
        var model: usize = @min(full_model, max_model_width);

        // One column stays free at the right edge, as in the session list.
        const fixed = indent + name + column_gap + column_gap + state;
        const room = (width -| 1) -| fixed;
        const title_floor = @min(full_title, min_title_width);
        if (room < title_floor + columnRoom(profile) + columnRoom(model)) profile = 0;
        if (room < title_floor + columnRoom(profile) + columnRoom(model)) model = 0;
        const extras = columnRoom(profile) + columnRoom(model);
        const title = @min(full_title, room -| extras);
        var slack = room -| (title + extras);
        grow(&state, full_state, &slack);
        grow(&name, full_name, &slack);
        grow(&model, full_model, &slack);
        grow(&profile, full_profile, &slack);
        return .{
            .name = name,
            .title = title,
            .state = state,
            .profile = profile,
            .model = model,
        };
    }

    fn grow(current: *usize, natural: usize, slack: *usize) void {
        if (current.* == 0 or slack.* == 0) return;
        const extra = @min(natural -| current.*, slack.*);
        current.* += extra;
        slack.* -= extra;
    }

    /// A column `width` wide and the gap before it.
    fn columnRoom(width: usize) usize {
        return if (width > 0) column_gap + width else 0;
    }

    fn titleStart(self: Columns, indent: usize) usize {
        return indent + self.name + column_gap;
    }

    fn stateStart(self: Columns, indent: usize) usize {
        return self.titleStart(indent) + columnRoom(self.title);
    }

    fn modelStart(self: Columns, indent: usize) usize {
        return self.stateStart(indent) + self.state + column_gap;
    }

    fn profileStart(self: Columns, indent: usize) usize {
        return self.modelStart(indent) + columnRoom(self.model);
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

fn composeHeadingRow(alloc: Allocator, projection: AgentsMenuProjection, width: u16) !std.ArrayList(u8) {
    var agent_count: usize = 0;
    var monitor_count: usize = 0;
    for (projection.rows) |row| {
        switch (row.kind) {
            .agent => agent_count += 1,
            .monitor => monitor_count += 1,
        }
    }
    var buf: [48]u8 = undefined;
    const text = if (!monitor_supported or monitor_count == 0)
        fmt_rt.bufPrint(&buf, "Agents {d}", .{projection.rows.len}) catch "Agents"
    else if (agent_count == 0)
        fmt_rt.bufPrint(&buf, "Monitors {d}", .{monitor_count}) catch "Monitors"
    else
        fmt_rt.bufPrint(&buf, "Agents {d} · Monitors {d}", .{ agent_count, monitor_count }) catch "Agents · Monitors";
    return row_text.composeTextRow(alloc, text, width, ui_render.selected_completion_style, indentWidth(width));
}

fn composeAgentRow(alloc: Allocator, projection: AgentsMenuProjection, index: usize, width: u16) !std.ArrayList(u8) {
    const rows = projection.rows;
    const row = rows[index];
    const selected = index == projection.selected;
    const indent = indentWidth(width);
    const columns: Columns = .of(projection, width, indent);
    // Selection is the whole row bold and bright, as in the session list.
    // An unselected row is dim, with its name in the agent's theme color (plain
    // for monitors or when the theme sets none), what it is doing in plain
    // text, and a state that waits for the user bright.
    const dim = if (selected) ui_render.selected_completion_style else ui_render.dim_style;
    const plain = if (selected) ui_render.selected_completion_style else "";
    const name_style = if (selected) plain else if (row.kind == .monitor) "" else shared_theme.agentStyle(shared_theme.current(), row.name);
    const state_style = if (selected) ui_render.selected_completion_style else switch (row.state_tone) {
        .needs_user => ui_render.hint_style,
        .active => "",
        .idle => ui_render.dim_style,
    };

    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(alloc);
    try line.appendNTimes(alloc, ' ', indent);
    var name_start = indent;
    var name_width = columns.name;
    if (row.subagent) {
        // The branch runs down a fx's subagents and ends at the last one, and
        // a subagent's own subagents hang off it on a branch of their own. It
        // is dim on every row, the selected one too, so it reads as one line.
        try line.appendSlice(alloc, ui_render.dim_style);
        if (row.nested) try line.appendSlice(alloc, if (lastOnBranch(rows, parentRow(rows, index))) "  " else "│ ");
        try line.appendSlice(alloc, if (lastOnBranch(rows, index)) "└ " else "├ ");
        try line.appendSlice(alloc, ui_render.reset_style);
        name_start += branchWidth(row);
        name_width -|= branchWidth(row);
    }
    // appendCell ends every cell with a full reset, so the name's color ends
    // there too and the title starts in its own style.
    try appendCell(alloc, &line, name_start, row.name, name_width, name_style);
    try appendCell(alloc, &line, columns.titleStart(indent), titleOf(row), columns.title, dim);
    try appendCell(alloc, &line, columns.stateStart(indent), row.state, columns.state, state_style);
    var model_buf: [model_label_bytes]u8 = undefined;
    try appendCell(alloc, &line, columns.modelStart(indent), detailColumnLabel(row, &model_buf), columns.model, dim);
    try appendCell(alloc, &line, columns.profileStart(indent), row.profile, columns.profile, dim);
    if (display_width.visibleWidthIgnoringAnsi(line.items) <= width) return line;

    // Too narrow for even the name and state: cut the row at the edge.
    var clipped: std.ArrayList(u8) = .empty;
    errdefer clipped.deinit(alloc);
    try row_text.appendClipped(alloc, &clipped, line.items, width);
    try clipped.appendSlice(alloc, ui_render.reset_style);
    line.deinit(alloc);
    return clipped;
}

pub fn composeAgentsMenuRow(
    alloc: Allocator,
    projection: AgentsMenuProjection,
    row_index: u16,
    width: u16,
    row_budget: u16,
) !std.ArrayList(u8) {
    if (width == 0 or row_index >= menuRowCount(projection, row_budget)) return .empty;
    const heading = headingRowCount(projection, row_budget);
    if (row_index < heading) {
        return if (row_index == 0) composeHeadingRow(alloc, projection, width) else .empty;
    }
    const index = windowStart(projection, row_budget) + (row_index - heading);
    if (index >= projection.rows.len) return .empty;
    return composeAgentRow(alloc, projection, index, width);
}

const hint_variants = [_][]const u8{
    "↑↓ preview     enter switch     esc back",
    "↑↓ preview  enter switch  esc back",
    "↑↓ preview  enter switch  esc",
    "enter switch  esc back",
};

const closable_hint_variants = [_][]const u8{
    "↑↓ preview     enter switch     delete close     esc back",
    "↑↓ preview  enter switch  delete close  esc back",
    "↑↓ preview  enter  delete close  esc",
    "enter switch  esc back",
};

const search_hint_variants = [_][]const u8{
    "↑↓ preview     enter switch     esc clear",
    "↑↓ preview  enter switch  esc clear",
    "↑↓ preview  enter  esc clear",
    "enter switch  esc clear",
};

const armed_hint_variants = [_][]const u8{
    "press delete again to close this subagent",
};

const armed_instance_hint_variants = [_][]const u8{
    "press delete again to close this instance",
};

const monitor_hint_variants = [_][]const u8{
    "↑↓ navigate     enter open     esc back",
    "↑↓ move  enter open  esc back",
    "↑↓ move  enter open  esc",
    "enter open  esc back",
};

const monitor_search_hint_variants = [_][]const u8{
    "↑↓ navigate     enter open     esc clear",
    "↑↓ move  enter open  esc clear",
    "↑↓ move  enter  esc clear",
    "enter open  esc clear",
};

/// Delete closes a subagent's or an instance's row after a second press
/// confirms it; while there is a search, it erases the search instead.
/// Monitor rows open their detail on Enter and never offer Delete close.
pub fn hintVariants(projection: AgentsMenuProjection) []const []const u8 {
    if (monitor_supported and projection.selected_monitor) {
        return if (projection.search.len > 0) &monitor_search_hint_variants else &monitor_hint_variants;
    }
    if (projection.close_armed) return if (projection.selected_instance) &armed_instance_hint_variants else &armed_hint_variants;
    if (projection.search.len > 0) return &search_hint_variants;
    if (projection.selected_closable) return &closable_hint_variants;
    return &hint_variants;
}

test "agents menu hints run strictly widest to narrowest, so every variant can show" {
    // The footer shows the first variant that fits, so a variant no narrower
    // than the one before it never shows.
    for ([_][]const []const u8{
        &hint_variants,
        &closable_hint_variants,
        &search_hint_variants,
        &monitor_hint_variants,
        &monitor_search_hint_variants,
    }) |variants| {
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
    .{ .name = "main", .title = "Fix the login bug", .state = "working", .state_tone = .active, .model = "anthropic/claude-opus-4-7", .effort = "high" },
    .{ .name = "tester", .subagent = true, .title = "Run the auth tests", .profile = "tester", .state = "needs approval", .state_tone = .needs_user, .model = "openai/gpt-5.4-mini" },
    .{ .name = "docs", .subagent = true, .title = "", .state = "idle" },
};

test "the agent list counts the agents, then shows each one's name, title, state, model, and a profile other than main in columns" {
    const projection: AgentsMenuProjection = .{ .rows = &test_team, .selected = 1 };
    try expectRows(projection, 80, max_inline_rows, &.{
        "  Agents 3",
        "",
        "  main      Fix the login bug   working         opus 4-7 high",
        "  ├ tester  Run the auth tests  needs approval  gpt-5.4-mini   tester",
        "  └ docs    new session         idle",
    });
    for ([_]u16{ 2, 3, 4 }) |row_index| {
        const row = try testRow(projection, row_index, 80, max_inline_rows);
        defer std.testing.allocator.free(row.text);
        try std.testing.expectEqual(row_index == 3, row.selected);
    }
}

test "a working subagent's row keeps its title, and shows its turn's time with its state" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "working", .state_tone = .active, .model = "anthropic/claude-opus-4-7", .effort = "high" },
        .{ .name = "worker", .subagent = true, .title = "Run the auth tests", .state = "working 4m12s", .state_tone = .active, .model = "openai/gpt-5.4-mini" },
    };
    try expectRows(.{ .rows = &rows }, 80, max_inline_rows, &.{
        "  Agents 2",
        "",
        "  main      Fix the login bug   working        opus 4-7 high",
        "  \u{2514} worker  Run the auth tests  working 4m12s  gpt-5.4-mini",
    });
}

test "a search counts what it matched, and keeps the list open when nothing does" {
    const matched: AgentsMenuProjection = .{ .rows = test_team[1..2], .search = "TEST" };
    const heading = try testRow(matched, 0, 80, max_inline_rows);
    defer std.testing.allocator.free(heading.text);
    try std.testing.expectEqualStrings("  Agents 1", heading.text);
    try std.testing.expectEqual(@as(u16, 3), menuRowCount(matched, max_inline_rows));
    try std.testing.expectEqualStrings("↑↓ preview     enter switch     esc clear", hintVariants(matched)[0]);

    try expectRows(.{ .search = "nobody" }, 80, max_inline_rows, &.{ "  Agents 0", "" });
    try std.testing.expect(!(AgentsMenuProjection{}).active());
}

test "agents menu empty search keeps the zero count row in a one-row budget" {
    const empty_search: AgentsMenuProjection = .{ .search = "nobody" };
    try std.testing.expectEqual(@as(u16, 0), menuRowCount(empty_search, 0));
    try expectRows(empty_search, 80, 1, &.{"  Agents 0"});
    try expectRows(empty_search, 80, 2, &.{ "  Agents 0", "" });
    try std.testing.expectEqual(@as(usize, 0), windowStart(empty_search, 1));
}

test "the agent list draws an unselected row dim, with its name plain and a state that waits for the user bright" {
    const alloc = std.testing.allocator;
    const projection: AgentsMenuProjection = .{ .rows = &test_team, .selected = 0 };
    var waiting = try composeAgentsMenuRow(alloc, projection, 3, 80, max_inline_rows);
    defer waiting.deinit(alloc);
    const dim = ui_render.dim_style;
    const reset = ui_render.reset_style;
    const expected_waiting = try alloc.print(
        "  {[dim]s}├ {[reset]s}tester{[reset]s}  {[dim]s}Run the auth tests{[reset]s}" ++
            "  {[bright]s}needs approval{[reset]s}  {[dim]s}gpt-5.4-mini{[reset]s}   {[dim]s}tester{[reset]s}",
        .{ .dim = dim, .reset = reset, .bright = ui_render.hint_style },
    );
    defer alloc.free(expected_waiting);
    try std.testing.expectEqualStrings(expected_waiting, waiting.items);

    // The branch stays dim on the selected row.
    const chosen: AgentsMenuProjection = .{ .rows = &test_team, .selected = 2 };
    var last = try composeAgentsMenuRow(alloc, chosen, 4, 80, max_inline_rows);
    defer last.deinit(alloc);
    const expected_last = try alloc.print(
        "  {[dim]s}└ {[reset]s}{[bold]s}docs{[reset]s}    {[bold]s}new session{[reset]s}" ++
            "         {[bold]s}idle{[reset]s}",
        .{ .dim = dim, .reset = reset, .bold = ui_render.selected_completion_style },
    );
    defer alloc.free(expected_last);
    try std.testing.expectEqualStrings(expected_last, last.items);
}

test "the agent list draws the model after the state, and a profile other than main last, as a terminal shows it" {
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
    // Main runs in the main profile, so nothing follows its model.
    try grid.rowTextTrimmed(3, &text);
    try std.testing.expectEqualStrings("  main      Fix the login bug   working         opus 4-7 high", text.items);
    text.clearRetainingCapacity();
    try grid.rowTextTrimmed(4, &text);
    try std.testing.expectEqualStrings("  ├ tester  Run the auth tests  needs approval  gpt-5.4-mini   tester", text.items);
    // The model and the profile after it are dim, as the title is; the
    // state waiting for the user is not.
    const title = grid.cellAt(4, 13).?;
    const state = grid.cellAt(4, 33).?;
    const model = grid.cellAt(4, 49).?;
    const profile = grid.cellAt(4, 64).?;
    try std.testing.expectEqual(@as(u21, 'R'), title.codepoint);
    try std.testing.expectEqual(@as(u21, 'n'), state.codepoint);
    try std.testing.expectEqual(@as(u21, 'g'), model.codepoint);
    try std.testing.expectEqual(@as(u21, 't'), profile.codepoint);
    try std.testing.expect(model.style.eql(title.style));
    try std.testing.expect(profile.style.eql(title.style));
    try std.testing.expect(!state.style.eql(title.style));
}

test "the agent list puts each fx's subagents under it on a branch that ends at the last one" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "fx 1", .title = "Plan the parser work", .state = "idle" },
        .{ .name = "reviewer", .subagent = true, .title = "Review the parser", .state = "working", .state_tone = .active },
        .{ .name = "tester", .subagent = true, .title = "Run the auth tests", .profile = "tester", .state = "idle" },
        .{ .name = "fx 2", .title = "Trace the resize flake", .state = "has a question", .state_tone = .needs_user },
        .{ .name = "scout", .subagent = true, .title = "Map the session store", .state = "working", .state_tone = .active },
        .{ .name = "fx 3", .title = "", .state = "idle" },
    };
    try expectRows(.{ .rows = &rows }, 80, max_inline_rows, &.{
        "  Agents 6",
        "",
        "  fx 1        Plan the parser work    idle",
        "  ├ reviewer  Review the parser       working",
        "  └ tester    Run the auth tests      idle            tester",
        "  fx 2        Trace the resize flake  has a question",
        "  └ scout     Map the session store   working",
        "  fx 3        new session             idle",
    });
}

test "a subagent's own subagents hang off its branch, which goes on past them to its next sibling" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "working", .state_tone = .active },
        .{ .name = "lead", .subagent = true, .title = "Plan the fix", .state = "idle" },
        .{ .name = "helper", .subagent = true, .nested = true, .title = "Check one fix", .state = "working", .state_tone = .active },
        .{ .name = "checker", .subagent = true, .nested = true, .title = "Run the tests", .state = "idle" },
        .{ .name = "tester", .subagent = true, .title = "Run the auth tests", .profile = "tester", .state = "idle" },
        .{ .name = "scout", .subagent = true, .nested = true, .title = "Map the store", .state = "idle" },
    };
    try expectRows(.{ .rows = &rows }, 80, max_inline_rows, &.{
        "  Agents 6",
        "",
        "  main         Fix the login bug   working",
        "  ├ lead       Plan the fix        idle",
        "  │ ├ helper   Check one fix       working",
        "  │ └ checker  Run the tests       idle",
        "  └ tester     Run the auth tests  idle     tester",
        "    └ scout    Map the store       idle",
    });
}

test "the state column is as wide as the widest state shown, so the model follows an idle one closely" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "idle", .model = "anthropic/claude-opus-4-7", .effort = "high" },
        .{ .name = "scout", .subagent = true, .title = "List the open items", .state = "idle", .model = "anthropic/claude-opus-4-7" },
    };
    try expectRows(.{ .rows = &rows }, 80, max_inline_rows, &.{
        "  Agents 2",
        "",
        "  main     Fix the login bug    idle  opus 4-7 high",
        "  └ scout  List the open items  idle  opus 4-7",
    });
}

test "a failed or stopped subagent's state fits the state column, wide and narrow" {
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "working", .state_tone = .active },
        .{ .name = "builder", .subagent = true, .title = "Build the parser", .state = "failed", .model = "anthropic/claude-opus-4-7" },
        .{ .name = "tester", .subagent = true, .title = "Run the auth tests", .state = "stopped", .model = "openai/gpt-5.4-mini" },
        .{ .name = "docs", .subagent = true, .title = "", .state = "idle" },
    };
    const projection: AgentsMenuProjection = .{ .rows = &rows };
    // The column is as wide as the widest state shown, "stopped".
    try expectRows(projection, 80, max_inline_rows, &.{
        "  Agents 4",
        "",
        "  main       Fix the login bug   working",
        "  ├ builder  Build the parser    failed   opus 4-7",
        "  ├ tester   Run the auth tests  stopped  gpt-5.4-mini",
        "  └ docs     new session         idle",
    });
    // Narrower, the model goes first, and the state always fits.
    try expectRows(projection, 48, max_inline_rows, &.{
        "  Agents 4",
        "",
        "  main       Fix the login bug   working",
        "  ├ builder  Build the parser    failed",
        "  ├ tester   Run the auth tests  stopped",
        "  └ docs     new session         idle",
    });
    try expectRows(projection, 40, max_inline_rows, &.{
        "  Agents 4",
        "",
        "  main       Fix the login bug  working",
        "  ├ builder  Build the parser   failed",
        "  ├ tester   Run the auth tes…  stopped",
        "  └ docs     new session        idle",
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
    const projection: AgentsMenuProjection = .{ .rows = &rows };
    for ([_]u16{ 80, 48 }) |width| {
        try expectRows(projection, width, max_inline_rows, &.{
            "  Agents 3",
            "",
            "  main     Fix the login bug         idle",
            "  ├ scout  日本語日本語日本語日本語  stopped",
            "  └ docs   Write the docs.           idle",
        });
    }
    // Narrower, the title cell takes what is left: a cut keeps whole wide
    // characters, and the state column stays under one column on every row.
    try expectRows(projection, 40, max_inline_rows, &.{
        "  Agents 3",
        "",
        "  main     Fix the login bug    idle",
        "  ├ scout  日本語日本語日本語…  stopped",
        "  └ docs   Write the docs.      idle",
    });
    try expectRows(projection, 34, max_inline_rows, &.{
        "  Agents 3",
        "",
        "  main     Fix the logi…  idle",
        "  ├ scout  日本語日本語…  stopped",
        "  └ docs   Write the do…  idle",
    });
}

test "a narrow agent list leaves out the profile, then the model, and cuts a long title" {
    const projection: AgentsMenuProjection = .{ .rows = &test_team };
    try expectRows(projection, 64, max_inline_rows, &.{
        "  Agents 3",
        "",
        "  main      Fix the login bug   working         opus 4-7 high",
        "  ├ tester  Run the auth tests  needs approval  gpt-5.4-mini",
        "  └ docs    new session         idle",
    });
    try expectRows(projection, 48, max_inline_rows, &.{
        "  Agents 3",
        "",
        "  main      Fix the login bug   working",
        "  ├ tester  Run the auth tests  needs approval",
        "  └ docs    new session         idle",
    });
    try expectRows(projection, 40, max_inline_rows, &.{
        "  Agents 3",
        "",
        "  main      Fix the lo…  working",
        "  ├ tester  Run the au…  needs approval",
        "  └ docs    new session  idle",
    });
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
        .{ .name = "auditor", .subagent = true, .title = "", .purpose = "You audit the parser.", .state = "working", .state_tone = .active },
        .{ .name = "writer", .subagent = true, .title = "Write the docs", .purpose = "You write the docs.", .state = "idle" },
        .{ .name = "scout", .subagent = true, .title = "", .purpose = "", .state = "idle" },
    };
    try expectRows(.{ .rows = &rows }, 80, max_inline_rows, &.{
        "  Agents 4",
        "",
        "  main       new session            idle",
        "  ├ auditor  You audit the parser.  working",
        "  ├ writer   Write the docs         idle",
        "  └ scout    new session            idle",
    });
}

test "a purpose is drawn as a title is: control bytes, bidi overrides, and wide characters are escaped or counted, and a cut keeps whole characters" {
    // An escape sequence, a right-to-left override, CJK, and an emoji.
    const wide = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "idle" },
        .{ .name = "scout", .subagent = true, .title = "", .purpose = "Audit \x1b[2J\u{202e}日本語 \u{1F642} logic", .state = "working", .state_tone = .active },
        .{ .name = "docs", .subagent = true, .title = "", .purpose = "Write", .state = "idle" },
    };
    // The state column starts under the same column on every row, so the wide
    // characters count as the columns they take.
    try expectRows(.{ .rows = &wide }, 80, max_inline_rows, &.{
        "  Agents 3",
        "",
        "  main     Fix the login bug                     idle",
        "  ├ scout  Audit \\x1b[2J\\u{202e}日本語 \u{1F642} logic  working",
        "  └ docs   Write                                 idle",
    });
    for ([_]u16{ 2, 3, 4 }) |row_index| {
        const row = try testRow(.{ .rows = &wide }, row_index, 80, max_inline_rows);
        defer std.testing.allocator.free(row.text);
        try std.testing.expect(text_utils.isTerminalSafe(row.text));
    }

    // Too narrow for all of it: the cut lands between whole wide characters.
    const long = [_]AgentsMenuRow{.{ .name = "scout", .subagent = true, .title = "", .purpose = "日本語日本語日本語日本語", .state = "idle" }};
    try expectRows(.{ .rows = &long }, 30, 1, &.{
        "  └ scout  日本語日本…   idle",
    });
}

test "the agent list's columns count emoji sequences and flattened whitespace as a row draws them" {
    // A heart with its emoji variation selector takes two columns, and a run
    // of tabs and line breaks draws as one space.
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Ship it \u{2764}\u{fe0f}", .state = "idle" },
        .{ .name = "docs", .subagent = true, .title = "Fix\t\tthe\nbug", .state = "working", .state_tone = .active },
    };
    try expectRows(.{ .rows = &rows }, 80, max_inline_rows, &.{
        "  Agents 2",
        "",
        "  main    Ship it \u{2764}\u{fe0f}   idle",
        "  └ docs  Fix the bug  working",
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
    try std.testing.expectEqualStrings("  └ re\\x1b[2Jview  task \\x1b]2;pwned\\x07 \\u{009b}2J  idle", row.text);
    try std.testing.expect(text_utils.isTerminalSafe(row.text));
}

test "the agent list scrolls to keep the selected agent in view, and a branch that goes on below the last row stays open" {
    const names = "abcdef";
    var rows: [names.len]AgentsMenuRow = undefined;
    rows[0] = .{ .name = "main", .title = "t", .state = "idle" };
    for (rows[1..], 1..) |*row, at| row.* = .{ .name = names[at..][0..1], .subagent = true, .title = "t", .state = "idle" };
    var projection: AgentsMenuProjection = .{ .rows = &rows, .selected = 0 };
    // Two rows hold no heading: both go to agents.
    try expectRows(projection, 80, 2, &.{
        "  main  t  idle",
        "  ├ b   t  idle",
    });
    projection.selected = 3;
    projection.window_start = windowStart(projection, 2);
    try expectRows(projection, 80, 2, &.{
        "  ├ c   t  idle",
        "  ├ d   t  idle",
    });
    const bottom = try testRow(projection, 1, 80, 2);
    defer std.testing.allocator.free(bottom.text);
    try std.testing.expect(bottom.selected);

    // Five rows hold the heading and three agents.
    projection.selected = 5;
    projection.window_start = windowStart(projection, 5);
    try expectRows(projection, 80, 5, &.{
        "  Agents 6",
        "",
        "  ├ d   t  idle",
        "  ├ e   t  idle",
        "  └ f   t  idle",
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
        "  {[dim]s}├ {[reset]s}{[agent]s}tester{[reset]s}  {[dim]s}Run the auth tests{[reset]s}" ++
            "  {[bright]s}needs approval{[reset]s}  {[dim]s}gpt-5.4-mini{[reset]s}   {[dim]s}tester{[reset]s}",
        .{ .dim = dim, .reset = reset, .bright = ui_render.hint_style, .agent = tester },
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
    const projection: AgentsMenuProjection = .{ .rows = &test_team, .selected = 1 };
    try expectRows(projection, 80, max_inline_rows, &.{
        "  Agents 3",
        "",
        "  main      Fix the login bug   working         opus 4-7 high",
        "  ├ tester  Run the auth tests  needs approval  gpt-5.4-mini   tester",
        "  └ docs    new session         idle",
    });
    try expectRows(projection, 40, max_inline_rows, &.{
        "  Agents 3",
        "",
        "  main      Fix the lo…  working",
        "  ├ tester  Run the au…  needs approval",
        "  └ docs    new session  idle",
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

test "monitor switcher: presentation renders combined heading, aligned monitor rows, narrow clipping, terminal-safe escaping, and monitor hints" {
    const alloc = std.testing.allocator;
    const rows = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix auth", .state = "idle", .model = "anthropic/claude-opus-4-7" },
        .{ .name = "helper", .subagent = true, .title = "Check logs", .state = "working 4s", .state_tone = .active, .model = "openai/gpt-5.4-mini" },
        .{ .kind = .monitor, .name = "mon-1", .title = "fx CI", .state = "schedule", .state_tone = .active, .monitor_summary = "every 5m · 4/100" },
        .{ .kind = .monitor, .name = "mon-2", .title = "", .purpose = "echo watch", .state = "watch", .state_tone = .active, .monitor_summary = "0/100" },
    };
    const projection: AgentsMenuProjection = .{
        .rows = &rows,
        .selected = 2,
        .selected_monitor = true,
    };
    try expectRows(projection, 90, max_inline_rows, &.{
        "  Agents 2 · Monitors 2",
        "",
        "  main      Fix auth    idle        opus 4-7",
        "  └ helper  Check logs  working 4s  gpt-5.4-mini",
        "  mon-1     fx CI       schedule    every 5m · 4/100",
        "  mon-2     echo watch  watch       0/100",
    });

    // Narrow 40-column width drops the summary column and stays strictly within 40 cells.
    try expectRows(projection, 40, max_inline_rows, &.{
        "  Agents 2 · Monitors 2",
        "",
        "  main      Fix auth    idle",
        "  └ helper  Check logs  working 4s",
        "  mon-1     fx CI       schedule",
        "  mon-2     echo watch  watch",
    });

    // Monitor-only filtered projection uses "Monitors N" heading, never "Agents N".
    const only_mon: AgentsMenuProjection = .{
        .rows = rows[2..3],
        .selected = 0,
        .selected_monitor = true,
        .search = "ci",
    };
    try expectRows(only_mon, 80, max_inline_rows, &.{
        "  Monitors 1",
        "",
        "  mon-1  fx CI  schedule  every 5m · 4/100",
    });

    // Untrusted monitor labels with ESC bytes, newlines, and wide CJK characters stay terminal-safe on the VT grid.
    const hostile = [_]AgentsMenuRow{
        .{ .kind = .monitor, .name = "mon-9", .title = "ci\n\x1b[31m日本語チェック", .state = "watch", .state_tone = .active, .monitor_summary = "0/100" },
    };
    const hostile_proj: AgentsMenuProjection = .{ .rows = &hostile, .selected = 0, .selected_monitor = true };
    const hostile_row = try testRow(hostile_proj, 2, 40, max_inline_rows);
    defer alloc.free(hostile_row.text);
    try std.testing.expect(display_width.visibleWidth(hostile_row.text) <= 40);
    try std.testing.expect(std.mem.find(u8, hostile_row.text, "\x1b") == null);
    try std.testing.expect(std.mem.find(u8, hostile_row.text, "\\x1b[31m") != null);
    try std.testing.expect(hostile_row.selected);

    // Monitor hints show open/back (and clear while searching), never delete close or enter switch.
    const mon_hints = hintVariants(projection);
    try std.testing.expect(std.mem.find(u8, mon_hints[0], "enter open") != null);
    try std.testing.expect(std.mem.find(u8, mon_hints[0], "delete close") == null);
    try std.testing.expect(std.mem.find(u8, mon_hints[0], "enter switch") == null);
    const mon_search_hints = hintVariants(only_mon);
    try std.testing.expect(std.mem.find(u8, mon_search_hints[0], "esc clear") != null);
}

test "the agent list expands capped columns into leftover width while keeping a one-column right margin" {
    const team = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix the login bug", .state = "idle", .model = "example/model-alpha-beta-0123", .effort = "high" },
        .{ .name = "worker-integration-audit", .subagent = true, .title = "Audit the parser rules", .state = "working 1h12m34s", .state_tone = .active, .model = "example/model-alpha-beta-0123", .effort = "high", .profile = "security-reviewer" },
    };
    for ([_]u16{ 118, 140 }) |width| {
        try expectRows(.{ .rows = &team }, width, max_inline_rows, &.{
            "  Agents 2",
            "",
            "  main                        Fix the login bug       idle              model-alpha-beta-0123 high",
            "  └ worker-integration-audit  Audit the parser rules  working 1h12m34s  model-alpha-beta-0123 high  security-reviewer",
        });
    }

    const with_monitor = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix auth", .state = "idle", .model = "example/model-alpha-beta-0123", .effort = "high" },
        .{ .kind = .monitor, .name = "mon-1", .title = "CI check", .state = "watch", .state_tone = .active, .monitor_summary = "every 5m · until done · 4/100" },
    };
    try expectRows(.{ .rows = &with_monitor }, 80, max_inline_rows, &.{
        "  Agents 1 · Monitors 1",
        "",
        "  main   Fix auth  idle   model-alpha-beta-0123 high",
        "  mon-1  CI check  watch  every 5m · until done · 4/100",
    });

    const single = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix a bug!", .state = "idle", .model = "example/model-alpha-beta-0123", .effort = "high" },
    };
    try expectRows(.{ .rows = &single }, 53, 1, &.{"  main  Fix a bug!  idle  model-alpha-beta-0123 high"});
    try expectRows(.{ .rows = &single }, 52, 1, &.{"  main  Fix a bug!  idle  model-alpha-beta-0123 hi…"});
    try expectRows(.{ .rows = &single }, 51, 1, &.{"  main  Fix a bug!  idle  model-alpha-beta-0123 h…"});
    try expectRows(.{ .rows = &single }, 50, 1, &.{"  main  Fix a bug!  idle"});
}

test "the agent list keeps caps while the title is cut, fills partial slack in priority order, and skips dropped columns" {
    const crowded = [_]AgentsMenuRow{
        .{ .name = "worker-integration-audit", .subagent = true, .title = "Audit the parser rules", .state = "working 1h12m34s", .state_tone = .active, .model = "example/model-alpha-beta-0123", .effort = "high", .profile = "security-reviewer" },
    };
    // Title is still cut (18 of 22), so capped columns do not take its room.
    try expectRows(.{ .rows = &crowded }, 105, 1, &.{"  └ worker-integration-…  Audit the parser …  working 1h12m…  model-alpha-beta-0123 h…  security-review…"});
    // Four leftover columns go to state (+2), then name (+2).
    try expectRows(.{ .rows = &crowded }, 113, 1, &.{"  └ worker-integration-au…  Audit the parser rules  working 1h12m34s  model-alpha-beta-0123 h…  security-review…"});
    // Seven leftover columns finish state (+2) and name (+4), then give one to model (+1).
    try expectRows(.{ .rows = &crowded }, 116, 1, &.{"  └ worker-integration-audit  Audit the parser rules  working 1h12m34s  model-alpha-beta-0123 hi…  security-review…"});

    // Dropping profile leaves room to finish the model without bringing back a truncated profile.
    const dropped_profile = [_]AgentsMenuRow{
        .{ .name = "main", .title = "Fix a bug!", .state = "idle", .model = "example/model-alpha-beta-0123", .effort = "high", .profile = "security-reviewer" },
    };
    try expectRows(.{ .rows = &dropped_profile }, 60, 1, &.{"  main  Fix a bug!  idle  model-alpha-beta-0123 high"});
}
