//! Built-in color themes plus theme.json loading.
//!
//! `fx_dark` and `fx_light` retain their historical palette bytes. The ui
//! keeps diff marker accents off until a theme is explicitly selected. Both
//! core presentation and ui rendering resolve their themed values from here.
//! User themes load from `~/.fx/themes/<name>.json` first, then enabled mods'
//! `themes/<name>.json` in mod name order (selected with FX_THEME=<name>) in
//! either the native fx slot schema or the VS Code theme schema (`colors` +
//! `tokenColors`), so editor themes like GitHub Dark apply directly. Hex colors
//! resolve to truecolor escapes when the terminal supports them, otherwise they
//! quantize to the xterm-256 palette.

const std = @import("std");
const build_options = @import("build_options");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");
const profile_paths = @import("profile_paths.zig");
const sort_utils = @import("sort_utils.zig");
const text_utils = @import("text_utils.zig");
const testing_fifo = @import("testing_fifo.zig");
const mods_mod = if (build_options.libfx) struct {} else @import("../mods/mods.zig");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

pub const SyntaxPalette = struct {
    /// `syntax: false` in a native theme turns syntax highlighting off; the
    /// style slots keep their defaults but the highlighter passes text through.
    enabled: bool = true,
    keyword_style: []const u8,
    string_style: []const u8,
    number_style: []const u8,
    comment_style: []const u8,
    /// Command words (the grammar's variable.function).
    function_style: []const u8,
    /// `$VAR`, `${VAR}`, and `~` references.
    variable_style: []const u8,
    /// `&&`, `|`, redirects, glob stars.
    operator_style: []const u8,
    /// Language literals such as `true`, `null`, and `None`. Follows
    /// `number` when a theme sets that slot and not this one.
    constant_style: []const u8,
    /// PascalCase names in code, which most languages use for types.
    /// Empty leaves them plain.
    type_style: []const u8 = "",
    /// Brackets, commas, semicolons, dots, and colons in code. Empty leaves
    /// them plain.
    punctuation_style: []const u8 = "",
    /// Names called in code (`name(`). Set from a theme's `function` slot;
    /// empty, as in the builtins, leaves calls plain.
    code_function_style: []const u8 = "",
};

pub const Theme = struct {
    name: []const u8,
    light: bool,

    divider_style: []const u8,
    hint_style: []const u8,
    statusline_style: []const u8,
    tag_style: []const u8,
    subtitle_style: []const u8,
    system_notice_label_style: []const u8,
    system_notice_text_style: []const u8,
    dim_style: []const u8,
    warning_style: []const u8,
    green_style: []const u8,
    red_style: []const u8,
    diff_added_style: []const u8,
    diff_removed_style: []const u8,
    /// The changed part of a removed or added line paired with its
    /// counterpart. Empty leaves the whole line in its diff color.
    diff_added_word_style: []const u8 = "",
    diff_removed_word_style: []const u8 = "",
    // When selected, the line number and +/- sign carry the diff color:
    // green for additions (#30A46C), red for deletions (#E5484D).
    // Unconfigured builtins keep markers monochrome. Both truecolor and
    // 256-color variants ship in each theme for terminal capability selection.
    diff_added_marker_truecolor: []const u8,
    diff_removed_marker_truecolor: []const u8,
    diff_added_marker_fallback: []const u8,
    diff_removed_marker_fallback: []const u8,
    approval_button_inactive_style: []const u8,
    selected_completion_style: []const u8,
    permission_auto_style: []const u8,
    /// The activity marker while fx works. Follows `permission_auto` when a
    /// theme sets that slot and not this one.
    accent_style: []const u8,
    user_card_marker_style: []const u8,
    user_card_accent_style: []const u8,
    inline_code_open: []const u8,
    task_completed_open: []const u8,
    /// Markdown headings, quote rails, list markers, and rules. Empty keeps
    /// the terminal attributes alone (bold, dim, underline).
    heading_open: []const u8 = "",
    quote_open: []const u8 = "",
    list_marker_open: []const u8 = "",
    rule_open: []const u8 = "",
    tool_stdout_style: []const u8,
    tool_stderr_style: []const u8,
    link_style: []const u8,
    /// Colors that tell agents apart, picked per agent name. Empty leaves
    /// names in the surrounding text color.
    agent_1_style: []const u8 = "",
    agent_2_style: []const u8 = "",
    agent_3_style: []const u8 = "",
    agent_4_style: []const u8 = "",
    agent_5_style: []const u8 = "",
    agent_6_style: []const u8 = "",
    /// The terminal's default text color while the theme is active: reply
    /// text and everything else fx writes without a color. Null leaves the
    /// terminal's own color.
    foreground: ?Rgb = null,
    syntax: SyntaxPalette,
};

pub const fx_dark: Theme = .{
    .name = "fx-dark",
    .light = false,

    .divider_style = "\x1b[38;5;240m",
    .hint_style = "\x1b[38;5;255m",
    .statusline_style = "\x1b[38;5;245m",
    .tag_style = "\x1b[1;38;5;255m",
    .subtitle_style = "\x1b[1;38;5;255m",
    .system_notice_label_style = "\x1b[1;38;5;252m",
    .system_notice_text_style = "\x1b[38;5;250m",
    .dim_style = "\x1b[38;5;245m",
    .warning_style = "\x1b[38;5;252m",
    .green_style = "\x1b[38;5;252m",
    .red_style = "\x1b[38;5;252m",
    .diff_added_style = "\x1b[38;5;252m",
    .diff_removed_style = "\x1b[38;5;252m",
    .diff_added_marker_truecolor = "\x1b[38;2;48;164;108m",
    .diff_removed_marker_truecolor = "\x1b[38;2;229;72;77m",
    .diff_added_marker_fallback = "\x1b[38;5;71m",
    .diff_removed_marker_fallback = "\x1b[38;5;167m",
    .approval_button_inactive_style = "\x1b[48;5;239m\x1b[38;5;255m",
    .selected_completion_style = "\x1b[1;38;5;255m",
    .permission_auto_style = "\x1b[38;5;252m",
    .accent_style = "\x1b[38;5;252m",
    .user_card_marker_style = "\x1b[38;5;255m",
    .user_card_accent_style = "\x1b[38;5;252m",
    .inline_code_open = "\x1b[38;5;255m",
    .task_completed_open = "\x1b[38;5;252m",
    .tool_stdout_style = "\x1b[38;5;245m",
    .tool_stderr_style = "\x1b[38;5;252m",
    .link_style = "\x1b[38;5;75m",
    .syntax = .{
        .keyword_style = "\x1b[38;5;252m",
        .string_style = "\x1b[38;5;250m",
        .number_style = "\x1b[38;5;250m",
        .comment_style = "\x1b[38;5;245m",
        .function_style = "\x1b[38;5;252m",
        .variable_style = "\x1b[38;5;252m",
        .operator_style = "\x1b[38;5;252m",
        .constant_style = "\x1b[38;5;250m",
    },
};

pub const fx_light: Theme = .{
    .name = "fx-light",
    .light = true,

    .divider_style = "\x1b[38;5;250m",
    .hint_style = "\x1b[38;5;235m",
    .statusline_style = "\x1b[38;5;241m",
    .tag_style = "\x1b[1;38;5;235m",
    .subtitle_style = "\x1b[1;38;5;235m",
    .system_notice_label_style = "\x1b[1;38;5;238m",
    .system_notice_text_style = "\x1b[38;5;241m",
    .dim_style = "\x1b[38;5;247m",
    .warning_style = "\x1b[38;5;238m",
    .green_style = "\x1b[38;5;238m",
    .red_style = "\x1b[38;5;238m",
    .diff_added_style = "\x1b[38;5;238m",
    .diff_removed_style = "\x1b[38;5;238m",
    .diff_added_marker_truecolor = "\x1b[38;2;48;164;108m",
    .diff_removed_marker_truecolor = "\x1b[38;2;229;72;77m",
    .diff_added_marker_fallback = "\x1b[38;5;71m",
    .diff_removed_marker_fallback = "\x1b[38;5;167m",
    .approval_button_inactive_style = "\x1b[48;5;251m\x1b[38;5;237m",
    .selected_completion_style = "\x1b[1;38;5;235m",
    .permission_auto_style = "\x1b[38;5;238m",
    .accent_style = "\x1b[38;5;238m",
    .user_card_marker_style = "\x1b[38;5;235m",
    .user_card_accent_style = "\x1b[38;5;238m",
    .inline_code_open = "\x1b[38;5;235m",
    .link_style = "\x1b[38;5;25m",
    .task_completed_open = "\x1b[38;5;238m",
    .tool_stdout_style = "\x1b[38;5;245m",
    .tool_stderr_style = "\x1b[38;5;252m",
    .syntax = .{
        .keyword_style = "\x1b[38;5;238m",
        .string_style = "\x1b[38;5;241m",
        .number_style = "\x1b[38;5;241m",
        .comment_style = "\x1b[38;5;243m",
        .function_style = "\x1b[38;5;238m",
        .variable_style = "\x1b[38;5;238m",
        .operator_style = "\x1b[38;5;238m",
        .constant_style = "\x1b[38;5;241m",
    },
};

pub fn builtin(light: bool) Theme {
    return if (light) fx_light else fx_dark;
}

// --- Escape slots ---

/// Number of escape slots in a Theme: every string field but `name`, then the
/// syntax palette's.
pub const style_slot_count: usize = blk: {
    var count: usize = 0;
    const theme_info = @typeInfo(Theme).@"struct";
    for (theme_info.field_names, theme_info.field_types) |field_name, field_type| {
        if (field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) count += 1;
    }
    for (@typeInfo(SyntaxPalette).@"struct".field_types) |field_type| {
        if (field_type == []const u8) count += 1;
    }
    break :blk count;
};

/// The escape slot at `index`, in `style_slot_count` order.
pub fn styleSlot(theme: Theme, index: usize) []const u8 {
    var copy = theme;
    return styleSlotPtr(&copy, index).*;
}

/// Keep field dispatch out of callers' loops so each slot does not expand
/// another copy of their bodies.
noinline fn styleSlotPtr(theme: *Theme, index: usize) *[]const u8 {
    comptime var field_index: usize = 0;
    const theme_info = @typeInfo(Theme).@"struct";
    inline for (theme_info.field_names, theme_info.field_types) |field_name, field_type| {
        if (comptime field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) {
            if (index == field_index) return &@field(theme.*, field_name);
            field_index += 1;
        }
    }
    const syntax_palette_info = @typeInfo(SyntaxPalette).@"struct";
    inline for (syntax_palette_info.field_names, syntax_palette_info.field_types) |field_name, field_type| {
        if (comptime field_type == []const u8) {
            if (index == field_index) return &@field(theme.syntax, field_name);
            field_index += 1;
        }
    }
    unreachable;
}

/// The longest foreground open the transcript can restore after a wrap or a
/// paced block boundary (`SgrState` in `src/ui/assistant/pacer.zig`).
pub const max_restorable_open_bytes: usize = 24;

/// Most leading zeros one padded escape adds: nine distinct forms for a
/// three-value color, two for a palette color.
const max_added_zeros: usize = 2;

/// Gives every escape slot a loaded theme sets its own bytes. Theme files
/// often use one color for several slots, and the transcript keeps text as
/// drawn bytes, so a light/dark flip could not tell which slot drew a color
/// that two slots share, and both would get the first one's new color. A
/// repeated escape gets leading zeros on its last color's values (`;23;68m`
/// becomes `;23;068m`), which terminals read as the same numbers, so it draws
/// the same color. Slots the file leaves to the builtin variant keep its
/// bytes, and an escape whose last parameter is not a color value stays as
/// it is. A repeat past the padding limits keeps the shared escape, so its
/// slot takes the first sharing slot's new color, as before.
fn giveSlotsDistinctEscapes(alloc: std.mem.Allocator, theme: *Theme) ParseError!void {
    const base = builtin(theme.light);
    var originals: [style_slot_count][]const u8 = undefined;
    var inherited: [style_slot_count]bool = undefined;
    for (&originals, &inherited, 0..) |*original, *from_base, index| {
        original.* = styleSlotPtr(theme, index).*;
        from_base.* = std.mem.eql(u8, original.*, styleSlot(base, index));
    }
    for (originals, inherited, 0..) |original, from_base, index| {
        if (original.len == 0 or from_base) continue;
        // Inherited slots all keep the one original form, wherever they are,
        // so sharing it with any of them takes one form; each earlier set slot
        // that shares it takes another.
        var shares_inherited = false;
        var earlier_set: usize = 0;
        for (originals, inherited, 0..) |other, other_from_base, other_index| {
            if (other_index == index or !std.mem.eql(u8, other, original)) continue;
            if (other_from_base) {
                shares_inherited = true;
            } else if (other_index < index) {
                earlier_set += 1;
            }
        }
        const repeats = @intFromBool(shares_inherited) + earlier_set;
        if (repeats == 0) continue;
        if (try zeroPaddedEscape(alloc, original, repeats)) |padded| {
            styleSlotPtr(theme, index).* = padded;
        } else {
            var starts: [3]usize = undefined;
            if (lastColorValueStarts(original, &starts) != null) {
                debug_trace.logf("theme", "theme_slot_escape_shared slot={d} repeat={d} reason=padding_limit", .{ index, repeats });
            }
        }
    }
}

/// `escape` with leading zeros on the values of its last color, as the
/// `repeat`th distinct form. Null when the escape is not one SGR sequence
/// that ends with a color, when the form needs more than `max_added_zeros`
/// zeros, or when it would grow a restorable open past
/// `max_restorable_open_bytes`. Forms are ordered by how many zeros they add.
/// Caller owns the returned slice.
fn zeroPaddedEscape(alloc: std.mem.Allocator, escape: []const u8, repeat: usize) ParseError!?[]u8 {
    var starts: [3]usize = undefined;
    const values = lastColorValueStarts(escape, &starts) orelse return null;
    var zeros: [3]usize = .{ 0, 0, 0 };
    distinctZeroCounts(repeat, zeros[0..values]);
    var added: usize = 0;
    for (zeros[0..values]) |count| added += count;
    if (added > max_added_zeros) return null;
    if (escape.len <= max_restorable_open_bytes and escape.len + added > max_restorable_open_bytes) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var copied: usize = 0;
    for (starts[0..values], zeros[0..values]) |start, count| {
        try out.appendSlice(alloc, escape[copied..start]);
        try out.appendNTimes(alloc, '0', count);
        copied = start;
    }
    try out.appendSlice(alloc, escape[copied..]);
    return try out.toOwnedSlice(alloc);
}

/// Writes into `zeros`, one count per color value (one or three), the
/// `repeat`th (from 1) way to spread leading zeros over them, counting ways
/// with fewer zeros first.
fn distinctZeroCounts(repeat: usize, zeros: []usize) void {
    std.debug.assert(zeros.len == 1 or zeros.len == 3);
    if (zeros.len == 1) {
        zeros[0] = repeat;
        return;
    }
    var seen: usize = 0;
    var total: usize = 1;
    while (true) : (total += 1) {
        // Walk the splits of `total` over the three values in a fixed order.
        var first: usize = 0;
        while (first <= total) : (first += 1) {
            var second: usize = 0;
            while (second <= total - first) : (second += 1) {
                seen += 1;
                if (seen == repeat) {
                    zeros[0] = first;
                    zeros[1] = second;
                    zeros[2] = total - first - second;
                    return;
                }
            }
        }
    }
}

/// Finds where each value of the last color in a single SGR escape starts,
/// as byte offsets into `escape`. Returns how many values the color has (1
/// for `5;n`, 3 for `2;r;g;b`), or null when the escape is not one SGR
/// sequence of digits that ends with a color's values.
fn lastColorValueStarts(escape: []const u8, starts: *[3]usize) ?usize {
    if (escape.len < 4 or !std.mem.startsWith(u8, escape, "\x1b[") or escape[escape.len - 1] != 'm') return null;
    const body_start: usize = 2;
    const body = escape[body_start .. escape.len - 1];
    var owed: usize = 0;
    var expect_mode = false;
    var color_values: usize = 0;
    var ends_with_color = false;
    var part_start: usize = 0;
    var index: usize = 0;
    while (index <= body.len) : (index += 1) {
        if (index < body.len and body[index] != ';') {
            if (!std.ascii.isDigit(body[index])) return null;
            continue;
        }
        const part = body[part_start..index];
        if (part.len == 0) return null;
        if (expect_mode) {
            expect_mode = false;
            owed = if (std.mem.eql(u8, part, "2")) 3 else if (std.mem.eql(u8, part, "5")) 1 else return null;
            color_values = 0;
            ends_with_color = false;
        } else if (owed > 0) {
            starts[color_values] = body_start + part_start;
            color_values += 1;
            owed -= 1;
            ends_with_color = owed == 0;
        } else {
            expect_mode = std.mem.eql(u8, part, "38") or std.mem.eql(u8, part, "48");
            ends_with_color = false;
        }
        part_start = index + 1;
    }
    if (!ends_with_color) return null;
    return color_values;
}

pub const agent_style_count = 6;

/// The color that tells the agent called `name` apart, or "" when the theme
/// leaves agents uncolored. A name keeps its color across turns and
/// sessions, since it hashes to the slot. Slots the theme leaves empty are
/// skipped, so a theme that sets a few colors spreads names over those.
pub fn agentStyle(theme: Theme, name: []const u8) []const u8 {
    const styles = [agent_style_count][]const u8{
        theme.agent_1_style, theme.agent_2_style, theme.agent_3_style,
        theme.agent_4_style, theme.agent_5_style, theme.agent_6_style,
    };
    var set: [agent_style_count][]const u8 = undefined;
    var count: usize = 0;
    for (styles) |style| {
        if (style.len == 0) continue;
        set[count] = style;
        count += 1;
    }
    if (count == 0 or name.len == 0) return "";
    return set[std.hash.Fnv1a_32.hash(name) % count];
}

test "agentStyle keeps a name on one set color and leaves agents plain without any" {
    try std.testing.expectEqualStrings("", agentStyle(fx_dark, "scout"));
    var theme = fx_dark;
    theme.agent_2_style = "\x1b[38;5;1m";
    theme.agent_5_style = "\x1b[38;5;2m";
    const first = agentStyle(theme, "scout");
    try std.testing.expect(std.mem.eql(u8, first, theme.agent_2_style) or std.mem.eql(u8, first, theme.agent_5_style));
    try std.testing.expectEqualStrings(first, agentStyle(theme, "scout"));
    try std.testing.expectEqualStrings("", agentStyle(theme, ""));
}

/// The theme currently applied to the process. Core producers that cannot
/// import ui state read their colors through `current()`; `activate` is called
/// by the ui layer whenever a theme is applied.
var active_theme: Theme = fx_dark;

pub fn current() Theme {
    return active_theme;
}

pub fn activate(theme: Theme) void {
    active_theme = theme;
}

pub const ThemeChoice = union(enum) {
    pin_light,
    pin_dark,
    custom: []const u8,
};

/// Classifies a configured theme value (FX_THEME or the settings "theme"
/// key): light/dark pin the builtin variant, anything else names a theme file
/// under ~/.fx/themes.
pub fn classifyValue(value: []const u8) ?ThemeChoice {
    if (value.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(value, "light")) return .pin_light;
    if (std.ascii.eqlIgnoreCase(value, "dark")) return .pin_dark;
    return .{ .custom = value };
}

/// Where the active theme came from: the configured custom theme file key (so
/// live terminal flips can re-resolve it), and whether a light/dark variant is
/// pinned by configuration. Recorded once at startup by the app lifecycle.
/// The name is copied into bounded internal storage: callers never donate
/// memory, and the bound matches loadNamed's validation.
var source_name_buf: [64]u8 = undefined;
var source_name_len: usize = 0;
var source_name_set: bool = false;
var variant_pinned: bool = false;

pub fn setSource(name: ?[]const u8, pinned: bool) void {
    source_name_set = false;
    source_name_len = 0;
    if (name) |value| {
        if (value.len <= source_name_buf.len) {
            @memcpy(source_name_buf[0..value.len], value);
            source_name_len = value.len;
            source_name_set = true;
        } else {
            debug_trace.logf("theme", "theme_source_name_too_long len={d}", .{value.len});
        }
    }
    variant_pinned = pinned;
}

pub fn sourceName() ?[]const u8 {
    if (!source_name_set) return null;
    return source_name_buf[0..source_name_len];
}

pub fn variantPinned() bool {
    return variant_pinned;
}

// --- Hex colors and terminal capability resolution ---

pub const HexColor = struct { rgb: Rgb, alpha: u8 };

/// Parses `#rgb`, `#rrggbb`, and `#rrggbbaa` (the forms VS Code themes use).
pub fn parseHexColor(bytes: []const u8) ?HexColor {
    if (bytes.len < 2 or bytes[0] != '#') return null;
    const hex = bytes[1..];
    const n = std.fmt.charToDigit;
    switch (hex.len) {
        3 => {
            const r = n(hex[0], 16) catch return null;
            const g = n(hex[1], 16) catch return null;
            const b = n(hex[2], 16) catch return null;
            return .{ .rgb = .{ .r = r * 17, .g = g * 17, .b = b * 17 }, .alpha = 0xff };
        },
        6, 8 => {
            var channels: [4]u8 = .{ 0, 0, 0, 0xff };
            const count = hex.len / 2;
            for (0..count) |i| {
                const hi = n(hex[i * 2], 16) catch return null;
                const lo = n(hex[i * 2 + 1], 16) catch return null;
                channels[i] = hi * 16 + lo;
            }
            return .{ .rgb = .{ .r = channels[0], .g = channels[1], .b = channels[2] }, .alpha = channels[3] };
        },
        else => return null,
    }
}

/// Composites a possibly translucent color over a background, the same way an
/// editor renders theme colors with an alpha channel.
pub fn blendOver(fg: Rgb, alpha: u8, bg: Rgb) Rgb {
    if (alpha == 0xff) return fg;
    const a: u32 = alpha;
    const inv: u32 = 0xff - a;
    return .{
        .r = @intCast((@as(u32, fg.r) * a + @as(u32, bg.r) * inv + 127) / 255),
        .g = @intCast((@as(u32, fg.g) * a + @as(u32, bg.g) * inv + 127) / 255),
        .b = @intCast((@as(u32, fg.b) * a + @as(u32, bg.b) * inv + 127) / 255),
    };
}

const cube_levels = [6]u8{ 0, 95, 135, 175, 215, 255 };

fn cubeLevelIndex(v: u8) u8 {
    var best: u8 = 0;
    var best_dist: u32 = std.math.maxInt(u32);
    for (cube_levels, 0..) |level, i| {
        const d = if (level > v) level - v else v - level;
        if (d < best_dist) {
            best_dist = d;
            best = @intCast(i);
        }
    }
    return best;
}

fn colorDistance(r1: u8, g1: u8, b1: u8, r2: u8, g2: u8, b2: u8) u32 {
    const dr = @as(i32, r1) - r2;
    const dg = @as(i32, g1) - g2;
    const db = @as(i32, b1) - b2;
    return @intCast(dr * dr + dg * dg + db * db);
}

/// Maps an RGB color to the nearest xterm-256 palette index, choosing between
/// the 6x6x6 color cube (16-231) and the grayscale ramp (232-255).
pub fn rgbToAnsi256(r: u8, g: u8, b: u8) u8 {
    const ri = cubeLevelIndex(r);
    const gi = cubeLevelIndex(g);
    const bi = cubeLevelIndex(b);
    const cube_dist = colorDistance(r, g, b, cube_levels[ri], cube_levels[gi], cube_levels[bi]);

    const avg: u32 = (@as(u32, r) + g + b) / 3;
    const gray_idx: u32 = if (avg < 8) 0 else @min((avg - 8) / 10, 23);
    const gray_level: u8 = @intCast(8 + gray_idx * 10);
    const gray_dist = colorDistance(r, g, b, gray_level, gray_level, gray_level);

    if (gray_dist < cube_dist) return @intCast(232 + gray_idx);
    return 16 + 36 * ri + 6 * gi + bi;
}

const SlotSpec = struct {
    fg: ?Rgb = null,
    bg: ?Rgb = null,
    bold: bool = false,
    italic: bool = false,
};

fn writeColorParam(writer: *std.Io.Writer, prefix: []const u8, rgb: Rgb, truecolor: bool) !void {
    if (truecolor) {
        try writer.print("{s};2;{d};{d};{d}", .{ prefix, rgb.r, rgb.g, rgb.b });
    } else {
        try writer.print("{s};5;{d}", .{ prefix, rgbToAnsi256(rgb.r, rgb.g, rgb.b) });
    }
}

/// True when an SGR open sets the given parameter ("1" bold, "3" italic, "48"
/// background), parsed from the parameter list rather than substring matched.
/// An empty parameter, as in `ESC[m`, is "". The arguments of a foreground,
/// background, or underline color are not parameters of their own. Handles
/// slots built from multiple concatenated SGR escapes.
pub fn sgrHasParam(open: []const u8, param: []const u8) bool {
    var rest = open;
    while (std.mem.find(u8, rest, "\x1b[")) |start| {
        const after = rest[start + 2 ..];
        const end = std.mem.findScalar(u8, after, 'm') orelse return false;
        var it = std.mem.splitScalar(u8, after[0..end], ';');
        var skip: usize = 0;
        while (it.next()) |part| {
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            if (std.mem.eql(u8, part, "38") or std.mem.eql(u8, part, "48") or std.mem.eql(u8, part, "58")) {
                if (std.mem.eql(u8, part, param)) return true;
                // Color introducer: 5;n consumes one parameter, 2;r;g;b three.
                // Skipping keeps RGB triples from reading as bold/italic.
                const mode = it.next() orelse break;
                if (std.mem.eql(u8, mode, "2")) {
                    skip = 3;
                } else if (std.mem.eql(u8, mode, "5")) {
                    skip = 1;
                }
                continue;
            }
            if (std.mem.eql(u8, part, param)) return true;
        }
        rest = after[end + 1 ..];
    }
    return false;
}

/// The closing sequence that fully neutralizes an SGR open: always resets the
/// foreground, and resets background, bold, and italic only when the open set
/// them. Builtin fg-only slots keep their historical one-escape close.
pub fn closingFor(open: []const u8) []const u8 {
    const has_bg = sgrHasParam(open, "48");
    const has_bold = sgrHasParam(open, "1");
    const has_italic = sgrHasParam(open, "3");
    if (has_bg) {
        if (has_bold and has_italic) return "\x1b[39m\x1b[49m\x1b[22m\x1b[23m";
        if (has_bold) return "\x1b[39m\x1b[49m\x1b[22m";
        if (has_italic) return "\x1b[39m\x1b[49m\x1b[23m";
        return "\x1b[39m\x1b[49m";
    }
    if (has_bold and has_italic) return "\x1b[39m\x1b[22m\x1b[23m";
    if (has_bold) return "\x1b[39m\x1b[22m";
    if (has_italic) return "\x1b[39m\x1b[23m";
    return "\x1b[39m";
}

/// Renders a slot style as one SGR escape. Caller owns the returned slice.
fn slotEscapeChecked(alloc: std.mem.Allocator, spec: SlotSpec, truecolor: bool) ParseError![]u8 {
    return slotEscape(alloc, spec, truecolor) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Writer.Allocating reports allocation failure as WriteFailed in 0.17.
        error.WriteFailed => error.OutOfMemory,
    };
}

fn slotEscape(alloc: std.mem.Allocator, spec: SlotSpec, truecolor: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("\x1b[");
    // Parameters join with one `;`: an empty one would reset every attribute.
    var separator: []const u8 = "";
    if (spec.bold) {
        try writer.writeAll("1");
        separator = ";";
    }
    if (spec.italic) {
        try writer.print("{s}3", .{separator});
        separator = ";";
    }
    if (spec.fg) |fg| {
        try writer.writeAll(separator);
        try writeColorParam(writer, "38", fg, truecolor);
        separator = ";";
    }
    if (spec.bg) |bg| {
        try writer.writeAll(separator);
        try writeColorParam(writer, "48", bg, truecolor);
    }
    try writer.writeByte('m');
    return out.toOwnedSlice();
}

test "slot escapes join their parameters with single semicolons" {
    const alloc = std.testing.allocator;
    const red: Rgb = .{ .r = 255, .g = 0, .b = 0 };
    const blue: Rgb = .{ .r = 0, .g = 0, .b = 255 };
    const cases = [_]struct { spec: SlotSpec, want: []const u8 }{
        .{ .spec = .{ .bold = true, .bg = blue }, .want = "\x1b[1;48;2;0;0;255m" },
        .{ .spec = .{ .bold = true, .italic = true, .bg = blue }, .want = "\x1b[1;3;48;2;0;0;255m" },
        .{ .spec = .{ .bold = true }, .want = "\x1b[1m" },
        .{ .spec = .{ .bold = true, .fg = red }, .want = "\x1b[1;38;2;255;0;0m" },
        .{ .spec = .{ .fg = red, .bg = blue }, .want = "\x1b[38;2;255;0;0;48;2;0;0;255m" },
        .{ .spec = .{ .italic = true, .fg = red, .bg = blue }, .want = "\x1b[3;38;2;255;0;0;48;2;0;0;255m" },
    };
    for (cases) |case| {
        const escape = try slotEscape(alloc, case.spec, true);
        defer alloc.free(escape);
        try std.testing.expectEqualStrings(case.want, escape);
    }
}

// --- theme.json parsing ---

pub const max_theme_bytes: usize = 1024 * 1024;

pub const ParseError = error{ InvalidTheme, OutOfMemory };
pub const ParseOptions = struct { truecolor: bool = true };

/// Parses a theme.json document, auto-detecting the native fx slot schema and
/// the VS Code theme schema. Slots the file does not mention inherit from the
/// matching builtin variant, so partial themes compose with the fx look.
///
/// The returned Theme borrows from `alloc`; themes are process-lifetime state,
/// so the caller keeps the allocation alive rather than freeing per theme.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8, options: ParseOptions) ParseError!Theme {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return error.InvalidTheme;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidTheme,
    };
    var theme = if (looksLikeVsCode(root)) try parseVsCode(alloc, root, options) else try parseNative(alloc, root, options);
    try giveSlotsDistinctEscapes(alloc, &theme);
    return theme;
}

fn looksLikeVsCode(root: std.json.ObjectMap) bool {
    if (root.get("tokenColors")) |token_colors| {
        if (token_colors == .array) return true;
    }
    if (root.get("colors")) |colors| {
        if (colors == .object) {
            var it = colors.object.iterator();
            while (it.next()) |entry| {
                if (std.mem.findScalar(u8, entry.key_ptr.*, '.') != null) return true;
            }
        }
    }
    return false;
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// Maps JSON slot keys to Theme fields: field names minus a trailing
/// `_style` or `_open` ("divider", "inline_code"). Unknown keys are ignored
/// so newer theme files keep loading on older binaries.
fn assignSlotEscape(theme: *Theme, json_key: []const u8, escape: []const u8) void {
    const info = @typeInfo(Theme).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) {
            const stripped = comptime blk: {
                if (std.mem.endsWith(u8, field_name, "_style")) break :blk field_name[0 .. field_name.len - "_style".len];
                if (std.mem.endsWith(u8, field_name, "_open")) break :blk field_name[0 .. field_name.len - "_open".len];
                break :blk field_name;
            };
            if (std.mem.eql(u8, json_key, stripped)) {
                @field(theme, field_name) = escape;
                return;
            }
        }
    }
}

fn parseSlotSpec(value: std.json.Value) ParseError!SlotSpec {
    return switch (value) {
        .string => |s| blk: {
            const parsed = parseHexColor(s) orelse return error.InvalidTheme;
            if (parsed.alpha != 0xff) return error.InvalidTheme;
            break :blk SlotSpec{ .fg = parsed.rgb };
        },
        .object => |object| blk: {
            var spec: SlotSpec = .{};
            if (object.get("fg")) |fg| {
                const parsed = parseHexColor(jsonString(fg) orelse return error.InvalidTheme) orelse return error.InvalidTheme;
                if (parsed.alpha != 0xff) return error.InvalidTheme;
                spec.fg = parsed.rgb;
            }
            if (object.get("bg")) |bg| {
                const parsed = parseHexColor(jsonString(bg) orelse return error.InvalidTheme) orelse return error.InvalidTheme;
                if (parsed.alpha != 0xff) return error.InvalidTheme;
                spec.bg = parsed.rgb;
            }
            if (object.get("bold")) |bold| {
                if (bold != .bool) return error.InvalidTheme;
                spec.bold = bold.bool;
            }
            if (object.get("italic")) |italic| {
                if (italic != .bool) return error.InvalidTheme;
                spec.italic = italic.bool;
            }
            if (spec.fg == null and spec.bg == null) return error.InvalidTheme;
            break :blk spec;
        },
        else => error.InvalidTheme,
    };
}

fn applySlot(theme: *Theme, alloc: std.mem.Allocator, json_key: []const u8, spec: SlotSpec, options: ParseOptions) ParseError!void {
    if (std.mem.eql(u8, json_key, "foreground")) {
        // The terminal's default color, not an escape fx writes before text,
        // so it takes one color and nothing else.
        const fg = spec.fg orelse return error.InvalidTheme;
        if (spec.bg != null or spec.bold or spec.italic) return error.InvalidTheme;
        theme.foreground = fg;
        return;
    }
    if (std.mem.eql(u8, json_key, "diff_added_marker") or std.mem.eql(u8, json_key, "diff_removed_marker")) {
        // Markers resolve both capability forms from one color so the
        // terminal picks at render time, matching the builtin contract.
        const fg = spec.fg orelse return error.InvalidTheme;
        if (spec.bg != null or spec.bold or spec.italic) return error.InvalidTheme;
        const truecolor = try slotEscapeChecked(alloc, .{ .fg = fg }, true);
        const fallback = try slotEscapeChecked(alloc, .{ .fg = fg }, false);
        if (json_key[5] == 'a') {
            theme.diff_added_marker_truecolor = truecolor;
            theme.diff_added_marker_fallback = fallback;
        } else {
            theme.diff_removed_marker_truecolor = truecolor;
            theme.diff_removed_marker_fallback = fallback;
        }
        return;
    }
    assignSlotEscape(theme, json_key, try slotEscapeChecked(alloc, spec, options.truecolor));
}

fn parseNative(alloc: std.mem.Allocator, root: std.json.ObjectMap, options: ParseOptions) ParseError!Theme {
    var light = false;
    if (root.get("type")) |type_value| {
        const type_string = jsonString(type_value) orelse return error.InvalidTheme;
        if (std.ascii.eqlIgnoreCase(type_string, "light")) {
            light = true;
        } else if (!std.ascii.eqlIgnoreCase(type_string, "dark")) {
            return error.InvalidTheme;
        }
    }
    var theme = builtin(light);
    if (root.get("name")) |name_value| {
        const name = jsonString(name_value) orelse return error.InvalidTheme;
        if (name.len == 0) return error.InvalidTheme;
        theme.name = try alloc.dupe(u8, name);
    }
    if (root.get("colors")) |colors_value| {
        if (colors_value != .object) return error.InvalidTheme;
        var it = colors_value.object.iterator();
        while (it.next()) |entry| {
            const spec = try parseSlotSpec(entry.value_ptr.*);
            try applySlot(&theme, alloc, entry.key_ptr.*, spec, options);
        }
        // Themes written before `accent` colored the activity marker
        // through `permission_auto`; keep that for them.
        if (colors_value.object.get("accent") == null and colors_value.object.get("permission_auto") != null) {
            theme.accent_style = theme.permission_auto_style;
        }
    }
    if (root.get("syntax")) |syntax_value| {
        switch (syntax_value) {
            .object => |syntax_object| try applySyntax(&theme, alloc, syntax_object, options),
            .bool => |enabled| theme.syntax.enabled = enabled,
            else => return error.InvalidTheme,
        }
    }
    return theme;
}

fn applySyntax(theme: *Theme, alloc: std.mem.Allocator, syntax: std.json.ObjectMap, options: ParseOptions) ParseError!void {
    defer followSyntaxSlots(theme, syntax.get("constant") != null);
    var it = syntax.iterator();
    while (it.next()) |entry| {
        const spec = try parseSlotSpec(entry.value_ptr.*);
        const resolved = try slotEscapeChecked(alloc, spec, options.truecolor);
        if (std.mem.eql(u8, entry.key_ptr.*, "keyword")) {
            theme.syntax.keyword_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "string")) {
            theme.syntax.string_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "number")) {
            theme.syntax.number_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "comment")) {
            theme.syntax.comment_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "function")) {
            theme.syntax.function_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "variable")) {
            theme.syntax.variable_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "operator")) {
            theme.syntax.operator_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "constant")) {
            theme.syntax.constant_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "type")) {
            theme.syntax.type_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "punctuation")) {
            theme.syntax.punctuation_style = resolved;
        }
    }
}

/// Slots that older themes colored through another one keep following it:
/// literals took the number color, and a theme's function color now covers
/// calls in code too. The builtins leave calls plain.
fn followSyntaxSlots(theme: *Theme, constant_set: bool) void {
    const base = builtin(theme.light).syntax;
    if (!constant_set and !std.mem.eql(u8, theme.syntax.number_style, base.number_style)) {
        theme.syntax.constant_style = theme.syntax.number_style;
    }
    if (!std.mem.eql(u8, theme.syntax.function_style, base.function_style)) {
        theme.syntax.code_function_style = theme.syntax.function_style;
    }
}

// --- VS Code theme schema ---

const VsCodeSlot = struct {
    key: []const u8,
    sources: []const []const u8,
    bg_sources: []const []const u8 = &.{},
    bold: bool = false,
};

/// Maps editor workbench colors onto fx chrome slots. Unmapped slots inherit
/// the builtin variant, which keeps fx's neutral layout under editor themes.
const vscode_slot_map = [_]VsCodeSlot{
    .{ .key = "divider", .sources = &.{ "editorLineNumber.foreground", "panel.border" } },
    .{ .key = "hint", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "statusline", .sources = &.{ "statusBar.foreground", "editor.foreground", "foreground" } },
    .{ .key = "tag", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "subtitle", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "system_notice_label", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "system_notice_text", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "dim", .sources = &.{ "editorLineNumber.foreground", "editor.foreground", "foreground" } },
    // No foreground fallbacks: a link that matches body text stops reading as a link.
    .{ .key = "link", .sources = &.{"textLink.foreground"} },
    .{ .key = "warning", .sources = &.{ "editorWarning.foreground", "terminal.ansiYellow" } },
    .{ .key = "green", .sources = &.{"terminal.ansiGreen"} },
    .{ .key = "red", .sources = &.{"terminal.ansiRed"} },
    .{ .key = "diff_added", .sources = &.{ "editorGutter.addedBackground", "terminal.ansiGreen" } },
    .{ .key = "diff_removed", .sources = &.{ "editorGutter.deletedBackground", "terminal.ansiRed" } },
    .{ .key = "diff_added_marker", .sources = &.{ "editorGutter.addedBackground", "terminal.ansiGreen" } },
    .{ .key = "diff_removed_marker", .sources = &.{ "editorGutter.deletedBackground", "terminal.ansiRed" } },
    .{ .key = "approval_button_inactive", .sources = &.{ "editor.foreground", "foreground" }, .bg_sources = &.{"editor.lineHighlightBackground"} },
    .{ .key = "selected_completion", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "permission_auto", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "user_card_marker", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "user_card_accent", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "inline_code", .sources = &.{ "terminal.ansiCyan", "editor.foreground", "foreground" } },
    .{ .key = "task_completed", .sources = &.{ "terminal.ansiGreen", "editor.foreground", "foreground" } },
    .{ .key = "tool_stdout", .sources = &.{ "terminal.foreground", "editor.foreground", "foreground" } },
    .{ .key = "tool_stderr", .sources = &.{ "editorWarning.foreground", "terminal.foreground", "editor.foreground" } },
    .{ .key = "accent", .sources = &.{ "focusBorder", "button.background" } },
    .{ .key = "diff_added_word", .sources = &.{}, .bg_sources = &.{ "diffEditor.insertedTextBackground", "diffEditor.insertedLineBackground" } },
    .{ .key = "diff_removed_word", .sources = &.{}, .bg_sources = &.{ "diffEditor.removedTextBackground", "diffEditor.removedLineBackground" } },
    .{ .key = "agent_1", .sources = &.{"terminal.ansiBlue"} },
    .{ .key = "agent_2", .sources = &.{"terminal.ansiMagenta"} },
    .{ .key = "agent_3", .sources = &.{"terminal.ansiCyan"} },
    .{ .key = "agent_4", .sources = &.{"terminal.ansiYellow"} },
    .{ .key = "agent_5", .sources = &.{"terminal.ansiGreen"} },
    .{ .key = "agent_6", .sources = &.{"terminal.ansiRed"} },
};

/// Markdown slots read from the editor's markup scopes.
const vscode_markdown_scopes = [_]struct { slot: []const u8, scope: []const u8 }{
    .{ .slot = "heading", .scope = "markup.heading" },
    .{ .slot = "quote", .scope = "markup.quote" },
    .{ .slot = "list_marker", .scope = "punctuation.definition.list" },
};

const vscode_syntax_scopes = [_]struct { slot: []const u8, scope: []const u8 }{
    .{ .slot = "keyword", .scope = "keyword" },
    .{ .slot = "string", .scope = "string" },
    .{ .slot = "number", .scope = "constant.numeric" },
    .{ .slot = "comment", .scope = "comment" },
    .{ .slot = "function", .scope = "entity.name.function" },
    .{ .slot = "variable", .scope = "variable" },
    .{ .slot = "operator", .scope = "keyword.operator" },
    .{ .slot = "constant", .scope = "constant.language" },
    .{ .slot = "type", .scope = "entity.name.type" },
    .{ .slot = "punctuation", .scope = "punctuation" },
};

fn vscodeColor(colors: ?std.json.ObjectMap, sources: []const []const u8, bg: Rgb) ?Rgb {
    const map = colors orelse return null;
    for (sources) |key| {
        if (map.get(key)) |value| {
            if (jsonString(value)) |s| {
                if (parseHexColor(s)) |parsed| return blendOver(parsed.rgb, parsed.alpha, bg);
            }
        }
    }
    return null;
}

const ScopeMatch = struct { rgb: Rgb, bold: bool, italic: bool };

/// Finds the best TextMate scope match for one of fx's syntax slots. Exact
/// scope beats a dotted prefix match; on a tie the later entry wins, matching
/// VS Code's override order. Compound (space-separated) selectors are skipped.
fn tokenColorMatch(token_colors: []const std.json.Value, want: []const u8, bg: Rgb) ?ScopeMatch {
    var best_score: u8 = 0;
    var best: ?ScopeMatch = null;
    for (token_colors) |entry| {
        if (entry != .object) continue;
        const settings = switch (entry.object.get("settings") orelse continue) {
            .object => |object| object,
            else => continue,
        };
        const foreground = blk: {
            const value = settings.get("foreground") orelse break :blk null;
            const s = jsonString(value) orelse break :blk null;
            const parsed = parseHexColor(s) orelse break :blk null;
            break :blk blendOver(parsed.rgb, parsed.alpha, bg);
        } orelse continue;

        var score: u8 = 0;
        switch (entry.object.get("scope") orelse continue) {
            .string => |s| score = scopeAlternativesScore(s, want),
            .array => |items| {
                for (items.items) |item| {
                    const s = jsonString(item) orelse continue;
                    score = @max(score, scopeAlternativesScore(s, want));
                }
            },
            else => continue,
        }
        if (score == 0 or score < best_score) continue;

        var bold = false;
        var italic = false;
        if (settings.get("fontStyle")) |font_style| {
            if (jsonString(font_style)) |s| {
                bold = std.mem.find(u8, s, "bold") != null;
                italic = std.mem.find(u8, s, "italic") != null;
            }
        }
        best_score = score;
        best = .{ .rgb = foreground, .bold = bold, .italic = italic };
    }
    return best;
}

fn scopeAlternativesScore(scopes: []const u8, want: []const u8) u8 {
    var best: u8 = 0;
    var it = std.mem.splitScalar(u8, scopes, ',');
    while (it.next()) |part| {
        const alt = std.mem.trim(u8, part, " \t");
        if (std.mem.findScalar(u8, alt, ' ') != null) continue;
        if (std.mem.eql(u8, alt, want)) {
            best = @max(best, 2);
        } else if (std.mem.startsWith(u8, alt, want) and alt.len > want.len and alt[want.len] == '.') {
            best = @max(best, 1);
        }
    }
    return best;
}

fn parseVsCode(alloc: std.mem.Allocator, root: std.json.ObjectMap, options: ParseOptions) ParseError!Theme {
    const colors: ?std.json.ObjectMap = switch (root.get("colors") orelse .null) {
        .object => |object| object,
        else => null,
    };

    const declared_bg = vscodeColor(colors, &.{"editor.background"}, .{ .r = 0, .g = 0, .b = 0 });
    var light = false;
    if (root.get("type")) |type_value| {
        const type_string = jsonString(type_value) orelse return error.InvalidTheme;
        if (std.ascii.eqlIgnoreCase(type_string, "light") or std.ascii.eqlIgnoreCase(type_string, "hc-light")) {
            light = true;
        } else if (std.ascii.eqlIgnoreCase(type_string, "dark") or std.ascii.eqlIgnoreCase(type_string, "hc")) {
            light = false;
        } else {
            return error.InvalidTheme;
        }
    } else if (declared_bg) |bg| {
        const luminance = (@as(u32, bg.r) * 299 + @as(u32, bg.g) * 587 + @as(u32, bg.b) * 114) / 1000;
        light = luminance >= 128;
    }

    // Alpha-bearing workbench colors composite over the editor background,
    // matching how the editor itself renders them.
    const blend_bg = declared_bg orelse if (light) Rgb{ .r = 0xff, .g = 0xff, .b = 0xff } else Rgb{ .r = 0, .g = 0, .b = 0 };

    var theme = builtin(light);
    if (root.get("name")) |name_value| {
        if (jsonString(name_value)) |name| {
            if (name.len > 0) theme.name = try alloc.dupe(u8, name);
        }
    }

    for (vscode_slot_map) |mapping| {
        const fg = vscodeColor(colors, mapping.sources, blend_bg);
        const bg = vscodeColor(colors, mapping.bg_sources, blend_bg);
        if (fg == null and bg == null) continue;
        const spec: SlotSpec = .{ .fg = fg, .bg = bg, .bold = mapping.bold };
        try applySlot(&theme, alloc, mapping.key, spec, options);
    }

    if (root.get("tokenColors")) |token_colors| {
        if (token_colors == .array) {
            inline for (vscode_syntax_scopes) |target| {
                if (tokenColorMatch(token_colors.array.items, target.scope, blend_bg)) |match| {
                    const resolved = try slotEscapeChecked(alloc, .{ .fg = match.rgb, .bold = match.bold, .italic = match.italic }, options.truecolor);
                    @field(theme.syntax, target.slot ++ "_style") = resolved;
                }
            }
            inline for (vscode_markdown_scopes) |target| {
                if (tokenColorMatch(token_colors.array.items, target.scope, blend_bg)) |match| {
                    try applySlot(&theme, alloc, target.slot, .{ .fg = match.rgb, .bold = match.bold, .italic = match.italic }, options);
                }
            }
            followSyntaxSlots(&theme, !std.mem.eql(u8, theme.syntax.constant_style, builtin(light).syntax.constant_style));
        }
    }
    // As in native themes, the activity marker keeps the permission_auto
    // color it had before `accent` existed when the editor names no accent.
    const base = builtin(light);
    if (std.mem.eql(u8, theme.accent_style, base.accent_style) and
        !std.mem.eql(u8, theme.permission_auto_style, base.permission_auto_style))
    {
        theme.accent_style = theme.permission_auto_style;
    }
    return theme;
}

// --- Named themes that ship with fx ---

/// A named theme compiled into fx, with a dark and a light variant, so it
/// follows the terminal's mode the way fx's own theme does. It loads like a
/// theme file otherwise, and a file with the same name under ~/.fx/themes
/// takes its place. WebAssembly hosts, which have no theme files, get these
/// too.
pub const NamedTheme = struct {
    name: []const u8,
    description: []const u8,
    dark: []const u8,
    light: []const u8,

    pub fn bytes(self: NamedTheme, light: bool) []const u8 {
        return if (light) self.light else self.dark;
    }
};

fn shipped(comptime name: []const u8, comptime description: []const u8) NamedTheme {
    return .{
        .name = name,
        .description = description,
        .dark = comptime withoutJsonSpace(@embedFile("themes/" ++ name ++ "-dark.json")),
        .light = comptime withoutJsonSpace(@embedFile("themes/" ++ name ++ "-light.json")),
    };
}

/// `json` without the spaces and line breaks between its tokens, so the
/// binary carries the theme files compact while the repository keeps them
/// readable. Text inside strings stays as it is.
fn withoutJsonSpace(comptime json: []const u8) []const u8 {
    @setEvalBranchQuota(64 * json.len + 1000);
    comptime var out: [json.len]u8 = undefined;
    comptime var len: usize = 0;
    comptime var in_string = false;
    comptime var escaped = false;
    inline for (json) |byte| {
        if (in_string) {
            out[len] = byte;
            len += 1;
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                in_string = false;
            }
        } else if (!std.ascii.isWhitespace(byte)) {
            out[len] = byte;
            len += 1;
            if (byte == '"') in_string = true;
        }
    }
    const compact = out[0..len].*;
    return &compact;
}

test "shipped themes drop JSON spacing but keep every value" {
    try std.testing.expectEqualStrings("{\"a\":\"x y\\\" z\",\"b\":[1,2]}", comptime withoutJsonSpace("{\n  \"a\": \"x y\\\" z\",\n  \"b\": [ 1, 2 ]\n}\n"));
    for (named_themes) |theme| {
        for ([_]bool{ false, true }) |light| {
            try std.testing.expect(std.mem.findScalar(u8, theme.bytes(light), '\n') == null);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, theme.bytes(light), .{});
            parsed.deinit();
        }
    }
}

pub const named_themes = [_]NamedTheme{
    shipped("geist", "grays and teal, only colors from the Geist palette"),
    shipped("breadbin", "light blue and lavender, like an 8-bit home computer"),
    shipped("dotmatrix", "olive greens, like a handheld game screen"),
    shipped("beige", "cream, brown, and olive, like a beige PC"),
};

pub fn namedTheme(name: []const u8) ?NamedTheme {
    for (named_themes) |theme| {
        if (std.mem.eql(u8, theme.name, name)) return theme;
    }
    return null;
}

// --- Loading from ~/.fx/themes ---

pub const LoadError = error{ InvalidName, ThemeNotFound, InvalidTheme, OutOfMemory };

/// Returns the sibling variant name for the common `-dark` / `-light`
/// (or `_dark` / `_light`) file naming convention, so a pinned theme can
/// follow the terminal's detected mode: github-dark -> github-light.
/// Returns null when the name carries no recognizable variant suffix.
pub fn siblingName(alloc: std.mem.Allocator, name: []const u8, want_light: bool) !?[]const u8 {
    const suffixes = [_][]const u8{ "-dark", "-light", "_dark", "_light" };
    for (suffixes) |suffix| {
        if (name.len <= suffix.len) continue;
        const tail = name[name.len - suffix.len ..];
        if (!std.ascii.eqlIgnoreCase(tail, suffix)) continue;
        const is_light_suffix = std.mem.find(u8, suffix, "light") != null;
        if (is_light_suffix == want_light) return null;
        const base = name[0 .. name.len - suffix.len];
        // Preserve the suffix capitalization style: GitHub_Light -> GitHub_Dark.
        const replacement: []const u8 = if (std.ascii.isUpper(tail[1]))
            (if (want_light) "Light" else "Dark")
        else
            (if (want_light) "light" else "dark");
        return try alloc.print("{s}{s}{s}", .{ base, suffix[0..1], replacement });
    }
    return null;
}

pub const ModClash = struct {
    name: []u8,
    mods: [][]u8,

    pub fn deinit(self: *ModClash, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        for (self.mods) |m| alloc.free(m);
        alloc.free(self.mods);
        self.* = .{ .name = &.{}, .mods = &.{} };
    }
};

/// Holds the resolved source (and mod pin, when loaded from a mod) of one
/// custom theme name across a session, so terminal dark/light flips read the
/// same source and mod version even after an in-place mod update. A
/// different name, as `/theme` picks, finds its own source again.
pub const PinnedSource = if (build_options.libfx) struct {
    pub fn deinit(_: *@This(), _: std.mem.Allocator) void {}

    pub fn resolveNamed(
        self: *@This(),
        alloc: std.mem.Allocator,
        name: []const u8,
        terminal_light: bool,
        options: ParseOptions,
    ) LoadError!?Theme {
        return self.resolveNamedFor(alloc, alloc, name, terminal_light, options);
    }

    pub fn resolveNamedFor(
        _: *@This(),
        _: std.mem.Allocator,
        theme_alloc: std.mem.Allocator,
        name: []const u8,
        terminal_light: bool,
        options: ParseOptions,
    ) LoadError!?Theme {
        return resolveNamedStateless(theme_alloc, name, terminal_light, options);
    }
} else struct {
    kind: enum { uninitialized, none, user, mod } = .uninitialized,
    pin: ?mods_mod.Pin = null,
    themes_dir: ?[]u8 = null,
    io: std.Io = undefined,
    /// The name the source was found for; `validThemeName` bounds it.
    bound_name_buf: [max_theme_name_bytes]u8 = undefined,
    bound_name_len: usize = 0,

    pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        if (self.pin) |*p| p.release(alloc, self.io);
        if (self.themes_dir) |dir| alloc.free(dir);
        self.* = .{};
    }

    /// `resolveNamedFor` with one allocator for the source and the theme.
    pub fn resolveNamed(
        self: *@This(),
        alloc: std.mem.Allocator,
        name: []const u8,
        terminal_light: bool,
        options: ParseOptions,
    ) LoadError!?Theme {
        return self.resolveNamedFor(alloc, alloc, name, terminal_light, options);
    }

    /// The theme `name` gives a terminal of that mode, or null for fx's own.
    /// `source_alloc` holds the source the pin keeps, and is the allocator
    /// `deinit` takes; the returned theme lives in `theme_alloc`.
    pub fn resolveNamedFor(
        self: *@This(),
        source_alloc: std.mem.Allocator,
        theme_alloc: std.mem.Allocator,
        name: []const u8,
        terminal_light: bool,
        options: ParseOptions,
    ) LoadError!?Theme {
        const home = io_mod.homeDir();
        const user_dir = if (home) |h| try profile_paths.rootPath(theme_alloc, h, &.{"themes"}) else null;
        defer if (user_dir) |d| theme_alloc.free(d);
        const mods_dir = if (home) |h| try profile_paths.modsDir(theme_alloc, h) else null;
        defer if (mods_dir) |d| theme_alloc.free(d);
        return self.resolveNamedInFor(source_alloc, theme_alloc, user_dir, mods_dir, name, terminal_light, options);
    }

    pub fn resolveNamedIn(
        self: *@This(),
        alloc: std.mem.Allocator,
        user_themes_dir: ?[]const u8,
        mods_dir: ?[]const u8,
        name: []const u8,
        terminal_light: bool,
        options: ParseOptions,
    ) LoadError!?Theme {
        return self.resolveNamedInFor(alloc, alloc, user_themes_dir, mods_dir, name, terminal_light, options);
    }

    fn resolveNamedInFor(
        self: *@This(),
        source_alloc: std.mem.Allocator,
        theme_alloc: std.mem.Allocator,
        user_themes_dir: ?[]const u8,
        mods_dir: ?[]const u8,
        name: []const u8,
        terminal_light: bool,
        options: ParseOptions,
    ) LoadError!?Theme {
        if (!validThemeName(name)) {
            debug_trace.logf("theme", "custom_theme_load_failed name={s} err=InvalidName", .{name});
            return null;
        }
        if (self.kind != .uninitialized and !std.mem.eql(u8, self.bound_name_buf[0..self.bound_name_len], name)) {
            // The pin belongs to the name it was found for.
            self.deinit(source_alloc);
        }
        switch (self.kind) {
            .none => return resolveShipped(theme_alloc, name, terminal_light, options),
            .user, .mod => {
                const dir = self.themes_dir orelse return null;
                return resolveNamedFromDir(theme_alloc, dir, name, terminal_light, options);
            },
            .uninitialized => {},
        }
        @memcpy(self.bound_name_buf[0..name.len], name);
        self.bound_name_len = name.len;

        if (user_themes_dir) |dir| {
            if (try hasThemeFileInDir(theme_alloc, dir, name)) {
                self.themes_dir = try source_alloc.dupe(u8, dir);
                self.kind = .user;
                return resolveNamedFromDir(theme_alloc, dir, name, terminal_light, options);
            }
        }

        if (mods_dir) |m_dir| {
            if (try self.bindModSource(source_alloc, m_dir, name)) {
                const dir = self.themes_dir orelse return null;
                return resolveNamedFromDir(theme_alloc, dir, name, terminal_light, options);
            }
        }

        self.kind = .none;
        return resolveShipped(theme_alloc, name, terminal_light, options);
    }

    fn bindModSource(self: *@This(), alloc: std.mem.Allocator, mods_dir: []const u8, name: []const u8) !bool {
        const set = mods_mod.loadModPins(alloc, mods_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("theme", "mod_pins_load_failed name={s} err={s}", .{ name, @errorName(err) });
                return false;
            },
        };
        var transferred_idx: ?usize = null;
        defer {
            for (set.pins, 0..) |*p, idx| {
                if (transferred_idx == idx) {
                    // Ownership of p moved to `self.pin`.
                    continue;
                }
                p.release(alloc, set.io);
            }
            if (set.pins.len > 0) alloc.free(set.pins);
            for (set.problems) |problem| alloc.free(problem);
            if (set.problems.len > 0) alloc.free(set.problems);
            if (set.resolved_root) |r| alloc.free(r);
        }

        for (set.problems) |problem| {
            debug_trace.logf("theme", "mod_pin_skipped problem={s}", .{problem});
        }

        var matches: std.ArrayList(usize) = .empty;
        defer matches.deinit(alloc);
        for (set.pins, 0..) |p, idx| {
            const themes_dir = try std.Io.Dir.path.join(alloc, &.{ p.path, "themes" });
            defer alloc.free(themes_dir);
            if (try hasThemeFileInDir(alloc, themes_dir, name)) {
                try matches.append(alloc, idx);
            }
        }

        if (matches.items.len == 0) return false;
        if (matches.items.len >= 2) {
            var mod_list: std.ArrayList(u8) = .empty;
            defer mod_list.deinit(alloc);
            for (matches.items, 0..) |idx, pos| {
                if (pos > 0) try mod_list.appendSlice(alloc, ",");
                try mod_list.appendSlice(alloc, set.pins[idx].name);
            }
            debug_trace.logf("theme", "custom_theme_mod_clash name={s} mods={s}", .{ name, mod_list.items });
            return false;
        }

        const match_idx = matches.items[0];
        const chosen_themes_dir = try std.Io.Dir.path.join(alloc, &.{ set.pins[match_idx].path, "themes" });
        errdefer alloc.free(chosen_themes_dir);

        self.pin = set.pins[match_idx];
        self.io = set.io;
        self.themes_dir = chosen_themes_dir;
        self.kind = .mod;
        transferred_idx = match_idx;
        return true;
    }
};

fn hasThemeFileInDir(alloc: std.mem.Allocator, dir_path: []const u8, name: []const u8) !bool {
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return false,
    };
    defer dir.close(io_mod.getIo());
    const file_name = try alloc.print("{s}.json", .{name});
    defer alloc.free(file_name);
    // A stat never opens the file, so a FIFO here cannot block fx.
    _ = dir.statFile(io_mod.getIo(), file_name, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return true,
    };
    return true;
}

test "FXC-2627: a FIFO theme file counts as present without blocking, and a missing one does not" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ root, "pipe.json" });
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();

    const found = try hasThemeFileInDir(alloc, root, "pipe");
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expect(found);
    try std.testing.expect(!try hasThemeFileInDir(alloc, root, "missing"));
}

fn resolveNamedFromDir(
    alloc: std.mem.Allocator,
    dir_path: []const u8,
    name: []const u8,
    terminal_light: bool,
    options: ParseOptions,
) LoadError!?Theme {
    const theme = loadNamedFromDir(alloc, dir_path, name, options) catch |err| {
        debug_trace.logf("theme", "custom_theme_load_failed name={s} err={s}", .{ name, @errorName(err) });
        return null;
    };
    if (theme.light == terminal_light) return theme;
    if (siblingName(alloc, name, terminal_light) catch null) |sibling| {
        defer alloc.free(sibling);
        if (loadNamedFromDir(alloc, dir_path, sibling, options)) |swapped| {
            if (swapped.light == terminal_light) {
                debug_trace.logf("theme", "theme_variant_swapped from={s} to={s}", .{ name, sibling });
                return swapped;
            }
            // A sibling whose declared variant also mismatches is a user file
            // error; fall through to the builtin rather than trusting it.
            debug_trace.logf("theme", "theme_sibling_variant_mismatch name={s}", .{sibling});
        } else |err| {
            debug_trace.logf("theme", "theme_sibling_load_failed name={s} err={s}", .{ sibling, @errorName(err) });
        }
    }
    debug_trace.logf("theme", "theme_variant_fallback name={s} terminal_light={s}", .{ name, if (terminal_light) "true" else "false" });
    return null;
}

/// Resolves the named theme for the terminal's detected mode: checks
/// `~/.fx/themes/<name>.json` first, then enabled mods' `themes/<name>.json`
/// in name order, swaps to a sibling variant file in the same source when the
/// variant mismatches, and returns null to signal the builtin variant when
/// neither file fits. Stateless convenience wrapper; long-lived sessions should
/// keep a `PinnedSource` so live updates stay pinned to startup's mod version.
pub fn resolveNamed(alloc: std.mem.Allocator, name: []const u8, terminal_light: bool, options: ParseOptions) LoadError!?Theme {
    var source: PinnedSource = .{};
    defer source.deinit(alloc);
    return source.resolveNamed(alloc, name, terminal_light, options);
}

fn resolveNamedStateless(alloc: std.mem.Allocator, name: []const u8, terminal_light: bool, options: ParseOptions) LoadError!?Theme {
    if (io_mod.homeDir()) |home| {
        const dir_path = try profile_paths.rootPath(alloc, home, &.{"themes"});
        defer alloc.free(dir_path);
        if (try hasThemeFileInDir(alloc, dir_path, name)) return resolveNamedFromDir(alloc, dir_path, name, terminal_light, options);
    }
    return resolveShipped(alloc, name, terminal_light, options);
}

/// The named theme fx ships, in the variant for the terminal's mode, when no
/// theme file of that name was found; null when fx ships none by that name.
fn resolveShipped(alloc: std.mem.Allocator, name: []const u8, terminal_light: bool, options: ParseOptions) LoadError!?Theme {
    const named = namedTheme(name) orelse {
        debug_trace.logf("theme", "custom_theme_load_failed name={s} err=ThemeNotFound", .{name});
        return null;
    };
    return try parseNamed(alloc, named.bytes(terminal_light), name, options);
}

/// Whether a theme called `name` loads from a source fx reads: a file under
/// ~/.fx/themes, the themes of one enabled mod, or a named theme fx ships.
/// It looks where startup and live updates look, and either variant counts,
/// since fx falls back to its own theme for the other mode.
pub fn themeLoads(alloc: std.mem.Allocator, name: []const u8) bool {
    if (!validThemeName(name)) return false;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var source: PinnedSource = .{};
    defer source.deinit(arena.allocator());
    for ([_]bool{ false, true }) |light| {
        const theme = source.resolveNamed(arena.allocator(), name, light, .{}) catch |err| {
            debug_trace.logf("theme", "theme_check_failed err={s}", .{@errorName(err)});
            return false;
        };
        if (theme != null) return true;
    }
    return false;
}

/// The themes a session switched to, each kept once until the session ends.
/// Drawn rows, hidden agents' screens, and paced text can still hold the
/// escapes of a theme that is no longer active, so none is freed early;
/// switching back to a theme already kept allocates nothing.
pub const AppliedThemes = struct {
    arena: ?std.heap.ArenaAllocator = null,
    kept: std.ArrayList(Theme) = .empty,

    pub fn deinit(self: *AppliedThemes) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    /// The kept copy of `theme`, made the first time it is seen, in memory
    /// from `gpa`, which every call passes. `theme` may point into memory the
    /// caller frees next.
    pub fn keep(self: *AppliedThemes, gpa: std.mem.Allocator, theme: Theme) !Theme {
        for (self.kept.items) |kept| {
            if (deepEql(Theme, kept, theme)) return kept;
        }
        if (self.arena == null) self.arena = std.heap.ArenaAllocator.init(gpa);
        const alloc = self.arena.?.allocator();
        const copy = try deepCopy(Theme, alloc, theme);
        try self.kept.append(alloc, copy);
        return copy;
    }
};

/// A copy of `value` whose text lives in `alloc`. Every field is copied,
/// so a field added to `Theme` is copied too.
fn deepCopy(comptime T: type, alloc: std.mem.Allocator, value: T) !T {
    if (T == []const u8) return alloc.dupe(u8, value);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            var copy: T = value;
            inline for (info.field_names) |name| {
                @field(copy, name) = try deepCopy(@FieldType(T, name), alloc, @field(value, name));
            }
            return copy;
        },
        .optional, .bool, .int, .@"enum" => {
            comptime assertPlainData(T);
            return value;
        },
        else => @compileError("deepCopy cannot copy " ++ @typeName(T)),
    }
}

fn deepEql(comptime T: type, a: T, b: T) bool {
    if (T == []const u8) return std.mem.eql(u8, a, b);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (!deepEql(@FieldType(T, name), @field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        else => {
            comptime assertPlainData(T);
            return std.meta.eql(a, b);
        },
    }
}

/// Fails the build for a type that could hold a pointer, which a byte copy
/// or a byte compare would get wrong.
fn assertPlainData(comptime T: type) void {
    switch (@typeInfo(T)) {
        .bool, .int, .@"enum" => {},
        .optional => |info| assertPlainData(info.child),
        .@"struct" => |info| inline for (info.field_names) |name| assertPlainData(@FieldType(T, name)),
        else => @compileError(@typeName(T) ++ " is not plain data"),
    }
}

test "applied themes keep one copy of each theme and outlive the memory it came from" {
    var applied: AppliedThemes = .{};
    defer applied.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    const first = (try resolveNamed(scratch.allocator(), "geist", false, .{})).?;
    const kept = try applied.keep(std.testing.allocator, first);
    _ = scratch.reset(.free_all);
    for (0..20) |_| {
        const again = (try resolveNamed(scratch.allocator(), "geist", false, .{})).?;
        try std.testing.expectEqual(kept.dim_style.ptr, (try applied.keep(std.testing.allocator, again)).dim_style.ptr);
        _ = scratch.reset(.free_all);
    }
    scratch.deinit();
    try std.testing.expectEqual(@as(usize, 1), applied.kept.items.len);
    try std.testing.expect(deepEql(Theme, kept, kept));
    try std.testing.expect(std.mem.startsWith(u8, kept.dim_style, "\x1b["));
    _ = try applied.keep(std.testing.allocator, fx_dark);
    try std.testing.expectEqual(@as(usize, 2), applied.kept.items.len);
}

const max_theme_name_bytes = 64;

/// Whether `name` can name a theme file under ~/.fx/themes: 1 to 64 letters,
/// digits, `-`, `_`, or `.`, and not `.` or `..`.
pub fn validThemeName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_theme_name_bytes) return false;
    for (name) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.';
        if (!ok) return false;
    }
    return !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
}

/// Loads `~/.fx/themes/<name>.json`, or the named theme fx ships when no such
/// file exists, and resolves it for the terminal's color capability. `light`
/// picks the variant of a named theme fx ships; a theme file declares its
/// own. The returned Theme is process-lifetime state allocated from `alloc`;
/// the caller keeps the allocation alive.
pub fn loadNamed(alloc: std.mem.Allocator, name: []const u8, light: bool, options: ParseOptions) LoadError!Theme {
    if (!validThemeName(name)) return error.InvalidName;
    if (io_mod.homeDir()) |home| {
        const dir_path = try profile_paths.rootPath(alloc, home, &.{"themes"});
        defer alloc.free(dir_path);
        if (loadNamedFromDir(alloc, dir_path, name, options)) |theme| return theme else |err| switch (err) {
            error.ThemeNotFound => {},
            else => return err,
        }
    }
    const named = namedTheme(name) orelse return error.ThemeNotFound;
    return parseNamed(alloc, named.bytes(light), name, options);
}

fn loadNamedFromDir(alloc: std.mem.Allocator, dir_path: []const u8, name: []const u8, options: ParseOptions) LoadError!Theme {
    if (!validThemeName(name)) return error.InvalidName;

    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir_path, .{}) catch return error.ThemeNotFound;
    defer dir.close(io_mod.getIo());

    const file_name = try alloc.print("{s}.json", .{name});
    defer alloc.free(file_name);
    var file = io_mod.openExistingRegularFile(dir, file_name, .read_only) catch return error.ThemeNotFound;
    defer file.close(io_mod.getIo());
    const stat = file.stat(io_mod.getIo()) catch return error.ThemeNotFound;
    if (stat.size > max_theme_bytes) return error.InvalidTheme;
    const bytes = io_mod.readFileToEnd(alloc, &file, max_theme_bytes) catch return error.ThemeNotFound;
    defer alloc.free(bytes);

    return parseNamed(alloc, bytes, name, options);
}

/// Parses a theme loaded as `name`. A theme without "name", such as a named
/// theme fx ships, would keep its builtin base's name and pass for that
/// builtin, so a light/dark flip would not retint its colors.
fn parseNamed(alloc: std.mem.Allocator, bytes: []const u8, name: []const u8, options: ParseOptions) LoadError!Theme {
    var theme = try parse(alloc, bytes, options);
    if (std.mem.eql(u8, theme.name, builtin(theme.light).name)) theme.name = try alloc.dupe(u8, name);
    return theme;
}

/// Returns every theme name defined by two or more enabled mods (when not
/// shadowed by `~/.fx/themes/<name>.json`), for `fx doctor`. Caller frees each
/// element via `ModClash.deinit` and the outer slice.
pub fn findModClashes(alloc: std.mem.Allocator, home: ?[]const u8) ![]ModClash {
    if (comptime build_options.libfx) return &.{};
    const mods_dir = if (home) |h| try profile_paths.modsDir(alloc, h) else return &.{};
    defer alloc.free(mods_dir);
    const user_dir = if (home) |h| try profile_paths.rootPath(alloc, h, &.{"themes"}) else null;
    defer if (user_dir) |d| alloc.free(d);
    return findModClashesIn(alloc, user_dir, mods_dir);
}

pub fn findModClashesIn(alloc: std.mem.Allocator, user_dir: ?[]const u8, mods_dir: []const u8) ![]ModClash {
    if (comptime build_options.libfx) return &.{};

    const Ctx = struct {
        alloc: std.mem.Allocator,
        user_dir: ?[]const u8,
    };
    const Body = struct {
        fn run(ctx: Ctx, pinned: *const mods_mod.ModPins) anyerror![]ModClash {
            for (pinned.problems) |problem| {
                debug_trace.logf("theme", "mod_pin_skipped op=findModClashes problem={s}", .{problem});
            }
            var scratch_state = std.heap.ArenaAllocator.init(ctx.alloc);
            defer scratch_state.deinit();
            const scratch = scratch_state.allocator();

            var mod_roots = try pinned.roots(scratch, .themes);
            defer mod_roots.deinit(scratch);

            const Seen = struct {
                name: []const u8,
                mods: std.ArrayList([]const u8),
            };
            var seen: std.ArrayList(Seen) = .empty;
            for (mod_roots.items) |mod_root| {
                var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), mod_root.path, .{ .iterate = true }) catch continue;
                defer dir.close(io_mod.getIo());
                var it = dir.iterate();
                while (it.next(io_mod.getIo()) catch null) |item| {
                    if (item.kind != .file) continue;
                    if (!std.mem.endsWith(u8, item.name, ".json")) continue;
                    const stem = item.name[0 .. item.name.len - ".json".len];
                    if (!validThemeName(stem)) continue;
                    if (ctx.user_dir) |u_dir| {
                        if (try hasThemeFileInDir(scratch, u_dir, stem)) continue;
                    }
                    var slot: ?*Seen = null;
                    for (seen.items) |*s| {
                        if (std.mem.eql(u8, s.name, stem)) {
                            slot = s;
                            break;
                        }
                    }
                    if (slot) |s| {
                        try s.mods.append(scratch, mod_root.mod_name);
                    } else {
                        var list_mods: std.ArrayList([]const u8) = .empty;
                        try list_mods.append(scratch, mod_root.mod_name);
                        try seen.append(scratch, .{
                            .name = try scratch.dupe(u8, stem),
                            .mods = list_mods,
                        });
                    }
                }
            }

            var out: std.ArrayList(ModClash) = .empty;
            errdefer {
                for (out.items) |*c| c.deinit(ctx.alloc);
                out.deinit(ctx.alloc);
            }
            for (seen.items) |s| {
                if (s.mods.items.len < 2) continue;
                const name_copy = try ctx.alloc.dupe(u8, s.name);
                errdefer ctx.alloc.free(name_copy);
                const mods_copy = try ctx.alloc.alloc([]u8, s.mods.items.len);
                var filled: usize = 0;
                errdefer {
                    for (mods_copy[0..filled]) |m| ctx.alloc.free(m);
                    ctx.alloc.free(mods_copy);
                }
                for (s.mods.items, mods_copy) |m, *dst| {
                    dst.* = try ctx.alloc.dupe(u8, m);
                    filled += 1;
                }
                try out.append(ctx.alloc, .{ .name = name_copy, .mods = mods_copy });
            }
            sort_utils.sort(ModClash, out.items, {}, struct {
                fn lessThan(_: void, a: ModClash, b: ModClash) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lessThan);
            return try out.toOwnedSlice(ctx.alloc);
        }
    };
    return mods_mod.withPinnedMods(alloc, mods_dir, Ctx{
        .alloc = alloc,
        .user_dir = user_dir,
    }, []ModClash, Body.run) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("theme", "mod_pins_load_failed op=findModClashes err={s}", .{@errorName(err)});
            return &.{};
        },
    };
}

test "builtin selects the variant matching the light flag" {
    try std.testing.expectEqualStrings("fx-dark", builtin(false).name);
    try std.testing.expectEqualStrings("fx-light", builtin(true).name);
    try std.testing.expect(!builtin(false).light);
    try std.testing.expect(builtin(true).light);
}

/// Slots the builtins leave empty on purpose: empty keeps fx's historical
/// look, and a theme that sets one adds its color.
const optional_slots = [_][]const u8{
    "diff_added_word_style", "diff_removed_word_style", "heading_open",        "quote_open",
    "list_marker_open",      "rule_open",               "agent_1_style",       "agent_2_style",
    "agent_3_style",         "agent_4_style",           "agent_5_style",       "agent_6_style",
    "type_style",            "punctuation_style",       "code_function_style",
};

fn isOptionalSlot(comptime name: []const u8) bool {
    @setEvalBranchQuota(20_000);
    inline for (optional_slots) |optional| {
        if (comptime std.mem.eql(u8, optional, name)) return true;
    }
    return false;
}

test "every theme slot is populated" {
    @setEvalBranchQuota(20_000);
    const info = @typeInfo(Theme).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (comptime isOptionalSlot(field_name)) {
            try std.testing.expectEqualStrings("", @field(fx_dark, field_name));
            try std.testing.expectEqualStrings("", @field(fx_light, field_name));
        } else if (field_type == []const u8) {
            try std.testing.expect(@field(fx_dark, field_name).len > 0);
            try std.testing.expect(@field(fx_light, field_name).len > 0);
        } else if (field_type == SyntaxPalette) {
            const syntax_info = @typeInfo(SyntaxPalette).@"struct";
            inline for (syntax_info.field_names, syntax_info.field_types) |syntax_name, syntax_type| {
                if (syntax_type != []const u8) continue;
                if (comptime isOptionalSlot(syntax_name)) continue;
                try std.testing.expect(@field(fx_dark.syntax, syntax_name).len > 0);
                try std.testing.expect(@field(fx_light.syntax, syntax_name).len > 0);
            }
        }
    }
}

test "builtin themes pin the historical fx palette bytes" {
    // Dark defaults.
    try std.testing.expectEqualStrings("\x1b[38;5;240m", fx_dark.divider_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.statusline_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.user_card_marker_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.user_card_accent_style);
    try std.testing.expectEqualStrings("\x1b[38;5;255m", fx_dark.inline_code_open);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.task_completed_open);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.tool_stdout_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.tool_stderr_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_dark.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_dark.syntax.comment_style);

    // Light defaults.
    try std.testing.expectEqualStrings("\x1b[38;5;250m", fx_light.divider_style);
    try std.testing.expectEqualStrings("\x1b[38;5;235m", fx_light.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;5;241m", fx_light.statusline_style);
    try std.testing.expectEqualStrings("\x1b[38;5;235m", fx_light.user_card_marker_style);
    try std.testing.expectEqualStrings("\x1b[38;5;238m", fx_light.user_card_accent_style);
    try std.testing.expectEqualStrings("\x1b[38;5;235m", fx_light.inline_code_open);
    try std.testing.expectEqualStrings("\x1b[38;5;238m", fx_light.task_completed_open);
    // Tool text stays the pre-theme gray in both variants (parity guard).
    try std.testing.expectEqualStrings("\x1b[38;5;245m", fx_light.tool_stdout_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", fx_light.tool_stderr_style);
    try std.testing.expectEqualStrings("\x1b[38;5;238m", fx_light.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[38;5;243m", fx_light.syntax.comment_style);

    // Diff markers read the same on light and dark in both capability modes.
    try std.testing.expectEqualStrings("\x1b[38;2;48;164;108m", fx_dark.diff_added_marker_truecolor);
    try std.testing.expectEqualStrings("\x1b[38;2;229;72;77m", fx_dark.diff_removed_marker_truecolor);
    try std.testing.expectEqualStrings("\x1b[38;5;71m", fx_dark.diff_added_marker_fallback);
    try std.testing.expectEqualStrings("\x1b[38;5;167m", fx_dark.diff_removed_marker_fallback);
    try std.testing.expectEqualStrings(fx_dark.diff_added_marker_truecolor, fx_light.diff_added_marker_truecolor);
    try std.testing.expectEqualStrings(fx_dark.diff_removed_marker_truecolor, fx_light.diff_removed_marker_truecolor);
    try std.testing.expectEqualStrings(fx_dark.diff_added_marker_fallback, fx_light.diff_added_marker_fallback);
    try std.testing.expectEqualStrings(fx_dark.diff_removed_marker_fallback, fx_light.diff_removed_marker_fallback);
}

test "activate switches the current theme seen by core producers" {
    const previous = current();
    defer activate(previous);
    activate(fx_light);
    try std.testing.expectEqualStrings("fx-light", current().name);
    activate(fx_dark);
    try std.testing.expectEqualStrings("fx-dark", current().name);
}

test "parseHexColor accepts the hex forms VS Code themes use" {
    const short = parseHexColor("#fff").?;
    try std.testing.expectEqual(@as(u8, 0xff), short.rgb.r);
    try std.testing.expectEqual(@as(u8, 0xff), short.alpha);

    const full = parseHexColor("#82D2CE").?;
    try std.testing.expectEqual(@as(u8, 0x82), full.rgb.r);
    try std.testing.expectEqual(@as(u8, 0xd2), full.rgb.g);
    try std.testing.expectEqual(@as(u8, 0xce), full.rgb.b);

    const alpha = parseHexColor("#F0F0F026").?;
    try std.testing.expectEqual(@as(u8, 0x26), alpha.alpha);

    try std.testing.expect(parseHexColor("fff") == null);
    try std.testing.expect(parseHexColor("#ff") == null);
    try std.testing.expect(parseHexColor("#fffff") == null);
    try std.testing.expect(parseHexColor("#gggggg") == null);
    try std.testing.expect(parseHexColor("") == null);
}

test "blendOver composites translucent colors onto a background" {
    const bg = Rgb{ .r = 0x18, .g = 0x18, .b = 0x18 };
    const solid = blendOver(.{ .r = 0xf0, .g = 0xf0, .b = 0xf0 }, 0xff, bg);
    try std.testing.expectEqual(@as(u8, 0xf0), solid.r);

    // 0x26/0xff of #F0F0F0 over #181818.
    const faint = blendOver(.{ .r = 0xf0, .g = 0xf0, .b = 0xf0 }, 0x26, bg);
    try std.testing.expect(faint.r > bg.r and faint.r < 0x40);
    try std.testing.expectEqual(faint.r, faint.g);
    try std.testing.expectEqual(faint.g, faint.b);
}

test "rgbToAnsi256 lands on the expected palette indexes" {
    try std.testing.expectEqual(@as(u8, 16), rgbToAnsi256(0, 0, 0));
    try std.testing.expectEqual(@as(u8, 231), rgbToAnsi256(255, 255, 255));
    try std.testing.expectEqual(@as(u8, 196), rgbToAnsi256(255, 0, 0));
    try std.testing.expectEqual(@as(u8, 46), rgbToAnsi256(0, 255, 0));
    try std.testing.expectEqual(@as(u8, 21), rgbToAnsi256(0, 0, 255));
    try std.testing.expectEqual(@as(u8, 244), rgbToAnsi256(0x80, 0x80, 0x80));
}

test "parse resolves a native theme overlay on the matching builtin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const doc =
        \\{
        \\  "name": "test-native",
        \\  "colors": {
        \\    "divider": "#ff0000",
        \\    "approval_button_inactive": { "fg": "#191c22", "bg": "#81a1c1", "bold": true },
        \\    "diff_added_marker": "#30a46c"
        \\  },
        \\  "syntax": { "keyword": "#82d2ce", "comment": { "fg": "#6a9955", "italic": true } }
        \\}
    ;
    const theme = try parse(alloc, doc, .{ .truecolor = true });
    try std.testing.expectEqualStrings("test-native", theme.name);
    try std.testing.expect(!theme.light);
    try std.testing.expectEqualStrings("\x1b[38;2;255;0;0m", theme.divider_style);
    try std.testing.expectEqualStrings("\x1b[1;38;2;25;28;34;48;2;129;161;193m", theme.approval_button_inactive_style);
    try std.testing.expectEqualStrings("\x1b[38;2;48;164;108m", theme.diff_added_marker_truecolor);
    try std.testing.expectEqualStrings(fx_dark.diff_removed_marker_truecolor, theme.diff_removed_marker_truecolor);
    try std.testing.expectEqualStrings("\x1b[38;2;130;210;206m", theme.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[3;38;2;106;153;85m", theme.syntax.comment_style);
    // Untouched slots inherit the builtin variant.
    try std.testing.expectEqualStrings(fx_dark.hint_style, theme.hint_style);
    try std.testing.expectEqualStrings(fx_dark.syntax.string_style, theme.syntax.string_style);
}

test "parse reads foreground as one color for the terminal's default text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const theme = try parse(alloc, "{ \"colors\": { \"foreground\": \"#C8D3F5\" } }", .{ .truecolor = true });
    try std.testing.expectEqual(Rgb{ .r = 0xC8, .g = 0xD3, .b = 0xF5 }, theme.foreground.?);
    try std.testing.expect(fx_dark.foreground == null);
    try std.testing.expect((try parse(alloc, "{ \"colors\": { \"link\": \"#58A6FF\" } }", .{})).foreground == null);
    for (named_themes) |named| {
        try std.testing.expect((try parse(alloc, named.bytes(false), .{})).foreground == null);
        try std.testing.expect((try parse(alloc, named.bytes(true), .{})).foreground == null);
    }

    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"colors\": { \"foreground\": { \"fg\": \"#C8D3F5\", \"bold\": true } } }", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"colors\": { \"foreground\": { \"bg\": \"#000000\" } } }", .{}));
}

test "parse honors a native syntax boolean switch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const disabled = try parse(alloc, "{ \"name\": \"no-syntax\", \"syntax\": false }", .{ .truecolor = true });
    try std.testing.expect(!disabled.syntax.enabled);
    // Style slots keep the builtin defaults; the flag alone gates highlighting.
    try std.testing.expectEqualStrings(fx_dark.syntax.keyword_style, disabled.syntax.keyword_style);

    const enabled = try parse(alloc, "{ \"name\": \"yes-syntax\", \"syntax\": true }", .{ .truecolor = true });
    try std.testing.expect(enabled.syntax.enabled);

    const object = try parse(alloc, "{ \"name\": \"obj-syntax\", \"syntax\": { \"keyword\": \"#ff0000\" } }", .{ .truecolor = true });
    try std.testing.expect(object.syntax.enabled);

    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"syntax\": 3 }", .{ .truecolor = true }));
}

test "parse quantizes native themes for 256-color terminals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const theme = try parse(alloc, "{ \"colors\": { \"divider\": \"#ff0000\", \"diff_added_marker\": \"#30a46c\" } }", .{ .truecolor = false });
    try std.testing.expectEqualStrings("\x1b[38;5;196m", theme.divider_style);
    try std.testing.expectEqualStrings("\x1b[38;2;48;164;108m", theme.diff_added_marker_truecolor);
    const fallback_n = rgbToAnsi256(0x30, 0xa4, 0x6c);
    try std.testing.expectEqualStrings(try alloc.print("\x1b[38;5;{d}m", .{fallback_n}), theme.diff_added_marker_fallback);
}

test "parse resolves a VS Code theme through the adapter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const doc =
        \\{
        \\  "name": "Test Dark",
        \\  "colors": {
        \\    "editor.background": "#181818",
        \\    "editor.foreground": "#F0F0F0",
        \\    "statusBar.foreground": "#F0F0F099",
        \\    "editorLineNumber.foreground": "#F0F0F05C",
        \\    "editorWarning.foreground": "#F1B467",
        \\    "terminal.ansiGreen": "#3FA266",
        \\    "terminal.ansiRed": "#FC6B83",
        \\    "button.background": "#81A1C1",
        \\    "button.foreground": "#191c22"
        \\  },
        \\  "tokenColors": [
        \\    { "scope": "keyword.operator", "settings": { "foreground": "#111111" } },
        \\    { "scope": "keyword", "settings": { "foreground": "#82D2CE" } },
        \\    { "scope": ["string", "markup"], "settings": { "foreground": "#A8CC7C" } },
        \\    { "scope": "comment markup.link", "settings": { "foreground": "#000000" } },
        \\    { "scope": "comment", "settings": { "foreground": "#6A9955", "fontStyle": "italic" } }
        \\  ]
        \\}
    ;
    const theme = try parse(alloc, doc, .{ .truecolor = true });
    try std.testing.expectEqualStrings("Test Dark", theme.name);
    try std.testing.expect(!theme.light); // inferred from editor.background, no type field
    try std.testing.expectEqualStrings("\x1b[38;2;240;240;240m", theme.hint_style);
    // Alpha colors blend over editor.background before resolution.
    const status_expected = blendOver(.{ .r = 0xf0, .g = 0xf0, .b = 0xf0 }, 0x99, .{ .r = 0x18, .g = 0x18, .b = 0x18 });
    try std.testing.expectEqualStrings(try alloc.print("\x1b[38;2;{d};{d};{d}m", .{ status_expected.r, status_expected.g, status_expected.b }), theme.statusline_style);
    try std.testing.expectEqualStrings("\x1b[38;2;241;180;103m", theme.warning_style);
    try std.testing.expectEqualStrings("\x1b[38;2;63;162;102m", theme.green_style);
    try std.testing.expectEqualStrings("\x1b[38;2;252;107;131m", theme.red_style);
    // Exact scope beats prefix; later entries override at equal specificity;
    // compound selectors never fill a base slot.
    try std.testing.expectEqualStrings("\x1b[38;2;130;210;206m", theme.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[38;2;168;204;124m", theme.syntax.string_style);
    try std.testing.expectEqualStrings("\x1b[3;38;2;106;153;85m", theme.syntax.comment_style);
    // Unmapped scopes and slots inherit the builtin variant.
    try std.testing.expectEqualStrings(fx_dark.syntax.number_style, theme.syntax.number_style);
}

test "parse honors an explicit VS Code type field over background luminance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const theme = try parse(alloc, "{ \"type\": \"light\", \"colors\": { \"editor.background\": \"#181818\" } }", .{ .truecolor = true });
    try std.testing.expect(theme.light);
    try std.testing.expectEqualStrings(fx_light.dim_style[0..4], theme.dim_style[0..4]);
}

test "parse rejects malformed themes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "not json", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "[]", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"type\": \"solarized\" }", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"colors\": { \"divider\": \"red\" } }", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"colors\": { \"divider\": { \"bold\": true } } }", .{}));
}

test "every named theme fx ships has a dark and a light variant that parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (named_themes) |named| {
        try std.testing.expect(validThemeName(named.name));
        try std.testing.expect(classifyValue(named.name).? == .custom);
        for ([_]bool{ false, true }) |light| {
            const theme = try parse(alloc, named.bytes(light), .{});
            try std.testing.expectEqual(light, theme.light);
            // Every slot is set, so no part of the theme falls back to fx's grays.
            try std.testing.expect(!std.mem.eql(u8, theme.link_style, builtin(light).link_style));
            try std.testing.expect(!std.mem.eql(u8, theme.syntax.keyword_style, builtin(light).syntax.keyword_style));
        }
    }
}

test "named themes are found by exact name and load without a theme file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("dotmatrix", namedTheme("dotmatrix").?.name);
    try std.testing.expect(namedTheme("DOTMATRIX") == null);
    try std.testing.expect(namedTheme("fx-dark") == null);
    for ([_]bool{ false, true }) |light| {
        const theme = try loadNamed(arena.allocator(), "dotmatrix", light, .{});
        try std.testing.expectEqual(light, theme.light);
        // Named, so a light/dark flip treats it as a theme of its own, not fx's.
        try std.testing.expectEqualStrings("dotmatrix", theme.name);
    }
}

test "a named theme fx ships follows the terminal's mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |light| {
        const theme = (try resolveNamed(arena.allocator(), "beige", light, .{})).?;
        try std.testing.expectEqual(light, theme.light);
    }
}

test "loadNamed validates the theme name before touching disk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectError(error.InvalidName, loadNamed(alloc, "", false, .{}));
    try std.testing.expectError(error.InvalidName, loadNamed(alloc, "../escape", false, .{}));
    try std.testing.expectError(error.InvalidName, loadNamed(alloc, "a/b", false, .{}));
    try std.testing.expectError(error.InvalidName, loadNamed(alloc, "..", false, .{}));
    try std.testing.expectError(error.ThemeNotFound, loadNamed(alloc, "fx-theme-that-does-not-exist-9z9z", false, .{}));
}

test "siblingName maps variant suffixes for terminal-mode swaps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    try std.testing.expectEqualStrings("cursor-light", (try siblingName(alloc, "cursor-dark", true)).?);
    try std.testing.expectEqualStrings("cursor-dark", (try siblingName(alloc, "cursor-light", false)).?);
    try std.testing.expectEqualStrings("GitHub_Dark", (try siblingName(alloc, "GitHub_Light", false)).?);
    // Already on the wanted variant, or no recognizable suffix.
    try std.testing.expect((try siblingName(alloc, "cursor-dark", false)) == null);
    try std.testing.expect((try siblingName(alloc, "monokai", true)) == null);
    try std.testing.expect((try siblingName(alloc, "-dark", true)) == null);
}

test "sgrHasParam parses the parameter list exactly" {
    try std.testing.expect(sgrHasParam("\x1b[38;5;245m", "38"));
    try std.testing.expect(sgrHasParam("\x1b[1;38;2;1;2;3m", "38"));
    try std.testing.expect(sgrHasParam("\x1b[1;38;2;1;2;3m", "1"));
    try std.testing.expect(sgrHasParam("\x1b[3;48;5;240m", "48"));
    try std.testing.expect(sgrHasParam("\x1b[3;48;5;240m", "3"));
    // No prefix or substring confusion, and RGB triples are not attributes.
    try std.testing.expect(!sgrHasParam("\x1b[3;38;2;1;2;3m", "1"));
    try std.testing.expect(!sgrHasParam("\x1b[38;2;1;2;3m", "3"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245m", "3"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245m", "8"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245m", "48"));
    try std.testing.expect(!sgrHasParam("\x1b[39m", "38"));
    try std.testing.expect(sgrHasParam("\x1b[4;58;5;1m", "58"));
    try std.testing.expect(!sgrHasParam("\x1b[58;5;1m", "1"));
    try std.testing.expect(!sgrHasParam("\x1b[58;2;3;22;0m", "22"));
    try std.testing.expect(sgrHasParam("\x1b[m", ""));
    try std.testing.expect(sgrHasParam("\x1b[;1m", ""));
    try std.testing.expect(!sgrHasParam("\x1b[0m", ""));
    try std.testing.expect(!sgrHasParam("\x1b]8;;\x1b\\", ""));
    try std.testing.expect(!sgrHasParam("\x1b[2K", "2"));
    try std.testing.expect(!sgrHasParam("plain", "38"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245", "38"));
}

test "native themes set the markdown, diff word, agent, accent, and new syntax slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const theme = try parse(alloc,
        \\{ "colors": {
        \\    "accent": "#ff8800", "heading": { "fg": "#00ff00", "bold": true }, "quote": "#111111",
        \\    "list_marker": "#222222", "rule": "#333333",
        \\    "diff_added_word": { "bg": "#003300" }, "diff_removed_word": { "bg": "#330000" },
        \\    "agent_1": "#0000ff", "agent_6": "#ff00ff" },
        \\  "syntax": { "type": "#444444", "constant": "#555555", "punctuation": "#666666", "function": "#777777" } }
    , .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[38;2;255;136;0m", theme.accent_style);
    try std.testing.expectEqualStrings("\x1b[1;38;2;0;255;0m", theme.heading_open);
    try std.testing.expectEqualStrings("\x1b[38;2;17;17;17m", theme.quote_open);
    try std.testing.expectEqualStrings("\x1b[38;2;34;34;34m", theme.list_marker_open);
    try std.testing.expectEqualStrings("\x1b[38;2;51;51;51m", theme.rule_open);
    try std.testing.expectEqualStrings("\x1b[48;2;0;51;0m", theme.diff_added_word_style);
    try std.testing.expectEqualStrings("\x1b[48;2;51;0;0m", theme.diff_removed_word_style);
    try std.testing.expectEqualStrings("\x1b[38;2;0;0;255m", theme.agent_1_style);
    try std.testing.expectEqualStrings("", theme.agent_2_style);
    try std.testing.expectEqualStrings("\x1b[38;2;68;68;68m", theme.syntax.type_style);
    try std.testing.expectEqualStrings("\x1b[38;2;85;85;85m", theme.syntax.constant_style);
    try std.testing.expectEqualStrings("\x1b[38;2;102;102;102m", theme.syntax.punctuation_style);
    // Calls in code share the function color under its own escape form, so
    // a light/dark flip can still tell the two slots apart.
    try std.testing.expect(theme.syntax.code_function_style.len > 0);
}

test "older themes keep accent on permission_auto and literals on number" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const theme = try parse(alloc,
        \\{ "colors": { "permission_auto": "#ff0000" }, "syntax": { "number": "#00ff00" } }
    , .{ .truecolor = true });
    // Same color as its source slot, in its own distinct escape form.
    try std.testing.expectEqualStrings(try withoutPadding(alloc, theme.permission_auto_style), try withoutPadding(alloc, theme.accent_style));
    try std.testing.expectEqualStrings(try withoutPadding(alloc, theme.syntax.number_style), try withoutPadding(alloc, theme.syntax.constant_style));
    // A theme that sets no function color leaves calls in code plain.
    try std.testing.expectEqualStrings("", theme.syntax.code_function_style);
}

/// `escape` with the leading zeros `giveSlotsDistinctEscapes` adds removed.
fn withoutPadding(alloc: std.mem.Allocator, escape: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var at_value_start = true;
    for (escape, 0..) |byte, index| {
        const more_digits = index + 1 < escape.len and std.ascii.isDigit(escape[index + 1]);
        if (byte == '0' and at_value_start and more_digits) continue;
        at_value_start = byte == ';' or byte == '[';
        try out.append(alloc, byte);
    }
    return out.toOwnedSlice(alloc);
}

test "builtins leave the new slots at their historical look" {
    for ([_]Theme{ fx_dark, fx_light }) |theme| {
        try std.testing.expectEqualStrings(theme.permission_auto_style, theme.accent_style);
        try std.testing.expectEqualStrings(theme.syntax.number_style, theme.syntax.constant_style);
        try std.testing.expectEqualStrings("", theme.heading_open);
        try std.testing.expectEqualStrings("", theme.diff_added_word_style);
        try std.testing.expectEqualStrings("", theme.syntax.code_function_style);
        try std.testing.expectEqualStrings("", agentStyle(theme, "scout"));
    }
}

test "closingFor resets exactly what the open set" {
    try std.testing.expectEqualStrings("\x1b[39m", closingFor(fx_dark.hint_style));
    try std.testing.expectEqualStrings("\x1b[39m", closingFor(fx_dark.inline_code_open));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[22m", closingFor(fx_dark.tag_style));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[23m", closingFor("\x1b[3;38;2;1;2;3m"));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[22m\x1b[23m", closingFor("\x1b[1;3;38;2;1;2;3m"));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[49m\x1b[22m", closingFor("\x1b[48;5;255m\x1b[38;5;235m\x1b[1m"));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[49m", closingFor(fx_dark.approval_button_inactive_style));
}

test "classifyValue maps configured theme values" {
    try std.testing.expect(classifyValue("") == null);
    try std.testing.expect(classifyValue("light").? == .pin_light);
    try std.testing.expect(classifyValue("Dark").? == .pin_dark);
    try std.testing.expectEqualStrings("cursor-dark", classifyValue("cursor-dark").?.custom);
}

test "theme source copies the configured name and pin for live re-resolution" {
    defer setSource(null, false);
    try std.testing.expect(sourceName() == null);
    try std.testing.expect(!variantPinned());

    // The donor buffer may be freed right after setSource; the source state
    // must not dangle (startup state is deinited before the event loop).
    const donated = try std.testing.allocator.dupe(u8, "cursor-dark");
    setSource(donated, false);
    std.testing.allocator.free(donated);
    try std.testing.expectEqualStrings("cursor-dark", sourceName().?);
    try std.testing.expect(!variantPinned());

    setSource(null, true);
    try std.testing.expect(sourceName() == null);
    try std.testing.expect(variantPinned());

    const too_long = text_utils.repeat("x", 65);
    setSource(too_long, false);
    try std.testing.expect(sourceName() == null);
}

test "parse maps the link color and split syntax scopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const vscode_doc =
        \\{
        \\  "type": "dark",
        \\  "colors": { "textLink.foreground": "#58A6FF" },
        \\  "tokenColors": [
        \\    { "scope": "keyword", "settings": { "foreground": "#82D2CE" } },
        \\    { "scope": "entity.name.function", "settings": { "foreground": "#D2A8FF" } },
        \\    { "scope": "variable.other", "settings": { "foreground": "#FFA657" } },
        \\    { "scope": "keyword.operator", "settings": { "foreground": "#FF7B72" } }
        \\  ]
        \\}
    ;
    const vscode = try parse(alloc, vscode_doc, .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[38;2;88;166;255m", vscode.link_style);
    try std.testing.expectEqualStrings("\x1b[38;2;210;168;255m", vscode.syntax.function_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;166;87m", vscode.syntax.variable_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;123;114m", vscode.syntax.operator_style);
    // Keyword keeps its own scope, not keyword.operator's.
    try std.testing.expectEqualStrings("\x1b[38;2;130;210;206m", vscode.syntax.keyword_style);

    const native = try parse(alloc, "{ \"colors\": { \"link\": \"#58A6FF\" }, \"syntax\": { \"function\": \"#D2A8FF\", \"variable\": \"#FFA657\", \"operator\": \"#FF7B72\" } }", .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[38;2;88;166;255m", native.link_style);
    try std.testing.expectEqualStrings("\x1b[38;2;210;168;255m", native.syntax.function_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;166;87m", native.syntax.variable_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;123;114m", native.syntax.operator_style);

    // A VS Code theme without textLink keeps the builtin link color.
    const no_link = try parse(alloc, "{ \"type\": \"dark\", \"colors\": {} }", .{ .truecolor = true });
    try std.testing.expectEqualStrings(fx_dark.link_style, no_link.link_style);
}

test "repeated escapes get zero padded forms of the same color" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { escape: []const u8, repeat: usize, want: ?[]const u8 }{
        .{ .escape = "\x1b[38;2;20;20;20m", .repeat = 1, .want = "\x1b[38;2;20;20;020m" },
        .{ .escape = "\x1b[38;2;20;20;20m", .repeat = 2, .want = "\x1b[38;2;20;020;20m" },
        .{ .escape = "\x1b[38;2;20;20;20m", .repeat = 3, .want = "\x1b[38;2;020;20;20m" },
        .{ .escape = "\x1b[38;2;20;20;20m", .repeat = 4, .want = "\x1b[38;2;20;20;0020m" },
        .{ .escape = "\x1b[1;38;5;23m", .repeat = 2, .want = "\x1b[1;38;5;0023m" },
        // The last color is the background.
        .{ .escape = "\x1b[38;5;1;48;5;4m", .repeat = 1, .want = "\x1b[38;5;1;48;5;04m" },
        // Already at the restore limit: one more byte would lose its restore.
        .{ .escape = "\x1b[38;2;1;2;3;48;2;4;5;6m", .repeat = 1, .want = null },
        // Ends with an attribute, or holds several escapes: left alone.
        .{ .escape = "\x1b[38;5;235;1m", .repeat = 1, .want = null },
        .{ .escape = "\x1b[48;5;255m\x1b[38;5;235m\x1b[1m", .repeat = 1, .want = null },
        // Past two added zeros: the slot keeps the shared escape.
        .{ .escape = "\x1b[1;38;5;23m", .repeat = 3, .want = null },
        .{ .escape = "\x1b[38;2;20;20;20m", .repeat = 10, .want = null },
        // A 23-byte open has room for one zero before the restore limit.
        .{ .escape = "\x1b[1;3;38;2;255;255;255m", .repeat = 1, .want = "\x1b[1;3;38;2;255;255;0255m" },
        .{ .escape = "\x1b[1;3;38;2;255;255;255m", .repeat = 4, .want = null },
    };
    for (cases) |case| {
        const got = try zeroPaddedEscape(alloc, case.escape, case.repeat);
        defer if (got) |value| alloc.free(value);
        if (case.want) |want| {
            try std.testing.expectEqualStrings(want, got.?);
            // Parsed by parameter, the padded form opens what the original does.
            try std.testing.expectEqualStrings(closingFor(case.escape), closingFor(got.?));
            try std.testing.expectEqual(sgrHasParam(case.escape, "1"), sgrHasParam(got.?, "1"));
        } else {
            try std.testing.expect(got == null);
        }
    }
}

test "a truecolor escape has nine distinct padded forms within two extra bytes" {
    const alloc = std.testing.allocator;
    var seen: [10][]u8 = undefined;
    var count: usize = 0;
    defer for (seen[0..count]) |value| alloc.free(value);
    for (1..10) |repeat| {
        const padded = (try zeroPaddedEscape(alloc, "\x1b[38;2;240;240;240m", repeat)).?;
        seen[count] = padded;
        count += 1;
        try std.testing.expect(padded.len <= "\x1b[38;2;240;240;240m".len + 2);
        for (seen[0 .. count - 1]) |earlier| try std.testing.expect(!std.mem.eql(u8, earlier, padded));
    }
    try std.testing.expect(try zeroPaddedEscape(alloc, "\x1b[38;2;240;240;240m", 10) == null);
}

test "every foreground slot of a loaded theme stays restorable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // One color for every slot an editor theme maps, and one for every slot a
    // native file names, in a terminal without truecolor.
    const docs = [_][]const u8{
        "{ \"type\": \"dark\", \"colors\": { \"editor.foreground\": \"#D0D0D0\" } }",
        "{ \"name\": \"probe-mono\", \"colors\": { \"hint\": \"#D0D0D0\", \"statusline\": \"#D0D0D0\", \"system_notice_text\": \"#D0D0D0\", " ++
            "\"dim\": \"#D0D0D0\", \"warning\": \"#D0D0D0\", \"green\": \"#D0D0D0\", \"red\": \"#D0D0D0\", \"permission_auto\": \"#D0D0D0\", " ++
            "\"user_card_marker\": \"#D0D0D0\", \"user_card_accent\": \"#D0D0D0\", \"inline_code\": \"#D0D0D0\", \"task_completed\": \"#D0D0D0\", " ++
            "\"tool_stdout\": \"#D0D0D0\", \"tool_stderr\": \"#D0D0D0\", \"link\": \"#D0D0D0\" } }",
    };
    for (docs) |doc| {
        for ([_]bool{ false, true }) |truecolor| {
            const theme = try parse(alloc, doc, .{ .truecolor = truecolor });
            for (0..style_slot_count) |index| {
                const slot = styleSlot(theme, index);
                if (sgrHasParam(slot, "48")) continue;
                try std.testing.expect(slot.len <= max_restorable_open_bytes);
            }
        }
    }
}

test "a loaded theme gives every slot it sets its own escape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // As in many editor themes: red text and removed diff lines share one color, as
    // do body text and shell variables.
    const theme = try parse(alloc,
        \\{ "type": "light", "name": "probe-light",
        \\  "colors": { "hint": "#141414", "system_notice_text": "#141414", "red": "#BE1744", "diff_removed": "#BE1744" },
        \\  "syntax": { "variable": "#141414", "operator": "#141414" } }
    , .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[38;2;20;20;20m", theme.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;2;190;23;68m", theme.red_style);
    try std.testing.expectEqualStrings("\x1b[38;2;190;23;068m", theme.diff_removed_style);
    for (0..style_slot_count) |index| {
        const slot = styleSlot(theme, index);
        if (std.mem.eql(u8, slot, styleSlot(fx_light, index))) continue;
        for (0..index) |earlier| try std.testing.expect(!std.mem.eql(u8, styleSlot(theme, earlier), slot));
    }
    // Slots the file leaves alone keep the builtin bytes.
    try std.testing.expectEqualStrings(fx_light.warning_style, theme.warning_style);
    try std.testing.expectEqualStrings(fx_light.green_style, theme.green_style);
}

test "a set slot that quantizes onto inherited slots takes one padded form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // #D0D0D0 rounds to palette 252, which fx_dark gives warning, green, red,
    // and others after hint in slot order.
    const theme = try parse(alloc, "{ \"name\": \"probe-256\", \"colors\": { \"hint\": \"#D0D0D0\", \"dim\": \"#D0D0D0\" } }", .{ .truecolor = false });
    try std.testing.expectEqualStrings("\x1b[38;5;0252m", theme.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;5;00252m", theme.dim_style);
    try std.testing.expectEqualStrings(fx_dark.warning_style, theme.warning_style);
    try std.testing.expectEqualStrings("\x1b[38;5;252m", theme.warning_style);
}

test "builtin themes pin the new slot bytes" {
    try std.testing.expectEqualStrings("\x1b[38;5;75m", fx_dark.link_style);
    try std.testing.expectEqualStrings("\x1b[38;5;25m", fx_light.link_style);
    // The split slots default to the keyword color so default rendering is
    // byte-identical to before the split.
    for ([_][]const u8{ fx_dark.syntax.function_style, fx_dark.syntax.variable_style, fx_dark.syntax.operator_style }) |style| {
        try std.testing.expectEqualStrings(fx_dark.syntax.keyword_style, style);
    }
    for ([_][]const u8{ fx_light.syntax.function_style, fx_light.syntax.variable_style, fx_light.syntax.operator_style }) |style| {
        try std.testing.expectEqualStrings(fx_light.syntax.keyword_style, style);
    }
}

test "VS Code themes follow the same accent, constant, and call rules as native ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const theme = try parse(alloc,
        \\{ "type": "dark", "colors": { "editor.foreground": "#abcdef" },
        \\  "tokenColors": [
        \\    { "scope": "constant.numeric", "settings": { "foreground": "#112233" } },
        \\    { "scope": "entity.name.function", "settings": { "foreground": "#445566" } } ] }
    , .{ .truecolor = true });
    try std.testing.expectEqualStrings(try withoutPadding(alloc, theme.permission_auto_style), try withoutPadding(alloc, theme.accent_style));
    try std.testing.expectEqualStrings(try withoutPadding(alloc, theme.syntax.number_style), try withoutPadding(alloc, theme.syntax.constant_style));
    try std.testing.expectEqualStrings(try withoutPadding(alloc, theme.syntax.function_style), try withoutPadding(alloc, theme.syntax.code_function_style));
}

test "themes resolve user over mods, drop mod clashes, keep sibling in same source, and hold pin across mod updates" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "user-themes");
    try tmp.dir.createDirPath(io, "mods");

    const writeDoc = struct {
        fn run(dir: std.Io.Dir, rel: []const u8, content: []const u8) !void {
            if (std.Io.Dir.path.dirname(rel)) |parent| try dir.createDirPath(io_mod.getIo(), parent);
            try dir.writeFile(io_mod.getIo(), .{ .sub_path = rel, .data = content });
        }
    }.run;

    // User theme `shared` (dark only) wins over mod alpha's `shared`, and its
    // light sibling does NOT fall back to mod alpha's `shared-light`.
    try writeDoc(tmp.dir, "user-themes/shared-dark.json", "{\"type\":\"dark\",\"colors\":{\"hint\":\"#101010\"}}");
    try writeDoc(tmp.dir, "src-alpha/mod.json", "{\"name\":\"alpha\",\"version\":\"1.0.0\"}");
    try writeDoc(tmp.dir, "src-alpha/themes/shared-dark.json", "{\"type\":\"dark\",\"colors\":{\"hint\":\"#202020\"}}");
    try writeDoc(tmp.dir, "src-alpha/themes/shared-light.json", "{\"type\":\"light\",\"colors\":{\"hint\":\"#303030\"}}");
    try writeDoc(tmp.dir, "src-alpha/themes/pair-dark.json", "{\"type\":\"dark\",\"colors\":{\"hint\":\"#112233\"}}");
    try writeDoc(tmp.dir, "src-alpha/themes/pair-light.json", "{\"type\":\"light\",\"colors\":{\"hint\":\"#445566\"}}");
    try writeDoc(tmp.dir, "src-alpha/themes/clash.json", "{\"type\":\"dark\",\"colors\":{\"hint\":\"#AAAAAA\"}}");

    try writeDoc(tmp.dir, "src-beta/mod.json", "{\"name\":\"beta\",\"version\":\"1.0.0\"}");
    try writeDoc(tmp.dir, "src-beta/themes/clash.json", "{\"type\":\"dark\",\"colors\":{\"hint\":\"#BBBBBB\"}}");
    // Beta has `solo-dark` without `solo-light`, while alpha has `solo-light` — must not mix.
    try writeDoc(tmp.dir, "src-alpha/themes/solo-light.json", "{\"type\":\"light\",\"colors\":{\"hint\":\"#778899\"}}");
    try writeDoc(tmp.dir, "src-beta/themes/solo-dark.json", "{\"type\":\"dark\",\"colors\":{\"hint\":\"#667788\"}}");

    const root_abs = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const user_themes_dir = try std.Io.Dir.path.join(arena, &.{ root_abs, "user-themes" });
    const mods_dir = try std.Io.Dir.path.join(arena, &.{ root_abs, "mods" });
    try std.testing.expect((try mods_mod.add(arena, mods_dir, "alpha", try io_mod.dirRealpathAlloc(arena, tmp.dir, "src-alpha"))) == .ok);
    try std.testing.expect((try mods_mod.add(arena, mods_dir, "beta", try io_mod.dirRealpathAlloc(arena, tmp.dir, "src-beta"))) == .ok);

    // 1. User theme beats mod, and sibling stays in user source only.
    {
        var src: PinnedSource = .{};
        defer src.deinit(arena);
        const dark = (try src.resolveNamedIn(arena, user_themes_dir, mods_dir, "shared-dark", false, .{ .truecolor = true })).?;
        try std.testing.expectEqualStrings("\x1b[38;2;16;16;16m", dark.hint_style);
        try std.testing.expect((try src.resolveNamedIn(arena, user_themes_dir, mods_dir, "shared-dark", true, .{ .truecolor = true })) == null);
    }

    // 2. Clash between alpha and beta loads neither and reports in `findModClashesIn`.
    {
        var src: PinnedSource = .{};
        defer src.deinit(alloc);
        try std.testing.expect((try src.resolveNamedIn(alloc, user_themes_dir, mods_dir, "clash", false, .{ .truecolor = true })) == null);
        const clashes = try findModClashesIn(alloc, user_themes_dir, mods_dir);
        defer {
            for (clashes) |*c| c.deinit(alloc);
            alloc.free(clashes);
        }
        try std.testing.expectEqual(@as(usize, 1), clashes.len);
        try std.testing.expectEqualStrings("clash", clashes[0].name);
        try std.testing.expectEqualStrings("alpha", clashes[0].mods[0]);
        try std.testing.expectEqualStrings("beta", clashes[0].mods[1]);
    }

    // 3. Sibling from a different mod is never mixed.
    {
        var src: PinnedSource = .{};
        defer src.deinit(arena);
        try std.testing.expect((try src.resolveNamedIn(arena, user_themes_dir, mods_dir, "solo-dark", true, .{ .truecolor = true })) == null);
    }

    // 4. Mod theme holds its pin for the whole session across an update, so a
    // live light/dark flip reads the startup version even after `update`.
    var old_link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var mods_d = try std.Io.Dir.openDirAbsolute(io, mods_dir, .{});
    defer mods_d.close(io);
    const old_rel_len = try mods_d.readLink(io, "alpha", &old_link_buf);
    const old_rel = try arena.dupe(u8, old_link_buf[0..old_rel_len]);

    var pinned_src: PinnedSource = .{};
    const v1_dark = (try pinned_src.resolveNamedIn(arena, user_themes_dir, mods_dir, "pair-dark", false, .{ .truecolor = true })).?;
    try std.testing.expectEqualStrings("\x1b[38;2;17;34;51m", v1_dark.hint_style);

    try writeDoc(tmp.dir, "src-alpha/mod.json", "{\"name\":\"alpha\",\"version\":\"2.0.0\"}");
    try writeDoc(tmp.dir, "src-alpha/themes/pair-dark.json", "{\"type\":\"dark\",\"colors\":{\"hint\":\"#AABBCC\"}}");
    try writeDoc(tmp.dir, "src-alpha/themes/pair-light.json", "{\"type\":\"light\",\"colors\":{\"hint\":\"#DDEEFF\"}}");
    try std.testing.expect((try mods_mod.update(arena, mods_dir, "alpha", try io_mod.dirRealpathAlloc(arena, tmp.dir, "src-alpha"))) == .ok);

    // v1's `.store` folder must still exist while `pinned_src` holds the pin.
    var old_dir = try mods_d.openDir(io, old_rel, .{});
    old_dir.close(io);

    // Flipping to light still reads v1's pair-light (`#445566`), not v2's (`#DDEEFF`).
    const v1_light = (try pinned_src.resolveNamedIn(arena, user_themes_dir, mods_dir, "pair-dark", true, .{ .truecolor = true })).?;
    try std.testing.expectEqualStrings("\x1b[38;2;68;85;102m", v1_light.hint_style);

    // Releasing the pin lets `collect` remove the old v1 store folder.
    pinned_src.deinit(arena);
    try std.testing.expect((try mods_mod.collect(mods_dir, "alpha")) == .ok);
    try std.testing.expectError(error.FileNotFound, mods_d.openDir(io, old_rel, .{}));
}

test "a pinned source finds each name's own source as /theme switches between them, and themeLoads looks in mods" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const home = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    try tmp.dir.createDirPath(io, ".fx/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/userdark.json", .data = "{\"type\":\"dark\",\"colors\":{\"hint\":\"#101010\"}}" });
    try tmp.dir.createDirPath(io, "src-ocean/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "src-ocean/mod.json", .data = "{\"name\":\"oceanpack\",\"version\":\"1.0.0\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src-ocean/themes/modocean.json", .data = "{\"type\":\"dark\",\"colors\":{\"hint\":\"#202020\"}}" });
    const mods_dir = try profile_paths.modsDir(arena, home);
    try std.testing.expect((try mods_mod.add(arena, mods_dir, "oceanpack", try io_mod.dirRealpathAlloc(arena, tmp.dir, "src-ocean"))) == .ok);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    for ([_][]const u8{ "geist", "userdark", "modocean" }) |name| try std.testing.expect(themeLoads(alloc, name));
    for ([_][]const u8{ "missing", "../userdark", "" }) |name| try std.testing.expect(!themeLoads(alloc, name));

    var source: PinnedSource = .{};
    defer source.deinit(arena);
    const geist_hint = (try resolveShipped(arena, "geist", false, .{})).?.hint_style;
    const steps = [_]struct { name: []const u8, hint: []const u8 }{
        .{ .name = "geist", .hint = geist_hint },
        .{ .name = "userdark", .hint = "\x1b[38;2;16;16;16m" },
        .{ .name = "geist", .hint = geist_hint },
        .{ .name = "modocean", .hint = "\x1b[38;2;32;32;32m" },
        .{ .name = "userdark", .hint = "\x1b[38;2;16;16;16m" },
    };
    for (steps) |step| {
        const theme = (try source.resolveNamed(arena, step.name, false, .{})) orelse return error.TestExpectedTheme;
        try std.testing.expectEqualStrings(step.hint, theme.hint_style);
    }
}
