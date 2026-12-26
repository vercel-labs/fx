//! The title row that menus share: the title, then the menu's tabs or a
//! detail. Titles and tabs are lowercase.
//!
//! The title looks like bold text in a reply, and the active tab takes the
//! selection color and brackets. Every tab owns the cell on each side of its
//! name, which the brackets fill, so no name moves when the active tab changes.
//! Tabs that do not fit scroll as one strip that fills the row, cut with `…` at
//! each side that has more. The active tab is never cut.

const std = @import("std");
const row_text = @import("row_text.zig");
const ui_render = @import("../render.zig");

const Allocator = std.mem.Allocator;
const gap = "  ";
/// Between the title and the first tab, whose own cell makes the gap the same as
/// between two tabs.
pub const title_separator = " ";
pub const tab_gap_cells = 2;
const ellipsis = "…";
/// How much of the tab after the active one stays in view, `…` included.
const next_tab_peek = 4;
/// The terminal's own text color in bold, as `**bold**` draws in a reply.
pub const title_style = "\x1b[1m";
const faint = "\x1b[22;2m";
const not_faint = "\x1b[22m";

pub const Header = struct {
    title: []const u8,
    /// Nothing is drawn for a single tab, which nothing can switch from.
    tabs: []const []const u8 = &.{},
    active_tab: usize = 0,
    /// Dim text after the title, for a menu with no tabs.
    detail: []const u8 = "",
};

/// The caller owns the returned list.
pub fn compose(alloc: Allocator, header: Header, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    // Like the divider above it, the row may fill its last cell.
    const budget: usize = width;
    if (budget == 0) return row;

    try row.appendSlice(alloc, title_style);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, header.title, budget);
    try row.appendSlice(alloc, ui_render.reset_style);

    const left = budget -| row_text.terminalSafeSingleLineWidth(header.title);
    if (header.tabs.len < 2) {
        if (header.detail.len == 0 or left <= gap.len) return row;
        try row.appendSlice(alloc, ui_render.dim_style);
        try row.appendSlice(alloc, gap);
        try row_text.appendTerminalSafeSingleLineMiddleEllipsized(alloc, &row, header.detail, left - gap.len);
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }

    const active = @min(header.active_tab, header.tabs.len - 1);
    if (left <= title_separator.len) return row;
    const available = left - title_separator.len;
    const strip: Strip = .of(header.tabs, active);
    const view = strip.view(header.tabs, active, available) orelse {
        // Too narrow for the active tab and its `…`: that tab alone, or none.
        if (strip.active_end - strip.active_start <= available) {
            try row.appendSlice(alloc, title_separator);
            try appendTab(alloc, &row, header.tabs[active], true);
        }
        return row;
    };

    try row.appendSlice(alloc, title_separator);
    try row.appendSlice(alloc, ui_render.dim_style);
    if (view.start > 0) try row.appendSlice(alloc, ellipsis);
    const first_cell = view.start + @intFromBool(view.start > 0);
    const last_cell = view.end - @intFromBool(view.end < strip.width);
    var cell: usize = 0;
    for (header.tabs, 0..) |label, index| {
        const tab_width = tabWidth(label);
        if (index == active) {
            try appendTab(alloc, &row, label, true);
            try row.appendSlice(alloc, ui_render.dim_style);
        } else for (0..tab_width) |offset| {
            if (cell + offset < first_cell or cell + offset >= last_cell) continue;
            const in_label = offset > 0 and offset <= label.len;
            try row.append(alloc, if (in_label) std.ascii.toLower(label[offset - 1]) else ' ');
        }
        cell += tab_width;
    }
    if (view.end < strip.width) try row.appendSlice(alloc, ellipsis);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// Every tab on one line, in cells, before it is cut to the row.
const Strip = struct {
    width: usize,
    active_start: usize,
    active_end: usize,

    const View = struct { start: usize, end: usize };

    fn of(tabs: []const []const u8, active: usize) Strip {
        var strip: Strip = .{ .width = 0, .active_start = 0, .active_end = 0 };
        for (tabs, 0..) |label, index| {
            if (index == active) strip.active_start = strip.width;
            strip.width += tabWidth(label);
            if (index == active) strip.active_end = strip.width;
        }
        // Nothing shows in the last cell unless a bracket fills it.
        if (active + 1 < tabs.len) strip.width -= 1;
        return strip;
    }

    /// The cells to show: from the start while the active tab and a peek of
    /// the next one fit, and otherwise scrolled as little as shows them. Null
    /// when the active tab does not fit whole beside its `…`.
    fn view(self: Strip, tabs: []const []const u8, active: usize, available: usize) ?View {
        if (self.width <= available) return .{ .start = 0, .end = self.width };
        const peek = if (active + 1 < tabs.len) 1 + @min(next_tab_peek, tabs[active + 1].len) else 0;
        var start = (self.active_end + peek) -| available;
        if (start > 0) {
            // `… [active]` is as far as the strip scrolls.
            const furthest = self.active_start -| 2;
            while (start < furthest and !cutsCleanly(tabs, active, start)) start += 1;
            start = @min(start, furthest);
        }
        const end = @min(start + available, self.width);
        if (self.active_end + @intFromBool(end < self.width) > end) return null;
        return .{ .start = start, .end = end };
    }

    /// Whether a `…` at cell `start` reads well: with a space before a whole
    /// tab, or in place of two letters or more of a tab that keeps three.
    fn cutsCleanly(tabs: []const []const u8, active: usize, start: usize) bool {
        var tab_start: usize = 0;
        for (tabs[0..active]) |label| {
            const tab_end = tab_start + tabWidth(label);
            if (start + 1 == tab_start) return true;
            if (start < tab_end) return start >= tab_start + 2 and tab_end - start >= 5;
            tab_start = tab_end;
        }
        return false;
    }
};

/// A tab's name and the cell on each side of it.
pub fn tabWidth(label: []const u8) usize {
    return label.len + tab_gap_cells;
}

/// Tab labels are fx's own ASCII names. The active tab's brackets take its
/// color, faint and not bold.
pub fn appendTab(alloc: Allocator, row: *std.ArrayList(u8), label: []const u8, active: bool) !void {
    const style = if (active) ui_render.selected_completion_style else ui_render.dim_style;
    try row.appendSlice(alloc, style);
    try row.appendSlice(alloc, if (active) faint ++ "[" ++ not_faint else " ");
    if (active) try row.appendSlice(alloc, style);
    for (label) |byte| try row.append(alloc, std.ascii.toLower(byte));
    try row.appendSlice(alloc, if (active) faint ++ "]" else " ");
    try row.appendSlice(alloc, ui_render.reset_style);
}

fn expectPlain(header: Header, width: u16, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    const display_width = @import("../../core/shared/display_width.zig");
    var row = try compose(alloc, header, width);
    defer row.deinit(alloc);
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(alloc);
    var i: usize = 0;
    while (i < row.items.len) {
        if (row.items[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(row.items, i);
            continue;
        }
        try plain.append(alloc, row.items[i]);
        i += 1;
    }
    try std.testing.expectEqualStrings(expected, plain.items);
}

test "menu header shows every tab in lowercase, with brackets on only the active one" {
    const alloc = std.testing.allocator;
    const tabs = [_][]const u8{ "All", "fx", "Agents" };
    try expectPlain(.{ .title = "skills", .tabs = &tabs }, 80, "skills [all] fx  agents");
    try expectPlain(.{ .title = "skills", .tabs = tabs[0..1] }, 80, "skills");
    try expectPlain(.{ .title = "effort", .detail = "openai/gpt-5" }, 80, "effort  openai/gpt-5");

    var row = try compose(alloc, .{ .title = "skills", .tabs = &tabs, .active_tab = 2 }, 80);
    defer row.deinit(alloc);
    const style = ui_render.selected_completion_style;
    const tab = try std.mem.concat(alloc, u8, &.{ style, faint, "[", not_faint, style, "agents", faint, "]" });
    defer alloc.free(tab);
    try std.testing.expect(std.mem.find(u8, row.items, tab) != null);
}

test "menu header scrolls tabs that do not fit, cut at the edges but never in the active tab" {
    const tabs = [_][]const u8{ "All", "General", "Session", "Account", "Model" };
    const at = struct {
        fn at(active: usize) Header {
            return .{ .title = "commands", .tabs = &tabs, .active_tab = active };
        }
    }.at;
    try expectPlain(at(0), 48, "commands [all] general  session  account  model");
    try expectPlain(at(4), 48, "commands  all  general  session  account [model]");
    try expectPlain(at(0), 40, "commands [all] general  session  accoun…");
    try expectPlain(at(2), 40, "commands  all  general [session] accoun…");
    try expectPlain(at(3), 40, "commands …neral  session [account] model");
    try expectPlain(at(4), 40, "commands …eral  session  account [model]");
    try expectPlain(at(3), 18, "commands [account]");
    try expectPlain(at(3), 17, "commands");
}
