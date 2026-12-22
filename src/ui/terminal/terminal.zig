const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const child_wait = @import("../../core/shared/child_wait.zig");
const types = @import("../../core/shared/types.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const terminal_hangup = @import("../../core/shared/terminal_hangup.zig");
const contracts = @import("../../core/terminal/contracts.zig");

pub const interactive_mode_enable_sequence = "\x1b[>4;2m\x1b[>1u\x1b[?2004h\x1b[?5522h\x1b[?7l";
const interactive_mode_enable_without_paste_events_sequence = "\x1b[>4;2m\x1b[>1u\x1b[?2004h\x1b[?7l";
const tmux_interactive_mode_enable_sequence = "\x1b[>4;2m\x1b[?2004h\x1b[?7l";
const bracketed_paste_enable_sequence = "\x1b[?2004h";
pub const paste_events_enable_sequence = "\x1b[?5522h";
pub const paste_events_disable_sequence = "\x1b[?5522l";
const paste_events_mode_query_sequence = "\x1b[?5522$p";
pub const paste_events_disable_with_fence_sequence =
    paste_events_disable_sequence ++ paste_events_mode_query_sequence ++ theme_response_fence_query;

/// Frame-attached DEC mode 5522 transition so paste-event suppression commits
/// atomically with the frame that shows or hides a decision/auth surface
/// (`disable` before painted cells; `enable` after painted cells, R1.8, R4.1).
pub const PasteEventsTransition = enum { none, disable, enable };
const bracketed_and_paste_events_enable_sequence = "\x1b[?2004h\x1b[?5522h";
pub const theme_notification_enable_sequence = "\x1b[?2031h";
pub const theme_notification_disable_sequence = "\x1b[?2031l";
pub const theme_color_scheme_query = "\x1b[?996n";
pub const focus_reporting_enable_sequence = "\x1b[?1004h";
pub const focus_reporting_disable_sequence = "\x1b[?1004l";
const theme_background_query = "\x1b]11;?\x1b\\";
pub const theme_response_fence_query = "\x1b[c";
pub const theme_background_query_with_fence = theme_background_query ++ theme_response_fence_query;
/// Returns the terminal's default text color to its own, after a theme set
/// one with `writeForeground`. Uses BEL termination (no trailing semicolon).
pub const foreground_reset_sequence = "\x1b]110\x07";
/// Returns the terminal's background to its own, after a theme set one with
/// `writeBackground`. Uses BEL termination (no trailing semicolon).
pub const background_reset_sequence = "\x1b]111\x07";

/// Turns theme notifications on and, when `include_scheme_query` is true, asks
/// for the current color scheme without a trailing response fence.
pub fn themeSchemeOnlySequence(include_scheme_query: bool) []const u8 {
    return if (include_scheme_query)
        theme_notification_enable_sequence ++ theme_color_scheme_query
    else
        theme_notification_enable_sequence;
}

/// Turns theme notifications on, optionally asks for the current color scheme,
/// and ends with a primary device attributes fence in one slice.
pub fn themeSchemeProbeSequence(include_scheme_query: bool) []const u8 {
    return if (include_scheme_query)
        theme_notification_enable_sequence ++ theme_color_scheme_query ++ theme_response_fence_query
    else
        theme_notification_enable_sequence ++ theme_response_fence_query;
}

/// Turns theme notifications on, optionally asks for the current color scheme,
/// asks for the terminal's background, and ends with a response fence in one
/// slice.
pub fn themeCombinedProbeSequence(include_scheme_query: bool) []const u8 {
    return if (include_scheme_query)
        theme_notification_enable_sequence ++ theme_color_scheme_query ++ theme_background_query_with_fence
    else
        theme_notification_enable_sequence ++ theme_background_query_with_fence;
}

/// What gives the terminal its own text color and background back, for the
/// ones a theme gave it.
pub fn themeColorsResetSequence(foreground: bool, background: bool) []const u8 {
    if (foreground and background) return foreground_reset_sequence ++ background_reset_sequence;
    if (foreground) return foreground_reset_sequence;
    if (background) return background_reset_sequence;
    return "";
}
const alternate_screen_enter_sequence = "\x1b[?1049h";
pub const alternate_screen_leave_sequence = "\x1b[?1049l";
const kitty_keyboard_push_sequence = "\x1b[>1u";
const kitty_keyboard_pop_sequence = "\x1b[<u";

/// Sets the terminal's default text color with OSC 10, or returns it to the
/// terminal's own with OSC 110 when `rgb` is null.
pub fn writeForeground(writer: *std.Io.Writer, rgb: ?shared_theme.Rgb) std.Io.Writer.Error!void {
    const color = rgb orelse return writer.writeAll(foreground_reset_sequence);
    try writer.print("\x1b]10;#{x:0>2}{x:0>2}{x:0>2}\x1b\\", .{ color.r, color.g, color.b });
}

/// Sets the terminal's background with OSC 11, or returns it to the
/// terminal's own with OSC 111 when `rgb` is null.
pub fn writeBackground(writer: *std.Io.Writer, rgb: ?shared_theme.Rgb) std.Io.Writer.Error!void {
    const color = rgb orelse return writer.writeAll(background_reset_sequence);
    try writer.print("\x1b]11;#{x:0>2}{x:0>2}{x:0>2}\x1b\\", .{ color.r, color.g, color.b });
}
pub const alternate_mouse_tracking_leave_sequence = "\x1b[?1000l\x1b[?1006l";

pub fn alternateScreenEnterSequence(kitty_keyboard_active: bool) []const u8 {
    return if (kitty_keyboard_active)
        alternate_screen_enter_sequence ++ kitty_keyboard_push_sequence
    else
        alternate_screen_enter_sequence;
}

pub fn alternateScreenLeaveSequence(
    mouse_tracking_active: bool,
    kitty_keyboard_active: bool,
) []const u8 {
    return if (mouse_tracking_active)
        if (kitty_keyboard_active)
            alternate_mouse_tracking_leave_sequence ++ kitty_keyboard_pop_sequence ++ alternate_screen_leave_sequence
        else
            alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence
    else if (kitty_keyboard_active)
        kitty_keyboard_pop_sequence ++ alternate_screen_leave_sequence
    else
        alternate_screen_leave_sequence;
}

pub fn alternateScreenFrameRestoreSequence(
    mouse_tracking_active: bool,
    kitty_keyboard_active: bool,
) []const u8 {
    return if (mouse_tracking_active)
        if (kitty_keyboard_active)
            alternate_mouse_tracking_leave_sequence ++ kitty_keyboard_pop_sequence ++ alternate_screen_leave_sequence ++ "\x1b[?25l"
        else
            alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence ++ "\x1b[?25l"
    else if (kitty_keyboard_active)
        kitty_keyboard_pop_sequence ++ alternate_screen_leave_sequence ++ "\x1b[?25l"
    else
        alternate_screen_leave_sequence ++ "\x1b[?25l";
}

fn interactiveModeEnableSequence(tmux: ?[]const u8) []const u8 {
    return interactiveModeEnableSequenceWithPasteEvents(tmux, true);
}

pub fn interactiveModeEnableSequenceWithPasteEvents(tmux: ?[]const u8, paste_events_enabled: bool) []const u8 {
    if (tmux != null) return tmux_interactive_mode_enable_sequence;
    return if (paste_events_enabled)
        interactive_mode_enable_sequence
    else
        interactive_mode_enable_without_paste_events_sequence;
}

/// Terminal private modes restored inside the same write right after a full
/// terminal reset (`RIS`, `\x1bc`).
pub const RisModes = struct {
    paste_events: bool = true,
    theme_notifications: bool = false,
    focus_reporting: bool = false,
};

/// Writes the private mode enables restored immediately after `RIS` (`\x1bc`),
/// so a reset never clears keyboard, paste, or active theme reporting modes.
pub fn writeRisModeRestore(writer: *std.Io.Writer, modes: RisModes) std.Io.Writer.Error!void {
    try writer.writeAll(interactiveModeEnableSequenceWithPasteEvents(null, modes.paste_events));
    if (modes.theme_notifications) try writer.writeAll(theme_notification_enable_sequence);
    if (modes.focus_reporting) try writer.writeAll(focus_reporting_enable_sequence);
}

pub fn bracketedPasteRearmSequence(tmux: ?[]const u8, paste_events_enabled: bool) []const u8 {
    if (tmux == null and paste_events_enabled) return bracketed_and_paste_events_enable_sequence;
    return bracketed_paste_enable_sequence;
}

pub fn queryLayout(fd: std.posix.fd_t, footer_rows: u16) !types.Layout {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };

    const req: c_int = @intCast(std.c.T.IOCGWINSZ);
    const rc = std.c.ioctl(fd, req, &ws);
    if (rc == -1 or ws.row == 0 or ws.col == 0) {
        if (terminal_hangup.terminalHungUp(fd)) return error.TerminalHungUp;
        return error.UnableToReadTerminalSize;
    }
    return layoutFromSize(ws.row, ws.col, footer_rows);
}

/// What fx says when it starts in a terminal that `layoutFromSize` refuses as
/// too large: the TUI at launch, and `fx ask` before its first request.
pub const too_large_message = "fx needs a smaller terminal: " ++ contracts.grid_limits_text ++ ".\n";

pub fn layoutFromSize(rows: u16, cols: u16, footer_rows: u16) !types.Layout {
    if (rows == 0 or cols == 0) return error.UnableToReadTerminalSize;
    // Each grid fx builds has the terminal's size. The frame's layout and its
    // loops also reach one past the last row or column: at 65,535 rows a
    // launch overflows first in `frame_layout.rectFromTopHeight`. Both the TUI
    // and `fx ask` start at any height down to 1 row, so at 1 to 4 rows the
    // side limit is what refuses 65,535 columns.
    if (!contracts.gridSizeFits(cols, rows)) return error.TerminalTooLarge;

    // Below `footer_rows + 1` rows the layout still gives the frame solver a
    // valid 1-based geometry; the solver draws only what fits (composer first)
    // and restores the full view when the terminal grows.
    const content_bottom = if (rows > footer_rows) rows - footer_rows else 1;
    // The footer's rows sit where a 4-row footer has them, but never above
    // the footer's top row, and with no footer they are the last row. At 1 to
    // 3 rows a row 3 above the last would be above row 1. The side limit keeps
    // `rows + 1` in a `u16`.
    const footer_top = if (rows > footer_rows) @min(content_bottom + 1, rows) else 1;
    return .{
        .rows = rows,
        .cols = cols,
        .content_bottom = content_bottom,
        .divider_top_row = @max(rows -| 3, footer_top),
        .input_row = @max(rows -| 2, footer_top),
        .divider_bottom_row = @max(rows -| 1, footer_top),
        .hint_row = rows,
    };
}

/// A size fx cannot read or draw. A live resize to one keeps the last layout
/// and holds frames until a size fits (`resize_runtime.handleInvalidResize`).
pub fn isInvalidLayoutError(err: anyerror) bool {
    return err == error.UnableToReadTerminalSize or err == error.TerminalTooLarge;
}

pub fn moveCursorSequence(buf: []u8, row: u16, col: u16) ![]const u8 {
    return std.mem.print(buf, "\x1b[{d};{d}H", .{ row, col });
}

test "moveCursorSequence formats correctly" {
    var buf: [32]u8 = undefined;
    const seq = try moveCursorSequence(&buf, 10, 5);
    try std.testing.expectEqualStrings("\x1b[10;5H", seq);
}

test "moveCursorSequence row 1 col 1" {
    var buf: [32]u8 = undefined;
    const seq = try moveCursorSequence(&buf, 1, 1);
    try std.testing.expectEqualStrings("\x1b[1;1H", seq);
}

test "layoutFromSize derives shared native and WASM terminal geometry" {
    const layout = try layoutFromSize(24, 80, 4);
    try std.testing.expectEqual(@as(u16, 24), layout.rows);
    try std.testing.expectEqual(@as(u16, 80), layout.cols);
    try std.testing.expectEqual(@as(u16, 20), layout.content_bottom);
    try std.testing.expectEqual(@as(u16, 21), layout.divider_top_row);
    try std.testing.expectEqual(@as(u16, 22), layout.input_row);
    try std.testing.expectEqual(@as(u16, 23), layout.divider_bottom_row);
    try std.testing.expectEqual(@as(u16, 24), layout.hint_row);
}

test "layoutFromSize accepts 1 to 4 row heights for the TUI footer and keeps rows in bounds" {
    for ([_]u16{ 1, 2, 3, 4 }) |rows| {
        for ([_]u16{ 1, 2, 80 }) |cols| {
            const layout = try layoutFromSize(rows, cols, 4);
            try std.testing.expectEqual(rows, layout.rows);
            try std.testing.expectEqual(cols, layout.cols);
            try std.testing.expectEqual(@as(u16, 1), layout.content_bottom);
            try std.testing.expect(layout.divider_top_row >= 1 and layout.divider_top_row <= rows);
            try std.testing.expect(layout.input_row >= 1 and layout.input_row <= rows);
            try std.testing.expect(layout.divider_bottom_row >= 1 and layout.divider_bottom_row <= rows);
            try std.testing.expectEqual(rows, layout.hint_row);
        }
    }
    try std.testing.expectError(error.UnableToReadTerminalSize, layoutFromSize(0, 80, 4));
    try std.testing.expectError(error.UnableToReadTerminalSize, layoutFromSize(4, 0, 4));
}

test "layoutFromSize refuses a size fx's grids cannot hold, and takes the largest that fits" {
    // 5 x 52,429 is 262,145 cells, one past `contracts.max_render_cells`.
    const widest = contracts.max_render_cells / 5;
    try std.testing.expectError(error.TerminalTooLarge, layoutFromSize(5, widest + 1, 4));
    try std.testing.expectError(error.TerminalTooLarge, layoutFromSize(5, std.math.maxInt(u16), 4));
    // 65,535 x 4 holds fewer cells than the limit, but the frame's row loops
    // cannot count past its last row.
    try std.testing.expectError(error.TerminalTooLarge, layoutFromSize(std.math.maxInt(u16), 4, 4));
    try std.testing.expect(isInvalidLayoutError(error.TerminalTooLarge));

    try std.testing.expectEqual(@as(u16, widest), (try layoutFromSize(5, widest, 4)).cols);
    try std.testing.expectEqual(@as(u16, 65534), (try layoutFromSize(65534, 4, 4)).rows);

    // `fx ask` has no footer and no row minimum, so at 1 to 4 rows only the
    // side limit refuses 65,535 columns, which hold fewer cells than the
    // cell limit.
    try std.testing.expectError(error.TerminalTooLarge, layoutFromSize(4, std.math.maxInt(u16), 0));
    try std.testing.expectError(error.TerminalTooLarge, layoutFromSize(1, std.math.maxInt(u16), 0));
    try std.testing.expectEqual(contracts.max_grid_side, (try layoutFromSize(4, contracts.max_grid_side, 0)).cols);
    try std.testing.expectEqual(contracts.max_grid_side, (try layoutFromSize(contracts.max_grid_side, 4, 0)).rows);
}

test "layoutFromSize keeps the footer's rows inside a terminal of 1 to 3 rows" {
    // `fx ask` asks for no footer and has no row minimum, so its footer rows
    // never come from `rows - 3`, which overflows at 1 and 2 rows and gives
    // row 0 at 3.
    for ([_]u16{ 1, 2, 3 }) |rows| {
        errdefer std.debug.print("rows {d}\n", .{rows});
        for ([_]u16{ 80, contracts.max_grid_side }) |cols| {
            const layout = try layoutFromSize(rows, cols, 0);
            try std.testing.expectEqual(rows, layout.content_bottom);
            try std.testing.expectEqual(rows, layout.divider_top_row);
            try std.testing.expectEqual(rows, layout.input_row);
            try std.testing.expectEqual(rows, layout.divider_bottom_row);
            try std.testing.expectEqual(rows, layout.hint_row);
        }
    }
    // A footer of fewer than 4 rows holds all of its rows.
    const one = try layoutFromSize(2, 80, 1);
    try std.testing.expectEqual(@as(u16, 1), one.content_bottom);
    try std.testing.expectEqual(@as(u16, 2), one.divider_top_row);
    try std.testing.expectEqual(@as(u16, 2), one.input_row);
    try std.testing.expectEqual(@as(u16, 2), one.divider_bottom_row);
    const two = try layoutFromSize(5, 80, 2);
    try std.testing.expectEqual(@as(u16, 3), two.content_bottom);
    try std.testing.expectEqual(@as(u16, 4), two.divider_top_row);
    try std.testing.expectEqual(@as(u16, 4), two.input_row);
    try std.testing.expectEqual(@as(u16, 4), two.divider_bottom_row);
    try std.testing.expectEqual(@as(u16, 5), two.hint_row);
}

test "alternate screen enter and leave sequences manage mouse and kitty keyboard modes" {
    try std.testing.expectEqualStrings(
        alternate_screen_enter_sequence,
        alternateScreenEnterSequence(false),
    );
    try std.testing.expectEqualStrings(
        alternate_screen_enter_sequence ++ kitty_keyboard_push_sequence,
        alternateScreenEnterSequence(true),
    );
    try std.testing.expectEqualStrings(
        alternate_screen_leave_sequence,
        alternateScreenLeaveSequence(false, false),
    );
    try std.testing.expectEqualStrings(
        kitty_keyboard_pop_sequence ++ alternate_screen_leave_sequence,
        alternateScreenLeaveSequence(false, true),
    );
    try std.testing.expectEqualStrings(
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence,
        alternateScreenLeaveSequence(true, false),
    );
    try std.testing.expectEqualStrings(
        alternate_mouse_tracking_leave_sequence ++ kitty_keyboard_pop_sequence ++ alternate_screen_leave_sequence,
        alternateScreenLeaveSequence(true, true),
    );
}

test "background sets the terminal's background or returns it" {
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeBackground(&writer, .{ .r = 0x0b, .g = 0x3d, .b = 0x0b });
    try std.testing.expectEqualStrings("\x1b]11;#0b3d0b\x1b\\", writer.buffered());
    writer = .fixed(&buf);
    try writeBackground(&writer, null);
    try std.testing.expectEqualStrings(background_reset_sequence, writer.buffered());
}

test "the theme colors reset names only the colors a theme set" {
    try std.testing.expectEqualStrings("\x1b]110\x07", foreground_reset_sequence);
    try std.testing.expectEqualStrings("\x1b]111\x07", background_reset_sequence);
    try std.testing.expectEqualStrings("", themeColorsResetSequence(false, false));
    try std.testing.expectEqualStrings(foreground_reset_sequence, themeColorsResetSequence(true, false));
    try std.testing.expectEqualStrings(background_reset_sequence, themeColorsResetSequence(false, true));
    try std.testing.expectEqualStrings(foreground_reset_sequence ++ background_reset_sequence, themeColorsResetSequence(true, true));
}

test "theme probe and focus sequences emit exact single-slice payloads" {
    try std.testing.expectEqualStrings("\x1b[?1004h", focus_reporting_enable_sequence);
    try std.testing.expectEqualStrings("\x1b[?1004l", focus_reporting_disable_sequence);
    try std.testing.expectEqualStrings("\x1b[?2031h", themeSchemeOnlySequence(false));
    try std.testing.expectEqualStrings("\x1b[?2031h\x1b[?996n", themeSchemeOnlySequence(true));
    try std.testing.expectEqualStrings("\x1b[?2031h\x1b[c", themeSchemeProbeSequence(false));
    try std.testing.expectEqualStrings("\x1b[?2031h\x1b[?996n\x1b[c", themeSchemeProbeSequence(true));
    try std.testing.expectEqualStrings("\x1b[?2031h\x1b]11;?\x1b\\\x1b[c", themeCombinedProbeSequence(false));
    try std.testing.expectEqualStrings("\x1b[?2031h\x1b[?996n\x1b]11;?\x1b\\\x1b[c", themeCombinedProbeSequence(true));
}

test "writeRisModeRestore emits interactive modes and optional theme modes" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeRisModeRestore(&writer, .{});
    try std.testing.expectEqualStrings(interactive_mode_enable_sequence, writer.buffered());

    writer = .fixed(&buf);
    try writeRisModeRestore(&writer, .{ .paste_events = false });
    try std.testing.expectEqualStrings(interactive_mode_enable_without_paste_events_sequence, writer.buffered());

    writer = .fixed(&buf);
    try writeRisModeRestore(&writer, .{ .theme_notifications = true });
    try std.testing.expectEqualStrings(interactive_mode_enable_sequence ++ "\x1b[?2031h", writer.buffered());

    writer = .fixed(&buf);
    try writeRisModeRestore(&writer, .{ .theme_notifications = true, .focus_reporting = true });
    try std.testing.expectEqualStrings(
        interactive_mode_enable_sequence ++ "\x1b[?2031h\x1b[?1004h",
        writer.buffered(),
    );

    writer = .fixed(&buf);
    try writeRisModeRestore(&writer, .{ .paste_events = false, .focus_reporting = true });
    try std.testing.expectEqualStrings(
        interactive_mode_enable_without_paste_events_sequence ++ "\x1b[?1004h",
        writer.buffered(),
    );
}

test "foreground sets the terminal's default text color or returns it" {
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeForeground(&writer, .{ .r = 0xC8, .g = 0x0D, .b = 0xF5 });
    try std.testing.expectEqualStrings("\x1b]10;#c80df5\x1b\\", writer.buffered());
    writer = .fixed(&buf);
    try writeForeground(&writer, null);
    try std.testing.expectEqualStrings(foreground_reset_sequence, writer.buffered());
}

test "alternate screen frame restore leaves the cursor hidden for repaint" {
    try std.testing.expectEqualStrings(
        alternate_screen_leave_sequence ++ "\x1b[?25l",
        alternateScreenFrameRestoreSequence(false, false),
    );
    try std.testing.expectEqualStrings(
        kitty_keyboard_pop_sequence ++ alternate_screen_leave_sequence ++ "\x1b[?25l",
        alternateScreenFrameRestoreSequence(false, true),
    );
    try std.testing.expectEqualStrings(
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence ++ "\x1b[?25l",
        alternateScreenFrameRestoreSequence(true, false),
    );
    try std.testing.expectEqualStrings(
        alternate_mouse_tracking_leave_sequence ++ kitty_keyboard_pop_sequence ++ alternate_screen_leave_sequence ++ "\x1b[?25l",
        alternateScreenFrameRestoreSequence(true, true),
    );
}

test "interactive mode preserves direct terminal keyboard protocols" {
    try std.testing.expectEqualStrings(
        interactive_mode_enable_sequence,
        interactiveModeEnableSequence(null),
    );
    try std.testing.expect(std.mem.find(u8, interactiveModeEnableSequence(null), "\x1b[?5522h") != null);
    try std.testing.expect(
        std.mem.find(u8, interactiveModeEnableSequenceWithPasteEvents(null, false), "\x1b[?5522h") == null,
    );
}

test "interactive mode leaves kitty keyboard negotiation to tmux" {
    const sequence = interactiveModeEnableSequence("");

    try std.testing.expectEqualStrings(
        "\x1b[>4;2m\x1b[?2004h\x1b[?7l",
        sequence,
    );
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[>1u") == null);
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?5522h") == null);
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[>4;2m") != null);
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?2004h") != null);
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?7l") != null);
}

test "bracketed paste re-arm includes paste events only outside tmux when enabled" {
    try std.testing.expectEqualStrings("\x1b[?2004h\x1b[?5522h", bracketedPasteRearmSequence(null, true));
    try std.testing.expectEqualStrings("\x1b[?2004h", bracketedPasteRearmSequence(null, false));
    try std.testing.expectEqualStrings("\x1b[?2004h", bracketedPasteRearmSequence("", true));
}

test "interactive mode leaves native terminal scrollback enabled" {
    for ([_]?[]const u8{ null, "" }) |tmux| {
        const sequence = interactiveModeEnableSequence(tmux);
        try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?1000h") == null);
        try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?1002h") == null);
        try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?1006h") == null);
    }
}

test "terminalGone returns true for InputOutput on a closed TestPty" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expect(terminal_hangup.terminalGone(slave.handle, error.InputOutput));
}

test "terminalGone returns false for InputOutput on an open TestPty" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    const master: std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer master.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    try std.testing.expect(!terminal_hangup.terminalGone(slave.handle, error.InputOutput));
}

test "terminalGone returns false for non-InputOutput errors" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expect(!terminal_hangup.terminalGone(slave.handle, error.BrokenPipe));
}

test "terminalInputGone returns true on a closed TestPty and false on an open TestPty or file" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    try std.testing.expect(!terminal_hangup.terminalInputGone(slave.handle));
    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expect(terminal_hangup.terminalInputGone(slave.handle));
    try std.testing.expect(terminal_hangup.terminalGone(slave.handle, error.InputOutput));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "regular.txt", .{ .read = true });
    defer file.close(io_mod.getIo());
    try std.testing.expect(!terminal_hangup.terminalInputGone(file.handle));
}

test "terminalGone and terminalInputGone are false for a pipe whose writer closed" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);

    try std.testing.expect(!terminal_hangup.terminalGone(pipe[0], error.InputOutput));
    try std.testing.expect(!terminal_hangup.terminalInputGone(pipe[0]));
}

test "terminalGone and terminalInputGone are false for a regular file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "plain.txt", .{ .read = true });
    defer file.close(io_mod.getIo());

    try std.testing.expect(!terminal_hangup.terminalGone(file.handle, error.InputOutput));
    try std.testing.expect(!terminal_hangup.terminalInputGone(file.handle));
}

test "a descriptor that was closed is gone, without a crash" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);

    try std.testing.expect(terminal_hangup.terminalGone(pipe[0], error.InputOutput));
}

test "terminalInputGone is false for /dev/zero, a character device that is not a terminal" {
    // macOS poll reports POLLNVAL for /dev/zero, so it reads as a hang-up there.
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const zero_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{});
    defer zero_file.close(io_mod.getIo());

    try std.testing.expect(!terminal_hangup.terminalInputGone(zero_file.handle));
}

test "requireTerminals calls pipes and character devices that are not terminals not a terminal" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    defer _ = std.c.close(pipe[1]);
    try std.testing.expectError(error.NotATerminal, terminal_hangup.requireTerminals(pipe[0], pipe[1]));

    const zero = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{ .mode = .read_write });
    defer zero.close(io_mod.getIo());
    try std.testing.expectError(error.NotATerminal, terminal_hangup.requireTerminals(zero.handle, zero.handle));
}

test "requireTerminals calls a hung-up pty on either side a hang-up, never not a terminal" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const null_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .read_write });
    defer null_file.close(io_mod.getIo());
    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.slave);
    try terminal_hangup.requireTerminals(pty.slave, pty.slave);
    // While the master is open, a live terminal beside a non-terminal is never a hang-up.
    const zero_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{ .mode = .read_write });
    defer zero_file.close(io_mod.getIo());
    try std.testing.expectError(error.NotATerminal, terminal_hangup.requireTerminals(null_file.handle, pty.slave));
    try std.testing.expectError(error.NotATerminal, terminal_hangup.requireTerminals(pty.slave, null_file.handle));
    try std.testing.expectError(error.NotATerminal, terminal_hangup.requireTerminals(zero_file.handle, pty.slave));
    try std.testing.expectError(error.NotATerminal, terminal_hangup.requireTerminals(pty.slave, zero_file.handle));
    _ = std.c.close(pty.master);
    // Linux no longer counts the slave as a terminal once the master closes;
    // macOS still does. Either way a pair with the hung-up slave on one side
    // must read as a hang-up, not as "not a terminal", which would let a
    // command start work on a terminal that is gone, even when the other side
    // is /dev/null.
    try std.testing.expectError(error.TerminalHungUp, terminal_hangup.requireTerminals(null_file.handle, pty.slave));
    try std.testing.expectError(error.TerminalHungUp, terminal_hangup.requireTerminals(pty.slave, null_file.handle));
    // Both sides hung up: Linux sees no terminal and probes; macOS still sees
    // two terminals, and the caller's own read or write then finds the hang-up.
    if (comptime builtin.target.os.tag == .linux) {
        try std.testing.expectError(error.TerminalHungUp, terminal_hangup.requireTerminals(pty.slave, pty.slave));
    } else {
        terminal_hangup.requireTerminals(pty.slave, pty.slave) catch |err| try std.testing.expectEqual(error.TerminalHungUp, err);
    }
}

test "requireTerminals reads /dev/zero beside a live terminal at once, as not a terminal" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);
    const zero_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{ .mode = .read_write });
    defer zero_file.close(io_mod.getIo());

    const zio = io_mod.getIo();
    const started = std.Io.Clock.awake.now(zio).toNanoseconds();
    const in_result = terminal_hangup.requireTerminals(zero_file.handle, pty.slave);
    const out_result = terminal_hangup.requireTerminals(pty.slave, zero_file.handle);
    const elapsed_ns = std.Io.Clock.awake.now(zio).toNanoseconds() - started;
    try std.testing.expectError(error.NotATerminal, in_result);
    try std.testing.expectError(error.NotATerminal, out_result);
    try std.testing.expect(elapsed_ns < @as(@TypeOf(elapsed_ns), terminal_hangup.hangup_sign_wait_ms) * std.time.ns_per_ms);
}

test "requireTerminals beside a closed descriptor and a live terminal is not a terminal, not a hang-up" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);

    try std.testing.expectError(error.NotATerminal, terminal_hangup.requireTerminals(pipe[0], pty.slave));
    try std.testing.expectError(error.NotATerminal, terminal_hangup.requireTerminals(pty.slave, pipe[1]));
}

test "terminalHungUp is true only for a pty whose master closed" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.slave);
    try std.testing.expect(!terminal_hangup.terminalHungUp(pty.slave));
    _ = std.c.close(pty.master);
    try std.testing.expect(terminal_hangup.terminalHungUp(pty.slave));

    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);
    try std.testing.expect(!terminal_hangup.terminalHungUp(pipe[0]));

    const null_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .read_write });
    defer null_file.close(io_mod.getIo());
    try std.testing.expect(!terminal_hangup.terminalHungUp(null_file.handle));

    const zero_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{ .mode = .read_write });
    defer zero_file.close(io_mod.getIo());
    try std.testing.expect(!terminal_hangup.terminalHungUp(zero_file.handle));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "plain.txt", .{ .read = true });
    defer file.close(io_mod.getIo());
    try std.testing.expect(!terminal_hangup.terminalHungUp(file.handle));
}

test "terminalHungUp is false for a closed descriptor, and returns at once for /dev/zero" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);
    try std.testing.expect(!terminal_hangup.terminalHungUp(pipe[0]));

    const zero_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{ .mode = .read_write });
    defer zero_file.close(io_mod.getIo());
    const zio = io_mod.getIo();
    const started = std.Io.Clock.awake.now(zio).toNanoseconds();
    const hung = terminal_hangup.terminalHungUp(zero_file.handle);
    const elapsed_ns = std.Io.Clock.awake.now(zio).toNanoseconds() - started;
    try std.testing.expect(!hung);
    try std.testing.expect(elapsed_ns < @as(@TypeOf(elapsed_ns), terminal_hangup.hangup_sign_wait_ms) * std.time.ns_per_ms);
}

test "queryLayout on a closed descriptor reports an unreadable size, not a hang-up" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);
    try std.testing.expectError(error.UnableToReadTerminalSize, queryLayout(pipe[0], 0));
}

test "queryLayout reports a 0x0 pty that hung up as a hang-up, and an open 0x0 pty as an unreadable size" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.slave);
    try std.testing.expectError(error.UnableToReadTerminalSize, queryLayout(pty.slave, 0));
    _ = std.c.close(pty.master);
    try std.testing.expectError(error.TerminalHungUp, queryLayout(pty.slave, 0));
}

test "tcsetattrOrHangUp reports a pty that hung up after its attributes were read as a hang-up" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.slave);
    const original = try io_mod.tcgetattr(pty.slave);
    _ = std.c.close(pty.master);
    terminal_hangup.tcsetattrOrHangUp(pty.slave, original) catch |err| try std.testing.expectEqual(error.TerminalHungUp, err);
}

test "terminalInputGone is false for /dev/null, which macOS poll reports as POLLNVAL" {
    const null_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{});
    defer null_file.close(io_mod.getIo());

    try std.testing.expect(!terminal_hangup.terminalGone(null_file.handle, error.InputOutput));
    try std.testing.expect(!terminal_hangup.terminalInputGone(null_file.handle));
}

test "isNullDevice matches /dev/null by device number, so no pty counts as /dev/null" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const null_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{});
    defer null_file.close(io_mod.getIo());
    try std.testing.expect(terminal_hangup.isNullDevice(null_file.handle));

    // Three ptys stay open, so one may share /dev/null's inode number on Linux: only the device number may tell them apart.
    const first = try test_pty.TestPty.open();
    defer {
        _ = std.c.close(first.master);
        _ = std.c.close(first.slave);
    }
    const second = try test_pty.TestPty.open();
    defer {
        _ = std.c.close(second.master);
        _ = std.c.close(second.slave);
    }
    const third = try test_pty.TestPty.open();
    defer {
        _ = std.c.close(third.master);
        _ = std.c.close(third.slave);
    }
    try std.testing.expect(!terminal_hangup.isNullDevice(first.slave));
    try std.testing.expect(!terminal_hangup.isNullDevice(second.slave));
    try std.testing.expect(!terminal_hangup.isNullDevice(third.slave));
}

test "terminalGone returns true when a foreign foreground group owns the terminal" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;

    const ioctl_sctty: c_int = switch (builtin.target.os.tag) {
        .macos => 0x20007461,
        .linux => @intCast(std.os.linux.T.IOCSCTTY),
        else => unreachable,
    };
    const pty = try test_pty.TestPty.open();
    const master: std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer master.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    // Each pipe end closes once: a closed end is -1, so the closes at the
    // end of the test skip the ends that the code closed before.
    const End = struct {
        fn close(fd: *std.posix.fd_t) void {
            if (fd.* < 0) return;
            _ = std.c.close(fd.*);
            fd.* = -1;
        }
    };
    var res_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (&res_pipe) |*fd| End.close(fd);
    var done_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (&done_pipe) |*fd| End.close(fd);

    const p1 = std.c.fork();
    if (p1 < 0) return error.Unexpected;
    if (p1 == 0) {
        _ = std.c.close(pty.master);
        End.close(&res_pipe[0]);
        End.close(&done_pipe[1]);
        _ = std.c.setsid();
        _ = std.c.ioctl(pty.slave, ioctl_sctty, @as(c_int, 0));

        const p2 = std.c.fork();
        if (p2 < 0) std.c._exit(2);
        if (p2 == 0) {
            _ = std.c.setpgid(0, 0);
            const msg: []const u8 = if (terminal_hangup.terminalGone(pty.slave, error.InputOutput)) "OK" else "FAIL";
            _ = std.c.write(res_pipe[1], msg.ptr, msg.len);
            std.c._exit(0);
        }
        End.close(&res_pipe[1]);
        child_wait.reapBlocking(p2);
        var wait_done: [1]u8 = undefined;
        while (true) {
            const r = std.c.read(done_pipe[0], &wait_done, 1);
            if (r == 0) break;
            if (r < 0 and std.posix.errno(r) == .INTR) continue;
            break;
        }
        End.close(&done_pipe[0]);
        std.c._exit(0);
    }

    End.close(&res_pipe[1]);
    End.close(&done_pipe[0]);
    // On every way out of the test, the closed done pipe ends the middle
    // child's wait, and the test reaps it.
    defer {
        End.close(&done_pipe[1]);
        child_wait.reapBlocking(p1);
    }

    var msg_buf: [16]u8 = undefined;
    var msg_len: usize = 0;
    while (msg_len < msg_buf.len) {
        const n = std.c.read(res_pipe[0], msg_buf[msg_len..].ptr, msg_buf.len - msg_len);
        if (n == 0) break;
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            break;
        }
        msg_len += @intCast(n);
    }

    try std.testing.expectEqualStrings("OK", msg_buf[0..msg_len]);
}
