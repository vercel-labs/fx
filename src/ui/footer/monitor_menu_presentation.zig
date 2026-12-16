//! Draws the inline `/monitor` menu using fx's shared `menu_frame` and `row_text`
//! primitives: active/recent lists, detail view with keyboard controls and
//! full two-end scrolling, and an inline interval editor.

const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const menu = @import("../../core/monitor/menu.zig");
const monitor = @import("../../core/monitor/monitor.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const menu_frame = @import("menu_frame.zig");
const row_text = @import("row_text.zig");
const ui_render = @import("../render.zig");

const Allocator = std.mem.Allocator;
const Row = std.ArrayList(u8);

const title_rows: u16 = 2;
/// Maximum inline rows the monitor menu reserves before the terminal's own cap.
pub const max_inline_rows: u16 = 18;
const row_indent: usize = 2;
/// Where detail fact values start after `kind`, `state`, `warning`, `started`, `every`, `last`, `until`, `events`, `log`.
const fact_col: usize = 11;

pub const Projection = struct {
    state: menu.State = .{},
    filter: []const u8 = "",

    pub fn active(self: Projection) bool {
        return monitor.supported and self.state.active;
    }

    fn filtered(self: Projection, buf: *[monitor.max_menu_rows]menu.Row) []const menu.Row {
        return menu.filterTabRows(self.state.rows, self.state.tab, self.filter, buf);
    }
};

pub const DetailViewport = struct {
    total_lines: usize = 0,
    visible_lines: usize = 0,
    max_scroll: usize = 0,
    scroll: usize = 0,
    action_line_start: ?usize = null,
    selected_action_line: ?usize = null,
    selected_action_visible: bool = false,
    feedback_first_line: ?usize = null,
};

const ListCellCtx = struct {
    rows: []const menu.Row,
    label_cap: usize,
    now_ms: i64,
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
        2 => menu.formatListSummary(buf, row, ctx.now_ms),
        3 => menu.kindLabel(row.kind),
        else => "",
    };
}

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
    const show_tabs = p.state.hasRecentRows() or p.state.tab == .recent;
    const active_tab: ?[]const u8 = if (show_tabs) switch (p.state.tab) {
        .active => "Active",
        .recent => "Recent",
    } else null;
    const empty_message = switch (p.state.tab) {
        .active => if (has_filter) "No matching monitors." else "No monitors are running.",
        .recent => if (has_filter) "No matching ended monitors." else "No recently ended monitors.",
    };
    const empty_hint = if (p.state.tab == .active and !has_filter and p.state.hasRecentRows())
        "Press Tab to view recent ended monitors."
    else
        "";
    const cap: u16 = if (cell_ctx.rows.len == 0)
        (if (empty_hint.len > 0) 2 else 1)
    else
        @intCast(@min(cell_ctx.rows.len, menu.max_list_rows));
    return .{
        .title = title,
        .active_tab = active_tab,
        .ctx = cell_ctx,
        .item_count = cell_ctx.rows.len,
        .column_count = 4,
        .cell = listCell,
        .flex_column = 2,
        .selected = p.state.selected,
        .window_start = p.state.window_start,
        .list_cap = cap,
        .empty_message = empty_message,
        .empty_hint = empty_hint,
    };
}

fn formatListTitle(buf: *[48]u8, tab: menu.Tab, total: usize) []const u8 {
    return switch (tab) {
        .active => if (total == 0)
            "Monitors"
        else
            std.mem.print(buf, "Monitors {d}", .{total}) catch "Monitors",
        .recent => if (total == 0)
            "Recent monitors"
        else
            std.mem.print(buf, "Recent monitors {d}", .{total}) catch "Recent monitors",
    };
}

const DetailLine = union(enum) {
    blank,
    fact: struct {
        label: []const u8,
        value: []const u8,
        style: []const u8 = "",
        middle_ellipsize: bool = false,
    },
    section: []const u8,
    body_line: []const u8,
    note_line: []const u8,
    feedback_line: struct { text: []const u8, is_error: bool },
    action_row: struct {
        action: menu.Action,
        kind: monitor.SourceKind,
        id: []const u8,
        run_active: bool,
        selected: bool,
    },
};

const BuiltDetail = struct {
    body_lines: []const DetailLine,
    feedback_lines: []const DetailLine,
    actions: [menu.max_actions]menu.Action = undefined,
    action_count: usize = 0,
};

fn buildDetail(arena: Allocator, p: Projection, r: menu.Row, width: u16) !BuiltDetail {
    var body: std.ArrayList(DetailLine) = .empty;
    const compact = width <= 44;
    const now_ms = p.state.now_ms;

    const status_suffix = switch (r.status) {
        .running => if (r.run_active) "running (check active)" else "running",
        .stopping => "stopping",
        .paused => "paused",
        .ended => "ended",
    };
    const kind_value = try fmt_rt.allocPrint(arena, "{s} · {s}", .{ menu.kindLabel(r.kind), status_suffix });
    try body.append(arena, .{ .fact = .{ .label = "kind", .value = kind_value } });

    if (r.status == .ended) {
        var reason_buf: [128]u8 = undefined;
        const reason = try arena.dupe(u8, menu.formatStopReason(&reason_buf, r));
        try body.append(arena, .{ .fact = .{ .label = "reason", .value = reason } });
    } else if (r.status == .paused) {
        if (r.stop_detail) |reason| {
            if (!std.mem.eql(u8, reason, "paused")) try body.append(arena, .{ .fact = .{ .label = "reason", .value = reason } });
        }
    } else if (r.status == .stopping) {
        if (r.stop_detail) |detail| {
            if (detail.len > 0) try body.append(arena, .{ .fact = .{ .label = "error", .value = detail } });
        }
    } else if (r.status == .running) {
        const live_state = menu.effectiveLiveState(r);
        const state_value = if (r.kind == .reminder)
            menu.liveStateLabel(live_state)
        else
            try fmt_rt.allocPrint(arena, "{s} · {s}", .{ menu.liveStateLabel(live_state), menu.kindLabel(r.kind) });
        try body.append(arena, .{ .fact = .{ .label = "state", .value = state_value } });

        var warn_buf: [96]u8 = undefined;
        const warn_text = menu.formatWarning(&warn_buf, r, compact);
        if (warn_text.len > 0) {
            const owned_warn = try arena.dupe(u8, warn_text);
            try body.append(arena, .{ .fact = .{ .label = "warning", .value = owned_warn, .style = ui_render.warning_style } });
        }
    }

    if (r.started_at_ms > 0) {
        var started_buf: [64]u8 = undefined;
        const started_text = menu.formatStarted(&started_buf, r.started_at_ms, now_ms);
        if (started_text.len > 0) {
            const owned_started = try arena.dupe(u8, started_text);
            try body.append(arena, .{ .fact = .{ .label = "started", .value = owned_started } });
        }
    }

    const countdown_text: []const u8 = blk: {
        if (r.status != .running) break :blk "";
        const next_ms = r.next_run_ms orelse break :blk "";
        var cd_buf: [40]u8 = undefined;
        const cd = menu.formatCountdown(&cd_buf, next_ms, now_ms);
        if (cd.len == 0) break :blk "";
        break :blk try arena.dupe(u8, cd);
    };
    if (r.every) |every| {
        if (every.len > 0) {
            const every_value = if (countdown_text.len > 0)
                try fmt_rt.allocPrint(arena, "{s} · next {s}", .{ every, countdown_text })
            else
                every;
            try body.append(arena, .{ .fact = .{ .label = "every", .value = every_value } });
        } else if (countdown_text.len > 0) {
            try body.append(arena, .{ .fact = .{ .label = "next", .value = countdown_text } });
        }
    } else if (countdown_text.len > 0) {
        try body.append(arena, .{ .fact = .{ .label = "next", .value = countdown_text } });
    }

    if (r.status == .running or r.last_check_ms != null) {
        var last_buf: [96]u8 = undefined;
        const last_text = menu.formatLastCheck(&last_buf, r, now_ms, compact);
        const owned_last = try arena.dupe(u8, last_text);
        const last_warn = r.status == .running and (r.last_timed_out or (r.last_exit_code != null and r.last_exit_code.? != 0));
        try body.append(arena, .{ .fact = .{
            .label = "last",
            .value = owned_last,
            .style = if (last_warn) ui_render.warning_style else "",
        } });
    }

    if (r.until) |until| {
        if (until.len > 0) try body.append(arena, .{ .fact = .{ .label = "until", .value = until } });
    }

    const remaining = menu.remainingEvents(r.events_emitted);
    const events_text = try fmt_rt.allocPrint(arena, "{d}/{d} ({d} left)", .{ r.events_emitted, monitor.max_events, remaining });
    try body.append(arena, .{ .fact = .{
        .label = "events",
        .value = events_text,
        .style = if (r.status == .running and remaining <= monitor.low_events_warning_remaining) ui_render.warning_style else "",
    } });

    if (r.log_path) |path| {
        if (path.len > 0) {
            try body.append(arena, .{ .fact = .{ .label = "log", .value = path, .middle_ellipsize = true } });
        }
    }

    try body.append(arena, .{ .section = if (r.kind == .reminder) "prompt" else "command" });

    const body_cols = @max(@as(usize, width) -| (row_indent + 1), 1);
    const wrapped = try wrapTerminalSafeText(arena, r.body, body_cols);
    for (wrapped) |line| {
        try body.append(arena, .{ .body_line = line });
    }

    if (r.latest_output) |latest| {
        if (latest.len > 0) {
            try body.append(arena, .blank);
            try body.append(arena, .{ .section = "latest output" });
            const out_wrapped = try wrapTerminalSafeText(arena, latest, body_cols);
            for (out_wrapped) |line| {
                try body.append(arena, .{ .body_line = line });
            }
        }
    }

    var feedback: std.ArrayList(DetailLine) = .empty;
    if (p.state.feedback) |fb| {
        if (fb.len > 0) {
            const fb_wrapped = try wrapTerminalSafeText(arena, fb, body_cols);
            for (fb_wrapped) |line| {
                try feedback.append(arena, .{ .feedback_line = .{ .text = line, .is_error = p.state.feedback_is_error } });
            }
        }
    }

    var out: BuiltDetail = .{
        .body_lines = body.items,
        .feedback_lines = feedback.items,
    };
    out.action_count = menu.actionsFor(r, &out.actions).len;
    return out;
}

fn buildEditIntervalLines(arena: Allocator, p: Projection, r: menu.Row, width: u16) ![]const DetailLine {
    var lines: std.ArrayList(DetailLine) = .empty;
    try lines.append(arena, .{ .fact = .{ .label = "monitor", .value = r.label } });
    try lines.append(arena, .{ .fact = .{ .label = "current", .value = r.every orelse "none" } });
    try lines.append(arena, .blank);
    const body_cols = @max(@as(usize, width) -| (row_indent + 1), 1);
    const prompt_lines = try wrapTerminalSafeText(arena, "Type new interval (30s to 30d, e.g. 30s, 5m, 2h, 1d) and press Enter.", body_cols);
    for (prompt_lines) |line| try lines.append(arena, .{ .body_line = line });
    try lines.append(arena, .{ .note_line = "Changing the interval needs a new permission check." });

    if (p.state.feedback) |fb| {
        if (fb.len > 0) {
            try lines.append(arena, .blank);
            const fb_wrapped = try wrapTerminalSafeText(arena, fb, body_cols);
            for (fb_wrapped) |line| {
                try lines.append(arena, .{ .feedback_line = .{ .text = line, .is_error = p.state.feedback_is_error } });
            }
        }
    } else {
        const trimmed = std.mem.trim(u8, p.filter, " \t\r\n");
        if (trimmed.len > 0) {
            try lines.append(arena, .blank);
            if (monitor.schedule.parseEvery(trimmed)) |_| {
                const msg = try fmt_rt.allocPrint(arena, "Valid interval: {s} (press Enter to continue)", .{trimmed});
                const wrapped = try wrapTerminalSafeText(arena, msg, body_cols);
                for (wrapped) |line| try lines.append(arena, .{ .feedback_line = .{ .text = line, .is_error = false } });
            } else |err| switch (err) {
                error.InvalidFormat => try lines.append(arena, .{ .feedback_line = .{ .text = "Format: <number><s|m|h|d>, e.g. 5m", .is_error = true } }),
                error.OutOfRange => try lines.append(arena, .{ .feedback_line = .{ .text = "Interval must be between 30s and 30d.", .is_error = true } }),
            }
        }
    }
    return lines.items;
}

fn wrapTerminalSafeText(arena: Allocator, text: []const u8, cols: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var raw_lines = std.mem.splitScalar(u8, text, '\n');
    while (raw_lines.next()) |raw_line| {
        const clean_line = std.mem.trimEnd(u8, raw_line, "\r");
        const safe = try text_utils.encodeTerminalSafeInline(arena, clean_line, 8192);
        var rest: []const u8 = safe.bytes;
        if (rest.len == 0) continue;
        while (rest.len > 0) {
            const cut = nextWrapped(&rest, cols);
            try out.append(arena, cut);
        }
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

const DetailLayout = struct {
    row_count: u16 = 0,
    header: u16 = 0,
    visible_body: usize = 0,
    spacer: bool = false,
    pin_feedback: bool = false,
    feedback_slot: usize = 0,
    action_slot: usize = 0,
    show_all_actions: bool = false,
    scrollable_total: usize = 0,
    max_scroll: usize = 0,
    scroll: usize = 0,
    selected_action_visible: bool = false,
};

fn detailTotalContentRows(built: BuiltDetail) usize {
    const spacer: usize = if (built.action_count > 0 and built.feedback_lines.len == 0) 1 else 0;
    return built.body_lines.len + spacer + built.feedback_lines.len + built.action_count;
}

/// The smallest detail has one line of context and one selected action.
pub fn detailActionsFit(row_budget: u16) bool {
    return row_budget >= 2;
}

fn layoutDetail(built: BuiltDetail, row: menu.Row, selected_action: ?menu.Action, detail_scroll: usize, row_budget: u16) DetailLayout {
    if (row_budget == 0) return .{};
    const total_content = detailTotalContentRows(built);
    const row_count: u16 = @intCast(@min(@as(usize, row_budget), @as(usize, title_rows) + total_content));
    // Full 2-row header (title + blank) at >= 4 rows; compact 1-row title at 3 rows;
    // at 2 rows (80x12), skip header so 1 readable content/feedback line + 1 pinned action fit.
    const header: u16 = if (row_count >= title_rows + 2)
        title_rows
    else if (row_count == title_rows + 1)
        1
    else
        0;
    const content_rows: usize = @as(usize, row_count - header);

    // Reserve at least one visible selected action whenever >= 2 content rows fit
    // (1 readable content/feedback line + 1 action row). At <= 1 row, no action fits.
    const can_show_actions = detailActionsFit(row_count) and built.action_count > 0;
    const pin_feedback = built.feedback_lines.len > 0 and content_rows >= built.feedback_lines.len + 5;
    const feedback_slot: usize = if (pin_feedback) built.feedback_lines.len else 0;
    const scrollable_total: usize = built.body_lines.len + (if (pin_feedback) @as(usize, 0) else built.feedback_lines.len);
    const remaining_after_fb: usize = content_rows -| feedback_slot;
    const show_all_actions = can_show_actions and (scrollable_total + @as(usize, if (feedback_slot > 0) 0 else 1) + built.action_count <= remaining_after_fb or
        remaining_after_fb >= built.action_count + 11);
    const action_slot: usize = if (!can_show_actions or remaining_after_fb == 0)
        0
    else if (show_all_actions)
        built.action_count
    else
        1;
    const body_area: usize = remaining_after_fb -| action_slot;
    const spacer = action_slot > 0 and feedback_slot == 0 and scrollable_total + 1 <= body_area;
    const visible_body: usize = body_area -| @intFromBool(spacer);
    const max_scroll = scrollable_total -| visible_body;
    const scroll = @min(detail_scroll, max_scroll);
    const selected_action_visible = action_slot > 0 and menu.actionIndex(row, selected_action) != null;

    return .{
        .row_count = row_count,
        .header = header,
        .visible_body = visible_body,
        .spacer = spacer,
        .pin_feedback = pin_feedback,
        .feedback_slot = feedback_slot,
        .action_slot = action_slot,
        .show_all_actions = show_all_actions,
        .scrollable_total = scrollable_total,
        .max_scroll = max_scroll,
        .scroll = scroll,
        .selected_action_visible = selected_action_visible,
    };
}

pub fn inspectDetailViewport(alloc: Allocator, p: Projection, width: u16, row_budget: u16) !DetailViewport {
    if (!p.active() or p.state.screen != .detail or width == 0 or row_budget == 0) return .{};
    const r = p.state.openRow() orelse return .{};
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const built = try buildDetail(arena_state.allocator(), p, r, width);
    const lay = layoutDetail(built, r, p.state.selected_action, p.state.detail_scroll, row_budget);
    return .{
        .total_lines = lay.scrollable_total,
        .visible_lines = lay.visible_body,
        .max_scroll = lay.max_scroll,
        .scroll = lay.scroll,
        .action_line_start = if (lay.action_slot > 0) lay.scrollable_total else null,
        .selected_action_line = if (lay.selected_action_visible) lay.scrollable_total else null,
        .selected_action_visible = lay.selected_action_visible,
        .feedback_first_line = if (built.feedback_lines.len > 0)
            (if (lay.pin_feedback) lay.scrollable_total else @as(usize, 0))
        else
            null,
    };
}

/// Steps detail action selection and fact scrolling symmetrically: Down moves
/// through actions first (starting by explicitly selecting actions[0] after a
/// stale-selection reset) and then scrolls facts to the bottom; Up reverses
/// scroll back to 0 and then steps back through actions.
pub fn stepDetailNavigation(
    alloc: Allocator,
    state: *menu.State,
    filter: []const u8,
    width: u16,
    row_budget: u16,
    delta: i32,
) !bool {
    if (!state.active or state.screen != .detail or delta == 0) return false;
    const r = state.openRow() orelse {
        if (delta < 0) state.detail_scroll -|= @intCast(-delta) else state.detail_scroll +|= @intCast(delta);
        return true;
    };
    const vp = try inspectDetailViewport(alloc, .{ .state = state.*, .filter = filter }, width, row_budget);
    state.detail_scroll = vp.scroll;
    var act_buf: [menu.max_actions]menu.Action = undefined;
    const actions = menu.actionsFor(r, &act_buf);

    if (delta > 0) {
        var remaining: usize = @intCast(delta);
        if (actions.len > 0) {
            if (state.selected_action == null) {
                state.selected_action = actions[0];
                remaining -|= 1;
            }
            if (remaining > 0) {
                const cur_idx = menu.actionIndex(r, state.selected_action) orelse 0;
                const room = (actions.len - 1) -| cur_idx;
                const take = @min(remaining, room);
                state.selected_action = actions[cur_idx + take];
                remaining -= take;
            }
        }
        if (remaining > 0) {
            state.detail_scroll = @min(vp.max_scroll, vp.scroll +| remaining);
        }
        return true;
    }

    var remaining: usize = @intCast(-delta);
    if (vp.scroll > 0) {
        const take = @min(remaining, vp.scroll);
        state.detail_scroll = vp.scroll - take;
        remaining -= take;
    }
    if (remaining > 0 and actions.len > 0) {
        if (state.selected_action) |sel| {
            const cur_idx = menu.actionIndex(r, sel) orelse 0;
            state.selected_action = actions[cur_idx -| remaining];
        }
    }
    return true;
}

/// Ensures newly set feedback is immediately visible: on tall screens feedback
/// stays pinned above actions; on short screens (such as 80x12) where feedback
/// is prepended to the scrollable body, resets scroll to 0 so line 0 shows.
pub fn scrollDetailToFeedback(
    alloc: Allocator,
    state: *menu.State,
    filter: []const u8,
    width: u16,
    row_budget: u16,
) !void {
    const vp = try inspectDetailViewport(alloc, .{ .state = state.*, .filter = filter }, width, row_budget);
    if (vp.feedback_first_line) |fb_line| {
        if (fb_line == 0) state.detail_scroll = 0;
    }
}

pub const LogStepAction = union(enum) {
    scrolled,
    load_earlier: u64,
    load_later: u64,
    unchanged,
};

fn logViewBodyCols(width: u16) usize {
    return @max(@as(usize, width) -| (row_indent + 1), 1);
}

fn logViewVisibleLines(row_count: u16) usize {
    const show_header = row_count > title_rows;
    const header: u16 = if (show_header) title_rows else 0;
    const content_rows: usize = @as(usize, row_count - header);
    // Reserve 1 row for the compact position/status line when content_rows > 1.
    return if (content_rows > 1) content_rows - 1 else content_rows;
}

fn effectiveLogScroll(log_view: menu.LogView, max_scroll: usize) usize {
    if (log_view.anchor_pending) {
        return if (log_view.anchor == .tail) max_scroll else 0;
    }
    return @min(log_view.scroll, max_scroll);
}

/// Steps scrolling or bounded byte-page navigation inside `.log_view`.
/// Never performs disk I/O; returns `.load_earlier` / `.load_later` when the
/// caller should schedule an off-input-path page read.
pub fn stepLogNavigation(
    alloc: Allocator,
    state: *menu.State,
    width: u16,
    row_budget: u16,
    delta: i32,
    page_mode: bool,
) !LogStepAction {
    if (!state.active or state.screen != .log_view or delta == 0) return .unchanged;
    const bytes = state.log_view.bytes orelse return .unchanged;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const lines = try wrapTerminalSafeText(arena_state.allocator(), bytes, logViewBodyCols(width));
    const total_rows = @as(usize, title_rows) + 1 + @max(lines.len, 1);
    const row_count: u16 = @intCast(@min(@as(usize, row_budget), total_rows));
    const visible = logViewVisibleLines(row_count);
    const max_scroll = lines.len -| visible;

    const cur_scroll = effectiveLogScroll(state.log_view, max_scroll);
    state.log_view.scroll = cur_scroll;
    state.log_view.anchor_pending = false;

    const step: usize = if (page_mode) @max(visible, 1) else @intCast(@abs(delta));
    if (delta < 0) {
        if (cur_scroll > 0) {
            state.log_view.scroll = cur_scroll -| step;
            return .scrolled;
        }
        if (state.log_view.hasEarlier() and !state.log_view.loading) {
            return .{ .load_earlier = state.log_view.window_start };
        }
        return .unchanged;
    }
    if (cur_scroll < max_scroll) {
        state.log_view.scroll = @min(max_scroll, cur_scroll +| step);
        return .scrolled;
    }
    if (state.log_view.hasLater() and !state.log_view.loading) {
        return .{ .load_later = state.log_view.window_end };
    }
    return .unchanged;
}

pub fn menuRowCount(alloc: Allocator, p: Projection, width: u16, row_budget: u16) !u16 {
    if (!p.active() or row_budget == 0) return 0;
    switch (p.state.screen) {
        .list => {
            var buf: [monitor.max_menu_rows]menu.Row = undefined;
            const rows = p.filtered(&buf);
            var title_buf: [48]u8 = undefined;
            const cell_ctx = ListCellCtx{ .rows = rows, .label_cap = maxLabelWidth(width), .now_ms = p.state.now_ms };
            const spec = listSpec(p, formatListTitle(&title_buf, p.state.tab, rows.len), &cell_ctx);
            return menu_frame.layout(spec, row_budget).row_count;
        },
        .detail => {
            const r = p.state.openRow() orelse return @min(row_budget, title_rows + 1);
            var arena_state: std.heap.ArenaAllocator = .init(alloc);
            defer arena_state.deinit();
            const built = try buildDetail(arena_state.allocator(), p, r, width);
            const total = @as(usize, title_rows) + detailTotalContentRows(built);
            return @intCast(@min(@as(usize, row_budget), total));
        },
        .edit_interval => {
            const r = p.state.openRow() orelse return @min(row_budget, title_rows + 1);
            var arena_state: std.heap.ArenaAllocator = .init(alloc);
            defer arena_state.deinit();
            const lines = try buildEditIntervalLines(arena_state.allocator(), p, r, width);
            const total = @as(usize, title_rows) + lines.len;
            return @intCast(@min(@as(usize, row_budget), total));
        },
        .log_view => {
            if (p.state.log_view.loading and p.state.log_view.bytes == null) {
                return @min(row_budget, title_rows + 1);
            }
            if (p.state.log_view.error_message) |msg| {
                var arena_state: std.heap.ArenaAllocator = .init(alloc);
                defer arena_state.deinit();
                const wrapped = try wrapTerminalSafeText(arena_state.allocator(), msg, logViewBodyCols(width));
                return @intCast(@min(@as(usize, row_budget), @as(usize, title_rows) + wrapped.len));
            }
            const bytes = p.state.log_view.bytes orelse return @min(row_budget, title_rows + 2);
            var arena_state: std.heap.ArenaAllocator = .init(alloc);
            defer arena_state.deinit();
            const wrapped = try wrapTerminalSafeText(arena_state.allocator(), bytes, logViewBodyCols(width));
            const total = @as(usize, title_rows) + 1 + @max(wrapped.len, 1);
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
            var buf: [monitor.max_menu_rows]menu.Row = undefined;
            const rows = p.filtered(&buf);
            var title_buf: [48]u8 = undefined;
            const cell_ctx = ListCellCtx{ .rows = rows, .label_cap = maxLabelWidth(width), .now_ms = p.state.now_ms };
            const spec = listSpec(p, formatListTitle(&title_buf, p.state.tab, rows.len), &cell_ctx);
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
                        2 => try menu_frame.composeMessageRow(alloc, "This monitor is no longer available.", width),
                        else => .empty,
                    };
                }
                return out;
            };
            const title = try fmt_rt.allocPrint(arena, "{s} · {s}", .{ r.id, r.label });
            const built = try buildDetail(arena, p, r, width);
            const lay = layoutDetail(built, r, p.state.selected_action, p.state.detail_scroll, row_count);
            const actions_start_row: usize = @as(usize, row_count) -| lay.action_slot;
            const feedback_start_row: usize = actions_start_row -| lay.feedback_slot;
            while (made < row_count) : (made += 1) {
                if (lay.header >= 1 and made == 0) {
                    out[made] = try menu_frame.composeTitleRow(alloc, title, null, width);
                    continue;
                }
                if (lay.header >= 2 and made == 1) {
                    out[made] = .empty;
                    continue;
                }
                const row_idx: usize = made;
                if (lay.action_slot > 0 and row_idx >= actions_start_row) {
                    const slot_idx = row_idx - actions_start_row;
                    if (lay.show_all_actions) {
                        const act = built.actions[slot_idx];
                        out[made] = try composeDetailLine(alloc, arena, .{ .action_row = .{
                            .action = act,
                            .kind = r.kind,
                            .id = r.id,
                            .run_active = r.run_active,
                            .selected = p.state.selected_action == act,
                        } }, width);
                    } else {
                        const pinned_act = if (p.state.selected_action) |sel|
                            (if (menu.actionIndex(r, sel) != null) sel else built.actions[0])
                        else
                            built.actions[0];
                        out[made] = try composeDetailLine(alloc, arena, .{ .action_row = .{
                            .action = pinned_act,
                            .kind = r.kind,
                            .id = r.id,
                            .run_active = r.run_active,
                            .selected = p.state.selected_action == pinned_act,
                        } }, width);
                    }
                    continue;
                }
                if (lay.feedback_slot > 0 and row_idx >= feedback_start_row) {
                    const fb_idx = row_idx - feedback_start_row;
                    out[made] = try composeDetailLine(alloc, arena, built.feedback_lines[fb_idx], width);
                    continue;
                }
                const rel: usize = @as(usize, made - lay.header);
                if (rel >= lay.visible_body) {
                    out[made] = .empty;
                    continue;
                }
                const line_idx = lay.scroll + rel;
                if (line_idx >= lay.scrollable_total) {
                    out[made] = .empty;
                    continue;
                }
                const line = if (!lay.pin_feedback and line_idx < built.feedback_lines.len)
                    built.feedback_lines[line_idx]
                else
                    built.body_lines[line_idx - (if (lay.pin_feedback) @as(usize, 0) else built.feedback_lines.len)];
                out[made] = try composeDetailLine(alloc, arena, line, width);
            }
            return out;
        },
        .edit_interval => {
            var arena_state: std.heap.ArenaAllocator = .init(alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const r = p.state.openRow() orelse {
                while (made < row_count) : (made += 1) {
                    out[made] = switch (made) {
                        0 => try menu_frame.composeTitleRow(alloc, "Change interval", null, width),
                        1 => .empty,
                        2 => try menu_frame.composeMessageRow(alloc, "This monitor is no longer available.", width),
                        else => .empty,
                    };
                }
                return out;
            };
            const title = try fmt_rt.allocPrint(arena, "{s} · Change interval", .{r.id});
            const lines = try buildEditIntervalLines(arena, p, r, width);
            const show_header = row_count > title_rows;
            const header: u16 = if (show_header) title_rows else 0;
            while (made < row_count) : (made += 1) {
                if (show_header and made == 0) {
                    out[made] = try menu_frame.composeTitleRow(alloc, title, null, width);
                    continue;
                }
                if (show_header and made == 1) {
                    out[made] = .empty;
                    continue;
                }
                const line_idx = made - header;
                if (line_idx >= lines.len) {
                    out[made] = .empty;
                    continue;
                }
                out[made] = try composeDetailLine(alloc, arena, lines[line_idx], width);
            }
            return out;
        },
        .log_view => {
            var arena_state: std.heap.ArenaAllocator = .init(alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const title = if (p.state.openRow()) |r|
                try fmt_rt.allocPrint(arena, "{s} · {s} · log", .{ r.id, r.label })
            else if (p.state.open_id) |id|
                try fmt_rt.allocPrint(arena, "{s} · log", .{id})
            else
                "Monitor log";
            const show_header = row_count > title_rows;
            const header: u16 = if (show_header) title_rows else 0;
            const lv = p.state.log_view;

            if (lv.loading and lv.bytes == null) {
                while (made < row_count) : (made += 1) {
                    out[made] = if (show_header and made == 0)
                        try menu_frame.composeTitleRow(alloc, title, null, width)
                    else if (show_header and made == 1)
                        .empty
                    else if (made == header)
                        try menu_frame.composeMessageRowAt(alloc, "Loading log...", width, row_indent)
                    else
                        .empty;
                }
                return out;
            }

            if (lv.error_message) |msg| {
                const wrapped = try wrapTerminalSafeText(arena, msg, logViewBodyCols(width));
                while (made < row_count) : (made += 1) {
                    if (show_header and made == 0) {
                        out[made] = try menu_frame.composeTitleRow(alloc, title, null, width);
                        continue;
                    }
                    if (show_header and made == 1) {
                        out[made] = .empty;
                        continue;
                    }
                    const rel: usize = @as(usize, made - header);
                    out[made] = if (rel < wrapped.len)
                        try composeDetailLine(alloc, arena, .{ .feedback_line = .{ .text = wrapped[rel], .is_error = true } }, width)
                    else
                        .empty;
                }
                return out;
            }

            const lines: []const []const u8 = if (lv.bytes) |bytes|
                try wrapTerminalSafeText(arena, bytes, logViewBodyCols(width))
            else
                &.{};
            const visible = logViewVisibleLines(row_count);
            const max_scroll = lines.len -| visible;
            const scroll = effectiveLogScroll(lv, max_scroll);
            const content_rows: usize = @as(usize, row_count - header);
            const show_meta = content_rows > 1;
            const meta_text = try formatLogMeta(arena, lv, lines.len, scroll, visible);

            while (made < row_count) : (made += 1) {
                if (show_header and made == 0) {
                    out[made] = try menu_frame.composeTitleRow(alloc, title, null, width);
                    continue;
                }
                if (show_header and made == 1) {
                    out[made] = .empty;
                    continue;
                }
                const rel: usize = @as(usize, made - header);
                if (show_meta and rel == 0) {
                    out[made] = try menu_frame.composeMessageRowAt(alloc, meta_text, width, row_indent);
                    continue;
                }
                const line_rel = rel - @as(usize, if (show_meta) 1 else 0);
                if (lines.len == 0) {
                    out[made] = if (line_rel == 0)
                        try menu_frame.composeMessageRowAt(alloc, "(empty log)", width, row_indent)
                    else
                        .empty;
                    continue;
                }
                const line_idx = scroll + line_rel;
                out[made] = if (line_idx < lines.len)
                    try composeDetailLine(alloc, arena, .{ .body_line = lines[line_idx] }, width)
                else
                    .empty;
            }
            return out;
        },
    }
}

fn formatLogMeta(arena: Allocator, lv: menu.LogView, total_lines: usize, scroll: usize, visible: usize) ![]const u8 {
    if (lv.total_bytes == 0) return "empty log";
    const files = if (lv.hasRolled()) ".log.1 + .log" else ".log";
    const first_line = if (total_lines == 0) 0 else scroll + 1;
    const last_line = @min(total_lines, scroll + visible);
    const start_byte = if (lv.window_end > lv.window_start) lv.window_start + 1 else lv.window_start;
    var out: std.Io.Writer.Allocating = .init(arena);
    try fmt_rt.print(&out.writer, "bytes {d}-{d}/{d} ({s}) · lines {d}-{d}/{d}", .{
        start_byte,
        lv.window_end,
        lv.total_bytes,
        files,
        first_line,
        last_line,
        total_lines,
    });
    if (lv.loading) try out.writer.writeAll(" · loading...");
    if (lv.hasEarlier()) try out.writer.writeAll(" · ↑ earlier");
    if (lv.hasLater()) try out.writer.writeAll(" · ↓ newer");
    return out.toOwnedSlice();
}

fn actionAnnotation(arena: Allocator, act: menu.Action, id: []const u8, run_active: bool) ![]const u8 {
    return switch (act) {
        .stop => fmt_rt.allocPrint(arena, "/monitor stop {s}", .{id}),
        .pause => "stops active run",
        .@"resume" => "needs permission",
        .check_now => if (run_active) "run in progress" else "keeps next due",
        .change_interval => "30s-30d · needs permission",
        .restart => "needs permission",
        .view_log => "retained output",
    };
}

fn composeMiddleEllipsizedFactRow(alloc: Allocator, label: []const u8, value: []const u8, width: u16, style: []const u8) !Row {
    var row: Row = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, ui_render.dim_style);
    if (width > 4) try row.appendNTimes(alloc, ' ', row_indent);
    const col = @min(fact_col, width);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, label, col -| row_indent);
    try row_text.appendSpacesToColumn(alloc, &row, col);
    try row.appendSlice(alloc, ui_render.reset_style);
    try row.appendSlice(alloc, style);
    try row_text.appendTerminalSafeSingleLineMiddleEllipsized(alloc, &row, value, @as(usize, width) -| col);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn composeDetailLine(alloc: Allocator, arena: Allocator, line: DetailLine, width: u16) !Row {
    const budget = @as(usize, width) -| 1;
    const indent = if (budget > row_indent) row_indent else 0;
    const room = budget -| indent;
    switch (line) {
        .blank => return .empty,
        .fact => |f| {
            const safe_width: u16 = if (width > 1) width - 1 else width;
            if (f.middle_ellipsize) {
                return composeMiddleEllipsizedFactRow(alloc, f.label, f.value, safe_width, f.style);
            }
            return row_text.composeFactRow(alloc, f.label, f.value, safe_width, fact_col, f.style, row_indent);
        },
        .section => |label| return menu_frame.composeMessageRowAt(alloc, label, width, row_indent),
        .body_line => |text| {
            var row: Row = .empty;
            errdefer row.deinit(alloc);
            try row.appendNTimes(alloc, ' ', indent);
            try row_text.appendSingleLineEllipsized(alloc, &row, text, room);
            return row;
        },
        .note_line => |text| return menu_frame.composeMessageRowAt(alloc, text, width, row_indent),
        .feedback_line => |fb| {
            var row: Row = .empty;
            errdefer row.deinit(alloc);
            try row.appendSlice(alloc, if (fb.is_error) ui_render.selected_completion_style else ui_render.dim_style);
            try row.appendNTimes(alloc, ' ', indent);
            try row_text.appendSingleLineEllipsized(alloc, &row, fb.text, room);
            try row.appendSlice(alloc, ui_render.reset_style);
            return row;
        },
        .action_row => |act| {
            var row: Row = .empty;
            errdefer row.deinit(alloc);
            try row.appendSlice(alloc, if (act.selected) ui_render.selected_completion_style else ui_render.dim_style);
            try row.appendNTimes(alloc, ' ', indent);
            try row_text.appendSingleLineEllipsized(alloc, &row, act.action.label(act.kind), room);
            if (width >= 56) {
                const cmd_col: usize = 22;
                try row_text.appendSpacesToColumn(alloc, &row, cmd_col);
                try row.appendSlice(alloc, ui_render.reset_style);
                try row.appendSlice(alloc, ui_render.dim_style);
                const annotation = try actionAnnotation(arena, act.action, act.id, act.run_active);
                try row_text.appendTerminalSafeSingleLine(alloc, &row, annotation, budget -| cmd_col);
            }
            try row.appendSlice(alloc, ui_render.reset_style);
            return row;
        },
    }
}

pub fn hintVariants(p: Projection) []const []const u8 {
    if (comptime !monitor.supported) return &.{};
    return switch (p.state.screen) {
        .list => blk: {
            var buf: [monitor.max_menu_rows]menu.Row = undefined;
            const rows = p.filtered(&buf);
            const show_tabs = p.state.hasRecentRows() or p.state.tab == .recent;
            if (rows.len == 0) {
                if (show_tabs) {
                    break :blk if (p.state.tab == .active)
                        &.{ "tab recent     esc close", "tab  esc" }
                    else
                        &.{ "tab active     esc close", "tab  esc" };
                }
                break :blk &.{"esc close"};
            }
            if (show_tabs) {
                break :blk if (p.state.tab == .active) &.{
                    "↑↓ navigate     enter open     tab recent     esc close",
                    "↑↓ move  enter open  tab  esc",
                    "enter open  tab  esc",
                    "enter esc",
                } else &.{
                    "↑↓ navigate     enter open     tab active     esc close",
                    "↑↓ move  enter open  tab  esc",
                    "enter open  tab  esc",
                    "enter esc",
                };
            }
            break :blk &.{
                "↑↓ navigate     enter open     esc close",
                "↑↓ move  enter open  esc",
                "enter open  esc close",
                "enter esc",
            };
        },
        .detail => blk: {
            const can_run = p.state.selected_action != null and
                p.state.detail_action_visible and
                if (p.state.openRow()) |row| menu.actionIndex(row, p.state.selected_action) != null else false;
            if (!can_run) {
                break :blk if (!p.state.detail_action_visible) &.{
                    "↑↓ scroll     esc back",
                    "↑↓ scroll  esc back",
                    "esc back",
                } else &.{
                    "↑↓ scroll / select     esc back",
                    "↑↓ scroll  esc back",
                    "esc back",
                };
            }
            break :blk &.{
                "↑↓ action     enter run     esc back",
                "↑↓ move  enter run  esc back",
                "enter run  esc back",
                "enter esc",
            };
        },
        .edit_interval => &.{
            "type duration (30s-30d)     enter apply     esc cancel",
            "enter apply  esc cancel",
            "enter esc",
        },
        .log_view => &.{
            "↑↓ scroll     ←→ page     esc back",
            "↑↓ scroll  ←→ page  esc back",
            "↑↓ scroll  esc back",
            "esc back",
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

fn renderToVtText(alloc: Allocator, p: Projection, width: u16, row_budget: u16) ![]u8 {
    const count = try menuRowCount(alloc, p, width, row_budget);
    const rows = try composeRows(alloc, p, width, count);
    defer {
        for (rows) |*r| r.deinit(alloc);
        alloc.free(rows);
    }
    var grid = try vt_emulator.Grid.init(alloc, @max(width, 1), @max(count, 1));
    defer grid.deinit();
    for (rows, 0..) |r, idx| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(r.items) < width);
        var pos_buf: [32]u8 = undefined;
        try grid.feed(try std.mem.print(&pos_buf, "\x1b[{d};1H", .{idx + 1}));
        try grid.feed(r.items);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (0..count) |idx| {
        try grid.rowTextTrimmed(@intCast(idx + 1), &out);
        try out.append(alloc, '\n');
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
            .selected_action = .stop,
            .rows = @constCast(&detail_rows_data),
        },
    };
    const detail_count = try menuRowCount(alloc, detail_p, 60, 16);
    try std.testing.expect(detail_count >= 8);
    const joined = try renderToVtText(alloc, detail_p, 60, 16);
    defer alloc.free(joined);
    try std.testing.expect(std.mem.find(u8, joined, "schedule") != null);
    try std.testing.expect(std.mem.find(u8, joined, "5m") != null);
    try std.testing.expect(std.mem.find(u8, joined, "^MAIN GREEN$") != null);
    try std.testing.expect(std.mem.find(u8, joined, "4/100") != null);
    try std.testing.expect(std.mem.find(u8, joined, "mon-1.log") != null);
    try std.testing.expect(std.mem.find(u8, joined, "--paginate") != null);
    try std.testing.expect(std.mem.find(u8, joined, "Stop monitor") != null);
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
        try std.testing.expect(std.mem.find(u8, plain, "aaa…  ") != null);
    }
}

test "monitor controls: VT proof of narrow short detail scroll to both ends with pinned selected action and invisible action guard" {
    const alloc = std.testing.allocator;
    const long_cmd = "step1\nstep2\nstep3\nstep4\nstep5\nstep6\nstep7\nstep8\nstep9\nstep10";
    const rows_data = [_]menu.Row{.{
        .id = @constCast("mon-1"),
        .label = @constCast("long job"),
        .kind = .scheduled_command,
        .body = @constCast(long_cmd),
        .every = @constCast("5m"),
        .events_emitted = 1,
    }};
    var state: menu.State = .{
        .active = true,
        .screen = .detail,
        .open_id = @constCast("mon-1"),
        .open_status = .running,
        .selected_action = .stop,
        .rows = @constCast(&rows_data),
    };

    // At 40 cols x 8 rows (6 content lines), top facts are visible at scroll 0 and one selected action stays pinned at the bottom.
    const top_vp = try inspectDetailViewport(alloc, .{ .state = state }, 40, 8);
    try std.testing.expect(top_vp.selected_action_visible);
    const top_vt = try renderToVtText(alloc, .{ .state = state }, 40, 8);
    defer alloc.free(top_vt);
    try std.testing.expect(std.mem.find(u8, top_vt, "schedule") != null);
    try std.testing.expect(std.mem.find(u8, top_vt, "Stop monitor") != null);

    // At 40 cols x 1 row (no room for both context and action), selected_action_visible is false so Enter cannot fire blindly.
    const tiny_vp = try inspectDetailViewport(alloc, .{ .state = state }, 40, 1);
    try std.testing.expect(!tiny_vp.selected_action_visible);

    // Step Down all the way to the bottom -> Change interval becomes selected and pinned on the VT grid alongside step10.
    for (0..40) |_| {
        _ = try stepDetailNavigation(alloc, &state, "", 40, 8, 1);
    }
    const bot_vp = try inspectDetailViewport(alloc, .{ .state = state }, 40, 8);
    try std.testing.expect(bot_vp.selected_action_visible);
    try std.testing.expectEqual(@as(?menu.Action, .change_interval), state.selected_action);
    const bot_vt = try renderToVtText(alloc, .{ .state = state }, 40, 8);
    defer alloc.free(bot_vt);
    try std.testing.expect(std.mem.find(u8, bot_vt, "step10") != null);
    try std.testing.expect(std.mem.find(u8, bot_vt, "Change interval") != null);

    // Step Up all the way back to the top -> scroll reaches 0, top facts return, and Stop monitor is selected again.
    for (0..40) |_| {
        _ = try stepDetailNavigation(alloc, &state, "", 40, 8, -1);
    }
    try std.testing.expectEqual(@as(usize, 0), state.detail_scroll);
    try std.testing.expectEqual(@as(?menu.Action, .stop), state.selected_action);
    const back_vp = try inspectDetailViewport(alloc, .{ .state = state }, 40, 8);
    try std.testing.expect(back_vp.selected_action_visible);
    const back_vt = try renderToVtText(alloc, .{ .state = state }, 40, 8);
    defer alloc.free(back_vt);
    try std.testing.expect(std.mem.find(u8, back_vt, "schedule") != null);
    try std.testing.expect(std.mem.find(u8, back_vt, "Stop monitor") != null);
}

test "monitor controls: presentation renders tabs, plain permission wording, and interval editor within width" {
    const alloc = std.testing.allocator;
    const rows_data = [_]menu.Row{
        .{
            .id = @constCast("mon-1"),
            .label = @constCast("health"),
            .kind = .scheduled_command,
            .body = @constCast("echo ok"),
            .every = @constCast("5m"),
            .events_emitted = 1,
            .status = .paused,
        },
        .{
            .id = @constCast("mon-2"),
            .label = @constCast("watch"),
            .kind = .stream,
            .body = @constCast("tail -f log"),
            .events_emitted = 2,
            .status = .ended,
            .stop_reason = .user_stopped,
        },
    };

    const recent_vt = try renderToVtText(alloc, .{
        .state = .{ .active = true, .screen = .list, .tab = .recent, .rows = @constCast(&rows_data) },
    }, 100, 14);
    defer alloc.free(recent_vt);
    try std.testing.expect(std.mem.find(u8, recent_vt, "Recent") != null);
    try std.testing.expect(std.mem.find(u8, recent_vt, "mon-2") != null);
    try std.testing.expect(std.mem.find(u8, recent_vt, "stopped") != null);

    const ended_vt = try renderToVtText(alloc, .{
        .state = .{
            .active = true,
            .screen = .detail,
            .open_id = @constCast("mon-2"),
            .selected_action = .restart,
            .feedback = @constCast("Restarting this monitor needs a new permission check."),
            .feedback_is_error = true,
            .rows = @constCast(&rows_data),
        },
    }, 80, 16);
    defer alloc.free(ended_vt);
    try std.testing.expect(std.mem.find(u8, ended_vt, "Restart watch") != null);
    try std.testing.expect(std.mem.find(u8, ended_vt, "needs permission") != null);
    try std.testing.expect(std.mem.find(u8, ended_vt, "fresh admission") == null);

    const edit_vt = try renderToVtText(alloc, .{
        .state = .{ .active = true, .screen = .edit_interval, .open_id = @constCast("mon-1"), .rows = @constCast(&rows_data) },
        .filter = "10m",
    }, 40, 14);
    defer alloc.free(edit_vt);
    try std.testing.expect(std.mem.find(u8, edit_vt, "10m") != null);
    try std.testing.expect(std.mem.find(u8, edit_vt, "cadence") == null);
    try std.testing.expect(std.mem.find(u8, edit_vt, "admission") == null);
}

fn renderToVtGrid(alloc: Allocator, p: Projection, width: u16, row_budget: u16) !vt_emulator.Grid {
    const count = try menuRowCount(alloc, p, width, row_budget);
    const rows = try composeRows(alloc, p, width, count);
    defer {
        for (rows) |*r| r.deinit(alloc);
        alloc.free(rows);
    }
    var grid = try vt_emulator.Grid.init(alloc, width, @max(count, 1));
    errdefer grid.deinit();
    for (rows, 0..) |r, idx| {
        if (idx > 0) try grid.feed("\r\n");
        try grid.feed(r.items);
    }
    return grid;
}

fn gridRowText(alloc: Allocator, grid: vt_emulator.Grid, row: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try grid.rowTextTrimmed(row, &out);
    return out.toOwnedSlice(alloc);
}

test "monitor details: VT grid renders live list, detail, warnings, and pinned stop across 100, 60, and 40 columns" {
    const alloc = std.testing.allocator;
    const now_ms: i64 = 1_765_890_125_000; // 2025-12-16 13:02:05 UTC
    const rows_data = [_]menu.Row{
        .{
            .id = @constCast("mon-1"),
            .label = @constCast("ci 日本語 café\xcc\x81 \x1b[31mcheck"),
            .kind = .scheduled_command,
            .live_state = .waiting,
            .body = @constCast("gh api repos/vercel-labs/fx/commits/main --paginate && echo done"),
            .every = @constCast("5m"),
            .until = @constCast("^MAIN GREEN$"),
            .events_emitted = 90,
            .started_at_ms = now_ms - 125_000,
            .last_check_ms = now_ms - 12_000,
            .last_exit_code = 7,
            .last_timed_out = true,
            .next_run_ms = now_ms + 45_000,
            .latest_output = @constCast("line-a\nline-b \x1b[32mgreen\x1b[0m\nline-c"),
            .log_path = @constCast("/Users/example/very/deep/profile/path/.fx/monitors/session-12345/mon-1.log"),
        },
        .{
            .id = @constCast("mon-2"),
            .label = @constCast("daily reminder"),
            .kind = .reminder,
            .live_state = .reminder,
            .body = @constCast("Check open PRs"),
            .every = @constCast("1d"),
            .events_emitted = 1,
            .started_at_ms = now_ms - 60_000,
            .next_run_ms = now_ms + 3600_000,
        },
    };

    // 1. List view across 100, 60, and 40 columns.
    const list_p = Projection{
        .state = .{
            .active = true,
            .screen = .list,
            .now_ms = now_ms,
            .rows = @constCast(&rows_data),
        },
    };
    for ([_]u16{ 100, 60, 40 }) |width| {
        var grid = try renderToVtGrid(alloc, list_p, width, 12);
        defer grid.deinit();
        const title = try gridRowText(alloc, grid, 1);
        defer alloc.free(title);
        try std.testing.expectEqualStrings("Monitors 2", title);
        const r1 = try gridRowText(alloc, grid, 3);
        defer alloc.free(r1);
        const r2 = try gridRowText(alloc, grid, 4);
        defer alloc.free(r2);
        try std.testing.expect(std.mem.find(u8, r1, "mon-1") != null);
        try std.testing.expect(std.mem.find(u8, r2, "mon-2") != null);
        try std.testing.expect(std.mem.findScalar(u8, r1, 0x1b) == null);
        if (width >= 60) {
            // Timeout warning beats failure and low_events in priority on list row.
            try std.testing.expect(std.mem.find(u8, r1, "! timed out") != null);
            try std.testing.expect(std.mem.find(u8, r2, "in 1h") != null);
        }
    }

    // 2. Detail view across 100, 60, and 40 columns with scroll=0 and scroll=8:
    //    Stop monitor stays pinned on the bottom row and log filename stays readable at 40 cols.
    for ([_]u16{ 100, 60, 40 }) |width| {
        for ([_]usize{ 0, 8 }) |scroll| {
            const detail_p = Projection{
                .state = .{
                    .active = true,
                    .screen = .detail,
                    .open_id = @constCast("mon-1"),
                    .detail_scroll = scroll,
                    .now_ms = now_ms,
                    .rows = @constCast(&rows_data),
                },
            };
            const row_count = try menuRowCount(alloc, detail_p, width, 14);
            var grid = try renderToVtGrid(alloc, detail_p, width, 14);
            defer grid.deinit();

            var all_text: std.ArrayList(u8) = .empty;
            defer all_text.deinit(alloc);
            for (1..row_count + 1) |row_1b| {
                const line = try gridRowText(alloc, grid, @intCast(row_1b));
                defer alloc.free(line);
                try std.testing.expect(display_width.visibleWidth(line) < width);
                try std.testing.expect(std.mem.findScalar(u8, line, 0x1b) == null);
                try all_text.appendSlice(alloc, line);
                try all_text.append(alloc, '\n');
            }

            // Bottom row is always the pinned Stop monitor action.
            const bottom = try gridRowText(alloc, grid, row_count);
            defer alloc.free(bottom);
            try std.testing.expect(std.mem.find(u8, bottom, "Stop monitor") != null);

            if (scroll == 0) {
                try std.testing.expect(std.mem.find(u8, all_text.items, "waiting · schedule") != null);
                if (width <= 44) {
                    try std.testing.expect(std.mem.find(u8, all_text.items, "timed out · 10 left") != null);
                } else {
                    try std.testing.expect(std.mem.find(u8, all_text.items, "last check timed out (retrying) · 10 left") != null);
                }
                try std.testing.expect(std.mem.find(u8, all_text.items, "13:00:00 · 2m 5s") != null);
                try std.testing.expect(std.mem.find(u8, all_text.items, "5m · next in 45s") != null);
                try std.testing.expect(std.mem.find(u8, all_text.items, "90/100 (10 left)") != null);
                try std.testing.expect(std.mem.find(u8, all_text.items, "mon-1.log") != null);
            } else {
                try std.testing.expect(std.mem.find(u8, all_text.items, "latest output") != null);
                try std.testing.expect(std.mem.find(u8, all_text.items, "line-c") != null);
                try std.testing.expect(std.mem.find(u8, all_text.items, "\\x1b") != null);
            }
        }
    }
}

test "monitor log: VT grid renders terminal-safe paged log view across 100 and 40 columns and requests earlier/later pages at bounds" {
    const alloc = std.testing.allocator;
    const rows_data = [_]menu.Row{.{
        .id = @constCast("mon-1"),
        .label = @constCast("app-logs"),
        .kind = .stream,
        .body = @constCast("tail -f app.log"),
        .has_log_file = true,
    }};
    const page_text = "line-01\nline-02 \x1b[31mRED\x1b[0m\nline-03\nline-04\nline-05\nline-06\nline-07\nline-08\nline-09\nline-10\n";
    var state: menu.State = .{
        .active = true,
        .screen = .log_view,
        .open_id = @constCast("mon-1"),
        .rows = @constCast(&rows_data),
        .log_view = .{
            .request_id = 1,
            .bytes = @constCast(page_text),
            .window_start = 100,
            .window_end = 100 + page_text.len,
            .total_bytes = 500,
            .older_bytes = 250,
            .current_bytes = 250,
            .anchor = .tail,
            .anchor_pending = true,
        },
    };

    for ([_]u16{ 100, 40 }) |width| {
        const vt = try renderToVtText(alloc, .{ .state = state }, width, 8);
        defer alloc.free(vt);
        try std.testing.expect(std.mem.find(u8, vt, "mon-1 · app-logs · log") != null);
        try std.testing.expect(std.mem.find(u8, vt, "line-10") != null);
        try std.testing.expect(std.mem.findScalar(u8, vt, 0x1b) == null);
    }

    // At tail boundary, pressing Down triggers load_later at window_end.
    const later = try stepLogNavigation(alloc, &state, 80, 8, 1, false);
    try std.testing.expectEqual(LogStepAction{ .load_later = 100 + page_text.len }, later);

    // Paging up brings line-01 and escaped ANSI line into view, then triggers load_earlier at window_start.
    var earlier: LogStepAction = .unchanged;
    for (0..6) |_| {
        earlier = try stepLogNavigation(alloc, &state, 80, 8, -1, true);
        if (earlier == .load_earlier) break;
    }
    try std.testing.expectEqual(LogStepAction{ .load_earlier = 100 }, earlier);
    const top_vt = try renderToVtText(alloc, .{ .state = state }, 80, 8);
    defer alloc.free(top_vt);
    try std.testing.expect(std.mem.find(u8, top_vt, "line-01") != null);
    try std.testing.expect(std.mem.find(u8, top_vt, "\\x1b") != null);
}

test "short monitor: 80x12 detail with interval feedback keeps one visible selected action pinned, feedback readable, and drops enter hint when row_budget <= 1" {
    const alloc = std.testing.allocator;
    const rows_data = [_]menu.Row{.{
        .id = @constCast("mon-1"),
        .label = @constCast("health check"),
        .kind = .scheduled_command,
        .body = @constCast("echo ok"),
        .every = @constCast("5m"),
        .events_emitted = 1,
        .has_log_file = true,
    }};
    var state: menu.State = .{
        .active = true,
        .screen = .detail,
        .open_id = @constCast("mon-1"),
        .open_status = .running,
        .selected_action = .change_interval,
        .feedback = @constCast("Changing the interval to 10m needs a new permission check. Allow the new interval in /permissions, then try again."),
        .feedback_is_error = true,
        .rows = @constCast(&rows_data),
    };

    // 80x12 gives inlinePickerRowBudgetCapped(12, 0, 0, 18) == 2 rows.
    const vp2 = try inspectDetailViewport(alloc, .{ .state = state }, 80, 2);
    try std.testing.expect(vp2.selected_action_visible);
    const vt2 = try renderToVtText(alloc, .{ .state = state }, 80, 2);
    defer alloc.free(vt2);
    try std.testing.expect(std.mem.find(u8, vt2, "Changing the interval to 10m") != null);
    try std.testing.expect(std.mem.find(u8, vt2, "Change interval") != null);

    // Stepping Down past the last action keeps one action pinned and scrolls the rest of feedback into view.
    for (0..2) |_| {
        _ = try stepDetailNavigation(alloc, &state, "", 80, 2, 1);
    }
    const vt2_scrolled = try renderToVtText(alloc, .{ .state = state }, 80, 2);
    defer alloc.free(vt2_scrolled);
    try std.testing.expect(std.mem.find(u8, vt2_scrolled, "then try again.") != null);
    try std.testing.expect(std.mem.find(u8, vt2_scrolled, "View log") != null);

    // At row_budget == 1 (80x11 or smaller), truly no action fits alongside context; hint must not advertise Enter.
    const vp1 = try inspectDetailViewport(alloc, .{ .state = state }, 80, 1);
    try std.testing.expect(!vp1.selected_action_visible);
    var tiny_state = state;
    tiny_state.detail_action_visible = vp1.selected_action_visible;
    for (hintVariants(.{ .state = tiny_state })) |variant| {
        try std.testing.expect(std.mem.find(u8, variant, "enter") == null);
    }
}
