//! Draws the inline `/monitor` menu using fx's shared `menu_frame` and `row_text`
//! primitives: a titled single-line list of running monitors, an empty state
//! inside the menu, and a detail screen with full wrapped command/prompt and a
//! stop action.

const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const menu = @import("../../core/monitor/menu.zig");
const monitor = @import("../../core/monitor/monitor.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const menu_frame = @import("menu_frame.zig");
const row_text = @import("row_text.zig");
const ui_render = @import("../render.zig");

const Allocator = std.mem.Allocator;
const Row = std.ArrayList(u8);

/// Title row and blank row below it.
const title_rows: u16 = 2;
/// Maximum inline rows the monitor menu reserves before the terminal's own cap.
pub const max_inline_rows: u16 = 14;
const row_indent: usize = 2;
/// Where detail fact values start after `kind`, `every`, `until`, `events`, `log`.
const fact_col: usize = 12;

pub const Projection = struct {
    state: menu.State = .{},
    filter: []const u8 = "",

    pub fn active(self: Projection) bool {
        return self.state.active;
    }

    fn filtered(self: Projection, buf: *[monitor.max_monitors]menu.Row) []const menu.Row {
        return menu.filterRows(self.state.rows, self.filter, buf);
    }
};

const ListCellCtx = struct {
    rows: []const menu.Row,
    label_cap: usize,
};

fn maxLabelWidth(width: u16) usize {
    if (width <= 44) return 12;
    if (width <= 64) return 18;
    return 28;
}

fn listCell(ctx_ptr: *const anyopaque, item: usize, column: usize, buf: []u8) []const u8 {
    const ctx: *const ListCellCtx = @ptrCast(@alignCast(ctx_ptr));
    const row = ctx.rows[item];
    return switch (column) {
        0 => row.id,
        1 => fitLabelCell(buf, row.label, ctx.label_cap),
        2 => menu.formatSummary(buf, row),
        3 => menu.kindLabel(row.kind),
        else => "",
    };
}

/// Flattens, escapes, and ellipsizes a label cell through `row_text` so an
/// overlong label ends with `…` and never starves the summary column (`break-ui`).
fn fitLabelCell(buf: []u8, label: []const u8, max_cols: usize) []const u8 {
    var scratch: [16 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    var out: std.ArrayList(u8) = .empty;
    row_text.appendTerminalSafeSingleLine(fixed.allocator(), &out, label, max_cols) catch {
        return if (max_cols > 0) "…" else "";
    };
    const len = @min(out.items.len, buf.len);
    @memcpy(buf[0..len], out.items[0..len]);
    return buf[0..len];
}

fn listSpec(p: Projection, title: []const u8, cell_ctx: *const ListCellCtx) menu_frame.Spec {
    const has_filter = std.mem.trim(u8, p.filter, " \t\r\n").len > 0;
    const cap: u16 = if (cell_ctx.rows.len == 0)
        1
    else
        @intCast(@min(cell_ctx.rows.len, menu.max_list_rows));
    return .{
        .title = title,
        .ctx = cell_ctx,
        .item_count = cell_ctx.rows.len,
        .column_count = 4,
        .cell = listCell,
        .flex_column = 2,
        .selected = p.state.selected,
        .window_start = p.state.window_start,
        .list_cap = cap,
        .empty_message = if (has_filter) "No matching monitors." else "No monitors are running.",
    };
}

fn formatListTitle(buf: *[32]u8, total: usize) []const u8 {
    if (total == 0) return "Monitors";
    return std.mem.print(buf, "Monitors {d}", .{total}) catch "Monitors";
}

const DetailLine = union(enum) {
    blank,
    fact: struct { label: []const u8, value: []const u8 },
    section: []const u8,
    body_line: []const u8,
    stop_action: []const u8,
};

fn buildDetailLines(arena: Allocator, r: menu.Row, width: u16) ![]const DetailLine {
    var lines: std.ArrayList(DetailLine) = .empty;
    try lines.append(arena, .{ .fact = .{ .label = "kind", .value = menu.kindLabel(r.kind) } });
    if (r.every) |every| {
        if (every.len > 0) try lines.append(arena, .{ .fact = .{ .label = "every", .value = every } });
    }
    if (r.until) |until| {
        if (until.len > 0) try lines.append(arena, .{ .fact = .{ .label = "until", .value = until } });
    }
    const events_text = try fmt_rt.allocPrint(arena, "{d}/{d}", .{ r.events_emitted, monitor.max_events });
    try lines.append(arena, .{ .fact = .{ .label = "events", .value = events_text } });
    if (r.log_path) |path| {
        if (path.len > 0) try lines.append(arena, .{ .fact = .{ .label = "log", .value = path } });
    }
    try lines.append(arena, .blank);
    try lines.append(arena, .{ .section = if (r.kind == .reminder) "prompt" else "command" });

    const body_cols = @max(@as(usize, width) -| (row_indent + 1), 1);
    const wrapped = try wrapTerminalSafeText(arena, r.body, body_cols);
    for (wrapped) |line| {
        try lines.append(arena, .{ .body_line = line });
    }
    try lines.append(arena, .blank);
    try lines.append(arena, .{ .stop_action = r.id });
    return lines.items;
}

/// The most encoded bytes one line of a details body shows. Commands and
/// prompts come from the model, and details redraw while they are open, so
/// the work per frame stays bounded (RULES.md R3.7); a longer line ends in
/// `…`.
const detail_line_max_bytes = 64 * 1024;

/// Encodes untrusted text (escaping ESC/control bytes while keeping explicit
/// line breaks) and wraps each line strictly to `cols` terminal columns without
/// splitting a grapheme or an escape sequence like `\x1b`.
fn wrapTerminalSafeText(arena: Allocator, text: []const u8, cols: usize) ![]const []const u8 {
    return wrapTerminalSafeLines(arena, text, cols, std.math.maxInt(usize));
}

pub fn wrapTerminalSafeLines(arena: Allocator, text: []const u8, cols: usize, max_lines: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var raw_lines = std.mem.splitScalar(u8, text, '\n');
    while (raw_lines.next()) |raw_line| {
        if (out.items.len >= max_lines) break;
        const clean_line = std.mem.trimEnd(u8, raw_line, "\r");
        const safe = try text_utils.encodeTerminalSafeInline(arena, clean_line, detail_line_max_bytes);
        var rest: []const u8 = safe.bytes;
        if (rest.len == 0) continue;
        while (rest.len > 0 and out.items.len < max_lines) {
            const cut = nextWrapped(&rest, cols);
            try out.append(arena, cut);
        }
        if (safe.truncated and out.items.len < max_lines) try out.append(arena, "…");
    }
    if (out.items.len == 0) try out.append(arena, "(empty)");
    return out.items;
}

fn nextWrapped(rest: *[]const u8, cols: usize) []const u8 {
    const text = rest.*[display_width.zeroWidthRowsLenAtLineStart(rest.*, cols)..];
    var line = display_width.wrapCutIgnoringAnsi(text, cols);
    if (line.len == 0) line = text[0..display_width.displayUnitAt(text, 0).byte_len];
    if (line.len < text.len and text[line.len] != ' ') {
        line = text[0..escapeStartBefore(text, line.len)];
    }
    const after = std.mem.trimStart(u8, text[line.len..], " ");
    rest.* = after[display_width.zeroWidthRowsLenAfterBreak(after, cols)..];
    return std.mem.trimEnd(u8, line, " ");
}

fn escapeStartBefore(text: []const u8, cut: usize) usize {
    const start = cut -| 3;
    var i = cut;
    while (i > start) {
        i -= 1;
        if (text[i] == '\\' and i + 1 < text.len and text[i + 1] == 'x' and i + 4 > cut) {
            return if (i > 0) i else cut;
        }
    }
    return cut;
}

pub fn detailLineCount(alloc: Allocator, r: menu.Row, width: u16) !usize {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    return (try buildDetailLines(arena_state.allocator(), r, width)).len;
}

pub fn menuRowCount(alloc: Allocator, p: Projection, width: u16, row_budget: u16) !u16 {
    if (!p.active() or row_budget == 0) return 0;
    switch (p.state.screen) {
        .list => {
            var buf: [monitor.max_monitors]menu.Row = undefined;
            const rows = p.filtered(&buf);
            var title_buf: [32]u8 = undefined;
            const cell_ctx = ListCellCtx{ .rows = rows, .label_cap = maxLabelWidth(width) };
            const spec = listSpec(p, formatListTitle(&title_buf, rows.len), &cell_ctx);
            return menu_frame.layout(spec, row_budget).row_count;
        },
        .detail => {
            const r = p.state.openRow() orelse return @min(row_budget, title_rows + 1);
            const lines = try detailLineCount(alloc, r, width);
            const total = @as(usize, title_rows) + lines;
            return @intCast(@min(@as(usize, row_budget), total));
        },
    }
}

pub fn composeRows(alloc: Allocator, p: Projection, width: u16, row_count: u16) ![]Row {
    const out = try alloc.alloc(Row, row_count);
    var made: u16 = 0;
    errdefer {
        for (out[0..made]) |*r| r.deinit(alloc);
        alloc.free(out);
    }
    if (!p.active() or width == 0 or row_count == 0) {
        while (made < row_count) : (made += 1) out[made] = .empty;
        return out;
    }
    switch (p.state.screen) {
        .list => {
            var buf: [monitor.max_monitors]menu.Row = undefined;
            const rows = p.filtered(&buf);
            var title_buf: [32]u8 = undefined;
            const cell_ctx = ListCellCtx{ .rows = rows, .label_cap = maxLabelWidth(width) };
            const spec = listSpec(p, formatListTitle(&title_buf, rows.len), &cell_ctx);
            const prepared = menu_frame.prepare(spec, width, row_count);
            while (made < row_count) : (made += 1) {
                out[made] = try menu_frame.composePreparedRow(alloc, spec, prepared, made);
            }
            return out;
        },
        .detail => {
            var arena_state: std.heap.ArenaAllocator = .init(alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const r = p.state.openRow() orelse {
                while (made < row_count) : (made += 1) {
                    out[made] = switch (made) {
                        0 => try menu_frame.composeTitleRow(alloc, "Monitor", null, width),
                        1 => .empty,
                        2 => try menu_frame.composeMessageRow(alloc, "This monitor is no longer running.", width),
                        else => .empty,
                    };
                }
                return out;
            };
            const title = try fmt_rt.allocPrint(arena, "{s} · {s}", .{ r.id, r.label });
            const lines = try buildDetailLines(arena, r, width);
            const show_header = row_count > title_rows;
            const header: u16 = if (show_header) title_rows else 0;
            const visible = @as(usize, row_count - header);
            const max_scroll = lines.len -| visible;
            const scroll = @min(p.state.detail_scroll, max_scroll);
            while (made < row_count) : (made += 1) {
                if (show_header and made == 0) {
                    out[made] = try menu_frame.composeTitleRow(alloc, title, null, width);
                    continue;
                }
                if (show_header and made == 1) {
                    out[made] = .empty;
                    continue;
                }
                const line_idx = scroll + (made - header);
                if (line_idx >= lines.len) {
                    out[made] = .empty;
                    continue;
                }
                out[made] = try composeDetailLine(alloc, arena, lines[line_idx], width);
            }
            return out;
        },
    }
}

fn composeDetailLine(alloc: Allocator, arena: Allocator, line: DetailLine, width: u16) !Row {
    const budget = @as(usize, width) -| 1;
    const indent = if (budget > row_indent) row_indent else 0;
    const room = budget -| indent;
    switch (line) {
        .blank => return .empty,
        .fact => |f| {
            // Leave the last cell empty so a fact row never wraps.
            const safe_width: u16 = if (width > 1) width - 1 else width;
            return row_text.composeFactRow(alloc, f.label, f.value, safe_width, fact_col, "", row_indent);
        },
        .section => |label| return menu_frame.composeMessageRowAt(alloc, label, width, row_indent),
        .body_line => |text| {
            var row: Row = .empty;
            errdefer row.deinit(alloc);
            try row.appendNTimes(alloc, ' ', indent);
            try row_text.appendSingleLineEllipsized(alloc, &row, text, room);
            return row;
        },
        .stop_action => |id| {
            var row: Row = .empty;
            errdefer row.deinit(alloc);
            try row.appendSlice(alloc, ui_render.selected_completion_style);
            try row.appendNTimes(alloc, ' ', indent);
            try row_text.appendSingleLineEllipsized(alloc, &row, "Stop monitor", room);
            if (width >= 56) {
                const cmd_col: usize = 20;
                try row_text.appendSpacesToColumn(alloc, &row, cmd_col);
                try row.appendSlice(alloc, ui_render.reset_style);
                try row.appendSlice(alloc, ui_render.dim_style);
                const typed = try fmt_rt.allocPrint(arena, "/monitor stop {s}", .{id});
                try row_text.appendTerminalSafeSingleLine(alloc, &row, typed, budget -| cmd_col);
            }
            try row.appendSlice(alloc, ui_render.reset_style);
            return row;
        },
    }
}

pub fn hintVariants(p: Projection) []const []const u8 {
    return switch (p.state.screen) {
        .list => blk: {
            var buf: [monitor.max_monitors]menu.Row = undefined;
            const rows = p.filtered(&buf);
            if (rows.len == 0) break :blk &.{"esc close"};
            break :blk &.{
                "↑↓ navigate     enter open     esc close",
                "↑↓ move  enter open  esc",
                "enter open  esc close",
                "enter esc",
            };
        },
        .detail => &.{
            "↑↓ scroll     enter stop monitor     esc back",
            "enter stop monitor  esc back",
            "enter stop  esc back",
            "enter esc",
        },
    };
}

fn plainRowText(alloc: Allocator, ansi: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < ansi.len) {
        if (ansi[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(ansi, i);
            continue;
        }
        try out.append(alloc, ansi[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

test "list rows fit 100 and 40 columns, collapse whitespace, handle unicode, and escape ESC bytes" {
    const alloc = std.testing.allocator;
    const sample_rows = [_]menu.Row{
        .{
            .id = @constCast("mon-1"),
            .label = @constCast("fx main\n\tCI \x1b[31m日本語チェック"),
            .kind = .scheduled_command,
            .body = @constCast("sha=$(gh api repos/vercel-labs/fx/commits/main -q .sha) || exit 1; echo done"),
            .every = @constCast("5m"),
            .until = @constCast("^MAIN GREEN$"),
            .events_emitted = 4,
        },
        .{
            .id = @constCast("mon-2"),
            .label = @constCast("daily standup reminder with a very long label that must truncate cleanly"),
            .kind = .reminder,
            .body = @constCast("Check open PRs\nand CI status"),
            .every = @constCast("1d"),
            .events_emitted = 1,
        },
    };
    const p = Projection{
        .state = .{ .active = true, .screen = .list, .rows = @constCast(&sample_rows) },
    };

    for ([_]u16{ 100, 40 }) |width| {
        const count = try menuRowCount(alloc, p, width, 12);
        try std.testing.expect(count >= 4);
        const rows = try composeRows(alloc, p, width, count);
        defer {
            for (rows) |*r| r.deinit(alloc);
            alloc.free(rows);
        }
        for (rows) |r| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(r.items) < width);
            const plain = try plainRowText(alloc, r.items);
            defer alloc.free(plain);
            try std.testing.expect(std.mem.findScalar(u8, plain, '\n') == null);
            try std.testing.expect(std.mem.findScalar(u8, plain, '\t') == null);
            try std.testing.expect(std.mem.findScalar(u8, plain, 0x1b) == null);
        }
        const first_item = try plainRowText(alloc, rows[2].items);
        defer alloc.free(first_item);
        try std.testing.expect(std.mem.find(u8, first_item, "mon-1") != null);
        try std.testing.expect(std.mem.find(u8, first_item, "\\x1b") != null or width == 40);
        if (width == 100) {
            try std.testing.expect(std.mem.find(u8, first_item, "schedule") != null);
            try std.testing.expect(std.mem.find(u8, first_item, "every 5m") != null);
            try std.testing.expect(std.mem.find(u8, first_item, "4/100") != null);
        }
    }
}

test "empty state and detail view render inside the menu within terminal width" {
    const alloc = std.testing.allocator;
    const empty_p = Projection{ .state = .{ .active = true, .screen = .list } };
    const empty_count = try menuRowCount(alloc, empty_p, 80, 12);
    try std.testing.expect(empty_count >= 3);
    const empty_rows = try composeRows(alloc, empty_p, 80, empty_count);
    defer {
        for (empty_rows) |*r| r.deinit(alloc);
        alloc.free(empty_rows);
    }
    const empty_msg = try plainRowText(alloc, empty_rows[2].items);
    defer alloc.free(empty_msg);
    try std.testing.expect(std.mem.find(u8, empty_msg, "No monitors are running") != null);

    const detail_rows_data = [_]menu.Row{.{
        .id = @constCast("mon-1"),
        .label = @constCast("fx main CI"),
        .kind = .scheduled_command,
        .body = @constCast("sha=$(gh api repos/vercel-labs/fx/commits/main -q .sha) || exit 1; out=$(gh api \"repos/vercel-labs/fx/commits/$sha/check-runs?per_page=100\" --paginate)"),
        .every = @constCast("5m"),
        .until = @constCast("^MAIN GREEN$"),
        .events_emitted = 4,
        .log_path = @constCast("/Users/example/.fx/monitors/sess-1/mon-1.log"),
    }};
    const detail_p = Projection{
        .state = .{
            .active = true,
            .screen = .detail,
            .open_id = @constCast("mon-1"),
            .rows = @constCast(&detail_rows_data),
        },
    };
    const detail_count = try menuRowCount(alloc, detail_p, 60, 16);
    try std.testing.expect(detail_count >= 8);
    const detail_rows = try composeRows(alloc, detail_p, 60, detail_count);
    defer {
        for (detail_rows) |*r| r.deinit(alloc);
        alloc.free(detail_rows);
    }
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    for (detail_rows) |r| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(r.items) < 60);
        const plain = try plainRowText(alloc, r.items);
        defer alloc.free(plain);
        try joined.appendSlice(alloc, plain);
        try joined.append(alloc, '\n');
    }
    try std.testing.expect(std.mem.find(u8, joined.items, "schedule") != null);
    try std.testing.expect(std.mem.find(u8, joined.items, "5m") != null);
    try std.testing.expect(std.mem.find(u8, joined.items, "^MAIN GREEN$") != null);
    try std.testing.expect(std.mem.find(u8, joined.items, "4/100") != null);
    try std.testing.expect(std.mem.find(u8, joined.items, "mon-1.log") != null);
    try std.testing.expect(std.mem.find(u8, joined.items, "--paginate") != null);
    try std.testing.expect(std.mem.find(u8, joined.items, "Stop monitor") != null);
}

test "a 200-char label ends with an ellipsis at 120 and 40 columns" {
    const alloc = std.testing.allocator;
    const long_label = text_utils.repeat("a", 200);
    const sample_rows = [_]menu.Row{.{
        .id = @constCast("mon-1"),
        .label = @constCast(long_label),
        .kind = .stream,
        .body = @constCast("echo hi"),
        .events_emitted = 0,
    }};
    const p = Projection{
        .state = .{ .active = true, .screen = .list, .rows = @constCast(&sample_rows) },
    };
    for ([_]u16{ 120, 40 }) |width| {
        const count = try menuRowCount(alloc, p, width, 12);
        const rows = try composeRows(alloc, p, width, count);
        defer {
            for (rows) |*r| r.deinit(alloc);
            alloc.free(rows);
        }
        const plain = try plainRowText(alloc, rows[2].items);
        defer alloc.free(plain);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(rows[2].items) < width);
        // The cut label must end with an ellipsis (followed by space before summary).
        try std.testing.expect(std.mem.find(u8, plain, "aaa…  ") != null);
    }
}

test "details wrap a long line whole up to the cap and mark a longer one with an ellipsis" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();

    const under = try arena.alloc(u8, detail_line_max_bytes - 1);
    @memset(under, 'a');
    const whole = try wrapTerminalSafeText(arena, under, 80);
    var shown: usize = 0;
    for (whole) |line| shown += line.len;
    try std.testing.expectEqual(under.len, shown);
    try std.testing.expect(!std.mem.eql(u8, whole[whole.len - 1], "…"));

    const over = try arena.alloc(u8, detail_line_max_bytes * 4);
    @memset(over, 'b');
    const cut = try wrapTerminalSafeText(arena, over, 80);
    shown = 0;
    for (cut[0 .. cut.len - 1]) |line| shown += line.len;
    try std.testing.expect(shown <= detail_line_max_bytes);
    try std.testing.expectEqualStrings("…", cut[cut.len - 1]);
}
