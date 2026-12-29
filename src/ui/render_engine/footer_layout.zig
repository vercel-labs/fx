const std = @import("std");

pub const FooterRows = struct {
    /// Outer top of the footer. Matches `banner` when a banner is
    /// active, otherwise matches `top_divider`.
    top: u16,
    top_divider: u16,
    /// Row that sits above the top divider for state banners.
    banner: u16,
    banner_active: bool = false,
    banner_rows: u16 = 0,
    input_base: u16,
    picker_divider: u16,
    picker_start: u16,
    bottom_divider: u16,
    hint: u16,
    total_rows: u16,
};

const Input = struct {
    footer_top_for_extra: u16,
    terminal_rows: u16,
    activity_offset: u16,
    extra_input_rows: u16,
    input_extra: u16,
    input_visible: bool = true,
    composer_top_chrome_rows: u16 = 1,
    picker_rows: u16,
    banner_active: bool,
    banner_rows: u16 = 0,
    allocated_rows: ?u16 = null,
};

pub fn reservedBaseRows(input_visible: bool, composer_top_chrome_rows: u16) u16 {
    return if (input_visible) 2 +| composer_top_chrome_rows else 3;
}

pub fn totalReservedRows(input_visible: bool, composer_top_chrome_rows: u16, extra_rows: u16) u16 {
    return reservedBaseRows(input_visible, composer_top_chrome_rows) +| @intFromBool(input_visible) +| extra_rows;
}

/// Rows the picker block adds to the footer: a modal panel sits between the
/// top and bottom dividers, while an inline picker below a visible input adds
/// its own divider row only when it has rows to draw.
pub fn pickerBlockRows(input_visible: bool, picker_rows: u16) u16 {
    if (!input_visible) return picker_rows;
    return if (picker_rows > 0) picker_rows +| 1 else 0;
}

/// Ctrl+O's footer is its keys alone, on the bottom row, under one blank
/// row that sets them apart from the page.
pub const transcript_viewer_rows: u16 = 1;
pub const transcript_viewer_gap_rows: u16 = 1;

/// `reservedBaseRows` for the footer on screen, which Ctrl+O shrinks to its
/// keys.
pub fn surfaceBaseRows(transcript_viewer: bool, input_visible: bool, composer_top_chrome_rows: u16) u16 {
    return if (transcript_viewer) transcript_viewer_rows else reservedBaseRows(input_visible, composer_top_chrome_rows);
}

pub fn resolve(input: Input) FooterRows {
    if (input.allocated_rows) |allocated_rows| {
        return resolveAllocated(input, allocated_rows);
    }

    const composer_top_chrome_rows: u16 = if (input.input_visible) input.composer_top_chrome_rows else 1;
    const total_reserved = totalReservedRows(input.input_visible, composer_top_chrome_rows, input.extra_input_rows);
    const max_top: u16 = if (input.terminal_rows > total_reserved)
        input.terminal_rows - total_reserved + 1
    else
        1;
    const outer_top = @min(input.footer_top_for_extra + input.activity_offset, max_top);
    const banner_offset: u16 = if (input.banner_rows > 0)
        input.banner_rows
    else if (input.banner_active)
        1
    else
        0;
    const banner_row = outer_top;
    const top_divider = outer_top + banner_offset;
    if (!input.input_visible) {
        const picker_start = top_divider + 1;
        const bottom_divider = picker_start + input.picker_rows;
        const hint = bottom_divider + 1;
        return .{
            .top = outer_top,
            .top_divider = top_divider,
            .banner = banner_row,
            .banner_active = banner_offset > 0,
            .banner_rows = banner_offset,
            .input_base = top_divider,
            .picker_divider = top_divider,
            .picker_start = picker_start,
            .bottom_divider = bottom_divider,
            .hint = hint,
            .total_rows = hint - outer_top + 1,
        };
    }
    const input_base = top_divider + composer_top_chrome_rows + input.input_extra;
    const picker_divider = input_base + 1;
    const bottom_divider = picker_divider + pickerBlockRows(true, input.picker_rows);
    const hint = bottom_divider + 1;
    return .{
        .top = outer_top,
        .top_divider = top_divider,
        .banner = banner_row,
        .banner_active = banner_offset > 0,
        .banner_rows = banner_offset,
        .input_base = input_base,
        .picker_divider = picker_divider,
        .picker_start = picker_divider + 1,
        .bottom_divider = bottom_divider,
        .hint = hint,
        .total_rows = hint - outer_top + 1,
    };
}

fn resolveAllocated(input: Input, requested_rows: u16) FooterRows {
    const top = @max(@min(input.footer_top_for_extra, input.terminal_rows), 1);
    const available = input.terminal_rows - top + 1;
    const allocated_rows = @max(@min(requested_rows, available), 1);
    const bottom = top + allocated_rows - 1;
    const requested_banner_rows: u16 = if (input.banner_rows > 0)
        input.banner_rows
    else if (input.banner_active)
        1
    else
        0;
    const banner_rows = @min(requested_banner_rows, allocated_rows -| 1);
    const top_divider = top + banner_rows;
    const approval_rows = allocated_rows - banner_rows;
    const picker_start = if (approval_rows > 1) top_divider + 1 else top_divider;
    const bottom_divider = if (approval_rows > 1) bottom - 1 else bottom;

    return .{
        .top = top,
        .top_divider = top_divider,
        .banner = top,
        .banner_active = banner_rows > 0,
        .banner_rows = banner_rows,
        .input_base = top_divider,
        .picker_divider = top_divider,
        .picker_start = picker_start,
        .bottom_divider = bottom_divider,
        .hint = bottom,
        .total_rows = allocated_rows,
    };
}

test "footer rows anchor to transcript cursor" {
    const rows = resolve(.{
        .footer_top_for_extra = 8,
        .terminal_rows = 24,
        .activity_offset = 0,
        .extra_input_rows = 0,
        .input_extra = 0,
        .picker_rows = 0,
        .banner_active = false,
    });
    try std.testing.expectEqual(@as(u16, 8), rows.top);
    try std.testing.expectEqual(@as(u16, 8), rows.top_divider);
    try std.testing.expectEqual(@as(u16, 9), rows.input_base);
    try std.testing.expectEqual(@as(u16, 10), rows.picker_divider);
    try std.testing.expectEqual(@as(u16, 10), rows.bottom_divider);
    try std.testing.expectEqual(@as(u16, 11), rows.hint);
}

test "footer rows clamp near window bottom" {
    const rows = resolve(.{
        .footer_top_for_extra = 19,
        .terminal_rows = 24,
        .activity_offset = 0,
        .extra_input_rows = 2,
        .input_extra = 2,
        .picker_rows = 0,
        .banner_active = false,
    });
    try std.testing.expectEqual(@as(u16, 19), rows.top);
    try std.testing.expectEqual(@as(u16, 19), rows.top_divider);
    try std.testing.expectEqual(@as(u16, 22), rows.input_base);
    try std.testing.expectEqual(@as(u16, 23), rows.picker_divider);
    try std.testing.expectEqual(@as(u16, 23), rows.bottom_divider);
    try std.testing.expectEqual(@as(u16, 24), rows.hint);
}

test "footer rows reserve vertical picker block below input" {
    const rows = resolve(.{
        .footer_top_for_extra = 17,
        .terminal_rows = 24,
        .activity_offset = 0,
        .extra_input_rows = 4,
        .input_extra = 0,
        .picker_rows = 3,
        .banner_active = false,
    });
    try std.testing.expectEqual(@as(u16, 17), rows.top);
    try std.testing.expectEqual(@as(u16, 17), rows.top_divider);
    try std.testing.expectEqual(@as(u16, 18), rows.input_base);
    try std.testing.expectEqual(@as(u16, 19), rows.picker_divider);
    try std.testing.expectEqual(@as(u16, 20), rows.picker_start);
    try std.testing.expectEqual(@as(u16, 23), rows.bottom_divider);
    try std.testing.expectEqual(@as(u16, 24), rows.hint);
}

test "footer rows collapse visible tint top chrome" {
    const rows = resolve(.{
        .footer_top_for_extra = 20,
        .terminal_rows = 24,
        .activity_offset = 0,
        .extra_input_rows = 0,
        .input_extra = 0,
        .composer_top_chrome_rows = 0,
        .picker_rows = 0,
        .banner_active = false,
    });
    try std.testing.expectEqual(@as(u16, 20), rows.top);
    try std.testing.expectEqual(@as(u16, 20), rows.top_divider);
    try std.testing.expectEqual(@as(u16, 20), rows.input_base);
    try std.testing.expectEqual(@as(u16, 21), rows.bottom_divider);
    try std.testing.expectEqual(@as(u16, 22), rows.hint);
    try std.testing.expectEqual(@as(u16, 3), rows.total_rows);
}

test "footer rows keep tint multiline and picker offsets coherent" {
    const rows = resolve(.{
        .footer_top_for_extra = 18,
        .terminal_rows = 24,
        .activity_offset = 0,
        .extra_input_rows = 5,
        .input_extra = 1,
        .composer_top_chrome_rows = 0,
        .picker_rows = 3,
        .banner_active = false,
    });
    try std.testing.expectEqual(@as(u16, 17), rows.top);
    try std.testing.expectEqual(@as(u16, 17), rows.top_divider);
    try std.testing.expectEqual(@as(u16, 18), rows.input_base);
    try std.testing.expectEqual(@as(u16, 19), rows.picker_divider);
    try std.testing.expectEqual(@as(u16, 20), rows.picker_start);
    try std.testing.expectEqual(@as(u16, 23), rows.bottom_divider);
    try std.testing.expectEqual(@as(u16, 24), rows.hint);
}

test "footer rows keep the steering banner above input" {
    const rows = resolve(.{
        .footer_top_for_extra = 20,
        .terminal_rows = 24,
        .activity_offset = 0,
        .extra_input_rows = 1,
        .input_extra = 0,
        .composer_top_chrome_rows = 0,
        .picker_rows = 0,
        .banner_active = true,
        .banner_rows = 1,
    });
    try std.testing.expectEqual(@as(u16, 20), rows.top);
    try std.testing.expectEqual(@as(u16, 20), rows.banner);
    try std.testing.expectEqual(@as(u16, 21), rows.top_divider);
    try std.testing.expectEqual(@as(u16, 21), rows.input_base);
    try std.testing.expectEqual(@as(u16, 22), rows.bottom_divider);
    try std.testing.expectEqual(@as(u16, 23), rows.hint);
}

test "footer rows can replace input row with picker panel" {
    const rows = resolve(.{
        .footer_top_for_extra = 17,
        .terminal_rows = 24,
        .activity_offset = 0,
        .extra_input_rows = 7,
        .input_extra = 0,
        .input_visible = false,
        .composer_top_chrome_rows = 0,
        .picker_rows = 7,
        .banner_active = false,
    });
    try std.testing.expectEqual(@as(u16, 15), rows.top);
    try std.testing.expectEqual(@as(u16, 15), rows.top_divider);
    try std.testing.expectEqual(@as(u16, 15), rows.input_base);
    try std.testing.expectEqual(@as(u16, 15), rows.picker_divider);
    try std.testing.expectEqual(@as(u16, 16), rows.picker_start);
    try std.testing.expectEqual(@as(u16, 23), rows.bottom_divider);
    try std.testing.expectEqual(@as(u16, 24), rows.hint);
}

test "footer rows reserve an active steering banner" {
    const rows = resolve(.{
        .footer_top_for_extra = 8,
        .terminal_rows = 24,
        .activity_offset = 0,
        .extra_input_rows = 1,
        .input_extra = 0,
        .picker_rows = 0,
        .banner_active = true,
    });
    try std.testing.expectEqual(@as(u16, 8), rows.top);
    try std.testing.expectEqual(@as(u16, 8), rows.banner);
    try std.testing.expect(rows.banner_active);
    try std.testing.expectEqual(@as(u16, 9), rows.top_divider);
    try std.testing.expectEqual(@as(u16, 10), rows.input_base);
    try std.testing.expectEqual(@as(u16, 11), rows.bottom_divider);
    try std.testing.expectEqual(@as(u16, 12), rows.hint);
}

test "footer rows reserve explicit multi-row banner" {
    const rows = resolve(.{
        .footer_top_for_extra = 8,
        .terminal_rows = 24,
        .activity_offset = 0,
        .extra_input_rows = 6,
        .input_extra = 0,
        .picker_rows = 0,
        .banner_active = true,
        .banner_rows = 6,
    });
    try std.testing.expectEqual(@as(u16, 8), rows.top);
    try std.testing.expectEqual(@as(u16, 8), rows.banner);
    try std.testing.expect(rows.banner_active);
    try std.testing.expectEqual(@as(u16, 6), rows.banner_rows);
    try std.testing.expectEqual(@as(u16, 14), rows.top_divider);
    try std.testing.expectEqual(@as(u16, 15), rows.input_base);
    try std.testing.expectEqual(@as(u16, 16), rows.bottom_divider);
    try std.testing.expectEqual(@as(u16, 17), rows.hint);
}

test "picker block rows add an inline divider only when picker rows are non-zero" {
    try std.testing.expectEqual(@as(u16, 0), pickerBlockRows(true, 0));
    try std.testing.expectEqual(@as(u16, 2), pickerBlockRows(true, 1));
    try std.testing.expectEqual(@as(u16, 4), pickerBlockRows(true, 3));
    try std.testing.expectEqual(@as(u16, 0), pickerBlockRows(false, 0));
    try std.testing.expectEqual(@as(u16, 3), pickerBlockRows(false, 3));
}

test "bottom-anchored modal banners align flush with the terminal bottom and keep unclamped hint on overflow" {
    for ([_]u16{ 0, 1 }) |chrome| {
        for ([_]u16{ 1, 2, 8 }) |banner| {
            const natural: u16 = 8 + banner;
            const top: u16 = 24 - natural + 1;
            const rows = resolve(.{ .footer_top_for_extra = top, .terminal_rows = 24, .activity_offset = 0, .extra_input_rows = banner + 5, .input_extra = 0, .input_visible = false, .composer_top_chrome_rows = chrome, .picker_rows = 5, .banner_active = true, .banner_rows = banner });
            try std.testing.expectEqual(top, rows.top);
            try std.testing.expectEqual(top, rows.banner);
            try std.testing.expect(rows.banner_active);
            try std.testing.expectEqual(banner, rows.banner_rows);
            try std.testing.expectEqual(top + banner, rows.top_divider);
            try std.testing.expectEqual(@as(u16, 24), rows.hint);
            try std.testing.expectEqual(natural, rows.total_rows);
        }
    }
    var term_rows: u16 = 1;
    while (term_rows <= 80) : (term_rows += 1) {
        for ([_]bool{ false, true }) |visible| {
            var banner: u16 = 0;
            while (banner <= 8) : (banner += 1) {
                var picker: u16 = 0;
                while (picker <= 15) : (picker += 1) {
                    const extra = banner + pickerBlockRows(visible, picker);
                    const natural: u16 = 3 + extra;
                    const expected_top: u16 = if (term_rows >= natural) term_rows - natural + 1 else 1;
                    const rows = resolve(.{ .footer_top_for_extra = term_rows, .terminal_rows = term_rows, .activity_offset = 0, .extra_input_rows = extra, .input_extra = 0, .input_visible = visible, .composer_top_chrome_rows = 0, .picker_rows = picker, .banner_active = banner > 0, .banner_rows = banner });
                    try std.testing.expectEqual(expected_top, rows.top);
                    try std.testing.expectEqual(banner, rows.banner_rows);
                    try std.testing.expectEqual(expected_top + natural - 1, rows.hint);
                    try std.testing.expectEqual(natural, rows.total_rows);
                }
            }
        }
    }
}

test "footer layout fuzz: fixed seed preserves modal bottom anchor across bounded ranges" {
    var prng = std.Random.DefaultPrng.init(20261228);
    const rand = prng.random();
    for (0..500) |_| {
        const terminal_rows = rand.intRangeAtMost(u16, 1, 1000);
        const input_visible = rand.boolean();
        const chrome = rand.intRangeAtMost(u16, 0, 2);
        const banner_rows = rand.intRangeAtMost(u16, 0, 16);
        const picker_rows = rand.intRangeAtMost(u16, 0, 64);
        const extra_input_rows = rand.intRangeAtMost(u16, 0, 32);
        const requested_top = rand.intRangeAtMost(u16, 1, terminal_rows + 8);
        const rows = resolve(.{ .footer_top_for_extra = requested_top, .terminal_rows = terminal_rows, .activity_offset = 0, .extra_input_rows = extra_input_rows, .input_extra = 0, .input_visible = input_visible, .composer_top_chrome_rows = chrome, .picker_rows = picker_rows, .banner_active = banner_rows > 0, .banner_rows = banner_rows });
        const base: u16 = if (input_visible) 3 + chrome else 3;
        const total = base +| extra_input_rows;
        const max_top: u16 = if (terminal_rows > total) terminal_rows - total + 1 else 1;
        const expected_top = @min(requested_top, max_top);
        const expected_total = 3 + (if (input_visible) chrome else 0) + banner_rows + pickerBlockRows(input_visible, picker_rows);
        try std.testing.expect(rows.top >= 1 and rows.top <= terminal_rows);
        try std.testing.expectEqual(expected_top, rows.top);
        try std.testing.expectEqual(banner_rows, rows.banner_rows);
        try std.testing.expectEqual(expected_top + banner_rows, rows.top_divider);
        try std.testing.expectEqual(expected_top + expected_total - 1, rows.hint);
        try std.testing.expectEqual(expected_total, rows.total_rows);
    }
    const max_u16 = std.math.maxInt(u16);
    for ([_]u16{ 0, 1, 2, 3, 65534, max_u16 }) |terminal_rows| {
        for ([_]u16{ 0, 1, max_u16 }) |requested_top| {
            for ([_]u16{ 0, 4, max_u16 - 4, max_u16 }) |banner_rows| {
                for ([_]u16{ 0, max_u16 }) |picker_rows| {
                    for ([_]u16{ 0, max_u16 }) |chrome| {
                        for ([_]bool{ false, true }) |input_visible| {
                            const extra: u16 = banner_rows +| pickerBlockRows(input_visible, picker_rows);
                            const base_u32: u32 = if (input_visible) @min(@as(u32, max_u16), 3 + @as(u32, chrome)) else 3;
                            const total: u16 = @intCast(@min(@as(u32, max_u16), base_u32 + extra));
                            try std.testing.expectEqual(total, totalReservedRows(input_visible, chrome, extra));
                            try std.testing.expect(total >= 3);
                            const max_top: u16 = if (terminal_rows > total) terminal_rows - total + 1 else 1;
                            const expected_top = @min(requested_top, max_top);
                            const span: u32 = 3 + @as(u32, if (input_visible) chrome else 0) + banner_rows + pickerBlockRows(input_visible, picker_rows);
                            if (@as(u32, expected_top) + span - 1 > max_u16 or span > max_u16) continue;
                            const rows = resolve(.{ .footer_top_for_extra = requested_top, .terminal_rows = terminal_rows, .activity_offset = 0, .extra_input_rows = extra, .input_extra = 0, .input_visible = input_visible, .composer_top_chrome_rows = chrome, .picker_rows = picker_rows, .banner_active = banner_rows > 0, .banner_rows = banner_rows });
                            try std.testing.expectEqual(expected_top, rows.top);
                            try std.testing.expectEqual(@as(u16, @intCast(span)), rows.total_rows);
                            try std.testing.expectEqual(@as(u16, @intCast(@as(u32, expected_top) + span - 1)), rows.hint);
                        }
                    }
                }
            }
        }
    }
}
