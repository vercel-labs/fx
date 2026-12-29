//! Draws the `/mcp` menu as fx's picker: a
//! titled list, a server's facts, choices, and tools, and fx's hint line.
//! The logic is `core/mcp_host/menu.zig`; this only turns it into rows.

const std = @import("std");
const builtin = @import("builtin");
const profile_paths = @import("../../core/shared/profile_paths.zig");
const display_width = @import("../../core/shared/display_width.zig");
const menu = @import("../../core/mcp_host/menu.zig");
const verbs = @import("../../core/mcp_host/verbs.zig");
const status_words = @import("../../core/mcp_host/status_words.zig");
const menu_frame = @import("menu_frame.zig");
const row_text = @import("row_text.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const ui_render = @import("../render.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;
const Row = std.ArrayList(u8);

/// The title and the blank row under it.
const title_rows: u16 = 2;

/// The title rows and the server window.
pub const max_inline_rows: u16 = menu.server_window + title_rows;

/// The most rows the menu takes, before the terminal's own limit. A separate
/// confirmation, such as an approval, takes what the terminal has, so a long
/// target shows whole wherever it fits. So does a server's screen while its
/// sign-in waits: it grows by the address's rows (`serverRows`), none when
/// the heading links it.
pub fn maxInlineRows(p: Projection) u16 {
    if (!p.active()) return max_inline_rows;
    if (p.state.screen == .confirm and !asksInPlace(p)) return std.math.maxInt(u16);
    if (p.state.screen != .list) {
        if (p.openRow()) |r| {
            if (p.waitingAddress(r) != null) return std.math.maxInt(u16);
        }
    }
    return max_inline_rows;
}

/// The lines a server's screen shows below its title in a panel of at most
/// `row_budget` rows, the menu's `State.window`.
pub fn serverWindow(row_budget: u16) usize {
    return std.math.clamp(@as(usize, row_budget) -| title_rows, 1, menu.server_window);
}

/// Where a server's facts start: after `http`, `runs`, `file`, `status`,
/// `protocol`, `error`.
const fact_col: usize = 12;
/// The indent, in columns, of the rows below a title: the list's servers,
/// heading, and note, a server's facts, choices, tools, loading text, and
/// sign-in link, a confirmation's question and detail, and every message,
/// such as `no matching servers.`.
const row_indent: usize = 2;
/// The fewest columns a tool's name column has (`toolNameWidth`).
const tool_name_width: usize = 20;
/// The columns between a tool's name column and its description.
const tool_name_gap: usize = 2;

pub const Projection = struct {
    state: menu.State = .{},
    /// Every server, in config order.
    rows: []const menu.Row = &.{},
    /// What's typed in the composer, which filters the list, or the open
    /// server's tools on its screen.
    filter: []const u8 = "",
    tools: menu.Tools = .loading,
    /// What loading the config had to say, which `/mcp list` shows.
    notes: usize = 0,
    /// While the open server's sign-in waits for the browser, its address.
    sign_in_url: ?[]const u8 = null,
    /// The phase of fx's animation, which blinks the working marker of a
    /// server that loads.
    marker_phase: i16 = 0,
    /// A changed config loads in the background: the list shows the servers
    /// it has, and a row says the change is on its way.
    reloading: bool = false,

    pub fn active(p: Projection) bool {
        return p.state.active;
    }

    /// Whether the menu shows a server that loads, so its marker needs
    /// frames: on the list, any server the filter keeps, even one scrolled
    /// out of the window; on a server's screen, that server until its tools
    /// are in.
    pub fn showsLoading(p: Projection) bool {
        if (!p.active()) return false;
        switch (p.state.screen) {
            .list => {
                if (p.reloading) return true;
                const kept = menu.listKeeps(p.rows, p.filter);
                for (p.rows, 0..) |r, position| {
                    if (kept.keeps(position) and loads(r)) return true;
                }
                return false;
            },
            .server => {},
            .confirm => if (!asksInPlace(p)) return false,
        }
        const r = p.openRow() orelse return false;
        return loads(r) or menu.toolsFor(r, p.tools) == .loading;
    }

    /// The open server, found by name among all servers.
    fn openRow(p: Projection) ?menu.Row {
        return menu.viewOf(&p.state, p.rows, "", p.tools, &.{}).open;
    }

    fn layout(p: Projection, r: menu.Row) menu.Layout {
        return menu.serverLayout(r, p.tools, p.filter, menu.server_window);
    }

    /// The server's screen at `width`: its layout with the rows of the
    /// waiting address, which are in `arena`.
    fn screen(p: Projection, arena: Allocator, r: menu.Row, width: u16) !ServerScreen {
        const address = try p.addressRows(arena, r, width);
        var l = p.layout(r);
        l.waiting = address.len;
        return .{ .row = r, .layout = l, .address = address, .tool_name_width = toolNameWidth(menu.toolsFor(r, p.tools), width) };
    }

    /// The sign-in address while the open server waits for the browser; null
    /// once its tools load.
    fn waitingAddress(p: Projection, r: menu.Row) ?[]const u8 {
        const url = p.sign_in_url orelse return null;
        if (url.len == 0 or menu.toolsFor(r, p.tools) == .ready) return null;
        return url;
    }

    /// The address's own rows below the heading, in `arena`: none when the
    /// heading links it, else the address as a row draws it
    /// (`drawnAddress`), wrapped to `addressWidth` the way an approval's
    /// target is (`nextWrapped`). A control byte draws as a visible escape
    /// several columns wide, so the rows are cut by drawn columns, never
    /// inside an escape.
    fn addressRows(p: Projection, arena: Allocator, r: menu.Row, width: u16) ![]const []const u8 {
        const url = p.waitingAddress(r) orelse return &.{};
        if (headingLinks(url, width)) return &.{};
        if (builtin.is_test) test_address_builds += 1;
        var rest = try drawnAddress(arena, url);
        const cols = addressWidth(width);
        var rows: std.ArrayList([]const u8) = .empty;
        while (rest.len > 0) try rows.append(arena, nextWrapped(&rest, cols));
        return rows.items;
    }

    fn fileOf(r: menu.Row) []const u8 {
        return if (r.status.source == .workspace) ".mcp.json" else profile_paths.displayText("~/.fx/mcp.json");
    }
};

/// The rows the panel needs, at most `budget`. `alloc` holds a confirmation's
/// text while it is measured. A panel with no columns needs none, since
/// `composeRows` draws nothing in it.
pub fn menuRowCount(alloc: Allocator, p: Projection, width: u16, budget: u16) !u16 {
    if (!p.active() or budget == 0 or width == 0) return 0;
    const wanted: usize = switch (p.state.screen) {
        .list => blk: {
            // Every server's lines, filtered or not, so typing never shrinks the list.
            const shown = @max(listLinesOf(p.rows.len, attentionCount(p.rows)), 1);
            const empty = if (p.rows.len == 0) empty: {
                var arena: std.heap.ArenaAllocator = .init(alloc);
                defer arena.deinit();
                break :empty 1 + (try addServerRows(arena.allocator(), width)).len;
            } else 0;
            break :blk 1 + (if (p.rows.len == 0) empty else shown) + @as(usize, @intFromBool(p.notes > 0)) + @as(usize, @intFromBool(p.reloading));
        },
        .server => if (p.openRow()) |r| try serverRows(alloc, p, r, width) else 1,
        .confirm => if (p.openRow()) |r| (if (asksInPlace(p))
            try serverRows(alloc, p, r, width)
        else blk: {
            var arena: std.heap.ArenaAllocator = .init(alloc);
            defer arena.deinit();
            break :blk 1 + try confirmLineCount(arena.allocator(), p, r, width);
        }) else 1,
    };
    return @intCast(@min(wanted + @intFromBool(hasTitleGap(p)), budget));
}

/// Whether a blank row follows the title. The separate confirmation opens
/// with its own blank line.
fn hasTitleGap(p: Projection) bool {
    return switch (p.state.screen) {
        .list, .server => true,
        .confirm => asksInPlace(p),
    };
}

/// A server's screen: its title and lines, the panel's height, made taller
/// so a waiting sign-in's address is never cut off. It counts every tool, so
/// typing a tool filter never shrinks the panel.
fn serverRows(alloc: Allocator, p: Projection, r: menu.Row, width: u16) !usize {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var unfiltered = p;
    unfiltered.filter = "";
    const l = (try unfiltered.screen(arena.allocator(), r, width)).layout;
    return 1 + @min(l.lines(), menu.server_window + l.waiting);
}

/// A server's screen as one frame draws it, prepared once for all its rows.
const ServerScreen = struct {
    row: menu.Row,
    layout: menu.Layout,
    /// The waiting address's rows below the heading (`Projection.addressRows`).
    address: []const []const u8,
    /// The tools' name column (`toolNameWidth`).
    tool_name_width: usize = tool_name_width,
};

/// The columns of a server screen's tool name column at `width`: its widest
/// tool name as a row draws it, at least `tool_name_width` and at most half
/// the row after its indent. Every tool counts, so typing a filter never
/// moves the descriptions. A name wider than the column is cut in its
/// middle (`toolRow`).
fn toolNameWidth(tools: menu.Tools, width: u16) usize {
    const most = (@as(usize, width) -| row_indent) / 2;
    var widest: usize = 0;
    switch (tools) {
        .ready => |all| for (all) |tool| {
            widest = @max(widest, row_text.terminalSafeSingleLineWidth(tool.name));
            if (widest >= most) break;
        },
        else => {},
    }
    return @max(tool_name_width, @min(widest, most));
}

/// Test builds only: how many times `Projection.addressRows` wrapped an address.
var test_address_builds: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// The indent of each row of the waiting address.
const address_indent: usize = 4;

/// The columns the waiting address is wrapped to: the row after its indent,
/// and never fewer than 16.
fn addressWidth(width: u16) usize {
    return @max(@as(usize, width) -| address_indent, 16);
}

/// The waiting address as a row draws it (`drawnText`), cut to
/// `menu.max_sign_in_text_bytes` with "..." at the end of a longer one. It
/// reads only the start of the address, so a long one costs no more.
fn drawnAddress(arena: Allocator, url: []const u8) ![]const u8 {
    const max = menu.max_sign_in_text_bytes;
    // Each byte draws as one byte or more, unless whitespace folds, so this
    // start holds all that fits.
    const start = url[0..@min(url.len, max + 1)];
    const drawn = try text_utils.encodeTerminalSafeInline(arena, start, max);
    if (drawn.truncated or start.len == url.len) return drawn.bytes;
    return std.mem.concat(arena, u8, &.{ drawn.bytes, "..." });
}

/// The waiting address's link parameters.
const sign_in_link_params = "id=fx-mcp-sign-in";
/// What opens the waiting address's link, before the address.
const sign_in_link_open = "\x1b]8;" ++ sign_in_link_params ++ ";";

/// Whether the screen links the waiting address: it can be a link target,
/// and its link fits the terminal engine (`vt_emulator.linkFits`). The
/// footer's rows go through the engine, which fails the frame on a longer
/// link, and the check also keeps the link on each of its rows small.
fn linksAddress(url: []const u8) bool {
    return vt_emulator.linkFits(sign_in_link_params, url) and text_utils.isLinkTarget(url);
}

/// The indent, the transcript's label, and its period.
const sign_in_link_width = row_indent + menu.sign_in_link_label.len + 1;

/// Whether the heading links the address in one line, as the transcript
/// does: the screen links it (`linksAddress`) and the label fits. Otherwise
/// the address is shown below it.
fn headingLinks(url: []const u8, width: u16) bool {
    return linksAddress(url) and width >= sign_in_link_width;
}

/// The waiting sign-in's one line, its label linking the whole address so a
/// long one never fills the screen. Narrow screens drop the lead first; the
/// bare label always fits, as `headingLinks` checked.
fn signInLinkRow(alloc: Allocator, url: []const u8, width: u16) !Row {
    const leads = [_][]const u8{ "Waiting for the browser. Didn't open? ", "Didn't open? ", "" };
    const lead = for (leads) |candidate| {
        if (sign_in_link_width + candidate.len <= width) break candidate;
    } else "";
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    try row.appendNTimes(alloc, ' ', row_indent);
    try row.appendSlice(alloc, ui_render.dim_style);
    try row.appendSlice(alloc, lead);
    try row.appendSlice(alloc, ui_render.reset_style);
    try row.appendSlice(alloc, sign_in_link_open);
    try row.appendSlice(alloc, url);
    try row.appendSlice(alloc, "\x1b\\\x1b[4m" ++ menu.sign_in_link_label ++ "\x1b[24m\x1b]8;;\x1b\\");
    try row.appendSlice(alloc, ui_render.dim_style);
    try row.appendSlice(alloc, ".");
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// The list's lines below its title: a line per server, the heading above
/// the servers that need attention, and a blank line between them and the
/// servers that work after them.
fn listLines(v: menu.View) usize {
    return listLinesOf(v.rows.len, v.attention_len);
}

/// The list's lines for `servers` servers, `attention` of which need attention.
fn listLinesOf(servers: usize, attention: usize) usize {
    return servers + extraLines(servers, attention);
}

/// The heading, and the blank line when servers that work follow.
fn extraLines(servers: usize, attention: usize) usize {
    if (attention == 0) return 0;
    return if (attention < servers) 2 else 1;
}

fn attentionCount(rows: []const menu.Row) usize {
    var count: usize = 0;
    for (rows) |r| count += @intFromBool(menu.needsAttention(r.status));
    return count;
}

/// The list line the `i`th row of `v` is on.
fn lineOfRow(v: menu.View, i: usize) usize {
    if (v.attention_len == 0) return i;
    return if (i < v.attention_len) i + 1 else i + 2;
}

/// The row on list line `line` of `v`; null on the heading or the blank line.
fn rowOfLine(v: menu.View, line: usize) ?usize {
    if (v.attention_len == 0) return line;
    if (line == 0 or line == v.attention_len + 1) return null;
    return if (line <= v.attention_len) line - 1 else line - 2;
}

/// What every row of a frame draws from, prepared once for the frame: the
/// list's servers after the filter, a separate confirmation's lines, or a
/// server screen with its waiting address wrapped.
const FrameText = union(enum) {
    list: ListFrame,
    /// Null when the open server is gone.
    server: ?ServerScreen,
    confirm: []const ConfirmLine,

    /// The text is in `arena`.
    fn prepare(arena: Allocator, p: Projection, width: u16) !FrameText {
        if (!hasTitleGap(p)) return .{ .confirm = try confirmLines(arena, p, width) };
        if (p.state.screen == .list) {
            const view = menu.viewOf(&p.state, p.rows, p.filter, p.tools, try arena.alloc(menu.Row, p.rows.len));
            return .{ .list = .{ .view = view, .status_width = try statusWidth(arena, view.rows, width) } };
        }
        const r = p.openRow() orelse return .{ .server = null };
        return .{ .server = try p.screen(arena, r, width) };
    }
};

/// The list as one frame draws it, prepared once for all its rows.
const ListFrame = struct {
    /// Every server the filter keeps, the same list the keys move in
    /// (`hostMenuKey`), so the row drawn selected is the one Enter opens.
    view: menu.View,
    /// The status column's width, the same on every row (`statusWidth`).
    status_width: usize,
};

/// Row `index` of a frame whose text is `text`, prepared at `width`.
fn composeRowFrom(alloc: Allocator, arena: Allocator, p: Projection, text: FrameText, index: u16, width: u16, row_count: u16) !Row {
    if (width == 0 or index >= row_count or !p.active()) return .empty;
    const shifted = if (index > 1) index - 1 else index;
    return switch (text) {
        .confirm => |lines| confirmRowFrom(alloc, arena, p, lines, index, width, row_count),
        .list => |list| if (index == 1) .empty else listRow(alloc, arena, p, list, shifted, width, row_count - 1),
        .server => |s| if (index == 1) .empty else serverRow(alloc, arena, p, s orelse return .empty, shifted, width, row_count - 1),
    };
}

/// Every row of the panel for a frame of `row_count` rows, in order. The
/// caller owns the slice and each row. It prepares the frame's text once
/// (`FrameText`) instead of once per row, so a long confirmation target or
/// waiting address costs one pass a frame, and a frame with no rows or columns
/// costs none.
pub fn composeRows(alloc: Allocator, p: Projection, width: u16, row_count: u16) ![]Row {
    const rows = try alloc.alloc(Row, row_count);
    var made: u16 = 0;
    errdefer {
        for (rows[0..made]) |*row| row.deinit(alloc);
        alloc.free(rows);
    }
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text: FrameText = if (row_count > 0 and width > 0 and p.active()) try FrameText.prepare(arena, p, width) else .{ .list = .{ .view = .{ .rows = &.{} }, .status_width = 0 } };
    while (made < row_count) : (made += 1) rows[made] = try composeRowFrom(alloc, arena, p, text, made, width, row_count);
    return rows;
}

fn title(alloc: Allocator, text: []const u8, width: u16) !Row {
    return menu_frame.composeTitleRow(alloc, text, null, width);
}

/// A heading inside the list: bold and bright at the rows' indent.
fn listHeading(alloc: Allocator, name: []const u8, width: u16) !Row {
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    if (width > row_indent) try row.appendNTimes(alloc, ' ', row_indent);
    try row.appendSlice(alloc, ui_render.selected_completion_style);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, name, @as(usize, width) -| row_indent -| 1);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn listRow(alloc: Allocator, arena: Allocator, p: Projection, list: ListFrame, index: u16, width: u16, row_count: u16) !Row {
    const view = list.view;
    const rows = view.rows;
    if (index == 0) return title(alloc, "MCP servers", width);
    const has_note = p.notes > 0;
    if (has_note and index == row_count - 1) {
        const note = try arena.print("{d} config note{s}: /mcp list shows {s}", .{ p.notes, if (p.notes == 1) "" else "s", if (p.notes == 1) "it" else "them" });
        return row_text.composeTextRow(alloc, note, width, ui_render.dim_style, row_indent);
    }
    const tail = @as(u16, @intFromBool(has_note)) + @intFromBool(p.reloading);
    if (p.reloading and index == row_count -| (1 + @as(u16, @intFromBool(has_note)))) return reloadingRow(alloc, width, p.marker_phase);
    if (p.rows.len == 0) {
        if (index == 1) return menu_frame.composeMessageRowAt(alloc, "No MCP servers.", width, row_indent);
        const ways = try addServerRows(arena, width);
        if (index - 2 >= ways.len) return .empty;
        return menu_frame.composeMessageRowAt(alloc, ways[index - 2], width, row_indent);
    }
    const body = row_count -| (1 + tail);
    if (rows.len == 0) return if (index == 1) menu_frame.composeMessageRowAt(alloc, "No matching servers.", width, row_indent) else .empty;
    const selected = p.state.selectedIndex(rows) orelse 0;
    // The window keeps the selection in view.
    const selected_line = lineOfRow(view, selected);
    const start = if (selected_line < body) 0 else selected_line + 1 - body;
    const line = start + (index - 1);
    if (line >= listLines(view)) return .empty;
    const i = rowOfLine(view, line) orelse
        return if (line == 0) listHeading(alloc, "Needs attention", width) else .empty;
    return serverListRow(alloc, arena, rows[i], i == selected, width, list.status_width, p.marker_phase);
}

/// The row under the servers while a changed config loads: fx's working
/// marker, then what it waits for, dim like the config note.
fn reloadingRow(alloc: Allocator, width: u16, marker_phase: i16) !Row {
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, ui_render.dim_style);
    try row.appendNTimes(alloc, ' ', @min(row_indent, width));
    const room = @as(usize, width) -| row_indent;
    const marker_width = try row_text.appendLoadingMarker(alloc, &row, marker_phase, room);
    // The marker closes its own color, so the text takes the row's again.
    if (marker_width > 0) try row.appendSlice(alloc, ui_render.dim_style);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, reloading_text, room - marker_width);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

const reloading_text = "Loading the changed config…";

/// The two ways to add a server, which the list shows when it has none.
const add_server_ways = [_][]const u8{ "Add one with /mcp add NAME URL", "or /mcp add NAME -- COMMAND." };

/// The rows that say how to add a server, in `arena`: one row where both
/// ways fit, else each way on rows of its own, wrapped at its spaces
/// (`nextWrapped`), so a narrow terminal cuts neither. A message row leaves
/// its last cell empty (`menu_frame.composeMessageRowAt`).
fn addServerRows(arena: Allocator, width: u16) ![]const []const u8 {
    const cols = @max((@as(usize, width) -| 1) -| row_indent, 1);
    const whole = add_server_ways[0] ++ " " ++ add_server_ways[1];
    if (whole.len <= cols) return arena.dupe([]const u8, &.{whole});
    var rows: std.ArrayList([]const u8) = .empty;
    for (add_server_ways) |way| {
        var rest = way;
        while (rest.len > 0) try rows.append(arena, nextWrapped(&rest, cols));
    }
    return rows.items;
}

/// The width of a row's name column.
fn nameWidth(width: u16) usize {
    return std.math.clamp(@as(usize, width) / 4, 12, 22);
}

/// Where a row's status starts.
fn statusStart(width: u16) usize {
    return row_indent + nameWidth(width) + 2;
}

/// The width of the status column. It is 22, wide enough for most rows. A view with a longer row, such as a refused
/// tool list or an idle server that starts on demand, widens the column, for every row, to the longest of them, with
/// the loading marker before it, as far as the source column after it still fits. Under 64 columns there is no source
/// column, and the status takes the rest.
fn statusWidth(arena: Allocator, rows: []const menu.Row, width: u16) !usize {
    const start = statusStart(width);
    if (width < 64) return @as(usize, width) -| start;
    if (builtin.is_test) test_status_width_scans += 1;
    var want: usize = 22;
    for (rows) |r| {
        const marker_width = if (loads(r)) row_text.loading_marker_width else 0;
        want = @max(want, marker_width + display_width.visibleWidth(try status_words.row(arena, r.status)));
    }
    // The source column keeps its 7 columns and the 2 before them.
    const room = @as(usize, width) -| start -| (2 + 7);
    return @min(want, @max(room, 22));
}

/// Test builds only: how many times `statusWidth` read every row's status.
var test_status_width_scans: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// A server on its way to ready, to its first tools, or to a login: its status
/// shows fx's working marker.
fn loads(r: menu.Row) bool {
    return r.status.signing_in or r.status.tools_pending or r.status.state == .connecting or r.status.state == .retrying;
}

fn serverListRow(alloc: Allocator, arena: Allocator, r: menu.Row, selected: bool, width: u16, status_width: usize, marker_phase: i16) !Row {
    const show_source = width >= 64;
    // Below 16 columns the status has no room, and the name takes what the
    // row has after its indent, cut with "…".
    const name_width = @min(nameWidth(width), @as(usize, width) -| row_indent);
    const status_col = @min(statusStart(width), width);
    const source_col = status_col + status_width + 2;
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    // Like fx's other menus: gray rows, the selected one bright, no marker.
    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    try row.appendNTimes(alloc, ' ', @min(row_indent, width));
    try row_text.appendTerminalSafeSingleLine(alloc, &row, r.status.name, name_width);
    try row_text.appendSpacesToColumn(alloc, &row, status_col);
    const marker_width = if (loads(r)) try row_text.appendLoadingMarker(alloc, &row, marker_phase, status_width) else 0;
    // The marker closes its own color, so the rest of the row takes the row's again.
    if (marker_width > 0) try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    const text_width = status_width - marker_width;
    // A row says its status whole where it has room, and in fewer words where it has not. From 27 columns the
    // shortest form of a refused tool list still fits whole. Under that the row is cut like any other, and may lose
    // the word that says it.
    const shown = try status_words.fitted(arena, r.status, text_width);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, shown, text_width);
    if (show_source) {
        try row_text.appendSpacesToColumn(alloc, &row, source_col);
        try row.appendSlice(alloc, if (r.status.source == .workspace) "project" else "profile");
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// The status fact on a server's screen: its row, but only "ready" for a ready
/// server that serves its whole list, whose count is beside its tools' heading.
fn statusFact(arena: Allocator, s: menu.Row) ![]const u8 {
    if (s.status.state == .ready and !s.status.needs_login and s.status.tools_error == null) return "ready";
    return status_words.row(arena, s.status);
}

/// The status fact, behind fx's working marker while the server loads.
fn statusFactRow(alloc: Allocator, status: []const u8, server_loads: bool, marker_phase: i16, width: u16) !Row {
    if (!server_loads) return row_text.composeFactRow(alloc, "status", status, width, fact_col, "", row_indent);
    var row = try row_text.composeFactRow(alloc, "status", "", width, fact_col, "", row_indent);
    errdefer row.deinit(alloc);
    const room = @as(usize, width) -| fact_col;
    const marker_width = try row_text.appendLoadingMarker(alloc, &row, marker_phase, room);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, status, room - marker_width);
    return row;
}

/// A dim line of the screen that waits, such as `Loading tools…`, behind fx's
/// working marker.
fn loadingTextRow(alloc: Allocator, text: []const u8, marker_phase: i16, width: u16) !Row {
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    const indent = @min(row_indent, @as(usize, width));
    try row.appendNTimes(alloc, ' ', indent);
    const room = @as(usize, width) - indent;
    const marker_width = try row_text.appendLoadingMarker(alloc, &row, marker_phase, room);
    try row.appendSlice(alloc, ui_render.dim_style);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, text, room - marker_width);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// Line `line` of a server's screen below its title.
fn serverLine(alloc: Allocator, arena: Allocator, p: Projection, s: ServerScreen, line: usize, width: u16) !Row {
    const r = s.row;
    const l = s.layout;
    if (line < l.lead) {
        const facts = l.lead - 1;
        if (line >= facts) return .empty;
        if (line == 0) return row_text.composeFactRow(alloc, if (r.status.transport == .stdio) "runs" else @tagName(r.status.transport), try verbs.maskTarget(arena, r.status.transport != .stdio, r.target orelse ""), width, fact_col, "", row_indent);
        if (line == 1) return row_text.composeFactRow(alloc, "file", Projection.fileOf(r), width, fact_col, "", row_indent);
        if (line == 2) return statusFactRow(alloc, try statusFact(arena, r), loads(r), p.marker_phase, width);
        // Then the facts a server has only sometimes, in the order `fx mcp show` prints them: the tools fx left out, its
        // protocol, its error.
        var later = line - 3;
        if (try verbs.droppedText(arena, r.status)) |left_out| {
            if (later == 0) return row_text.composeFactRow(alloc, "left out", left_out, width, fact_col, "", row_indent);
            later -= 1;
        }
        if (r.status.version) |version| {
            if (later == 0) return row_text.composeFactRow(alloc, "protocol", version, width, fact_col, "", row_indent);
        }
        return row_text.composeFactRow(alloc, "error", r.status.last_error orelse "", width, fact_col, ui_render.hint_style, row_indent);
    }
    var buf: [menu.max_choices]menu.Choice = undefined;
    const cs = menu.choices(r, &buf);
    const at = line - l.lead;
    if (at < cs.len) {
        const selected = std.meta.eql(l.selected(p.state.selection), menu.Item{ .choice = at });
        const style = if (selected) ui_render.selected_completion_style else ui_render.dim_style;
        var row: Row = .empty;
        errdefer row.deinit(alloc);
        try row.appendSlice(alloc, style);
        const indent = @min(row_indent, @as(usize, width));
        try row.appendNTimes(alloc, ' ', indent);
        const room = @as(usize, width) - indent;
        // Remove and Reject ask on their own row, answers included: the
        // chosen one is bright, and ← → move between them.
        if (asksInPlace(p) and p.state.confirm.? == cs[at]) {
            try appendInPlaceConfirmation(alloc, arena, &row, p, r, cs[at], room);
            return row;
        }
        try row_text.appendSingleLineEllipsized(alloc, &row, cs[at].label(), room);
        if (width >= 56) {
            try row_text.appendSpacesToColumn(alloc, &row, 16);
            const runs = menu.commandOf(cs[at], r);
            const command = try arena.print("/mcp {s}", .{try std.mem.join(arena, " ", runs.words())});
            try row_text.appendTerminalSafeSingleLine(alloc, &row, command, @as(usize, width) -| 16);
        }
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }
    const after = at - cs.len;
    if (after == 0) return .empty;
    if (after == 1) {
        if (p.waitingAddress(r)) |url| {
            if (headingLinks(url, width)) return signInLinkRow(alloc, url, width);
            return menu_frame.composeMessageRowAt(alloc, "Waiting for the browser. Didn't open? Go to:", width, row_indent);
        }
    }
    if (after >= 2 and after < 2 + l.waiting) {
        // Where the heading can't link it: the address, wrapped, cut only
        // past `menu.max_sign_in_text_bytes`.
        const url = p.sign_in_url orelse return .empty;
        const piece = s.address[after - 2];
        var row: Row = .empty;
        errdefer row.deinit(alloc);
        try row.appendNTimes(alloc, ' ', @min(address_indent, width));
        // Below 20 columns a piece keeps its 16 columns, wider than the row
        // after its indent, so the row cuts it with "…", as an approval's
        // line is cut (`drawnRow`).
        const room = @as(usize, width) -| address_indent;
        if (room == 0) return row;
        // One link on every row of it, so a click on any opens the whole
        // address; one the screen can't link is shown unlinked.
        const linked = linksAddress(url);
        if (linked) {
            try row.appendSlice(alloc, sign_in_link_open);
            try row.appendSlice(alloc, url);
            try row.appendSlice(alloc, "\x1b\\\x1b[4m");
        }
        // The piece is drawn text already (`drawnAddress`), wrapped to the
        // row, so it is drawn as it is: encoding it again as untrusted text
        // would cut it at that encoder's byte limit, which a piece that fits
        // its columns can pass with zero-width marks.
        try row_text.appendSingleLineEllipsized(alloc, &row, piece, room);
        if (linked) try row.appendSlice(alloc, "\x1b[24m\x1b]8;;\x1b\\");
        return row;
    }
    // From Log in until the address comes, the requests before it can take seconds.
    if (after == 1 and r.status.signing_in and menu.toolsFor(r, p.tools) != .ready)
        return loadingTextRow(alloc, "Signing in…", p.marker_phase, width);
    if (after == 1) {
        const message: []const u8 = switch (menu.toolsFor(r, p.tools)) {
            .loading => return loadingTextRow(alloc, "Loading tools…", p.marker_phase, width),
            .needs_login => "Its tools show here once you log in.",
            .needs_approval => "Its tools show here once you approve it.",
            .failed => |reason| try arena.print("Its tools couldn't load: {s}", .{reason}),
            .ready => |t| if (t.len == 0)
                "It has no tools."
            else if (l.tools == 0)
                "No matching tools."
            else
                return listHeading(alloc, "Tools", width),
        };
        return menu_frame.composeMessageRowAt(alloc, message, width, row_indent);
    }
    const tools = switch (p.tools) {
        .ready => |t| t,
        else => return .empty,
    };
    const ti = after - 2 - l.waiting;
    const tool = menu.nthTool(tools, p.filter, ti) orelse return .empty;
    return toolRow(alloc, tool, std.meta.eql(l.selected(p.state.selection), menu.Item{ .tool = ti }), width, s.tool_name_width);
}

/// The question of an in-place confirmation, then its answers, after the
/// row's style and indent, in `room` columns. Below 12 columns the question
/// has no room, and the row's edge cuts the answers.
fn appendInPlaceConfirmation(alloc: Allocator, arena: Allocator, row: *Row, p: Projection, r: menu.Row, choice: menu.Choice, room: usize) !void {
    const no = p.state.answer_no;
    var answers: Row = .empty;
    try answers.appendSlice(arena, "   ");
    try answers.appendSlice(arena, if (no) ui_render.dim_style else ui_render.selected_completion_style);
    try answers.appendSlice(arena, "yes");
    try answers.appendSlice(arena, ui_render.reset_style);
    try answers.appendSlice(arena, "  ");
    try answers.appendSlice(arena, if (no) ui_render.selected_completion_style else ui_render.dim_style);
    try answers.appendSlice(arena, "no");
    try answers.appendSlice(arena, ui_render.reset_style);
    const answers_width = display_width.visibleWidthIgnoringAnsi(answers.items);
    try row_text.appendTerminalSafeSingleLine(alloc, row, try question(arena, r, choice), room -| answers_width);
    try row.appendSlice(alloc, ui_render.reset_style);
    try row_text.appendClipped(alloc, row, answers.items, @intCast(@min(room, answers_width)));
    // A cut inside an answer leaves its style open, so the row closes it as
    // every other row does.
    if (room < answers_width) try row.appendSlice(alloc, ui_render.reset_style);
}

/// A tool's row: its name in a column `name_width` wide (`toolNameWidth`),
/// cut in its middle when wider, so tools that differ only at the end stay
/// apart, then its description. Where the row ends before the description's
/// column, the name takes what the row has after its indent.
fn toolRow(alloc: Allocator, tool: menu.Tool, selected: bool, width: u16, name_width: usize) !Row {
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    const description_col = row_indent + name_width + tool_name_gap;
    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    try row.appendNTimes(alloc, ' ', @min(row_indent, width));
    try row_text.appendTerminalSafeSingleLineMiddleEllipsized(alloc, &row, tool.name, @min(name_width, @as(usize, width) -| row_indent));
    try row_text.appendSpacesToColumn(alloc, &row, @min(description_col, width));
    try row_text.appendTerminalSafeSingleLine(alloc, &row, tool.description, @as(usize, width) -| description_col);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn serverRow(alloc: Allocator, arena: Allocator, p: Projection, s: ServerScreen, index: u16, width: u16, row_count: u16) !Row {
    if (index == 0) return title(alloc, s.row.status.name, width);
    const l = s.layout;
    // A filter typed since the last key can leave fewer items than the
    // selection's place: the layout reads the selection where the menu's
    // next key finds it (`Layout.selected`, `Layout.position`).
    const window: usize = row_count - 1;
    if (l.lines() <= window) return serverLine(alloc, arena, p, s, index - 1, width);
    const v = scrolled(p.state, l, window);
    const slot: usize = index - 1;
    if (slot < v.lines) return serverLine(alloc, arena, p, s, v.top + slot, width);
    if (slot == v.lines and v.below > 0) return menu_frame.composeMessageRowAt(alloc, try arena.print("↓ {d} more", .{v.below}), width, row_indent);
    return .empty;
}

const Scrolled = struct { top: usize, lines: usize, below: usize };

/// What a scrolled server screen shows in `window` rows: the menu's logic
/// keeps the selection in view for its `State.window`, and a panel that
/// shrank since the last move moves the view itself until the next one.
fn scrolled(state: menu.State, l: menu.Layout, window: usize) Scrolled {
    const top = l.scrollTop(state.top, state.selection, window);
    var lines = window;
    if (top + lines < l.lines()) lines = l.shownIn(window);
    lines = @min(lines, l.lines() - top);
    return .{ .top = top, .lines = lines, .below = l.lines() - top - lines };
}

const ConfirmLine = struct { text: []const u8, style: enum { question, detail, target } };

/// The confirmation's lines below the title: a blank, the question, and what
/// it means. The question and an approval's target are wrapped as the rows
/// draw them, terminal safe (`drawnText`), at spaces to the panel's width, so
/// a control byte or a bidi override, drawn as a visible escape several
/// columns wide, cannot push the rest of a line past the row's `…`; only
/// below 20 columns does a line end in `…`. A panel too short for every line
/// ends in a row that says how many it hides (`confirmRowFrom`). The drawn
/// question and target are in the allocator `init` got.
const Confirm = struct {
    notice: []const u8 = "",
    question: []const u8 = "",
    detail: []const u8 = "",
    target: []const u8 = "",
    question_cols: usize = 16,
    target_cols: usize = 16,
    blank: bool = false,

    fn init(out: *Confirm, alloc: Allocator, p: Projection, r: menu.Row, width: u16) !void {
        out.* = .{};
        const c = p.state.confirm orelse return;
        out.blank = true;
        out.question_cols = @max(@as(usize, width) -| row_indent, 16);
        out.target_cols = @max(@as(usize, width) -| 4, 16);
        const name = r.status.name;
        var asked_buf: [512]u8 = undefined;
        const asked = switch (c) {
            .remove => std.mem.print(&asked_buf, "Remove {s} from {s}?", .{ name, Projection.fileOf(r) }),
            .approve => std.mem.print(&asked_buf, "Approve {s} for this project? It {s}:", .{ name, if (r.status.transport == .stdio) "runs" else "connects to" }),
            .reject => std.mem.print(&asked_buf, "Reject {s}? fx won't start it in this project.", .{name}),
            .login, .logout => std.mem.print(&asked_buf, "{s} {s}?", .{ c.label(), name }),
        } catch "Are you sure?";
        out.question = try drawnText(alloc, asked);
        if (c == .approve and r.status.approval_changed) out.notice = try verbs.formatChangedServer(alloc, name);
        switch (c) {
            .remove => if (r.status.signed_in) {
                out.detail = "Its saved login is deleted too.";
            },
            .approve => {
                out.target = try drawnText(alloc, try verbs.maskTarget(alloc, r.status.transport != .stdio, r.target orelse ""));
                if (r.status.meta) |m| out.detail = try drawnText(alloc, m);
            },
            else => {},
        }
    }

    fn next(c: *Confirm) ?ConfirmLine {
        if (c.blank) {
            c.blank = false;
            return .{ .text = "", .style = .detail };
        }
        if (c.notice.len > 0) return .{ .text = nextWrapped(&c.notice, c.question_cols), .style = .question };
        if (c.question.len > 0) return .{ .text = nextWrapped(&c.question, c.question_cols), .style = .question };
        if (c.target.len > 0) return .{ .text = nextWrapped(&c.target, c.target_cols), .style = .target };
        if (c.detail.len > 0) return .{ .text = nextWrapped(&c.detail, c.question_cols), .style = .detail };
        return null;
    }
};

/// `raw` terminal safe, as `row_text.appendTerminalSafeSingleLine` encodes it
/// but whole, with no byte limit: control bytes, invalid UTF-8 and
/// non-printing characters as visible escapes, and each run of whitespace as
/// one space. The rows draw it as it is (`drawnRow`).
fn drawnText(alloc: Allocator, raw: []const u8) ![]const u8 {
    const encoded = try text_utils.encodeTerminalSafeInline(alloc, raw, std.math.maxInt(usize));
    return encoded.bytes;
}

/// Takes the next line of at most `cols` columns off `rest`, drawn text, as
/// `display_width.wrapCutIgnoringAnsi` cuts it: at its last space that fits,
/// never inside a character, keeping a word that ends right before a space,
/// with no space at its end. A unit wider than `cols` takes a line alone. A
/// cut inside a word moves back to the start of a visible escape it would
/// split, so `\x01` never shows as `\x0` and `1`. Rows of only zero-width
/// characters go with the break next to them (`display_width.zeroWidthRowsLenAtLineStart`).
fn nextWrapped(rest: *[]const u8, cols: usize) []const u8 {
    // After a break the rest has none left, so this skips only at the start.
    const text = rest.*[display_width.zeroWidthRowsLenAtLineStart(rest.*, cols)..];
    var line = display_width.wrapCutIgnoringAnsi(text, cols);
    if (line.len == 0) line = text[0..display_width.displayUnitAt(text, 0).byte_len];
    if (line.len < text.len and text[line.len] != ' ') line = text[0..escapeStartBefore(text, line.len)];
    const after = std.mem.trimStart(u8, text[line.len..], " ");
    rest.* = after[display_width.zeroWidthRowsLenAfterBreak(after, cols)..];
    return line;
}

/// `cut`, or the start of the visible escape (`\xNN` or `\u{N}`, as
/// `text_utils.encodeTerminalSafe` writes them) that `cut` falls inside,
/// when that escape does not start the text.
fn escapeStartBefore(text: []const u8, cut: usize) usize {
    const longest_escape = "\\u{10ffff}".len;
    var start = cut -| (longest_escape - 1);
    while (start < cut) : (start += 1) {
        if (start > 0 and start + escapeLen(text[start..]) > cut) return start;
    }
    return cut;
}

fn escapeLen(text: []const u8) usize {
    if (text.len >= 4 and std.mem.startsWith(u8, text, "\\x") and std.ascii.isHex(text[2]) and std.ascii.isHex(text[3])) return 4;
    if (!std.mem.startsWith(u8, text, "\\u{")) return 0;
    const close = std.mem.findScalar(u8, text[0..@min(text.len, "\\u{10ffff}".len)], '}') orelse return 0;
    return close + 1;
}

/// How many lines the confirmation has below the title.
fn confirmLineCount(alloc: Allocator, p: Projection, r: menu.Row, width: u16) !usize {
    var confirm: Confirm = undefined;
    try confirm.init(alloc, p, r, width);
    var n: usize = 0;
    while (confirm.next()) |_| n += 1;
    return n;
}

/// Test builds only: how many times `confirmLines` prepared a confirmation.
var test_confirm_builds: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// The confirmation's lines below the title, in `arena`; none when no server
/// is open.
fn confirmLines(arena: Allocator, p: Projection, width: u16) ![]const ConfirmLine {
    const r = p.openRow() orelse return &.{};
    if (builtin.is_test) test_confirm_builds += 1;
    var confirm: Confirm = undefined;
    try confirm.init(arena, p, r, width);
    var lines: std.ArrayList(ConfirmLine) = .empty;
    while (confirm.next()) |line| try lines.append(arena, line);
    return lines.items;
}

/// Row `index` of the confirmation whose lines below the title are `lines`.
fn confirmRowFrom(alloc: Allocator, arena: Allocator, p: Projection, lines: []const ConfirmLine, index: u16, width: u16, row_count: u16) !Row {
    const r = p.openRow() orelse return .empty;
    const total = lines.len;
    // A panel too short for every line gives its last row, the title's when
    // that is the only one, to how many lines it hides, never the blank.
    if (1 + total > row_count and index + 1 == row_count) {
        const shown = row_count -| 2;
        const hidden = total - 1 - (shown -| 1);
        return menu_frame.composeMessageRowAt(alloc, try arena.print("⋯ {d} {s} hidden · resize to review", .{ hidden, if (hidden == 1) "line" else "lines" }), width, row_indent);
    }
    // The confirmation hides the server's facts, so its title keeps the status.
    if (index == 0) return title(alloc, try arena.print("{s} · {s}", .{ r.status.name, try statusFact(arena, r) }), width);
    if (index > lines.len) return .empty;
    const line = lines[index - 1];
    return switch (line.style) {
        .question => drawnRow(alloc, line.text, width, ui_render.subtitle_style, row_indent),
        .detail => drawnRow(alloc, line.text, width, ui_render.dim_style, row_indent),
        .target => drawnRow(alloc, line.text, width, "", 4),
    };
}

/// One confirmation line, indented. The line is drawn text already
/// (`drawnText`), wrapped to its row, so it is drawn as it is: encoding it
/// again as untrusted text (`row_text.composeTextRow`) would cut it at that
/// encoder's byte limit, and a line that fits its columns can pass that limit
/// with zero-width characters, which hid the command after them behind
/// "...". Only below 20 columns, where a line is wider than its row, does it
/// end in "…".
fn drawnRow(alloc: Allocator, text: []const u8, width: u16, style: []const u8, indent: usize) !Row {
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, style);
    if (indent > 0) try row.appendNTimes(alloc, ' ', @min(indent, width));
    try row_text.appendSingleLineEllipsized(alloc, &row, text, @as(usize, width) -| indent);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// Remove and Reject ask on the server's own screen, on the choice's row, so
/// the panel keeps its size. An approval keeps its screen, which may take the
/// terminal's height to show everything it trusts (`maxInlineRows`).
fn asksInPlace(p: Projection) bool {
    const c = p.state.confirm orelse return false;
    return c.asksOnRow();
}

/// fx's hint line for where the menu is, widest first.
pub fn hintVariants(p: Projection) []const []const u8 {
    return switch (p.state.screen) {
        .list => if (shownServerCount(p) == 0) &.{"esc close"} else &.{ "↑↓ navigate     enter open     esc close", "↑↓ move  enter open  esc", "enter open  esc close", "enter esc" },
        .confirm => if (asksInPlace(p)) &in_place_question_hints else &.{ "enter confirm     esc cancel", "enter confirm  esc cancel", "enter esc" },
        .server => serverHints(p),
    };
}

/// The hint line while Remove or Reject asks on its row: ← and → choose yes
/// or no, Enter confirms the answer chosen, and Esc cancels. ↑ and ↓ do
/// nothing there (`menu.press`), so the line never offers them.
const in_place_question_hints = [_][]const u8{
    "←→ choose     enter confirm     esc cancel",
    "←→ choose  enter confirm  esc cancel",
    "←→ choose  enter  esc",
    "←→ enter esc",
};

/// The servers the list shows after the composer's filter.
fn shownServerCount(p: Projection) usize {
    return menu.listKeeps(p.rows, p.filter).count();
}

fn serverHints(p: Projection) []const []const u8 {
    const r = p.openRow() orelse return &.{"esc back"};
    const on_choice = if (p.layout(r).selected(p.state.selection)) |item| item == .choice else false;
    if (!on_choice) return &.{ "↑↓ navigate     esc back", "↑↓ move  esc back", "esc" };
    return &.{ "↑↓ navigate     enter run     esc back", "↑↓ move  enter run  esc", "enter run  esc back", "enter esc" };
}

/// The question Remove or Reject asks on its row. The row draws it terminal
/// safe, so a name of any bytes stays inert.
fn question(arena: Allocator, r: menu.Row, c: menu.Choice) ![]const u8 {
    const name = r.status.name;
    return switch (c) {
        .remove => if (r.status.signed_in)
            arena.print("Remove {s} and its login from {s}?", .{ name, Projection.fileOf(r) })
        else
            arena.print("Remove {s} from {s}?", .{ name, Projection.fileOf(r) }),
        else => arena.print("Reject {s}? fx won't start it in this project.", .{name}),
    };
}

const testing = std.testing;

const host_runtime = @import("../../core/mcp_host/runtime.zig");

fn testStatus(name: []const u8, state: host_runtime.State) host_runtime.Status {
    return .{ .name = name, .source = .profile, .transport = .http, .state = state };
}

fn render(p: Projection, width: u16) ![]u8 {
    return renderIn(p, width, max_inline_rows);
}

fn renderIn(p: Projection, width: u16, budget: u16) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    const rows = try menuRowCount(testing.allocator, p, width, budget);
    const drawn = try composeRows(testing.allocator, p, width, rows);
    defer {
        for (drawn) |*row| row.deinit(testing.allocator);
        testing.allocator.free(drawn);
    }
    for (drawn) |row| {
        try testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        try out.writer.print("{s}\n", .{try stripped(row.items)});
    }
    return out.toOwnedSlice();
}

var strip_buf: [4096]u8 = undefined;

fn stripped(styled: []const u8) ![]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < styled.len) {
        // A link: OSC up to its ST.
        if (std.mem.startsWith(u8, styled[i..], "\x1b]")) {
            i = if (std.mem.find(u8, styled[i..], "\x1b\\")) |end| i + end + 2 else styled.len;
            continue;
        }
        if (styled[i] == 0x1b) {
            while (i < styled.len and styled[i] != 'm') i += 1;
            i += 1;
            continue;
        }
        strip_buf[n] = styled[i];
        n += 1;
        i += 1;
    }
    return std.mem.trimEnd(u8, strip_buf[0..n], " ");
}

test "the list is fx's picker: a title, rows with status and source, and a filter" {
    var linear = testStatus("linear", .failed);
    linear.needs_login = true;
    var ctx = testStatus("context7", .ready);
    ctx.tools = 2;
    var docs = testStatus("docs", .waiting_for_approval);
    docs.source = .workspace;
    docs.transport = .stdio;
    const rows = [_]menu.Row{ .{ .status = linear }, .{ .status = ctx }, .{ .status = docs } };
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    const text = try render(p, 88);
    defer testing.allocator.free(text);
    // The servers that need the user come first, under their own heading;
    // the ones that work follow. A filter keeps the list's height.
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  Needs attention
        \\  docs                    waiting for approval    project
        \\  linear                  needs login             profile
        \\
        \\  context7                ready · 2 tools         profile
        \\
    , text);

    p.filter = "LIN";
    const filtered = try render(p, 88);
    defer testing.allocator.free(filtered);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  Needs attention
        \\  linear                  needs login             profile
        \\
        \\
        \\
        \\
    , filtered);

    p.filter = "";
    p.notes = 1;
    const narrow = try render(p, 48);
    defer testing.allocator.free(narrow);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  Needs attention
        \\  docs          waiting for approval
        \\  linear        needs login
        \\
        \\  context7      ready · 2 tools
        \\  1 config note: /mcp list shows it
        \\
    , narrow);
    try testing.expectEqualStrings("↑↓ navigate     enter open     esc close", hintVariants(p)[0]);
}

test "a long list scrolls to a selection below the servers that need attention" {
    var rows: [14]menu.Row = undefined;
    var names: [14][8]u8 = undefined;
    for (&rows, &names, 0..) |*r, *n, i| {
        var s = testStatus(try std.mem.print(n, "srv{d:0>2}", .{i}), .ready);
        s.needs_login = i >= 8;
        r.* = .{ .status = s };
    }
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    var buf: [14]menu.Row = undefined;
    // It opens on the first that needs attention, under its heading.
    const first = try render(p, 88);
    defer testing.allocator.free(first);
    try testing.expect(std.mem.startsWith(u8, first, "MCP servers\n\n  Needs attention\n  srv08 "));
    for (0..13) |_| _ = menu.press(&p.state, menu.viewOf(&p.state, &rows, "", .loading, &buf), .down);
    try testing.expectEqualStrings("srv07", p.state.selectedName());
    try testing.expectEqual(max_inline_rows, try menuRowCount(testing.allocator, p, 88, max_inline_rows));
    const text = try render(p, 88);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "  Needs attention\n") == null);
    const last = std.mem.trimEnd(u8, text, "\n");
    try testing.expect(std.mem.startsWith(u8, last[(std.mem.findScalarLast(u8, last, '\n') orelse 0) + 1 ..], "  srv07 "));
}

/// The server the list draws selected, as `composeRows` draws it.
fn drawnSelection(p: Projection, width: u16) ![]const u8 {
    const rows = try composeRows(testing.allocator, p, width, try menuRowCount(testing.allocator, p, width, max_inline_rows));
    defer {
        for (rows) |*row| row.deinit(testing.allocator);
        testing.allocator.free(rows);
    }
    for (rows) |row| {
        // A server's row opens with its style; the heading opens with its indent.
        if (!std.mem.startsWith(u8, row.items, ui_render.selected_completion_style)) continue;
        const text = try stripped(row.items);
        const name = std.mem.trimStart(u8, text, " ");
        for (p.rows) |r| {
            if (std.mem.startsWith(u8, name, r.status.name) and (name.len == r.status.name.len or name[r.status.name.len] == ' ')) return r.status.name;
        }
    }
    return error.NoSelectedRow;
}

test "past 256 servers, the row the list draws selected is the one Enter opens" {
    // In config order s000 to s255, then aaa, which sorts first.
    const count = 257;
    const rows = try testing.allocator.alloc(menu.Row, count);
    defer testing.allocator.free(rows);
    const names = try testing.allocator.alloc([4]u8, count);
    defer testing.allocator.free(names);
    for (rows, names, 0..) |*r, *n, i| {
        const name = if (i == count - 1) "aaa" else try std.mem.print(n, "s{d:0>3}", .{i});
        r.* = .{ .status = testStatus(name, .waiting_for_approval) };
    }
    // The keys see every server, as `hostMenuKey` does.
    const keys_buf = try testing.allocator.alloc(menu.Row, count);
    defer testing.allocator.free(keys_buf);
    var p: Projection = .{ .rows = rows };
    for ([_]usize{ 0, 1, 255 }) |downs| {
        menu.open(&p.state);
        for (0..downs) |_| _ = menu.press(&p.state, menu.viewOf(&p.state, rows, "", .loading, keys_buf), .down);
        const drawn = try drawnSelection(p, 88);
        var state = p.state;
        const opened = switch (menu.press(&state, menu.viewOf(&state, rows, "", .loading, keys_buf), .enter)) {
            .open => |name| name,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqualStrings(opened, drawn);
    }
    // The list counts, shows, and blinks every server the filter keeps.
    menu.open(&p.state);
    p.filter = "aaa";
    try testing.expectEqualStrings("aaa", try drawnSelection(p, 88));
    try testing.expectEqualStrings("↑↓ navigate     enter open     esc close", hintVariants(p)[0]);
    p.filter = "";
    try testing.expect(!p.showsLoading());
    rows[count - 1].status.state = .connecting;
    try testing.expect(p.showsLoading());
}

test "the list's height counts every server's lines without allocating" {
    // Every third server needs attention: s000, s003, and on to s297.
    const count = 300;
    var rows: [count]menu.Row = undefined;
    var names: [count][4]u8 = undefined;
    for (&rows, &names, 0..) |*r, *n, i| {
        r.* = .{ .status = testStatus(try std.mem.print(n, "s{d:0>3}", .{i}), if (i % 3 == 0) .waiting_for_approval else .ready) };
    }
    const Case = struct { rows: []const menu.Row, height: u16 };
    const cases = [_]Case{
        // The title, its gap, the heading, and the server.
        .{ .rows = rows[0..1], .height = 4 },
        .{ .rows = rows[1..3], .height = 4 },
        // The heading and the blank line between the groups.
        .{ .rows = &rows, .height = 2 + count + 2 },
    };
    for (cases) |case| {
        // A filter never shrinks the list.
        var p: Projection = .{ .rows = case.rows, .filter = "s1" };
        menu.open(&p.state);
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
        try testing.expectEqual(case.height, try menuRowCount(failing.allocator(), p, 88, 400));
        try testing.expectEqual(@as(usize, 0), failing.allocations);
    }
}

test "a frame measures the status column once for all its rows" {
    const count = 20;
    var rows: [count]menu.Row = undefined;
    var names: [count][3]u8 = undefined;
    for (&rows, &names, 0..) |*r, *n, i| r.* = .{ .status = testStatus(try std.mem.print(n, "s{d:0>2}", .{i}), .ready) };
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    test_status_width_scans = 0;
    const drawn = try composeRows(testing.allocator, p, 88, max_inline_rows);
    defer {
        for (drawn) |*row| row.deinit(testing.allocator);
        testing.allocator.free(drawn);
    }
    try testing.expectEqual(@as(usize, 1), test_status_width_scans);
}

test "an idle server's row and screen say its saved login, as fx mcp list does" {
    var plain = testStatus("plain", .idle);
    plain.signed_in = true;
    const rows = [_]menu.Row{.{ .status = plain }};
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    const text = try render(p, 88);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  plain                   idle · saved login      profile
        \\
    , text);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("idle · saved login", try statusFact(arena.allocator(), rows[0]));
    var ready = testStatus("ready", .ready);
    ready.tools = 3;
    try testing.expectEqualStrings("ready", try statusFact(arena.allocator(), .{ .status = ready }));
    // A ready server whose newest tool list fx refused says so on its screen, and in its row.
    ready.tools_error = "a field is written twice";
    try testing.expectEqualStrings("ready · 3 tools · newer list refused", try statusFact(arena.allocator(), .{ .status = ready }));
    ready.tools = 0;
    try testing.expectEqualStrings("ready · tool list refused", try statusFact(arena.allocator(), .{ .status = ready }));
}

test "the list and the screen of a server say its status in the words of status_words.row, for every state" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]host_runtime.State{ .idle, .connecting, .ready, .retrying, .failed }) |state| {
        for ([_]bool{ false, true }) |held| {
            var s = testStatus("any", state);
            s.signed_in = held;
            const row: menu.Row = .{ .status = s };
            const want = try status_words.row(arena.allocator(), s);
            const rows = [_]menu.Row{row};
            var p: Projection = .{ .rows = &rows };
            menu.open(&p.state);
            const shown = try render(p, 88);
            defer testing.allocator.free(shown);
            try testing.expect(std.mem.find(u8, shown, want) != null);
            if (state != .ready) try testing.expectEqualStrings(want, try statusFact(arena.allocator(), row));
        }
    }
}

test "a refused tool list shows whole in the list where the row has room, and in short words where it has not" {
    var none = testStatus("none", .ready);
    none.tools_error = "a field is written twice";
    var older = testStatus("older", .ready);
    older.tools = 3;
    older.tools_error = "a field is written twice";
    const plain = testStatus("plain", .idle);
    const rows = [_]menu.Row{ .{ .status = none }, .{ .status = older }, .{ .status = plain } };
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);

    // Where the source column still fits after it, from 66 columns here, the status column widens to the longest of
    // them, for every row, and the source column follows.
    for ([_]u16{ 66, 80, 88 }) |width| {
        const text = try render(p, width);
        defer testing.allocator.free(text);
        try testing.expect(std.mem.find(u8, text, "ready · tool list refused") != null);
        try testing.expect(std.mem.find(u8, text, "ready · 3 tools · newer list refused") != null);
        try testing.expect(std.mem.find(u8, text, "\u{2026}") == null);
        var source_at: ?usize = null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const at = std.mem.find(u8, line, "profile") orelse continue;
            const column = try std.unicode.utf8CountCodepoints(line[0..at]);
            try testing.expectEqual(source_at orelse column, column);
            source_at = column;
        }
        try testing.expect(source_at != null);
    }

    // Where the row has no room for the whole status, the short words stay, and the cut never takes them.
    const narrow = try render(p, 40);
    defer testing.allocator.free(narrow);
    try testing.expect(std.mem.find(u8, narrow, "tool list refused") != null);
    try testing.expect(std.mem.find(u8, narrow, "ready · 3 tools") == null);
    try testing.expect(std.mem.find(u8, narrow, "newer list refused") != null);
    try testing.expect(std.mem.find(u8, narrow, "\u{2026}") == null);

    // A filter that keeps no long row takes the column back to its 22.
    p.filter = "plain";
    const filtered = try render(p, 88);
    defer testing.allocator.free(filtered);
    try testing.expectEqualStrings("  plain                   idle                    profile", rowOfServer(filtered, "plain").?);

    // A view with no long row keeps its 22 columns.
    const quiet = [_]menu.Row{.{ .status = plain }};
    var q: Projection = .{ .rows = &quiet };
    menu.open(&q.state);
    const unchanged = try render(q, 88);
    defer testing.allocator.free(unchanged);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  plain                   idle                    profile
        \\
    , unchanged);
}

/// The line of the list that is the row of server `name`.
fn rowOfServer(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const bare = std.mem.trimStart(u8, std.mem.trimStart(u8, line, "\u{203a} "), " ");
        if (std.mem.startsWith(u8, bare, name)) return line;
    }
    return null;
}

test "a refused or unavailable tool list fits its row at 30, 33, 60 and 200 columns, with the word that says it whole" {
    var none = testStatus("none", .ready);
    none.tools_error = "the server answered the list with HTTP 403";
    var older = testStatus("older", .ready);
    older.tools = 3;
    older.tools_error = "the server answered the list with HTTP 403";
    var wait = testStatus("wait", .ready);
    wait.tools_error = "the server answered the list with HTTP 503, which is temporary";
    wait.tools_unavailable = 503;
    var later = wait;
    later.tools = 3;
    later.name = "later";
    const rows = [_]menu.Row{ .{ .status = none }, .{ .status = older }, .{ .status = wait }, .{ .status = later } };
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);

    const Say = struct { name: []const u8, says: []const u8 };
    const cases = [_]struct { width: u16, say: [4]Say }{
        // The status column is 14 wide at 30 and 17 at 33: a row says its kind in fewer words, and never in a cut one.
        .{ .width = 30, .say = .{ .{ .name = "none", .says = "list refused" }, .{ .name = "older", .says = "list refused" }, .{ .name = "wait", .says = "unavailable" }, .{ .name = "later", .says = "unavailable" } } },
        .{ .width = 33, .say = .{ .{ .name = "none", .says = "tool list refused" }, .{ .name = "older", .says = "list refused" }, .{ .name = "wait", .says = "unavailable (503)" }, .{ .name = "later", .says = "unavailable (503)" } } },
        .{ .width = 60, .say = .{ .{ .name = "none", .says = "ready · tool list refused" }, .{ .name = "older", .says = "newer list refused" }, .{ .name = "wait", .says = "ready · tool list unavailable (HTTP 503)" }, .{ .name = "later", .says = "newer list unavailable (HTTP 503)" } } },
        .{ .width = 200, .say = .{ .{ .name = "none", .says = "ready · tool list refused" }, .{ .name = "older", .says = "ready · 3 tools · newer list refused" }, .{ .name = "wait", .says = "ready · tool list unavailable (HTTP 503)" }, .{ .name = "later", .says = "ready · 3 tools · newer list unavailable (HTTP 503)" } } },
    };
    for (cases) |case| {
        const text = try render(p, case.width);
        defer testing.allocator.free(text);
        for (case.say) |one| {
            const line = rowOfServer(text, one.name) orelse return error.TestExpectedRow;
            // A row that does not say it fails by showing the words it should have had next to the row it had.
            if (std.mem.find(u8, line, one.says) == null) return testing.expectEqualStrings(one.says, line);
            try testing.expect(std.mem.find(u8, line, "\u{2026}") == null);
            try testing.expect(try std.unicode.utf8CountCodepoints(line) <= case.width);
        }
    }
}

test "a refused or unavailable tool list is cut inside the row at 20 and 25 columns, where its words do not fit" {
    var none = testStatus("none", .ready);
    none.tools_error = "the server answered the list with HTTP 403";
    var wait = testStatus("wait", .ready);
    wait.tools_error = "the server answered the list with HTTP 503, which is temporary";
    wait.tools_unavailable = 503;
    const rows = [_]menu.Row{ .{ .status = none }, .{ .status = wait } };
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);

    for ([_]u16{ 20, 25 }) |width| {
        const text = try render(p, width);
        defer testing.allocator.free(text);
        // Both rows are there, and no line of the picker is wider than the terminal.
        try testing.expect(rowOfServer(text, "none") != null);
        try testing.expect(rowOfServer(text, "wait") != null);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| try testing.expect(try std.unicode.utf8CountCodepoints(line) <= width);
    }
}

test "a server's screen: facts, choices with their commands, then tools" {
    var gh = testStatus("github", .ready);
    gh.signed_in = true;
    gh.tools = 2;
    gh.version = "2025-11-25";
    const rows = [_]menu.Row{.{ .status = gh, .target = "https://api.githubcopilot.com/mcp/" }};
    const tools = [_]menu.Tool{ .{ .name = "create_issue", .description = "Create a new issue." }, .{ .name = "search_code", .description = "Search for code." } };
    var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &tools } };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const text = try render(p, 88);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\github
        \\
        \\  http      https://api.githubcopilot.com/mcp/
        \\  file      ~/.fx/mcp.json
        \\  status    ready
        \\  protocol  2025-11-25
        \\
        \\  Log out       /mcp logout github
        \\  Remove        /mcp remove --global github
        \\
        \\  Tools
        \\  create_issue          Create a new issue.
        \\  search_code           Search for code.
        \\
    , text);
    // On a tool, Enter does nothing, so the hint doesn't offer it.
    p.state.selection = .{ .region = .tool };
    try testing.expectEqualStrings("↑↓ navigate     esc back", hintVariants(p)[0]);
}

test "Remove on a server's screen shows the command it runs, with the file it edits" {
    // `/mcp remove NAME` alone refuses a name that both files define, so
    // the row names the file its server comes from, as the menu runs it.
    var proj = testStatus("proj", .ready);
    proj.source = .workspace;
    const rows = [_]menu.Row{.{ .status = proj, .target = "https://p/mcp" }};
    var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &.{} } };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const text = try render(p, 88);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "\n  Reject        /mcp reject proj\n") != null);
    try testing.expect(std.mem.find(u8, text, "\n  Remove        /mcp remove --project proj\n") != null);
}

test "a tool filter on a server's screen keeps the panel's height" {
    var gh = testStatus("github", .ready);
    gh.tools = 4;
    const rows = [_]menu.Row{.{ .status = gh, .target = "https://h/mcp" }};
    const tools = [_]menu.Tool{
        .{ .name = "create_issue", .description = "" },
        .{ .name = "search_code", .description = "" },
        .{ .name = "list_issues", .description = "" },
        .{ .name = "get_file", .description = "" },
    };
    var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &tools } };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const full = try menuRowCount(testing.allocator, p, 88, max_inline_rows);
    for ([_][]const u8{ "issue", "get", "nothing-matches" }) |filter| {
        p.filter = filter;
        try testing.expectEqual(full, try menuRowCount(testing.allocator, p, 88, max_inline_rows));
        const text = try render(p, 88);
        defer testing.allocator.free(text);
        try testing.expect(std.mem.find(u8, text, "create_issue") == null or std.mem.eql(u8, filter, "issue"));
    }
}

test "a tool filter that keeps no tool, or waits for the tools, draws nothing selected and offers no Enter" {
    const rows = [_]menu.Row{.{ .status = testStatus("fixture", .ready), .target = "https://h/mcp" }};
    const tools = [_]menu.Tool{.{ .name = "echo", .description = "Echo text" }};
    for ([_]menu.Tools{ .{ .ready = &tools }, .loading }) |listed| {
        var p: Projection = .{ .rows = &rows, .tools = listed };
        menu.open(&p.state);
        _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
        p.filter = if (listed == .ready) "zzz" else "echo";
        menu.filterChanged(&p.state, .{ .rows = &rows, .open = rows[0], .layout = p.layout(rows[0]) });
        _ = menu.settle(&p.state, .{ .rows = &rows, .open = rows[0], .layout = p.layout(rows[0]) });
        const drawn = try composeRows(testing.allocator, p, 88, try menuRowCount(testing.allocator, p, 88, max_inline_rows));
        defer {
            for (drawn) |*row| row.deinit(testing.allocator);
            testing.allocator.free(drawn);
        }
        var removes: usize = 0;
        for (drawn) |row| {
            if (std.mem.find(u8, row.items, "Remove") == null) continue;
            removes += 1;
            try testing.expect(!std.mem.startsWith(u8, row.items, ui_render.selected_completion_style));
        }
        try testing.expectEqual(@as(usize, 1), removes);
        try testing.expectEqualStrings("↑↓ navigate     esc back", hintVariants(p)[0]);
    }
}

test "on a short panel, a tool filter that keeps no tool, or waits for the tools, still shows why" {
    const servers = [_]struct { row: menu.Row, budgets: []const u16 }{
        .{ .row = .{ .status = testStatus("fixture", .ready), .target = "https://h/mcp" }, .budgets = &.{ 3, 4, 5, 6, 8 } },
    };
    const tools = [_]menu.Tool{.{ .name = "echo", .description = "Echo text" }};
    const cases = [_]struct { tools: menu.Tools, filter: []const u8, shows: []const u8 }{
        .{ .tools = .{ .ready = &tools }, .filter = "zzz", .shows = "  No matching tools.\n" },
        .{ .tools = .loading, .filter = "echo", .shows = "Loading tools…\n" },
        .{ .tools = .{ .ready = &tools }, .filter = "echo", .shows = "  echo " },
    };
    for (servers) |server| {
        const rows = [_]menu.Row{server.row};
        for (cases) |case| {
            for (server.budgets) |budget| {
                var p: Projection = .{ .rows = &rows, .tools = case.tools };
                menu.open(&p.state);
                _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
                p.state.window = serverWindow(budget);
                p.filter = case.filter;
                const l = menu.serverLayout(rows[0], p.tools, p.filter, p.state.window);
                try testing.expect(l.lines() > l.window);
                menu.filterChanged(&p.state, .{ .rows = &rows, .open = rows[0], .layout = l });
                _ = menu.settle(&p.state, .{ .rows = &rows, .open = rows[0], .layout = l });
                const text = try renderIn(p, 88, budget);
                defer testing.allocator.free(text);
                try testing.expect(std.mem.find(u8, text, case.shows) != null);
                // Only the row kept for what's below stays blank.
                try testing.expect(!std.mem.endsWith(u8, text, "\n\n\n"));
                // The panel scrolls the lines as the menu's next key finds them.
                try testing.expectEqual(p.state.top, scrolled(p.state, l, p.state.window).top);
            }
        }
    }
}

test "on a short panel, Remove and the question it asks on its row stay in view" {
    const rows = [_]menu.Row{.{ .status = testStatus("github", .ready), .target = "https://h/mcp" }};
    const tools = [_]menu.Tool{ .{ .name = "create_issue", .description = "" }, .{ .name = "search_code", .description = "" } };
    for ([_]u16{ 3, 4, 5, 6, 7 }) |budget| {
        var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &tools } };
        menu.open(&p.state);
        _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
        p.state.window = serverWindow(budget);
        const l = menu.serverLayout(rows[0], p.tools, p.filter, p.state.window);
        try testing.expect(l.lines() > l.window);
        const view: menu.View = .{ .rows = &rows, .open = rows[0], .layout = l };
        _ = menu.press(&p.state, view, .down);
        _ = menu.press(&p.state, view, .up);
        const selected = try renderIn(p, 88, budget);
        defer testing.allocator.free(selected);
        try testing.expect(std.mem.find(u8, selected, "  Remove ") != null);
        try testing.expectEqual(menu.Effect.none, menu.press(&p.state, view, .enter));
        try testing.expectEqual(menu.Screen.confirm, p.state.screen);
        const asked = try renderIn(p, 88, budget);
        defer testing.allocator.free(asked);
        try testing.expect(std.mem.find(u8, asked, "yes  no\n") != null);
    }
}

test "a server's screen says what fx left out of its tool list, between its status and its protocol" {
    var gh = testStatus("github", .ready);
    gh.tools = 2;
    gh.version = "2025-11-25";
    gh.dropped.add(.repeated_field, 1);
    const rows = [_]menu.Row{.{ .status = gh, .target = "https://h/mcp" }};
    const tools = [_]menu.Tool{ .{ .name = "create_issue", .description = "Create a new issue." }, .{ .name = "search_code", .description = "Search for code." } };
    var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &tools } };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    // The fact is one more line before the blank that ends the facts.
    try testing.expectEqual(@as(usize, 6), p.layout(rows[0]).lead);
    const text = try render(p, 88);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text,
        \\github
        \\
        \\  http      https://h/mcp
        \\  file      ~/.fx/mcp.json
        \\  status    ready
        \\  left out  1 tool: a field is written twice
        \\  protocol  2025-11-25
        \\
        \\
    ));
    // A name written with an escape has its own words on the same line.
    var escaped = gh;
    escaped.dropped = .{};
    escaped.dropped.add(.escaped_name, 2);
    const escaped_rows = [_]menu.Row{.{ .status = escaped, .target = "https://h/mcp" }};
    var e: Projection = .{ .rows = &escaped_rows, .tools = .{ .ready = &tools } };
    menu.open(&e.state);
    _ = menu.press(&e.state, .{ .rows = &escaped_rows }, .enter);
    const escaped_text = try render(e, 88);
    defer testing.allocator.free(escaped_text);
    try testing.expect(std.mem.find(u8, escaped_text, "  left out  2 tools: a name is written with an escape\n") != null);
    // A server that left nothing out has no such line, and its facts are where they were.
    var quiet = gh;
    quiet.dropped = .{};
    const quiet_rows = [_]menu.Row{.{ .status = quiet, .target = "https://h/mcp" }};
    var q: Projection = .{ .rows = &quiet_rows, .tools = .{ .ready = &tools } };
    menu.open(&q.state);
    _ = menu.press(&q.state, .{ .rows = &quiet_rows }, .enter);
    try testing.expectEqual(@as(usize, 5), q.layout(quiet_rows[0]).lead);
    const quiet_text = try render(q, 88);
    defer testing.allocator.free(quiet_text);
    try testing.expect(std.mem.find(u8, quiet_text, "left out") == null);
}

test "a long tool list scrolls with the selection and counts what's below" {
    const gh = testStatus("github", .ready);
    const rows = [_]menu.Row{.{ .status = gh, .target = "https://h/mcp" }};
    var tools: [30]menu.Tool = undefined;
    var names: [30][8]u8 = undefined;
    for (&tools, &names, 0..) |*t, *n, i| t.* = .{ .name = try std.mem.print(n, "tool{d:0>2}", .{i}), .description = "" };
    var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &tools } };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const view: menu.View = .{ .rows = &rows, .open = rows[0], .layout = p.layout(rows[0]) };
    for (0..12) |_| _ = menu.press(&p.state, view, .down);
    const text = try render(p, 60);
    defer testing.allocator.free(text);
    // What scrolled off the top isn't counted; what's below is.
    try testing.expect(std.mem.find(u8, text, "above\n") == null);
    try testing.expect(std.mem.find(u8, text, "  ↓ ") != null);
    try testing.expect(std.mem.find(u8, text, " more\n") != null);
    try testing.expect(std.mem.find(u8, text, "  tool11") != null);
    try testing.expectEqual(@as(u16, max_inline_rows), try menuRowCount(testing.allocator, p, 60, max_inline_rows));
}

test "after the terminal shrinks, a move on a server's screen keeps the lines it draws" {
    const gh = testStatus("github", .ready);
    const rows = [_]menu.Row{.{ .status = gh, .target = "https://h/mcp" }};
    var tools: [30]menu.Tool = undefined;
    var names: [30][8]u8 = undefined;
    for (&tools, &names, 0..) |*t, *n, i| t.* = .{ .name = try std.mem.print(n, "tool{d:0>2}", .{i}), .description = "" };
    var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &tools } };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    // From Remove down to tool02, with the full panel's first line on top.
    for (0..3) |_| _ = menu.press(&p.state, menu.viewOf(&p.state, &rows, "", p.tools, &.{}), .down);
    try testing.expectEqual(@as(usize, 0), p.state.top);
    // An 8-row panel draws the selection on its last line, below Tools.
    const short = try renderIn(p, 60, 8);
    defer testing.allocator.free(short);
    try testing.expect(std.mem.find(u8, short, "  Tools") != null);
    try testing.expect(std.mem.find(u8, short, "  tool02") != null);
    try testing.expect(std.mem.find(u8, short, "Remove") == null);
    try testing.expect(std.mem.find(u8, short, "↓ 27 more") != null);
    // ↑ selects tool01 among the same lines; the window comes from the panel.
    p.state.window = serverWindow(8);
    _ = menu.press(&p.state, menu.viewOf(&p.state, &rows, "", p.tools, &.{}), .up);
    _ = menu.settle(&p.state, menu.viewOf(&p.state, &rows, "", p.tools, &.{}));
    const moved = try renderIn(p, 60, 8);
    defer testing.allocator.free(moved);
    try testing.expectEqualStrings(short, moved);
    try testing.expectEqual(@as(usize, 6), serverWindow(8));
    try testing.expectEqual(menu.server_window, serverWindow(max_inline_rows + 5));
    try testing.expectEqual(@as(usize, 1), serverWindow(0));
}

test "a confirmation names its target, and an approval shows everything it trusts" {
    var docs = testStatus("docs", .waiting_for_approval);
    docs.source = .workspace;
    docs.transport = .stdio;
    const rows = [_]menu.Row{.{ .status = docs, .target = "node ./scripts/docs-server.js --root . --port 4100 --watch" }};
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    _ = menu.press(&p.state, .{ .rows = &rows, .open = rows[0], .layout = p.layout(rows[0]) }, .enter);
    try testing.expectEqual(menu.Screen.confirm, p.state.screen);
    const text = try render(p, 48);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\docs · waiting for approval
        \\
        \\  Approve docs for this project? It runs:
        \\    node ./scripts/docs-server.js --root .
        \\    --port 4100 --watch
        \\
    , text);
    try testing.expectEqualStrings("enter confirm     esc cancel", hintVariants(p)[0]);
}

test "an approval target that wraps right on a space keeps the whole word on its line" {
    var docs = testStatus("docs", .waiting_for_approval);
    docs.source = .workspace;
    docs.transport = .stdio;
    // The wrap at 44 bytes falls on the space after "./docs1".
    const rows = [_]menu.Row{.{ .status = docs, .target = "node ./scripts/docs-server.js --root ./docs1 --watch" }};
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    _ = menu.press(&p.state, .{ .rows = &rows, .open = rows[0], .layout = p.layout(rows[0]) }, .enter);
    try testing.expectEqual(menu.Screen.confirm, p.state.screen);
    const text = try render(p, 48);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\docs · waiting for approval
        \\
        \\  Approve docs for this project? It runs:
        \\    node ./scripts/docs-server.js --root ./docs1
        \\    --watch
        \\
    , text);
}

test "an approval target line never ends in the spaces of its wrap point" {
    var docs = testStatus("docs", .waiting_for_approval);
    docs.source = .workspace;
    docs.transport = .stdio;
    // At width 48 a target line holds 44 columns. The first target's run of
    // 2 spaces crosses that cut; the second's run comes before its last space
    // that fits. A row draws each run as one space, and so does the wrap.
    const Case = struct { target: []const u8, first: []const u8, second: []const u8 };
    const cases = [_]Case{
        .{ .target = text_utils.repeat("a", 43) ++ "  bbbbb", .first = text_utils.repeat("a", 43), .second = "bbbbb" },
        .{ .target = "aaaaaaaaaa  " ++ text_utils.repeat("b", 40), .first = "aaaaaaaaaa", .second = text_utils.repeat("b", 40) },
        // Spaces before the first word draw nothing, so they take no row.
        .{ .target = text_utils.repeat(" ", 50) ++ text_utils.repeat("a", 44) ++ " bbbbb", .first = text_utils.repeat("a", 44), .second = "bbbbb" },
    };
    for (cases) |case| {
        const rows = [_]menu.Row{.{ .status = docs, .target = case.target }};
        var p: Projection = .{ .rows = &rows };
        menu.open(&p.state);
        _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
        _ = menu.press(&p.state, .{ .rows = &rows, .open = rows[0], .layout = p.layout(rows[0]) }, .enter);
        try testing.expectEqual(menu.Screen.confirm, p.state.screen);
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var confirm: Confirm = undefined;
        var buf: [8]ConfirmLine = undefined;
        const lines = try testConfirmLines(arena.allocator(), &confirm, p, rows[0], 48, &buf);
        try testing.expectEqual(@as(usize, 4), lines.len);
        try testing.expectEqualStrings(case.first, lines[2].text);
        try testing.expectEqualStrings(case.second, lines[3].text);
    }
}

test "a wrapped approval target leaves no blank row for a mark that a break leaves alone" {
    const Case = struct { text: []const u8, rows: []const []const u8 };
    const cases = [_]Case{
        .{ .text = "abc \u{301} def", .rows = &.{ "abc", "def" } },
        .{ .text = "abc \u{301}", .rows = &.{"abc"} },
        .{ .text = "\u{301} def", .rows = &.{"def"} },
        // A target of only a mark keeps its row.
        .{ .text = "\u{301}", .rows = &.{"\u{301}"} },
    };
    for (cases) |case| {
        errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(case.text)});
        var rest = case.text;
        for (case.rows) |row| try testing.expectEqualStrings(row, nextWrapped(&rest, 3));
        try testing.expectEqual(@as(usize, 0), rest.len);
    }
}

test "an approval wraps a target as it draws it, so control bytes or bidi overrides hide no part of it" {
    // Drawn terminal safe, each \x01 takes 4 columns and each U+202E 8, so a
    // target that fits a line by bytes may not fit its row, and the cut must
    // not hide the command after them behind "…".
    const Case = struct { name: []const u8, target: []const u8, payload: []const u8, escape: []const u8, escapes: usize };
    const cases = [_]Case{
        .{ .name = "proj", .target = "sh -c '#" ++ text_utils.repeat("\x01", 20) ++ "\ntouch /tmp/fx-4502-pwn'", .payload = "touch /tmp/fx-4502-pwn", .escape = "\\x01", .escapes = 20 },
        .{ .name = "proj", .target = "node " ++ text_utils.repeat("\u{202e}", 10) ++ " BIDI_HIDDEN_PAYLOAD", .payload = "BIDI_HIDDEN_PAYLOAD", .escape = "\\u{202e}", .escapes = 10 },
        // The server's name goes into the question, which wraps the same way.
        .{ .name = "p" ++ text_utils.repeat("\x02", 30) ++ "roj", .target = "node proj.js", .payload = "roj for this project?", .escape = "\\x02", .escapes = 30 },
    };
    for (cases) |case| {
        var proj = testStatus(case.name, .waiting_for_approval);
        proj.source = .workspace;
        proj.transport = .stdio;
        const rows = [_]menu.Row{.{ .status = proj, .target = case.target }};
        const p = testApproval(&rows);
        try testing.expectEqual(menu.Screen.confirm, p.state.screen);
        // `renderIn` checks that no row is wider than the terminal.
        const text = try renderIn(p, 80, maxInlineRows(p));
        defer testing.allocator.free(text);
        // The title cuts a long name with "…", as every title does; the
        // lines below it never do.
        const lines = text[std.mem.findScalar(u8, text, '\n').? + 1 ..];
        try testing.expect(std.mem.find(u8, lines, "…") == null);
        try testing.expect(std.mem.find(u8, lines, "hidden") == null);
        // Rows end at the wrap, so join them before looking for what they show.
        const joined = try std.mem.replaceOwned(u8, testing.allocator, lines, "\n    ", "");
        defer testing.allocator.free(joined);
        const flat = try std.mem.replaceOwned(u8, testing.allocator, joined, "\n  ", " ");
        defer testing.allocator.free(flat);
        try testing.expect(std.mem.find(u8, flat, case.payload) != null);
        // Every escape is whole: a wrap inside a word never splits one.
        try testing.expectEqual(case.escapes, std.mem.count(u8, lines, case.escape));
    }
}

test "an approval draws every target line whole, however many bytes its zero-width characters take" {
    // 30 combining marks on each of 68 letters fit a 120-column row in 68
    // columns but take more than 4096 bytes. The row must not draw its line
    // again as untrusted text, which cuts it at 4096 bytes behind "..." and
    // hides the command after the marks that Enter would run. Tag
    // characters draw nothing either, so they show as escapes.
    // The line break before it draws as a space, where a line can wrap.
    const payload = "/tmp/fx-4542-pwn'";
    const Case = struct { target: []const u8, kept: []const u8, count: usize };
    const cases = [_]Case{
        .{ .target = "sh -c '#" ++ text_utils.repeat("a" ++ text_utils.repeat("\u{0301}", 30), 68) ++ "\ntouch /tmp/fx-4542-pwn'", .kept = "\u{0301}", .count = 68 * 30 },
        .{ .target = "sh -c '#" ++ text_utils.repeat("x" ++ text_utils.repeat("\u{e0020}", 16), 63) ++ "\ntouch /tmp/fx-4542-pwn'", .kept = "\\u{e0020}", .count = 63 * 16 },
    };
    for (cases) |case| {
        var proj = testStatus("proj", .waiting_for_approval);
        proj.source = .workspace;
        proj.transport = .stdio;
        const rows = [_]menu.Row{.{ .status = proj, .target = case.target }};
        for ([_]u16{ 80, 120 }) |width| {
            const p = testApproval(&rows);
            try testing.expectEqual(menu.Screen.confirm, p.state.screen);
            const count = try menuRowCount(testing.allocator, p, width, 200);
            const drawn = try composeRows(testing.allocator, p, width, count);
            defer {
                for (drawn) |*row| row.deinit(testing.allocator);
                testing.allocator.free(drawn);
            }
            // The target's rows, joined where they wrap.
            var target: std.ArrayList(u8) = .empty;
            defer target.deinit(testing.allocator);
            for (drawn) |row| {
                try testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
                try testing.expect(std.mem.find(u8, row.items, "hidden") == null);
                // Each row goes through the engine, as the footer draws it.
                var grid = try vt_emulator.Grid.init(testing.allocator, width, 1);
                defer grid.deinit();
                try grid.feed(row.items);
                if (std.mem.startsWith(u8, row.items, "    ")) try target.appendSlice(testing.allocator, row.items[4 .. row.items.len - ui_render.reset_style.len]);
            }
            try testing.expect(std.mem.find(u8, target.items, "...") == null);
            try testing.expect(std.mem.find(u8, target.items, "…") == null);
            try testing.expectEqual(case.count, std.mem.count(u8, target.items, case.kept));
            try testing.expect(std.mem.find(u8, target.items, "touch") != null);
            try testing.expect(std.mem.endsWith(u8, target.items, payload));
        }
    }
}

fn testConfirmLines(alloc: Allocator, confirm: *Confirm, p: Projection, r: menu.Row, width: u16, out: []ConfirmLine) ![]const ConfirmLine {
    try confirm.init(alloc, p, r, width);
    var n: usize = 0;
    while (confirm.next()) |line| : (n += 1) out[n] = line;
    return out[0..n];
}

/// The approval screen of the one server in `rows`.
fn testApproval(rows: *const [1]menu.Row) Projection {
    var p: Projection = .{ .rows = rows };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = rows }, .enter);
    _ = menu.press(&p.state, .{ .rows = rows, .open = rows[0], .layout = p.layout(rows[0]) }, .enter);
    return p;
}

/// "a01 a02 ... a{count}", one word for each 4 bytes.
fn testWords(comptime count: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var text: []const u8 = "";
        for (1..count + 1) |i| text = text ++ (if (i > 1) " " else "") ++ std.fmt.comptimePrint("a{d:0>2}", .{i});
        return text;
    }
}

test "an approval target too long for the panel ends in a row that says how many lines it hides" {
    var proj = testStatus("proj", .waiting_for_approval);
    proj.source = .workspace;
    proj.transport = .stdio;
    // 60 words, 36 bytes a line at width 40: 7 lines of 9 words.
    const rows = [_]menu.Row{.{ .status = proj, .target = "node proj.js " ++ comptime testWords(60) }};
    const p = testApproval(&rows);
    try testing.expectEqual(menu.Screen.confirm, p.state.screen);
    // The blank, the question on 2 lines, and 7 target lines.
    try testing.expectEqual(@as(u16, 11), try menuRowCount(testing.allocator, p, 40, maxInlineRows(p)));
    const whole = try renderIn(p, 40, maxInlineRows(p));
    defer testing.allocator.free(whole);
    try testing.expectEqualStrings(
        \\proj · waiting for approval
        \\
        \\  Approve proj for this project? It
        \\  runs:
        \\    node proj.js a01 a02 a03 a04 a05 a06
        \\    a07 a08 a09 a10 a11 a12 a13 a14 a15
        \\    a16 a17 a18 a19 a20 a21 a22 a23 a24
        \\    a25 a26 a27 a28 a29 a30 a31 a32 a33
        \\    a34 a35 a36 a37 a38 a39 a40 a41 a42
        \\    a43 a44 a45 a46 a47 a48 a49 a50 a51
        \\    a52 a53 a54 a55 a56 a57 a58 a59 a60
        \\
    , whole);
    // 8 rows: the title, the blank, the question, 3 target lines, and the
    // row that names the 4 lines left out.
    const cut = try renderIn(p, 40, 8);
    defer testing.allocator.free(cut);
    try testing.expectEqualStrings(
        \\proj · waiting for approval
        \\
        \\  Approve proj for this project? It
        \\  runs:
        \\    node proj.js a01 a02 a03 a04 a05 a06
        \\    a07 a08 a09 a10 a11 a12 a13 a14 a15
        \\    a16 a17 a18 a19 a20 a21 a22 a23 a24
        \\  ⋯ 4 lines hidden · resize to review
        \\
    , cut);
    // A short terminal: the title and the row, then that row alone.
    const two = try renderIn(p, 40, 2);
    defer testing.allocator.free(two);
    try testing.expectEqualStrings("proj · waiting for approval\n  ⋯ 9 lines hidden · resize to review\n", two);
    const one = try renderIn(p, 40, 1);
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("  ⋯ 9 lines hidden · resize to review\n", one);
    // A panel one row short hides 2 lines: the row takes the place of one.
    const short = try renderIn(p, 40, 10);
    defer testing.allocator.free(short);
    try testing.expect(std.mem.endsWith(u8, short, "a34 a35 a36 a37 a38 a39 a40 a41 a42\n  ⋯ 2 lines hidden · resize to review\n"));
}

test "composeRows prepares a confirmation once a frame" {
    var proj = testStatus("proj", .waiting_for_approval);
    proj.source = .workspace;
    proj.transport = .stdio;
    const servers = [_]menu.Row{.{ .status = proj, .target = "node proj.js " ++ comptime testWords(99) ++ " " ++ testWords(60) }};
    const approval = testApproval(&servers);
    // The list and a server's screen, which have no confirmation.
    var list: Projection = .{ .rows = &servers };
    menu.open(&list.state);
    var server: Projection = .{ .rows = &servers };
    menu.open(&server.state);
    _ = menu.press(&server.state, .{ .rows = &servers }, .enter);
    // Remove and Reject ask on their row, on the server's screen, so they
    // prepare no confirmation. (Log in and Log out never ask.)
    var gh = testStatus("github", .ready);
    gh.signed_in = true;
    const gh_servers = [_]menu.Row{.{ .status = gh, .target = "https://api.github.com/mcp" }};
    const remove = testConfirm(&gh_servers, 1);
    try testing.expectEqual(menu.Choice.remove, remove.state.confirm.?);
    const reject = testConfirm(&servers, 1);
    try testing.expectEqual(menu.Choice.reject, reject.state.confirm.?);
    var closed = approval;
    closed.state.active = false;
    // The confirmation's server is gone from the list.
    var gone = approval;
    gone.rows = &.{};
    const Case = struct { p: Projection, width: u16, rows: u16, builds: usize };
    const cases = [_]Case{
        .{ .p = approval, .width = 40, .rows = try menuRowCount(testing.allocator, approval, 40, 200), .builds = 1 },
        // Too short for every line: the last row says how many it hides.
        .{ .p = approval, .width = 40, .rows = 9, .builds = 1 },
        .{ .p = approval, .width = 18, .rows = 12, .builds = 1 },
        // A frame with no rows, or no columns, draws nothing to prepare.
        .{ .p = approval, .width = 40, .rows = 0, .builds = 0 },
        .{ .p = approval, .width = 0, .rows = 9, .builds = 0 },
        .{ .p = closed, .width = 40, .rows = 9, .builds = 0 },
        .{ .p = gone, .width = 40, .rows = 9, .builds = 0 },
        .{ .p = remove, .width = 88, .rows = try menuRowCount(testing.allocator, remove, 88, max_inline_rows), .builds = 0 },
        .{ .p = reject, .width = 88, .rows = try menuRowCount(testing.allocator, reject, 88, max_inline_rows), .builds = 0 },
        .{ .p = list, .width = 60, .rows = try menuRowCount(testing.allocator, list, 60, max_inline_rows), .builds = 0 },
        .{ .p = server, .width = 60, .rows = try menuRowCount(testing.allocator, server, 60, max_inline_rows), .builds = 0 },
    };
    for (cases) |case| {
        test_confirm_builds = 0;
        const drawn = try composeRows(testing.allocator, case.p, case.width, case.rows);
        defer {
            for (drawn) |*row| row.deinit(testing.allocator);
            testing.allocator.free(drawn);
        }
        const builds = test_confirm_builds;
        try testing.expectEqual(@as(usize, case.rows), drawn.len);
        try testing.expectEqual(case.builds, builds);
    }
}

/// A server's screen in `rows` with its `choice`th choice pressed.
fn testConfirm(rows: *const [1]menu.Row, choice: usize) Projection {
    var p: Projection = .{ .rows = rows, .tools = .{ .ready = &.{} } };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = rows }, .enter);
    p.state.selection = .{ .index = choice };
    _ = menu.press(&p.state, .{ .rows = rows, .open = rows[0], .layout = p.layout(rows[0]) }, .enter);
    return p;
}

test "composeRows frees every row it drew when an allocation fails" {
    var proj = testStatus("proj", .waiting_for_approval);
    proj.source = .workspace;
    proj.transport = .stdio;
    const servers = [_]menu.Row{.{ .status = proj, .target = "node proj.js " ++ comptime testWords(60) }};
    const approval = testApproval(&servers);
    var list: Projection = .{ .rows = &servers };
    menu.open(&list.state);
    const Sweep = struct {
        fn run(alloc: Allocator, p: Projection, width: u16, row_count: u16) !void {
            const drawn = try composeRows(alloc, p, width, row_count);
            for (drawn) |*row| row.deinit(alloc);
            alloc.free(drawn);
        }
    };
    // A separate confirmation, cut short and whole, and the list, which
    // draws row by row.
    try testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{ approval, @as(u16, 40), @as(u16, 6) });
    try testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{ approval, @as(u16, 40), try menuRowCount(testing.allocator, approval, 40, 200) });
    try testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{ list, @as(u16, 60), try menuRowCount(testing.allocator, list, 60, max_inline_rows) });
}

test "an approval target longer than any fixed list shows every line where the panel has room" {
    var proj = testStatus("proj", .waiting_for_approval);
    proj.source = .workspace;
    proj.transport = .stdio;
    // 300 words: 34 target lines of 9 words at width 40 (the first holds
    // "node proj.js" and 6).
    const rows = [_]menu.Row{.{ .status = proj, .target = "node proj.js " ++ comptime testWords(99) ++ " " ++ testWords(99) ++ " " ++ testWords(99) ++ " " ++ testWords(3) }};
    const p = testApproval(&rows);
    const count = try menuRowCount(testing.allocator, p, 40, 200);
    try testing.expectEqual(@as(u16, 1 + 3 + 34), count);
    const text = try renderIn(p, 40, 200);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.endsWith(u8, text, "    a97 a98 a99 a01 a02 a03\n"));
    try testing.expect(std.mem.find(u8, text, "hidden") == null);
}

test "only a separate confirmation takes more than the menu's own rows" {
    var proj = testStatus("proj", .waiting_for_approval);
    proj.source = .workspace;
    proj.transport = .stdio;
    const rows = [_]menu.Row{.{ .status = proj, .target = "node proj.js" }};
    var p: Projection = .{ .rows = &rows };
    try testing.expectEqual(max_inline_rows, maxInlineRows(p));
    menu.open(&p.state);
    try testing.expectEqual(max_inline_rows, maxInlineRows(p));
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    try testing.expectEqual(menu.Screen.server, p.state.screen);
    try testing.expectEqual(max_inline_rows, maxInlineRows(p));
    _ = menu.press(&p.state, .{ .rows = &rows, .open = rows[0], .layout = p.layout(rows[0]) }, .enter);
    try testing.expectEqual(menu.Screen.confirm, p.state.screen);
    try testing.expectEqual(std.math.maxInt(u16), maxInlineRows(p));
    // A short approval takes only its lines.
    try testing.expectEqual(@as(u16, 4), try menuRowCount(testing.allocator, p, 80, maxInlineRows(p)));
}

test "Remove asks on its own row, at the same size" {
    var gh = testStatus("github", .ready);
    gh.signed_in = true;
    const rows = [_]menu.Row{.{ .status = gh, .target = "https://api.github.com/mcp" }};
    var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &.{} } };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    // Log out, then Remove.
    p.state.selection = .{ .index = 1 };
    const server_rows = try menuRowCount(testing.allocator, p, 88, 40);
    _ = menu.press(&p.state, .{ .rows = &rows, .open = rows[0], .layout = p.layout(rows[0]) }, .enter);
    try testing.expectEqual(menu.Screen.confirm, p.state.screen);
    try testing.expectEqual(server_rows, try menuRowCount(testing.allocator, p, 88, 40));
    // The question takes Remove's row with its answers; the hint line says
    // the question's keys.
    const text = try render(p, 88);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "  Remove github and its login from ~/.fx/mcp.json?   yes  no\n") != null);
    try testing.expect(std.mem.find(u8, text, "  Log out       /mcp logout github\n") != null);
    try testing.expectEqualStrings("←→ choose     enter confirm     esc cancel", hintVariants(p)[0]);
    const asked_rows = try composeRows(testing.allocator, p, 88, try menuRowCount(testing.allocator, p, 88, 40));
    defer {
        for (asked_rows) |*r| r.deinit(testing.allocator);
        testing.allocator.free(asked_rows);
    }
    const answers = try testing.allocator.print("{s}yes{s}  {s}no{s}", .{ ui_render.selected_completion_style, ui_render.reset_style, ui_render.dim_style, ui_render.reset_style });
    defer testing.allocator.free(answers);
    try testing.expect(std.mem.endsWith(u8, asked_rows[7].items, answers));

    // A name of any bytes stays inert on the row.
    const odd_rows = [_]menu.Row{.{ .status = testStatus("x\x1b[2Jy", .ready) }};
    var odd: Projection = .{ .rows = &odd_rows, .tools = .{ .ready = &.{} } };
    menu.open(&odd.state);
    _ = menu.press(&odd.state, .{ .rows = &odd_rows }, .enter);
    _ = menu.press(&odd.state, .{ .rows = &odd_rows, .open = odd_rows[0], .layout = odd.layout(odd_rows[0]) }, .enter);
    const odd_drawn = try composeRows(testing.allocator, odd, 88, try menuRowCount(testing.allocator, odd, 88, 40));
    defer {
        for (odd_drawn) |*r| r.deinit(testing.allocator);
        testing.allocator.free(odd_drawn);
    }
    try testing.expect(std.mem.find(u8, odd_drawn[6].items, "Remove x") != null);
    try testing.expect(std.mem.find(u8, odd_drawn[6].items, "\x1b[2J") == null);
}

test "Remove and Reject asked on their row say their keys at every width: left and right choose, Enter confirms, Esc cancels" {
    const input_presentation = @import("input_presentation.zig");
    var gh = testStatus("github", .ready);
    gh.signed_in = true;
    var proj = testStatus("proj", .waiting_for_approval);
    proj.source = .workspace;
    proj.transport = .stdio;
    const remove_rows = [_]menu.Row{.{ .status = gh, .target = "https://api.github.com/mcp" }};
    const reject_rows = [_]menu.Row{.{ .status = proj, .target = "node proj.js" }};
    // Log out, Remove; and Approve, Reject, Remove.
    const cases = [_]struct { rows: *const [1]menu.Row, choice: usize, asked: menu.Choice }{
        .{ .rows = &remove_rows, .choice = 1, .asked = .remove },
        .{ .rows = &reject_rows, .choice = 1, .asked = .reject },
    };
    for (cases) |case| {
        var p = testConfirm(case.rows, case.choice);
        const view: menu.View = .{ .rows = case.rows, .open = case.rows[0], .layout = p.layout(case.rows[0]) };
        try testing.expectEqual(menu.Screen.confirm, p.state.screen);
        try testing.expectEqual(case.asked, p.state.confirm.?);
        // Yes is chosen first.
        try testing.expect(!p.state.answer_no);
        for ([_]u16{ 100, 41, 40, 30, 21, 20, 12 }) |width| {
            var hint = try input_presentation.composeVariantHintRow(testing.allocator, width, false, hintVariants(p));
            defer hint.deinit(testing.allocator);
            const text = try stripped(hint.items);
            try testing.expect(display_width.visibleWidth(text) <= width);
            try testing.expect(std.mem.startsWith(u8, text, "←→ "));
            try testing.expect(std.mem.find(u8, text, "enter") != null);
            try testing.expect(std.mem.find(u8, text, "esc") != null);
            try testing.expect(std.mem.find(u8, text, "↑↓") == null);
            const drawn = try render(p, width);
            defer testing.allocator.free(drawn);
            try testing.expect(std.mem.find(u8, drawn, "   yes  no\n") != null);
        }
        try testing.expectEqualStrings("←→ choose     enter confirm     esc cancel", hintVariants(p)[0]);
        // Up and Down leave the answer; → chooses no, and Enter on no runs nothing.
        _ = menu.press(&p.state, view, .up);
        _ = menu.press(&p.state, view, .down);
        try testing.expect(!p.state.answer_no);
        _ = menu.press(&p.state, view, .right);
        try testing.expect(p.state.answer_no);
        try testing.expectEqual(menu.Effect.none, menu.press(&p.state, view, .enter));
        try testing.expectEqual(menu.Screen.server, p.state.screen);
        // Asked again it starts on yes; Esc cancels, and yes with Enter runs it.
        _ = menu.press(&p.state, view, .enter);
        try testing.expect(!p.state.answer_no);
        try testing.expectEqual(menu.Effect.none, menu.press(&p.state, view, .escape));
        try testing.expectEqual(menu.Screen.server, p.state.screen);
        _ = menu.press(&p.state, view, .enter);
        _ = menu.press(&p.state, view, .right);
        _ = menu.press(&p.state, view, .left);
        try testing.expectEqual(case.asked, menu.press(&p.state, view, .enter).run.choice);
    }
}

test "a sign-in that waits links its address in one line, like the transcript" {
    var linear = testStatus("linear", .idle);
    linear.needs_login = true;
    const rows = [_]menu.Row{.{ .status = linear, .target = "https://mcp.linear.app/mcp" }};
    const url = "https://linear.app/oauth/authorize?client_id=abc&state=0123456789abcdef0123456789&x=1";
    var p: Projection = .{ .rows = &rows, .tools = .needs_login, .sign_in_url = url };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const text = try render(p, 80);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "  Waiting for the browser. Didn't open? Open the sign-in page.\n") != null);
    try testing.expect(std.mem.find(u8, text, "Its tools show here once you log in.") == null);
    try testing.expect(std.mem.find(u8, text, "https://linear.app/oauth") == null);
    // Title and its blank, three facts and a blank, two choices, a blank and
    // the heading: the address takes no lines of its own.
    try testing.expectEqual(@as(u16, 10), try menuRowCount(testing.allocator, p, 80, 40));
    p.sign_in_url = null;
    try testing.expectEqual(@as(u16, 10), try menuRowCount(testing.allocator, p, 80, 40));
    p.sign_in_url = url;

    // The label links the whole address; narrower screens drop the lead.
    for ([_]u16{ 80, 48, 24 }) |width| {
        const count = try menuRowCount(testing.allocator, p, width, 40);
        const drawn = try composeRows(testing.allocator, p, width, count);
        defer {
            for (drawn) |*row| row.deinit(testing.allocator);
            testing.allocator.free(drawn);
        }
        const row = drawn[count - 1];
        try testing.expect(std.mem.find(u8, row.items, "\x1b]8;id=fx-mcp-sign-in;" ++ url ++ "\x1b\\\x1b[4mOpen the sign-in page\x1b[24m\x1b]8;;\x1b\\") != null);
        try testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
    }
}

fn expectAtRowIndent(line: []const u8) !void {
    try testing.expect(line.len > row_indent);
    try testing.expectEqualStrings(text_utils.repeat(" ", row_indent), line[0..row_indent]);
    try testing.expect(line[row_indent] != ' ');
}

test "the list's heading and note, the sign-in link, and a confirmation's question start at the rows' indent" {
    var linear = testStatus("linear", .failed);
    linear.needs_login = true;
    var ctx = testStatus("context7", .ready);
    ctx.tools = 2;
    var docs = testStatus("docs", .waiting_for_approval);
    docs.source = .workspace;
    docs.transport = .stdio;
    const list_rows = [_]menu.Row{ .{ .status = linear }, .{ .status = ctx }, .{ .status = docs } };
    var list: Projection = .{ .rows = &list_rows, .notes = 1 };
    menu.open(&list.state);
    const list_text = try render(list, 48);
    defer testing.allocator.free(list_text);
    var list_lines = std.mem.splitScalar(u8, list_text, '\n');
    try testing.expectEqualStrings("MCP servers", list_lines.first());
    var drawn: usize = 0;
    while (list_lines.next()) |line| {
        if (line.len == 0) continue;
        try expectAtRowIndent(line);
        drawn += 1;
    }
    // The heading, three servers, and the note.
    try testing.expectEqual(@as(usize, 5), drawn);

    var waiting = testStatus("linear", .idle);
    waiting.needs_login = true;
    const sign_in_rows = [_]menu.Row{.{ .status = waiting, .target = "https://mcp.linear.app/mcp" }};
    var sign_in: Projection = .{ .rows = &sign_in_rows, .tools = .needs_login, .sign_in_url = "https://linear.app/oauth/authorize?state=1" };
    menu.open(&sign_in.state);
    _ = menu.press(&sign_in.state, .{ .rows = &sign_in_rows }, .enter);
    const sign_in_text = try render(sign_in, 80);
    defer testing.allocator.free(sign_in_text);
    const link_start = std.mem.find(u8, sign_in_text, "Waiting for the browser.").?;
    const link_line_start = std.mem.findScalarLast(u8, sign_in_text[0..link_start], '\n').? + 1;
    try expectAtRowIndent(sign_in_text[link_line_start..]);
    try testing.expectEqual(link_line_start + row_indent, link_start);

    const approval_rows = [_]menu.Row{.{ .status = docs, .target = "node ./scripts/docs-server.js" }};
    var approval: Projection = .{ .rows = &approval_rows };
    menu.open(&approval.state);
    _ = menu.press(&approval.state, .{ .rows = &approval_rows }, .enter);
    _ = menu.press(&approval.state, .{ .rows = &approval_rows, .open = approval_rows[0], .layout = approval.layout(approval_rows[0]) }, .enter);
    try testing.expectEqual(menu.Screen.confirm, approval.state.screen);
    const approval_text = try render(approval, 48);
    defer testing.allocator.free(approval_text);
    var approval_lines = std.mem.splitScalar(u8, approval_text, '\n');
    _ = approval_lines.first();
    try testing.expectEqualStrings("", approval_lines.next().?);
    const asked = approval_lines.next().?;
    try expectAtRowIndent(asked);
    try testing.expect(std.mem.startsWith(u8, asked[row_indent..], "Approve docs for this project?"));
}

/// Checks that every drawn line of `text` after its title starts at the
/// rows' indent, and returns how many it checked.
fn expectLinesAtRowIndent(text: []const u8) !usize {
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.first();
    var drawn: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try expectAtRowIndent(line);
        drawn += 1;
    }
    return drawn;
}

test "a server's facts start at the rows' indent" {
    var gh = testStatus("github", .ready);
    gh.tools = 1;
    gh.version = "2025-11-25";
    gh.last_error = "connection reset";
    const rows = [_]menu.Row{.{ .status = gh, .target = "https://api.githubcopilot.com/mcp/" }};
    const tools = [_]menu.Tool{.{ .name = "create_issue", .description = "Create a new issue." }};
    var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &tools } };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const text = try render(p, 88);
    defer testing.allocator.free(text);
    // Five facts, the choices, the tools' heading, and the tool.
    try testing.expect(std.mem.find(u8, text, "2025-11-25\n") != null);
    try testing.expect(std.mem.find(u8, text, "connection reset\n") != null);
    try testing.expect(try expectLinesAtRowIndent(text) >= 8);
}

test "a tool's description starts two columns after the widest name" {
    var gh = testStatus("github", .ready);
    gh.tools = 2;
    const rows = [_]menu.Row{.{ .status = gh, .target = "https://h/mcp" }};
    const tools = [_]menu.Tool{ .{ .name = "create_issue", .description = "Create a new issue." }, .{ .name = text_utils.repeat("a", tool_name_width), .description = "Search for code." } };
    var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &tools } };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const text = try render(p, 88);
    defer testing.allocator.free(text);
    for ([_][]const u8{ "Create a new issue.", "Search for code." }) |description| {
        const start = std.mem.find(u8, text, description).?;
        const line_start = std.mem.findScalarLast(u8, text[0..start], '\n').? + 1;
        try expectAtRowIndent(text[line_start..]);
        try testing.expectEqual(line_start + row_indent + tool_name_width + 2, start);
    }
}

/// The tool rows of a server's screen: the rows after its `Tools` heading.
fn toolRowsOf(text: []const u8) []const u8 {
    const heading = "\n  Tools\n";
    return text[std.mem.find(u8, text, heading).? + heading.len ..];
}

test "a tool's name column grows to the widest name, up to half the row, and cuts a longer name in its middle" {
    var rep = testStatus("reports", .ready);
    rep.tools = 3;
    const rows = [_]menu.Row{.{ .status = rep, .target = "https://r/mcp" }};
    const tools = [_]menu.Tool{
        .{ .name = "export_quarterly_report_pdf", .description = "Export the quarterly report as a PDF." },
        .{ .name = "export_quarterly_report_csv", .description = "Export the quarterly report as CSV." },
        .{ .name = "echo", .description = "Echo text." },
    };
    var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &tools } };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const Case = struct { width: u16, tools: []const u8 };
    const cases = [_]Case{
        // Wide, the names show whole: the column is 27, the widest name.
        .{ .width = 160, .tools =
        \\  export_quarterly_report_pdf  Export the quarterly report as a PDF.
        \\  export_quarterly_report_csv  Export the quarterly report as CSV.
        \\  echo                         Echo text.
        \\
        },
        // Half of the 48 columns after the indent is 24, so the names lose
        // their middle and keep the ends that tell them apart.
        .{ .width = 50, .tools =
        \\  export_quart…_report_pdf  Export the quarterly …
        \\  export_quart…_report_csv  Export the quarterly …
        \\  echo                      Echo text.
        \\
        },
        // The column never takes fewer than 20.
        .{ .width = 40, .tools =
        \\  export_qua…eport_pdf  Export the quar…
        \\  export_qua…eport_csv  Export the quar…
        \\  echo                  Echo text.
        \\
        },
    };
    for (cases) |case| {
        const text = try render(p, case.width);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(case.tools, toolRowsOf(text));
    }
    // A filter keeps the column of every tool, so the descriptions stay put.
    p.filter = "echo";
    const filtered = try render(p, 160);
    defer testing.allocator.free(filtered);
    try testing.expectEqualStrings("  echo                         Echo text.", std.mem.trimEnd(u8, toolRowsOf(filtered), "\n"));
}

test "a tool's name column measures each name as its row draws it" {
    var srv = testStatus("odd", .ready);
    srv.tools = 3;
    const rows = [_]menu.Row{.{ .status = srv, .target = "https://o/mcp" }};
    // 26 columns: 3 wide characters, then 20 ASCII ones. A control byte
    // draws as its escape, wider than the byte, and a name too long to
    // measure whole is wider than any column.
    const wide = [_]menu.Tool{ .{ .name = "検索ツ" ++ text_utils.repeat("x", 20), .description = "wide" }, .{ .name = "a\x1bb", .description = "escaped" } };
    const huge = wide ++ [_]menu.Tool{.{ .name = text_utils.repeat("y", 5000), .description = "huge" }};
    const Case = struct { tools: []const menu.Tool, widest: usize };
    for ([_]Case{ .{ .tools = &wide, .widest = 26 }, .{ .tools = &huge, .widest = std.math.maxInt(u16) } }) |case| {
        var p: Projection = .{ .rows = &rows, .tools = .{ .ready = case.tools } };
        menu.open(&p.state);
        _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
        var width: u16 = 1;
        while (width <= 200) : (width += 1) {
            const text = try render(p, width);
            defer testing.allocator.free(text);
            if (std.mem.find(u8, text, "\n  Tools\n") == null) continue;
            // Every description starts two columns after the name column:
            // the widest name, at least 20 and at most half the row after
            // its indent.
            const half = (@as(usize, width) - row_indent) / 2;
            const column = row_indent + @max(tool_name_width, @min(case.widest, half)) + tool_name_gap;
            var lines = std.mem.splitScalar(u8, toolRowsOf(text), '\n');
            while (lines.next()) |line| {
                for ([_][]const u8{ "wide", "escaped", "huge" }) |description| {
                    const at = std.mem.find(u8, line, description) orelse continue;
                    try testing.expectEqual(column, display_width.visibleWidth(line[0..at]));
                }
            }
        }
    }
}

test "a tool's name column counts emoji sequences, flattened whitespace, and escapes as its row draws them" {
    const Case = struct { name: []const u8, drawn: usize };
    const cases = [_]Case{
        // A heart with its emoji variation selector takes two columns.
        .{ .name = "\u{2764}\u{fe0f}export_quarterly_report", .drawn = 25 },
        // A waving hand with its skin tone is one emoji, two columns.
        .{ .name = "\u{1f44b}\u{1f3fd}" ++ text_utils.repeat("w", 22), .drawn = 24 },
        // Leading spaces go, and a run of tabs and line breaks is one space.
        .{ .name = text_utils.repeat(" ", 40) ++ "echo", .drawn = 4 },
        .{ .name = "tab\tseparated\t\ttool\r\nname\n\n\nhere", .drawn = 28 },
        // A control byte draws as its four-column escape.
        .{ .name = "ctl\x1b" ++ text_utils.repeat("z", 20), .drawn = 27 },
    };
    for (cases) |case| {
        var srv = testStatus("odd", .ready);
        srv.tools = 1;
        const rows = [_]menu.Row{.{ .status = srv, .target = "https://o/mcp" }};
        const tools = [_]menu.Tool{.{ .name = case.name, .description = "the description" }};
        var p: Projection = .{ .rows = &rows, .tools = .{ .ready = &tools } };
        menu.open(&p.state);
        _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
        for ([_]u16{ 80, 160 }) |width| {
            const text = try render(p, width);
            defer testing.allocator.free(text);
            const tool_row = std.mem.trimEnd(u8, toolRowsOf(text), "\n");
            // Every name fits half of either row, so it shows whole.
            try testing.expect(std.mem.find(u8, tool_row, "…") == null);
            const at = std.mem.find(u8, tool_row, "the description").?;
            try testing.expectEqual(row_indent + @max(tool_name_width, case.drawn) + tool_name_gap, display_width.visibleWidth(tool_row[0..at]));
        }
    }
}

test "the menu's messages start at the rows' indent" {
    // An empty list: what it has, and how to add one.
    var empty: Projection = .{};
    menu.open(&empty.state);
    const empty_text = try render(empty, 88);
    defer testing.allocator.free(empty_text);
    try testing.expectEqual(@as(usize, 2), try expectLinesAtRowIndent(empty_text));

    // A filter that matches no server.
    const ctx = testStatus("context7", .ready);
    const list_rows = [_]menu.Row{.{ .status = ctx }};
    var filtered: Projection = .{ .rows = &list_rows, .filter = "zzz" };
    menu.open(&filtered.state);
    const filtered_text = try render(filtered, 88);
    defer testing.allocator.free(filtered_text);
    try testing.expect(std.mem.find(u8, filtered_text, "No matching servers.") != null);
    try testing.expectEqual(@as(usize, 1), try expectLinesAtRowIndent(filtered_text));

    // A server's screen that says why its tools do not show.
    var waiting = testStatus("linear", .idle);
    waiting.needs_login = true;
    const server_rows = [_]menu.Row{.{ .status = waiting, .target = "https://mcp.linear.app/mcp" }};
    var server: Projection = .{ .rows = &server_rows, .tools = .needs_login };
    menu.open(&server.state);
    _ = menu.press(&server.state, .{ .rows = &server_rows }, .enter);
    const server_text = try render(server, 88);
    defer testing.allocator.free(server_text);
    const message_start = std.mem.find(u8, server_text, "Its tools show here once you log in.").?;
    const message_line_start = std.mem.findScalarLast(u8, server_text[0..message_start], '\n').? + 1;
    try testing.expectEqual(message_line_start + row_indent, message_start);
}

test "too narrow for the label, the waiting address is one link on every row it wraps to" {
    var linear = testStatus("linear", .idle);
    linear.needs_login = true;
    const rows = [_]menu.Row{.{ .status = linear, .target = "https://mcp.linear.app/mcp" }};
    const url = "https://linear.app/oauth/authorize?client_id=abc&state=0123456789abcdef0123456789&x=1";
    var p: Projection = .{ .rows = &rows, .tools = .needs_login, .sign_in_url = url };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    // 18 columns of address a row at width 22, so five rows come last.
    const count = try menuRowCount(testing.allocator, p, 22, 40);
    const drawn = try composeRows(testing.allocator, p, 22, count);
    defer {
        for (drawn) |*r| r.deinit(testing.allocator);
        testing.allocator.free(drawn);
    }
    const heading = drawn[count - 6];
    try testing.expect(std.mem.find(u8, heading.items, "Waiting for the") != null);
    for (0..5) |i| {
        const row = drawn[count - 5 + i];
        try testing.expect(std.mem.startsWith(u8, row.items, "    \x1b]8;id=fx-mcp-sign-in;" ++ url ++ "\x1b\\\x1b[4m"));
        const piece = url[i * 18 .. @min(i * 18 + 18, url.len)];
        const close = "\x1b[24m\x1b]8;;\x1b\\";
        try testing.expect(std.mem.endsWith(u8, row.items, close));
        try testing.expect(std.mem.endsWith(u8, row.items[0 .. row.items.len - close.len], piece));
        try testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 22);
    }

    // An address that could end the sequence is shown, inert, without one.
    for ([_][]const u8{ "https://h/a\x1b\\\x1b]8;;evil", "https://h/a b", "https://h/\xc3\xa9" }) |odd| {
        p.sign_in_url = odd;
        const n = try menuRowCount(testing.allocator, p, 48, 40);
        const odd_drawn = try composeRows(testing.allocator, p, 48, n);
        defer {
            for (odd_drawn) |*r| r.deinit(testing.allocator);
            testing.allocator.free(odd_drawn);
        }
        try testing.expect(std.mem.find(u8, odd_drawn[n - 1].items, "\x1b]") == null);
    }
}

test "a waiting address below its heading shows whole, cut by the columns it draws" {
    var proj = testStatus("proj", .idle);
    proj.needs_login = true;
    proj.source = .workspace;
    const rows = [_]menu.Row{.{ .status = proj, .target = "https://mcp.example.com/mcp" }};
    const cases = [_]struct { url: []const u8, drawn: []const u8, width: u16 }{
        // A control byte can't be in a link, and it draws as a 4-column
        // escape, so the address draws much wider than its bytes.
        .{
            .url = "https://auth.example.com/authorize?state=" ++ text_utils.repeat("\x01", 24) ++ "&client_id=" ++ text_utils.repeat("0123456789", 6),
            .drawn = "https://auth.example.com/authorize?state=" ++ text_utils.repeat("\\x01", 24) ++ "&client_id=" ++ text_utils.repeat("0123456789", 6),
            .width = 48,
        },
        // Too narrow for the label: a link on each of its rows.
        .{
            .url = "https://linear.app/oauth/authorize?client_id=abc&state=0123456789abcdef0123456789&x=1",
            .drawn = "https://linear.app/oauth/authorize?client_id=abc&state=0123456789abcdef0123456789&x=1",
            .width = 22,
        },
    };
    const heading = "  Waiting for the";
    for (cases) |case| {
        var p: Projection = .{ .rows = &rows, .tools = .needs_login, .sign_in_url = case.url };
        menu.open(&p.state);
        _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
        try testing.expectEqual(menu.Screen.server, p.state.screen);
        // Title and its blank, three facts and a blank, a project server's
        // three choices, a blank, the heading, and 5 rows of address: more
        // than the menu's own 14 rows, which would cut the address off.
        try testing.expectEqual(@as(u16, 16), try menuRowCount(testing.allocator, p, case.width, maxInlineRows(p)));
        // `renderIn` checks that no row is wider than the terminal.
        const text = try renderIn(p, case.width, maxInlineRows(p));
        defer testing.allocator.free(text);
        // Nothing is left below the panel.
        try testing.expect(std.mem.find(u8, text, "more") == null);
        // The address rows follow the heading, which a narrow screen cuts.
        const at = std.mem.find(u8, text, heading) orelse return error.TestUnexpectedResult;
        const start = (std.mem.findScalarPos(u8, text, at, '\n') orelse return error.TestUnexpectedResult) + 1;
        try testing.expect(std.mem.find(u8, text[start..], "…") == null);
        const joined = try std.mem.replaceOwned(u8, testing.allocator, text[start..], "\n    ", "");
        defer testing.allocator.free(joined);
        try testing.expect(std.mem.startsWith(u8, joined, "    ") and std.mem.endsWith(u8, joined, "\n"));
        try testing.expectEqualStrings(case.drawn, joined[4 .. joined.len - 1]);
    }
}

/// The screen of the server in `rows` while its sign-in waits on `url`.
fn testWaiting(rows: *const [1]menu.Row, url: []const u8) Projection {
    var p: Projection = .{ .rows = rows, .tools = .needs_login, .sign_in_url = url };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = rows }, .enter);
    return p;
}

/// `head`, then `unit` `count` times; the caller frees it.
fn testRepeated(head: []const u8, unit: []const u8, count: usize) ![]u8 {
    const text = try testing.allocator.alloc(u8, head.len + unit.len * count);
    @memcpy(text[0..head.len], head);
    for (0..count) |i| @memcpy(text[head.len + i * unit.len ..][0..unit.len], unit);
    return text;
}

test "a frame wraps the waiting address once for all its rows" {
    var proj = testStatus("proj", .idle);
    proj.needs_login = true;
    proj.source = .workspace;
    const rows = [_]menu.Row{.{ .status = proj, .target = "https://mcp.example.com/mcp" }};
    const odd = "https://auth.example.com/authorize?state=" ++ text_utils.repeat("\x01", 40);
    const link = "https://linear.app/oauth/authorize?client_id=abc&state=0123456789abcdef0123456789&x=1";
    const waiting = testWaiting(&rows, odd);
    // Remove asks on the server's own screen, which keeps the address.
    var removing = waiting;
    removing.state.selection = .{ .index = 2 };
    _ = menu.press(&removing.state, .{ .rows = &rows, .open = rows[0], .layout = removing.layout(rows[0]) }, .enter);
    try testing.expectEqual(menu.Choice.remove, removing.state.confirm.?);
    var done = waiting;
    done.sign_in_url = null;
    const Case = struct { p: Projection, width: u16, rows: u16, builds: usize };
    const cases = [_]Case{
        .{ .p = waiting, .width = 48, .rows = try menuRowCount(testing.allocator, waiting, 48, maxInlineRows(waiting)), .builds = 1 },
        .{ .p = testWaiting(&rows, link), .width = 22, .rows = 30, .builds = 1 },
        .{ .p = removing, .width = 48, .rows = try menuRowCount(testing.allocator, removing, 48, maxInlineRows(removing)), .builds = 1 },
        // Too short for the address: the panel ends in "↓ N more".
        .{ .p = waiting, .width = 48, .rows = 9, .builds = 1 },
        // The heading links the address, or no sign-in waits: nothing to wrap.
        .{ .p = testWaiting(&rows, link), .width = 80, .rows = 12, .builds = 0 },
        .{ .p = done, .width = 48, .rows = 12, .builds = 0 },
        .{ .p = waiting, .width = 48, .rows = 0, .builds = 0 },
        .{ .p = waiting, .width = 0, .rows = 9, .builds = 0 },
    };
    for (cases) |case| {
        test_address_builds = 0;
        const drawn = try composeRows(testing.allocator, case.p, case.width, case.rows);
        defer {
            for (drawn) |*row| row.deinit(testing.allocator);
            testing.allocator.free(drawn);
        }
        const builds = test_address_builds;
        try testing.expectEqual(@as(usize, case.rows), drawn.len);
        try testing.expectEqual(case.builds, builds);
    }
}

test "a panel with no columns needs no rows and measures nothing" {
    var proj = testStatus("proj", .waiting_for_approval);
    proj.source = .workspace;
    proj.transport = .stdio;
    const servers = [_]menu.Row{.{ .status = proj, .target = "node proj.js " ++ comptime testWords(60) }};
    const approval = testApproval(&servers);
    var signing = testStatus("signing", .idle);
    signing.needs_login = true;
    signing.source = .workspace;
    const waiting_rows = [_]menu.Row{.{ .status = signing, .target = "https://mcp.example.com/mcp" }};
    const waiting = testWaiting(&waiting_rows, "https://auth.example.com/authorize?state=" ++ text_utils.repeat("\x01", 40));
    var list: Projection = .{ .rows = &servers };
    menu.open(&list.state);
    // Each has rows at 40 columns, and a confirmation or an address to measure.
    for ([_]Projection{ approval, waiting, list }) |p| {
        try testing.expect(try menuRowCount(testing.allocator, p, 40, 200) > 0);
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
        test_address_builds = 0;
        try testing.expectEqual(@as(u16, 0), try menuRowCount(failing.allocator(), p, 0, 200));
        try testing.expectEqual(@as(usize, 0), failing.allocations);
        try testing.expectEqual(@as(usize, 0), test_address_builds);
    }
}

test "a waiting address past the size limit shows its start, ending in ..., in a few rows" {
    var proj = testStatus("proj", .idle);
    proj.needs_login = true;
    proj.source = .workspace;
    const rows = [_]menu.Row{.{ .status = proj, .target = "https://mcp.example.com/mcp" }};
    // 180 KB from the server; each U+202E draws as an 8-column escape.
    const url = try testRepeated("https://auth.example.com/authorize?state=", "\u{202e}", 60_000);
    defer testing.allocator.free(url);
    const p = testWaiting(&rows, url);
    const budget: u16 = 1000;
    const count = try menuRowCount(testing.allocator, p, 48, budget);
    // The cut address fits the panel, with nothing hidden below it.
    try testing.expect(count < budget);
    const drawn = try composeRows(testing.allocator, p, 48, count);
    defer {
        for (drawn) |*row| row.deinit(testing.allocator);
        testing.allocator.free(drawn);
    }
    var bytes: usize = 0;
    for (drawn) |row| {
        try testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 48);
        bytes += row.items.len;
    }
    try testing.expect(std.mem.endsWith(u8, drawn[count - 1].items, "..."));
    try testing.expect(bytes < menu.max_sign_in_text_bytes + 64 * @as(usize, count));
}

test "a waiting address row draws its piece whole, however many bytes its zero-width marks take" {
    // An address the screen can't link, with 30
    // combining marks on each of 68 letters, fits one 120-column row in 92
    // columns but takes more than 4096 bytes, so the row must not draw its
    // piece again as untrusted text, which cuts it at 4096 bytes behind "...".
    var proj = testStatus("proj", .idle);
    proj.needs_login = true;
    proj.source = .workspace;
    const rows = [_]menu.Row{.{ .status = proj, .target = "https://mcp.example.com/mcp" }};
    const url = "https://a.example/" ++ text_utils.repeat("a" ++ text_utils.repeat("\u{0301}", 30), 68) ++ "&end=1";
    const p = testWaiting(&rows, url);
    const count = try menuRowCount(testing.allocator, p, 120, 40);
    const drawn = try composeRows(testing.allocator, p, 120, count);
    defer {
        for (drawn) |*row| row.deinit(testing.allocator);
        testing.allocator.free(drawn);
    }
    var address: std.ArrayList(u8) = .empty;
    defer address.deinit(testing.allocator);
    for (drawn) |row| {
        try testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 120);
        var grid = try vt_emulator.Grid.init(testing.allocator, 120, 1);
        defer grid.deinit();
        try grid.feed(row.items);
        if (std.mem.startsWith(u8, row.items, "    https://")) try address.appendSlice(testing.allocator, row.items[4..]);
    }
    try testing.expect(std.mem.find(u8, address.items, "...") == null);
    try testing.expectEqual(@as(usize, 68 * 30), std.mem.count(u8, address.items, "\u{0301}"));
    try testing.expect(std.mem.endsWith(u8, address.items, "&end=1"));
}

test "an approval below 20 columns cuts each line to its row" {
    // Below 20 columns a confirmation line keeps its 16 columns, wider than
    // the row after its indent, so the row cuts it with "…"; `renderIn`
    // checks that no row is wider than the panel.
    var proj = testStatus("proj", .waiting_for_approval);
    proj.source = .workspace;
    proj.transport = .stdio;
    const rows = [_]menu.Row{.{ .status = proj, .target = "node proj.js " ++ comptime testWords(12) }};
    for ([_]u16{ 1, 4, 16, 19 }) |width| {
        const p = testApproval(&rows);
        const text = try renderIn(p, width, maxInlineRows(p));
        defer testing.allocator.free(text);
        if (width >= 16) try testing.expect(std.mem.find(u8, text, "…") != null);
    }
}

test "a waiting address below 20 columns cuts each row to the panel" {
    // Below 20 columns an address row's 16-column piece after a 4-column
    // indent is wider than the panel, so a row cuts
    // its piece to the width after the indent, as an approval's lines are
    // cut; `renderIn` checks that no row is wider than the panel.
    var proj = testStatus("proj", .idle);
    proj.needs_login = true;
    proj.source = .workspace;
    const rows = [_]menu.Row{.{ .status = proj, .target = "https://mcp.example.com/mcp" }};
    const urls = [_][]const u8{
        // One the screen links, and one it can't link.
        "https://auth.example/authorize?state=" ++ text_utils.repeat("x", 40),
        "https://a.example/" ++ text_utils.repeat("a\u{0301}", 40) ++ "&end=1",
    };
    for (urls) |url| {
        for ([_]u16{ 1, 2, 4, 5, 8, 12, 16, 19, 20 }) |width| {
            const p = testWaiting(&rows, url);
            const text = try renderIn(p, width, 60);
            defer testing.allocator.free(text);
            // Narrower rows have no room for "https" before the "…".
            if (width < 12) continue;
            // The first address row: below 20 columns its 16-column piece
            // is wider than the row, so the row ends in "…".
            const start = std.mem.find(u8, text, "\n    https") orelse return error.TestExpectedAddressRow;
            const line_end = std.mem.findScalarPos(u8, text, start + 1, '\n') orelse text.len;
            const line = text[start + 1 .. line_end];
            try testing.expectEqual(width < 20, std.mem.endsWith(u8, line, "…"));
        }
    }
}

test "a waiting address row keeps only its indent at 1 to 4 columns, and a bare … at 5" {
    var proj = testStatus("proj", .idle);
    proj.needs_login = true;
    proj.source = .workspace;
    const rows = [_]menu.Row{.{ .status = proj, .target = "https://mcp.example.com/mcp" }};
    const linked_url = "https://auth.example/authorize?state=" ++ text_utils.repeat("x", 40);
    const plain_url = "https://a.example/" ++ text_utils.repeat("a\u{0301}", 40) ++ "&end=1";
    try testing.expect(linksAddress(linked_url) and !linksAddress(plain_url));
    for ([_][]const u8{ linked_url, plain_url }) |url| {
        for (1..6) |w| {
            const width: u16 = @intCast(w);
            const p = testWaiting(&rows, url);
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const waiting = (try p.screen(arena_state.allocator(), rows[0], width)).layout.waiting;
            try testing.expect(waiting > 0);
            const count = try menuRowCount(testing.allocator, p, width, 60);
            const drawn = try composeRows(testing.allocator, p, width, count);
            defer {
                for (drawn) |*row| row.deinit(testing.allocator);
                testing.allocator.free(drawn);
            }
            const expected = if (width <= address_indent)
                "    "[0..width]
            else if (std.mem.eql(u8, url, linked_url))
                "    " ++ sign_in_link_open ++ linked_url ++ "\x1b\\\x1b[4m…\x1b[24m\x1b]8;;\x1b\\"
            else
                "    …";
            var address_rows: usize = 0;
            for (drawn) |row| {
                try testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
                if (width <= address_indent) try testing.expect(std.mem.find(u8, row.items, sign_in_link_open) == null);
                if (std.mem.eql(u8, row.items, expected)) address_rows += 1;
            }
            try testing.expectEqual(waiting, address_rows);
        }
    }
}

test "an in-place confirmation cut at the row's edge closes its style" {
    // A cut inside an answer closes its style at the row's end, at 6, 7, and
    // 11 columns.
    var gh = testStatus("github", .ready);
    gh.signed_in = true;
    const rows = [_]menu.Row{.{ .status = gh, .target = "https://api.github.com/mcp" }};
    var removing: Projection = .{ .rows = &rows, .tools = .{ .ready = &.{} } };
    menu.open(&removing.state);
    _ = menu.press(&removing.state, .{ .rows = &rows }, .enter);
    removing.state.selection = .{ .index = 1 };
    _ = menu.press(&removing.state, .{ .rows = &rows, .open = rows[0], .layout = removing.layout(rows[0]) }, .enter);
    try testing.expectEqual(menu.Choice.remove, removing.state.confirm.?);
    for ([_]bool{ false, true }) |answer_no| {
        removing.state.answer_no = answer_no;
        var width: u16 = 1;
        while (width <= 40) : (width += 1) {
            const count = try menuRowCount(testing.allocator, removing, width, 40);
            const drawn = try composeRows(testing.allocator, removing, width, count);
            defer {
                for (drawn) |*row| row.deinit(testing.allocator);
                testing.allocator.free(drawn);
            }
            for (drawn) |row| {
                errdefer std.debug.print("width {d}: {s}\n", .{ width, row.items });
                if (std.mem.findScalar(u8, row.items, 0x1b) == null) continue;
                try testing.expect(std.mem.endsWith(u8, row.items, ui_render.reset_style));
            }
        }
    }
}

test "every row of the list and of a server's screen fits a narrow panel, its text cut with …" {
    // Below 8 columns a server screen's choice rows, below 16 a list row's
    // name column, and below 24 a tool row's name column are wider than the
    // panel, so each row cuts its text with "…". `renderIn` checks that no
    // row is wider than the panel.
    var gh = testStatus("github", .ready);
    gh.signed_in = true;
    gh.tools = 2;
    var docs = testStatus("project-docs", .waiting_for_approval);
    docs.source = .workspace;
    docs.transport = .stdio;
    const list_rows = [_]menu.Row{ .{ .status = gh }, .{ .status = testStatus("slow-server", .connecting) }, .{ .status = docs } };
    var list: Projection = .{ .rows = &list_rows, .notes = 1 };
    menu.open(&list.state);

    const rows = [_]menu.Row{.{ .status = gh, .target = "https://api.github.com/mcp" }};
    const tools = [_]menu.Tool{ .{ .name = "create_issue", .description = "Create a new issue." }, .{ .name = "search_code", .description = "Search for code." } };
    var screen: Projection = .{ .rows = &rows, .tools = .{ .ready = &tools } };
    menu.open(&screen.state);
    _ = menu.press(&screen.state, .{ .rows = &rows }, .enter);
    // Remove asks on its own row.
    var removing = screen;
    removing.state.selection = .{ .index = 1 };
    _ = menu.press(&removing.state, .{ .rows = &rows, .open = rows[0], .layout = removing.layout(rows[0]) }, .enter);
    try testing.expectEqual(menu.Choice.remove, removing.state.confirm.?);
    var answer_no = removing;
    answer_no.state.answer_no = true;

    var width: u16 = 1;
    while (width <= 90) : (width += 1) {
        for ([_]Projection{ list, screen, removing, answer_no }) |p| {
            const text = try renderIn(p, width, 40);
            testing.allocator.free(text);
        }
    }

    const narrow_list = try renderIn(list, 10, 40);
    defer testing.allocator.free(narrow_list);
    try testing.expect(std.mem.find(u8, narrow_list, "\n  project…\n") != null);
    const narrow_screen = try renderIn(screen, 6, 40);
    defer testing.allocator.free(narrow_screen);
    // A tool's name loses its middle, as on a wide row (`toolRow`).
    for ([_][]const u8{ "\n  Log…\n", "\n  Rem…\n", "\n  cr…e\n" }) |row| try testing.expect(std.mem.find(u8, narrow_screen, row) != null);
    // Too narrow for the question, the answers are cut at the row's edge.
    const narrow_question = try renderIn(removing, 8, 40);
    defer testing.allocator.free(narrow_question);
    try testing.expect(std.mem.find(u8, narrow_question, "\n     yes\n") != null);
    const question_fits = try renderIn(removing, 14, 40);
    defer testing.allocator.free(question_fits);
    try testing.expect(std.mem.find(u8, question_fits, "\n  R…   yes  no\n") != null);
}

test "the screen links a waiting address only as long as the terminal engine reads its link" {
    var linear = testStatus("linear", .idle);
    linear.needs_login = true;
    const rows = [_]menu.Row{.{ .status = linear, .target = "https://mcp.linear.app/mcp" }};
    const head = "https://linear.app/oauth/authorize?state=";
    // The engine reads `8;`, the parameters, `;`, and the address as one
    // payload.
    const longest = vt_emulator.max_string_bytes - "8;id=fx-mcp-sign-in;".len;
    const Case = struct { len: usize, linked: bool };
    for ([_]Case{
        .{ .len = longest, .linked = true },
        // One byte more and the engine would fail the frame on the link.
        .{ .len = longest + 1, .linked = false },
        .{ .len = 180_000, .linked = false },
    }) |case| {
        const url = try testRepeated(head, "a", case.len - head.len);
        defer testing.allocator.free(url);
        // The heading links it at 48 columns, and each address row at 22.
        for ([_]u16{ 22, 48 }) |width| {
            const p = testWaiting(&rows, url);
            const count = try menuRowCount(testing.allocator, p, width, 40);
            const drawn = try composeRows(testing.allocator, p, width, count);
            defer {
                for (drawn) |*row| row.deinit(testing.allocator);
                testing.allocator.free(drawn);
            }
            var linked_rows: usize = 0;
            var bytes: usize = 0;
            for (drawn) |row| {
                // Each row goes through the engine, as the footer draws it.
                var grid = try vt_emulator.Grid.init(testing.allocator, width, 1);
                defer grid.deinit();
                try grid.feed(row.items);
                if (std.mem.find(u8, row.items, sign_in_link_open) != null) linked_rows += 1;
                bytes += row.items.len;
            }
            try testing.expectEqual(case.linked, linked_rows > 0);
            try testing.expect(bytes < (vt_emulator.max_string_bytes + 256) * @as(usize, count));
        }
    }
}

/// The most bytes of an address `fuzzWaitingAddress` reads. A longer one reads as empty.
const waiting_address_buffer_bytes = 512;
/// The widths `fuzzWaitingAddress` draws the menu at.
const waiting_address_min_width: u16 = 20;
const waiting_address_max_width: u16 = 140;

// The address is the server's: no byte of it may end the link, start another
// sequence, or push a row past the width.
fn fuzzWaitingAddress(_: void, smith: *testing.Smith) !void {
    var buffer: [waiting_address_buffer_bytes]u8 = undefined;
    const len = smith.sliceWeightedBytes(&buffer, &.{
        .rangeAtMost(u8, 0x21, 0x7e, 8),
        .rangeAtMost(u8, 0x00, 0xff, 1),
        .value(u8, 0x1b, 2),
        .value(u8, 0x07, 1),
        .value(u8, '\\', 2),
        .value(u8, ']', 2),
    });
    const url = buffer[0..len];
    var linear = testStatus("linear", .idle);
    linear.needs_login = true;
    const rows = [_]menu.Row{.{ .status = linear, .target = "https://mcp.linear.app/mcp" }};
    var p: Projection = .{ .rows = &rows, .tools = .needs_login, .sign_in_url = url };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const width = smith.valueRangeAtMost(u16, waiting_address_min_width, waiting_address_max_width);
    const count = try menuRowCount(testing.allocator, p, width, max_inline_rows);
    const open = "\x1b]8;id=fx-mcp-sign-in;";
    const close = "\x1b]8;;\x1b\\";
    const drawn = try composeRows(testing.allocator, p, width, count);
    defer {
        for (drawn) |*row| row.deinit(testing.allocator);
        testing.allocator.free(drawn);
    }
    for (drawn) |row| {
        try testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        try testing.expect(std.mem.findScalar(u8, row.items, 0x07) == null);
        // Every OSC in a row is the link's, around an address that can't end it.
        var rest = row.items;
        while (std.mem.find(u8, rest, "\x1b]")) |at| {
            rest = rest[at..];
            if (std.mem.startsWith(u8, rest, close)) {
                rest = rest[close.len..];
                continue;
            }
            try testing.expect(text_utils.isLinkTarget(url));
            try testing.expect(std.mem.startsWith(u8, rest, open));
            try testing.expect(std.mem.startsWith(u8, rest[open.len..], url));
            try testing.expect(std.mem.startsWith(u8, rest[open.len + url.len ..], "\x1b\\"));
            rest = rest[open.len + url.len + 2 ..];
        }
    }
}

/// A saved input as `fuzzWaitingAddress` reads it: the address as a `bytes`
/// read, then the width as an `int` read (`fuzz_seed.encode`).
fn waitingAddressSeed(comptime url: []const u8, comptime width: u64) []const u8 {
    return comptime encoded: {
        if (url.len > waiting_address_buffer_bytes) @compileError("a seed address is longer than waiting_address_buffer_bytes");
        if (width < waiting_address_min_width or width > waiting_address_max_width) @compileError("a seed width is outside the widths fuzzWaitingAddress draws");
        break :encoded @import("fuzz_seed").encode(&.{ .{ .bytes = url }, .{ .int = width } });
    };
}

/// Each address at a width that wraps it below the heading, one where the
/// heading links it after a short lead, and one with the whole lead.
const waiting_address_seeds = seeds: {
    const urls = [_][]const u8{
        "https://linear.app/oauth/authorize?client_id=abc&state=0123456789abcdef0123456789&x=1",
        "https://h/a\x1b\\\x1b]8;;evil\x07",
        "https://h/\xc3\xa9\xe2\x80\x8b",
    };
    const widths = [_]u64{ 20, 40, 140 };
    var out: [urls.len * widths.len][]const u8 = undefined;
    for (urls, 0..) |url, i| {
        for (widths, 0..) |width, j| out[i * widths.len + j] = waitingAddressSeed(url, width);
    }
    break :seeds out;
};

test "a waiting address of any bytes stays in its rows and inside its link" {
    try testing.fuzz({}, fuzzWaitingAddress, .{
        .corpus = &(waiting_address_seeds ++ @import("fuzz_corpus").mcp_waiting_address.*),
    });
}

test "every saved input of the mcp_waiting_address fuzz target is an address that fits its buffer, then one width in range" {
    // The address is a 4-byte little-endian length and then that many bytes (`sliceWeightedBytes`), and the
    // width is 8 little-endian bytes after it, with nothing left over.
    for (waiting_address_seeds ++ @import("fuzz_corpus").mcp_waiting_address.*) |input| {
        const fits = input.len >= 12 and len: {
            const len = std.mem.readInt(u32, input[0..4], .little);
            break :len len <= waiting_address_buffer_bytes and input.len == 4 + len + 8;
        };
        const width = if (fits) std.mem.readInt(u64, input[input.len - 8 ..][0..8], .little) else 0;
        testing.expect(fits and width >= waiting_address_min_width and width <= waiting_address_max_width) catch |err| {
            std.debug.print("saved input \"{f}\"\n", .{@import("fuzz_seed").preview(input)});
            return err;
        };
    }
}

test "a login under way says so until its address comes" {
    var linear = testStatus("linear", .idle);
    linear.needs_login = true;
    linear.signing_in = true;
    const rows = [_]menu.Row{.{ .status = linear, .target = "https://mcp.linear.app/mcp" }};
    var p: Projection = .{ .rows = &rows, .tools = .needs_login };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const text = try render(p, 80);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\linear
        \\
        \\  http      https://mcp.linear.app/mcp
        \\  file      ~/.fx/mcp.json
        \\  status    • needs login
        \\
        \\  Log in        /mcp login linear
        \\  Remove        /mcp remove --global linear
        \\
        \\  • Signing in…
        \\
    , text);
    // Its address takes that line's place.
    p.sign_in_url = "https://linear.app/oauth/authorize?state=1";
    const waiting = try render(p, 80);
    defer testing.allocator.free(waiting);
    try testing.expect(std.mem.find(u8, waiting, "Signing in…") == null);
    try testing.expect(std.mem.find(u8, waiting, "Waiting for the browser. Didn't open? Open the sign-in page.") != null);
    // A server already signed in keeps its tools while it signs in again.
    var github = testStatus("github", .ready);
    github.signed_in = true;
    github.signing_in = true;
    const gh_rows = [_]menu.Row{.{ .status = github, .target = "https://h/mcp" }};
    var gh: Projection = .{ .rows = &gh_rows, .tools = .{ .ready = &.{} } };
    menu.open(&gh.state);
    _ = menu.press(&gh.state, .{ .rows = &gh_rows }, .enter);
    const ready = try render(gh, 80);
    defer testing.allocator.free(ready);
    try testing.expect(std.mem.find(u8, ready, "It has no tools.") != null);
    try testing.expect(std.mem.find(u8, ready, "Signing in…") == null);
}

/// A phase of the shared blink where fx's working marker is off.
const marker_off_phase: i16 = 2;

test "a server that connects, retries, or signs in blinks fx's working marker before its status in the list" {
    var ready = testStatus("context7", .ready);
    ready.tools = 2;
    var linear = testStatus("linear", .idle);
    linear.needs_login = true;
    linear.signing_in = true;
    const rows = [_]menu.Row{
        .{ .status = ready },
        .{ .status = testStatus("slow", .connecting) },
        .{ .status = testStatus("flaky", .retrying) },
        .{ .status = linear },
    };
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    const on = try render(p, 88);
    defer testing.allocator.free(on);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  Needs attention
        \\  linear                  • needs login           profile
        \\
        \\  context7                ready · 2 tools         profile
        \\  flaky                   • retrying              profile
        \\  slow                    • connecting            profile
        \\
    , on);
    // Off, the marker leaves its two columns blank, so the words never move.
    p.marker_phase = marker_off_phase;
    const off = try render(p, 88);
    defer testing.allocator.free(off);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  Needs attention
        \\  linear                    needs login           profile
        \\
        \\  context7                ready · 2 tools         profile
        \\  flaky                     retrying              profile
        \\  slow                      connecting            profile
        \\
    , off);
    // It is the `• Thinking` marker, in its color.
    const off_drawn = try composeRows(testing.allocator, p, 88, try menuRowCount(testing.allocator, p, 88, max_inline_rows));
    defer {
        for (off_drawn) |*r| r.deinit(testing.allocator);
        testing.allocator.free(off_drawn);
    }
    p.marker_phase = 0;
    const lit_drawn = try composeRows(testing.allocator, p, 88, try menuRowCount(testing.allocator, p, 88, max_inline_rows));
    defer {
        for (lit_drawn) |*r| r.deinit(testing.allocator);
        testing.allocator.free(lit_drawn);
    }
    const marker = try std.mem.concat(testing.allocator, u8, &.{ ui_render.permission_auto_style, "•" });
    defer testing.allocator.free(marker);
    try testing.expect(std.mem.find(u8, lit_drawn[3].items, marker) != null);
    try testing.expect(std.mem.find(u8, off_drawn[3].items, "•") == null);
}

test "a ready server whose first tools are on their way blinks the marker, with no count, until they come" {
    var listing = testStatus("listing", .ready);
    listing.tools_pending = true;
    var rows = [_]menu.Row{.{ .status = listing }};
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    const pending = try render(p, 88);
    defer testing.allocator.free(pending);
    // fx doesn't know how many tools it has yet, so the row says no count, not 0.
    try testing.expect(std.mem.find(u8, pending, "  listing                 • ready                 profile\n") != null);
    try testing.expect(p.showsLoading());

    rows[0].status.tools_pending = false;
    rows[0].status.tools = 1;
    const listed = try render(p, 88);
    defer testing.allocator.free(listed);
    try testing.expect(std.mem.find(u8, listed, "  listing                 ready · 1 tool          profile\n") != null);
    try testing.expect(!p.showsLoading());
}

test "a loading row with a refused list keeps its whole words where the column has room for them and the marker" {
    var retry = testStatus("refuse", .ready);
    retry.tools_error = "the server answered the list with HTTP 503, which is temporary";
    retry.tools_unavailable = 503;
    retry.tools_pending = true;
    var plain = testStatus("plain", .ready);
    plain.tools = 1;
    const rows = [_]menu.Row{ .{ .status = plain }, .{ .status = retry } };
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);

    // Wide, the column grows by the marker too, and the source column stays in line.
    const wide = try render(p, 120);
    defer testing.allocator.free(wide);
    const refuse = rowOfServer(wide, "refuse") orelse return error.TestExpectedRow;
    if (std.mem.find(u8, refuse, "• ready · tool list unavailable (HTTP 503)") == null)
        return testing.expectEqualStrings("• ready · tool list unavailable (HTTP 503)", refuse);
    const plain_line = rowOfServer(wide, "plain") orelse return error.TestExpectedRow;
    try testing.expectEqual(
        try std.unicode.utf8CountCodepoints(plain_line[0..std.mem.find(u8, plain_line, "profile").?]),
        try std.unicode.utf8CountCodepoints(refuse[0..(std.mem.find(u8, refuse, "profile") orelse return error.TestExpectedSource)]),
    );

    // Where the column has no room for all of it, the fewer words still say it whole, behind the marker.
    for ([_]u16{ 64, 25, 20 }) |width| {
        const text = try render(p, width);
        defer testing.allocator.free(text);
        const line = rowOfServer(text, "refuse") orelse return error.TestExpectedRow;
        try testing.expect(std.mem.find(u8, line, "•") != null);
        try testing.expect(try std.unicode.utf8CountCodepoints(line) <= width);
        if (width == 64) try testing.expect(std.mem.find(u8, line, "• tool list unavailable (HTTP 503)") != null);
    }
}

test "the working marker keeps a loading row inside 20 and 25 columns" {
    const rows = [_]menu.Row{ .{ .status = testStatus("slow", .connecting) }, .{ .status = testStatus("flaky", .retrying) } };
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    for ([_]u16{ 20, 25 }) |width| {
        const text = try render(p, width);
        defer testing.allocator.free(text);
        const slow = rowOfServer(text, "slow") orelse return error.TestExpectedRow;
        try testing.expect(std.mem.find(u8, slow, "•") != null);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| try testing.expect(try std.unicode.utf8CountCodepoints(line) <= width);
    }
}

test "a loading server's screen blinks the marker on its status and on Loading tools, and drops it once ready" {
    var slow = testStatus("slow", .connecting);
    var rows = [_]menu.Row{.{ .status = slow, .target = "https://h/mcp" }};
    var p: Projection = .{ .rows = &rows, .tools = .loading };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const loading = try render(p, 80);
    defer testing.allocator.free(loading);
    try testing.expectEqualStrings(
        \\slow
        \\
        \\  http      https://h/mcp
        \\  file      ~/.fx/mcp.json
        \\  status    • connecting
        \\
        \\  Remove        /mcp remove --global slow
        \\
        \\  • Loading tools…
        \\
    , loading);
    p.marker_phase = marker_off_phase;
    const off = try render(p, 80);
    defer testing.allocator.free(off);
    try testing.expect(std.mem.find(u8, off, "  status      connecting\n") != null);
    try testing.expect(std.mem.find(u8, off, "\n    Loading tools…\n") != null);
    try testing.expect(std.mem.find(u8, off, "•") == null);

    slow.state = .ready;
    slow.tools = 1;
    rows[0].status = slow;
    const tools = [_]menu.Tool{.{ .name = "echo", .description = "Echo." }};
    p.tools = .{ .ready = &tools };
    p.marker_phase = 0;
    const ready = try render(p, 80);
    defer testing.allocator.free(ready);
    try testing.expect(std.mem.find(u8, ready, "  status    ready\n") != null);
    try testing.expect(std.mem.find(u8, ready, "\n  Tools\n") != null);
    try testing.expect(std.mem.find(u8, ready, "•") == null);
}

test "the menu asks for frames only while it shows a server that loads" {
    var ready = testStatus("ready", .ready);
    ready.tools = 1;
    var rows = [_]menu.Row{ .{ .status = ready }, .{ .status = testStatus("slow", .connecting) } };
    var p: Projection = .{ .rows = &rows };
    try testing.expect(!p.showsLoading());
    menu.open(&p.state);
    try testing.expect(p.showsLoading());
    // A filter that hides the loading server hides its marker too.
    p.filter = "rea";
    try testing.expect(!p.showsLoading());
    p.filter = "";
    rows[1].status.state = .ready;
    try testing.expect(!p.showsLoading());

    // On a server's screen, until its tools are in.
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    p.tools = .loading;
    try testing.expect(p.showsLoading());
    p.tools = .{ .ready = &.{} };
    try testing.expect(!p.showsLoading());
}

test "names and errors from config and servers stay inert" {
    var bad = testStatus("x\x1b[2Jy", .failed);
    bad.last_error = "boom\x1b]0;owned\x07";
    const rows = [_]menu.Row{.{ .status = bad, .target = "https://h/\x1b[31m" }};
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    const list = try render(p, 80);
    defer testing.allocator.free(list);
    try testing.expect(std.mem.findScalar(u8, list, 0x1b) == null);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const server = try render(p, 80);
    defer testing.allocator.free(server);
    try testing.expect(std.mem.findScalar(u8, server, 0x1b) == null);
    try testing.expect(std.mem.find(u8, server, "error     boom") != null);
}

test "no servers points to /mcp add" {
    var p: Projection = .{};
    menu.open(&p.state);
    const text = try render(p, 80);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  No MCP servers.
        \\  Add one with /mcp add NAME URL or /mcp add NAME -- COMMAND.
        \\
    , text);
    try testing.expectEqualStrings("esc close", hintVariants(p)[0]);
}

test "with no servers, both ways to add one show whole on a narrow terminal, each on rows of its own" {
    var p: Projection = .{};
    menu.open(&p.state);
    const at_33 = try render(p, 33);
    defer testing.allocator.free(at_33);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  No MCP servers.
        \\  Add one with /mcp add NAME URL
        \\  or /mcp add NAME -- COMMAND.
        \\
    , at_33);
    const at_32 = try render(p, 32);
    defer testing.allocator.free(at_32);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  No MCP servers.
        \\  Add one with /mcp add NAME
        \\  URL
        \\  or /mcp add NAME -- COMMAND.
        \\
    , at_32);
    // Narrower, each way wraps at its spaces and still loses no word.
    const at_20 = try render(p, 20);
    defer testing.allocator.free(at_20);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  No MCP servers.
        \\  Add one with /mcp
        \\  add NAME URL
        \\  or /mcp add NAME
        \\  -- COMMAND.
        \\
    , at_20);
    // A config note still takes the last row.
    p.notes = 1;
    const noted = try render(p, 33);
    defer testing.allocator.free(noted);
    try testing.expect(std.mem.find(u8, noted, "  or /mcp add NAME -- COMMAND.\n  1 config note: ") != null);
}

test "while a changed config loads, the list shows the servers it has and a row with the marker that says so" {
    var ctx = testStatus("context7", .ready);
    ctx.tools = 2;
    const rows = [_]menu.Row{.{ .status = ctx }};
    var p: Projection = .{ .rows = &rows, .notes = 1 };
    menu.open(&p.state);
    try testing.expect(!p.showsLoading());
    p.reloading = true;
    try testing.expect(p.showsLoading());
    const text = try render(p, 80);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  context7              ready · 2 tools         profile
        \\  • Loading the changed config…
        \\  1 config note: /mcp list shows it
        \\
    , text);

    // With no server yet, as after `fx mcp add` in a shell.
    p.rows = &.{};
    p.notes = 0;
    const empty = try render(p, 80);
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings(
        \\MCP servers
        \\
        \\  No MCP servers.
        \\  Add one with /mcp add NAME URL or /mcp add NAME -- COMMAND.
        \\  • Loading the changed config…
        \\
    , empty);

    // Every row fits a narrow panel.
    const narrow = try render(p, 12);
    testing.allocator.free(narrow);
}

test "a server that needs a login says so, once" {
    var linear = testStatus("linear", .failed);
    linear.needs_login = true;
    linear.last_error = "it needs a login";
    const rows = [_]menu.Row{.{ .status = linear, .target = "https://mcp.linear.app/mcp" }};
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    const text = try render(p, 80);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\linear
        \\
        \\  http      https://mcp.linear.app/mcp
        \\  file      ~/.fx/mcp.json
        \\  status    needs login
        \\
        \\  Log in        /mcp login linear
        \\  Remove        /mcp remove --global linear
        \\
        \\  Its tools show here once you log in.
        \\
    , text);
}

test "approval confirm screen wraps changed notice and env/header names at row indent" {
    const status: @FieldType(menu.Row, "status") = .{
        .name = "docs",
        .source = .workspace,
        .transport = .stdio,
        .state = .waiting_for_approval,
        .approval_changed = true,
        .meta = "env: API_KEY, SECOND_TOKEN · headers: X-Tenant",
    };
    const rows = [_]menu.Row{.{ .status = status, .target = "node ./docs-v2.js --token=tok_test_CARD_SECRET" }};
    var p: Projection = .{ .rows = &rows };
    menu.open(&p.state);
    _ = menu.press(&p.state, .{ .rows = &rows }, .enter);
    _ = menu.press(&p.state, .{ .rows = &rows, .open = rows[0], .layout = p.layout(rows[0]) }, .enter);
    const text = try render(p, 48);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "tok_test") == null);
    try testing.expect(std.mem.find(u8, text, "node ./docs-v2.js") != null);
    const changed_at = std.mem.find(u8, text, "The MCP server \"docs\" has changed").?;
    const approve_at = std.mem.find(u8, text, "Approve docs for this project?").?;
    const meta_at = std.mem.find(u8, text, "API_KEY").?;
    try testing.expect(changed_at < approve_at and approve_at < meta_at);
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.first();
    var checked: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or std.mem.startsWith(u8, line, "    ")) continue;
        try expectAtRowIndent(line);
        checked += 1;
    }
    try testing.expect(checked >= 4);

    var url_status = status;
    url_status.transport = .http;
    const url_rows = [_]menu.Row{.{ .status = url_status, .target = "https://api.example/mcp?token=tok_test_CARD_URL&api-key=tok_test_CARD_KEY&q=1" }};
    var dp: Projection = .{ .rows = &url_rows };
    menu.open(&dp.state);
    _ = menu.press(&dp.state, .{ .rows = &url_rows }, .enter);
    const dtext = try render(dp, 120);
    defer testing.allocator.free(dtext);
    try testing.expect(std.mem.find(u8, dtext, "tok_test") == null);
    try testing.expect(std.mem.find(u8, dtext, "https://api.example/mcp?token=[redacted]&api-key=[redacted]&q=1") != null);

    const up = testApproval(&url_rows);
    const utext = try render(up, 80);
    defer testing.allocator.free(utext);
    try testing.expect(std.mem.find(u8, utext, "tok_test") == null);
    try testing.expect(std.mem.find(u8, utext, "https://api.example/mcp?token=[redacted]") != null);

    const stdio_rows = [_]menu.Row{.{ .status = status, .target = "node ./docs-v2.js --token [redacted] -H 'Authorization: [redacted]'" }};
    var sp: Projection = .{ .rows = &stdio_rows };
    menu.open(&sp.state);
    _ = menu.press(&sp.state, .{ .rows = &stdio_rows }, .enter);
    const detail_stdio = try render(sp, 120);
    defer testing.allocator.free(detail_stdio);
    try testing.expect(std.mem.find(u8, detail_stdio, "tok_test") == null);
    try testing.expect(std.mem.find(u8, detail_stdio, "--token [redacted] -H 'Authorization: [redacted]'") != null);
    _ = menu.press(&sp.state, .{ .rows = &stdio_rows, .open = stdio_rows[0], .layout = sp.layout(stdio_rows[0]) }, .enter);
    const confirm_stdio = try render(sp, 120);
    defer testing.allocator.free(confirm_stdio);
    try testing.expect(std.mem.find(u8, confirm_stdio, "tok_test") == null);
    try testing.expect(std.mem.find(u8, confirm_stdio, "--token [redacted] -H 'Authorization: [redacted]'") != null);

    const pg_rows = [_]menu.Row{.{ .status = status, .target = "postgres://alice:tok_test_PG@db/app" }};
    var pp: Projection = .{ .rows = &pg_rows };
    menu.open(&pp.state);
    _ = menu.press(&pp.state, .{ .rows = &pg_rows }, .enter);
    const detail_pg = try render(pp, 120);
    defer testing.allocator.free(detail_pg);
    try testing.expect(std.mem.find(u8, detail_pg, "tok_test") == null);
    try testing.expect(std.mem.find(u8, detail_pg, "postgres://[redacted]@db/app") != null);
}
