//! A bottom overlay for the selected /btw exchange and its recent history.
const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const side = @import("../../core/input/side_chat_view.zig");
const display = @import("../../core/shared/display_width.zig");
const row_text = @import("row_text.zig");
const render = @import("../render.zig");

const max_rows = 14;
const visible_earlier_questions = 5;
const failed = "No answer. Ask again below.";
const working = "Asking a side question…";
const close_keys = "esc to close";
const answer_keys = "c to copy · f to fork · esc to close";
const history_keys = "tab to browse · c to copy · f to fork · x to clear history · esc to close";
const browsing_keys = "tab to browse · c to copy · x to clear history · esc to close";
const editing_keys = "enter to send · esc to close";

pub fn reserved(pane: side.Pane, width: u16, terminal_rows: u16) u16 {
    const budget = @min(max_rows, terminal_rows / 2);
    if (pane.current()) |exchange| {
        var scan: Scan = .{ .width = width };
        scan.fill(answerText(exchange));
        const history_rows: u16 = @intCast(visibleQuestions(pane).len);
        return @min(budget, 4 +| history_rows +| @as(u16, @intCast(@min(scan.count, max_rows))));
    }
    return @min(budget, 3);
}

fn answerText(exchange: side.Exchange) []const u8 {
    return exchange.answer orelse if (exchange.failed) failed else working;
}

fn visibleQuestions(pane: side.Pane) struct { start: usize, len: usize } {
    const selected = pane.selected orelse return .{ .start = 0, .len = 0 };
    const max = 1 + visible_earlier_questions;
    const start = @min(selected, pane.history.len -| max);
    return .{ .start = start, .len = @min(max, pane.history.len - start) };
}

fn questionWindow(pane: side.Pane, row_count: u16) struct { start: usize, len: u16 } {
    const window = visibleQuestions(pane);
    const visible = @min(@as(u16, @intCast(window.len)), @max(@as(u16, 1), row_count -| 5));
    const selected = pane.selected orelse return .{ .start = 0, .len = 0 };
    return .{ .start = @min(selected, window.start + window.len - visible), .len = visible };
}

const Scan = struct {
    width: u16,
    lines: [][]const u8 = &.{},
    start: usize = 0,
    count: usize = 0,

    fn push(self: *Scan, line: []const u8) void {
        const index = self.count;
        self.count += 1;
        if (index >= self.start and index - self.start < self.lines.len) self.lines[index - self.start] = line;
    }

    fn fill(self: *Scan, text: []const u8) void {
        var logical = std.mem.splitScalar(u8, text, '\n');
        while (logical.next()) |paragraph| {
            var rest = paragraph;
            while (true) {
                const available = @max(self.width -| 4, 2);
                const cut = display.wrapCutIgnoringAnsi(rest, available);
                self.push(cut);
                if (cut.len == 0 or cut.len == rest.len) break;
                rest = std.mem.trimStart(u8, rest[cut.len..], " \t");
                if (rest.len == 0) break;
            }
        }
    }
};

fn bodyRows(pane: side.Pane, row_count: u16) u16 {
    const question_rows = questionWindow(pane, row_count).len;
    const for_spacing: u16 = if (row_count >= question_rows + 5) 2 else 0;
    return row_count -| (2 + question_rows + for_spacing);
}

pub fn maxScroll(pane: side.Pane, width: u16, row_count: u16) usize {
    const choice = pane.current() orelse return 0;
    var scan: Scan = .{ .width = width };
    scan.fill(answerText(choice));
    return scan.count -| bodyRows(pane, row_count);
}

pub const Rows = struct {
    lines: [max_rows][]const u8 = @splat(""),
    count: u16 = 0,

    pub fn init(pane: side.Pane, width: u16, row_count: u16) Rows {
        var result: Rows = .{};
        const exchange = pane.current() orelse return result;
        const visible = bodyRows(pane, row_count);
        if (visible == 0) return result;
        const text = answerText(exchange);
        var scan: Scan = .{ .width = width };
        scan.fill(text);
        const offset = @min(pane.scroll_back, scan.count -| visible);
        result.count = @intCast(@min(visible, scan.count));
        var viewport: Scan = .{ .width = width, .start = offset, .lines = result.lines[0..result.count] };
        viewport.fill(text);
        return result;
    }

    pub fn compose(self: *const Rows, alloc: std.mem.Allocator, pane: side.Pane, width: u16, row: u16, row_count: u16) !std.ArrayList(u8) {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        if (row == 0) {
            for (0..width) |_| try out.appendSlice(alloc, "▔");
            return out;
        }
        const selected = pane.selected;
        const current = pane.current();
        const window = questionWindow(pane, row_count);
        const last_row = row + 1 == row_count;
        if (last_row) {
            const complete = if (current) |exchange| exchange.answer != null else false;
            const can_fork = complete and selected == pane.history.len -| 1;
            const full_keys = if (pane.editing) editing_keys else if (!complete) close_keys else if (pane.history.len > 1)
                (if (can_fork) history_keys else browsing_keys)
            else if (can_fork) answer_keys else close_keys;
            const keys = if (!pane.editing and pane.history.len > 1 and width < 74 and complete)
                (if (can_fork) "tab browse · c copy · f fork · x clear · esc close" else "tab browse · c copy · x clear · esc close")
            else
                full_keys;
            var hint: [128]u8 = undefined;
            const close = "esc twice to close";
            const configured = if (pane.double_esc_to_close)
                fmt_rt.bufPrint(&hint, "{s}{s}", .{ keys[0 .. std.mem.find(u8, keys, "esc") orelse keys.len], close }) catch close
            else
                keys;
            try append(alloc, &out, "  ", if (pane.notice.len > 0) pane.notice else configured, width, render.hint_style);
        } else if (current == null) {
            if (row == 1) try append(alloc, &out, "  ", side.usage, width, render.hint_style);
        } else if (row <= window.len) {
            const index = window.start + row - 1;
            const active = selected == index;
            const prefix = "  /btw ";
            try row_text.appendClipped(alloc, &out, "  ", width);
            try out.appendSlice(alloc, if (active) render.bold_style else render.dim_style);
            try row_text.appendClipped(alloc, &out, "/btw ", width -| 2);
            try out.appendSlice(alloc, render.reset_style);
            try out.appendSlice(alloc, render.hint_style);
            const text = pane.history[index].question;
            try row_text.appendClippedEllipsized(alloc, &out, text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len], width -| @as(u16, @intCast(prefix.len)));
            try out.appendSlice(alloc, render.reset_style);
        } else {
            const body_start = 1 + window.len + @as(u16, @intFromBool(row_count >= window.len + 5));
            if (row >= body_start and row - body_start < self.count) {
                try append(alloc, &out, "    ", self.lines[row - body_start], width, if (current.?.answer == null) render.hint_style else "");
            }
        }
        return out;
    }
};

fn append(alloc: std.mem.Allocator, out: *std.ArrayList(u8), prefix: []const u8, text: []const u8, width: u16, style: []const u8) !void {
    try row_text.appendClipped(alloc, out, prefix, width);
    try out.appendSlice(alloc, style);
    try row_text.appendClippedEllipsized(alloc, out, text, width -| @as(u16, @intCast(prefix.len)));
    try out.appendSlice(alloc, render.reset_style);
}

test "side question pane wraps the selected answer, keeps its key row, and scrolls at small sizes" {
    const allocator = std.testing.allocator;
    const items = [_]side.Exchange{
        .{ .question = "First", .answer = "An earlier answer." },
        .{ .question = "Current", .answer = "One short line.\nTwo short lines.\nThree short lines." },
    };
    var pane: side.Pane = .{ .history = &items, .selected = 1, .editing = false, .scroll_back = 0, .notice = "" };
    const width = 34;
    const row_count = reserved(pane, width, 12);
    try std.testing.expectEqual(@as(u16, 6), row_count);
    try std.testing.expectEqual(@as(usize, 2), maxScroll(pane, width, row_count));
    var rows = Rows.init(pane, width, row_count);
    try std.testing.expectEqualStrings("One short line.", rows.lines[0]);
    pane.scroll_back = 1;
    rows = Rows.init(pane, width, row_count);
    try std.testing.expectEqualStrings("Two short lines.", rows.lines[0]);
    for (0..row_count) |index| {
        var row = try rows.compose(allocator, pane, width, @intCast(index), row_count);
        defer row.deinit(allocator);
        try std.testing.expect(display.visibleWidthIgnoringAnsi(row.items) <= width);
        if (index + 1 == row_count) try std.testing.expect(std.mem.find(u8, row.items, "tab browse") != null);
    }
}
