//! Built-in color themes and theme.json parsing.
//!
//! `fx_dark` and `fx_light` retain their historical palette colors, each
//! slot drawn with a zero-padded escape of its own (`withDistinctSlotEscapes`).
//! The ui keeps diff marker accents off until a theme is explicitly selected.
//! Both core presentation and ui rendering resolve their themed values from
//! here.
//! A theme file uses either the native fx slot schema or the VS Code theme
//! schema (`colors` + `tokenColors`), so editor themes like GitHub Dark apply
//! directly. Hex colors resolve to truecolor escapes when the terminal
//! supports them, otherwise they quantize to the xterm-256 palette.
//! `src/core/themes/` finds themes by name and loads them.

const std = @import("std");
const cold_blob = @import("cold_blob.zig");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");
const text_utils = @import("text_utils.zig");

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
    /// The terminal's background while the theme is active, set at the top
    /// of a theme file. Null leaves the terminal's own.
    background: ?Rgb = null,
    /// Only the terminal's own colors: its default text color and its 16
    /// palette colors, with bold and reverse, and no fills.
    palette_only: bool = false,
    syntax: SyntaxPalette,
};

pub const fx_dark: Theme = withDistinctSlotEscapes(.{
    .name = "fx-dark",
    .light = false,

    .divider_style = "\x1b[38;5;240m",
    .hint_style = "\x1b[38;5;255m",
    .statusline_style = "\x1b[38;5;245m",
    .tag_style = "\x1b[1;38;5;255m",
    .subtitle_style = "\x1b[1;38;5;255m",
    .system_notice_label_style = "\x1b[1;38;5;255m",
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
});

pub const fx_light: Theme = withDistinctSlotEscapes(.{
    .name = "fx-light",
    .light = true,

    .divider_style = "\x1b[38;5;250m",
    .hint_style = "\x1b[38;5;235m",
    .statusline_style = "\x1b[38;5;241m",
    .tag_style = "\x1b[1;38;5;235m",
    .subtitle_style = "\x1b[1;38;5;235m",
    .system_notice_label_style = "\x1b[1;38;5;235m",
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
});

pub fn builtin(light: bool) Theme {
    return if (light) fx_light else fx_dark;
}

/// The `off` theme: the terminal's own colors, so its color scheme shows
/// through. `light` records the terminal's mode; the colors are the same.
pub fn off(light: bool) Theme {
    var theme = off_palette;
    theme.light = light;
    return theme;
}

/// The SGR parameters each `off` slot draws with: the terminal's default
/// text color (39), its 16 palette colors, bold (1), and reverse (7).
fn offParams(comptime slot: []const u8) []const u8 {
    const table = .{
        .{ "39", .{ "hint_style", "system_notice_text_style", "user_card_marker_style", "operator_style", "punctuation_style", "variable_style" } },
        .{ "1;39", .{ "tag_style", "subtitle_style", "system_notice_label_style", "selected_completion_style", "heading_open" } },
        .{ "90", .{ "divider_style", "statusline_style", "dim_style", "quote_open", "list_marker_open", "rule_open", "tool_stdout_style", "comment_style" } },
        .{ "33", .{ "warning_style", "number_style", "constant_style", "agent_3_style" } },
        .{ "32", .{ "green_style", "diff_added_style", "diff_added_marker_truecolor", "diff_added_marker_fallback", "string_style", "task_completed_open", "agent_2_style" } },
        .{ "31", .{ "red_style", "diff_removed_style", "diff_removed_marker_truecolor", "diff_removed_marker_fallback", "tool_stderr_style", "agent_1_style" } },
        .{ "1;32", .{"diff_added_word_style"} },
        .{ "1;31", .{"diff_removed_word_style"} },
        .{ "36", .{ "permission_auto_style", "accent_style", "user_card_accent_style", "inline_code_open", "type_style", "agent_6_style" } },
        .{ "34", .{ "link_style", "function_style", "code_function_style", "agent_4_style" } },
        .{ "35", .{ "keyword_style", "agent_5_style" } },
        .{ "7", .{"approval_button_inactive_style"} },
    };
    inline for (table) |row| {
        inline for (row[1]) |name| {
            if (comptime std.mem.eql(u8, name, slot)) return row[0];
        }
    }
    @compileError("no off color for theme slot " ++ slot);
}

/// Each slot's escape from `offParams`, with leading zeros on its last
/// parameter for each earlier slot that has the same one, and one more for a
/// slot that would otherwise be a close (`isPlainClose`). Terminals read
/// `\x1b[090m` as `\x1b[90m`, and the retint can tell every slot apart, also
/// from the closes after spans.
const off_palette: Theme = blk: {
    @setEvalBranchQuota(200_000);
    var theme: Theme = fx_dark;
    theme.name = "off";
    theme.foreground = null;
    theme.palette_only = true;
    var seen: [style_slot_count][]const u8 = undefined;
    var index: usize = 0;
    const slot_names = offSlotNames();
    for (slot_names) |slot| {
        const params = offParams(slot);
        var repeats: usize = 0;
        for (seen[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier, params)) repeats += 1;
        }
        seen[index] = params;
        const zeros = repeats + @intFromBool(isPlainClose("\x1b[" ++ params ++ "m"));
        const last_start = if (std.mem.findScalarLast(u8, params, ';')) |at| at + 1 else 0;
        const escape = "\x1b[" ++ params[0..last_start] ++ zeroRun(zeros) ++ params[last_start..] ++ "m";
        setSlotByName(&theme, slot, escape);
        index += 1;
    }
    break :blk theme;
};

fn zeroRun(comptime count: usize) []const u8 {
    var text: []const u8 = "";
    for (0..count) |_| text = text ++ "0";
    return text;
}

/// Every escape slot's field name, in `style_slot_count` order.
fn offSlotNames() [style_slot_count][]const u8 {
    var names: [style_slot_count][]const u8 = undefined;
    var index: usize = 0;
    const theme_info = @typeInfo(Theme).@"struct";
    for (theme_info.field_names, theme_info.field_types) |field_name, field_type| {
        if (field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) {
            names[index] = field_name;
            index += 1;
        }
    }
    const syntax_info = @typeInfo(SyntaxPalette).@"struct";
    for (syntax_info.field_names, syntax_info.field_types) |field_name, field_type| {
        if (field_type == []const u8) {
            names[index] = field_name;
            index += 1;
        }
    }
    return names;
}

fn setSlotByName(theme: *Theme, comptime slot: []const u8, escape: []const u8) void {
    if (@hasField(Theme, slot)) {
        @field(theme, slot) = escape;
    } else {
        @field(theme.syntax, slot) = escape;
    }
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

/// Whether `escape` is the whole escape of one of `theme`'s slots. An
/// empty one is none, though a slot that a theme leaves out is empty.
pub fn hasSlotEscape(theme: Theme, escape: []const u8) bool {
    if (escape.len == 0) return false;
    var copy = theme;
    for (0..style_slot_count) |index| {
        if (std.mem.eql(u8, styleSlotPtr(&copy, index).*, escape)) return true;
    }
    return false;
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

/// The leading zeros `max_slot_escape_bytes` leaves room for on the longest
/// escape `slotEscape` writes. Shorter escapes take more, up to the same
/// limit (`zeroPaddedEscape`).
const longest_escape_padding_zeros: usize = 2;

/// The longest escape a loaded theme gives a slot: bold, italic, and a
/// truecolor foreground and background (`slotEscape`), with room for
/// `longest_escape_padding_zeros` zeros. `zeroPaddedEscape` pads no escape
/// past it.
pub const max_slot_escape_bytes: usize = "\x1b[1;3;38;2;255;255;255;48;2;255;255;255m".len + longest_escape_padding_zeros;

/// Gives every escape slot a loaded theme sets its own bytes. Theme files
/// often use one color for several slots, and the transcript keeps text as
/// drawn bytes, so a light/dark flip could not tell which slot drew a color
/// that two slots share, and both would get the first one's new color. A
/// repeated escape gets leading zeros on its last color's values (`;23;68m`
/// becomes `;23;068m`), which terminals read as the same numbers, so it draws
/// the same color. Slots the file leaves to the builtin variant keep its
/// bytes, which are padded forms of their own (`withDistinctSlotEscapes`), so
/// a set slot takes the first form that no other slot holds. An escape whose
/// last parameter is not a color value stays as it is. A repeat past the
/// padding limits keeps the shared escape, so its slot takes the first
/// sharing slot's new color, as before.
fn giveSlotsDistinctEscapes(alloc: std.mem.Allocator, theme: *Theme) ParseError!void {
    const base = builtin(theme.light);
    var inherited: [style_slot_count]bool = undefined;
    for (&inherited, 0..) |*from_base, index| {
        from_base.* = std.mem.eql(u8, styleSlotPtr(theme, index).*, styleSlot(base, index));
    }
    for (inherited, 0..) |from_base, index| {
        const original = styleSlotPtr(theme, index).*;
        if (original.len == 0 or from_base) continue;
        if (!escapeTaken(theme.*, inherited, index, original)) continue;
        var repeat: usize = 1;
        while (try zeroPaddedEscape(alloc, original, repeat)) |padded| : (repeat += 1) {
            if (!escapeTaken(theme.*, inherited, index, padded)) {
                styleSlotPtr(theme, index).* = padded;
                break;
            }
            alloc.free(padded);
        } else {
            var starts: [3]usize = undefined;
            if (lastColorValueStarts(original, &starts) != null) {
                debug_trace.logf("theme", "theme_slot_escape_shared slot={d} repeat={d} reason=padding_limit", .{ index, repeat });
            }
        }
    }
}

/// Whether a slot other than `index` holds `escape`: an inherited slot
/// anywhere, or a set slot before `index`, which has its final bytes.
fn escapeTaken(theme: Theme, inherited: [style_slot_count]bool, index: usize, escape: []const u8) bool {
    for (inherited, 0..) |from_base, other| {
        if (other == index or (!from_base and other > index)) continue;
        if (std.mem.eql(u8, styleSlot(theme, other), escape)) return true;
    }
    return false;
}

/// `theme` with its own bytes in every escape slot, by the rule
/// `giveSlotsDistinctEscapes` gives a loaded theme: a slot that repeats an
/// earlier slot's escape takes that escape's next zero-padded form. So a
/// live flip from a builtin maps each slot to its own new style
/// (`theme_retint.tokens`), as a flip from a loaded theme does. The syntax
/// slots come first (`paddingOrder`), so the tokens of a code block, the
/// most of any reply, take the fewest zeros.
fn withDistinctSlotEscapes(comptime shared: Theme) Theme {
    @setEvalBranchQuota(200_000);
    var theme = shared;
    const names = paddingOrder();
    inline for (names, 0..) |name, index| {
        const escape = slotByName(shared, name);
        var repeats: usize = 0;
        inline for (names[0..index]) |earlier| {
            if (std.mem.eql(u8, slotByName(shared, earlier), escape)) repeats += 1;
        }
        if (escape.len > 0 and repeats > 0) {
            if (comptimeZeroPaddedEscape(escape, repeats)) |padded| setSlotByName(&theme, name, padded);
        }
    }
    return theme;
}

/// Every escape slot's field name, the syntax palette's first.
fn paddingOrder() [style_slot_count][]const u8 {
    var order: [style_slot_count][]const u8 = undefined;
    var count: usize = 0;
    inline for (.{ false, true }) |theme_field| {
        inline for (offSlotNames()) |name| {
            if (@hasField(Theme, name) == theme_field) {
                order[count] = name;
                count += 1;
            }
        }
    }
    return order;
}

fn slotByName(theme: Theme, comptime slot: []const u8) []const u8 {
    return if (@hasField(Theme, slot)) @field(theme, slot) else @field(theme.syntax, slot);
}

/// `escape` with leading zeros on the values of its last color, as the
/// `repeat`th distinct form. Null when the escape is not one SGR sequence
/// that ends with a color, when the form would grow it past
/// `max_slot_escape_bytes`, or when it would grow a restorable open past
/// `max_restorable_open_bytes`. So a palette color, whose one value takes
/// every zero, has one form for each zero that fits, and a truecolor color,
/// whose three values share them, has many more. Forms are ordered by how
/// many zeros they add. Caller owns the returned slice.
fn zeroPaddedEscape(alloc: std.mem.Allocator, escape: []const u8, repeat: usize) ParseError!?[]u8 {
    const padding = Padding.of(escape, repeat) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var copied: usize = 0;
    for (padding.starts[0..padding.values], padding.zeros[0..padding.values]) |start, count| {
        try out.appendSlice(alloc, escape[copied..start]);
        try out.appendNTimes(alloc, '0', count);
        copied = start;
    }
    try out.appendSlice(alloc, escape[copied..]);
    return try out.toOwnedSlice(alloc);
}

/// `zeroPaddedEscape` for a builtin theme, which is a constant.
fn comptimeZeroPaddedEscape(comptime escape: []const u8, comptime repeat: usize) ?[]const u8 {
    const padding = Padding.of(escape, repeat) orelse return null;
    var out: []const u8 = "";
    var copied: usize = 0;
    for (padding.starts[0..padding.values], padding.zeros[0..padding.values]) |start, count| {
        out = out ++ escape[copied..start] ++ zeroRun(count);
        copied = start;
    }
    return out ++ escape[copied..];
}

/// Where the `repeat`th distinct form of `escape` puts leading zeros: the
/// start of each value of its last color, and how many zeros each takes.
const Padding = struct {
    starts: [3]usize,
    zeros: [3]usize,
    values: usize,

    fn of(escape: []const u8, repeat: usize) ?Padding {
        var padding: Padding = .{ .starts = undefined, .zeros = .{ 0, 0, 0 }, .values = 0 };
        padding.values = lastColorValueStarts(escape, &padding.starts) orelse return null;
        distinctZeroCounts(repeat, padding.zeros[0..padding.values]);
        var added: usize = 0;
        for (padding.zeros[0..padding.values]) |count| added += count;
        if (escape.len + added > max_slot_escape_bytes) return null;
        if (escape.len <= max_restorable_open_bytes and escape.len + added > max_restorable_open_bytes) return null;
        return padding;
    }
};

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

const agent_style_count = 6;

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

/// Versioned semantic trace contract (`v=1`) for synchronized theme/style state.
/// Acquires the bound leaf mutex (`lockUncancelable` / `defer unlock`), captures
/// a generation token while held, and emits strictly after unlock.
pub const SyncTrace = struct {
    mutex: *const std.Io.Mutex,
    gen: u32 = 1,
    last_read: std.atomic.Value(u32) = .init(0),

    pub const Token = struct { g: u32 };

    const Guard = struct {
        owner: ?*std.Io.Mutex,
        zio: std.Io,

        pub fn unlock(self: *Guard) void {
            const m = self.owner orelse unreachable;
            self.owner = null;
            m.unlock(self.zio);
        }
    };

    pub fn lock(self: *const SyncTrace, mutex: *std.Io.Mutex) Guard {
        std.debug.assert(mutex == self.mutex);
        const zio = io_mod.getIo();
        mutex.lockUncancelable(zio);
        return .{ .owner = mutex, .zio = zio };
    }

    pub fn nextWrite(self: *SyncTrace, guard: *const Guard) Token {
        std.debug.assert(guard.owner == self.mutex);
        self.gen +%= 1;
        return .{ .g = self.gen };
    }

    pub fn readGen(self: *const SyncTrace, guard: *const Guard) Token {
        std.debug.assert(guard.owner == self.mutex);
        return .{ .g = self.gen };
    }

    pub fn emitWrite(_: *const SyncTrace, event: []const u8, tok: Token, light: bool) void {
        if (debug_trace.isScopeEnabled("theme")) emit(event, tok.g, light);
    }

    pub fn emitRead(self: *SyncTrace, event: []const u8, tok: Token, light: bool) void {
        if (!debug_trace.isScopeEnabled("theme")) return;
        if (self.last_read.fetchMax(tok.g, .monotonic) >= tok.g) return;
        emit(event, tok.g, light);
    }

    noinline fn emit(event: []const u8, g: u32, light: bool) void {
        debug_trace.logf("theme", "event={s} v=1 gen={d} sync=mutex light={s}", .{
            event,
            g,
            if (light) "true" else "false",
        });
    }
};

/// The theme currently applied to the process. Core producers that cannot
/// import ui state read their colors through `current()`; `activate` is called
/// by the ui layer whenever a theme is applied.
var active_theme_mutex: std.Io.Mutex = .init;
var active_theme: Theme = fx_dark;
var theme_trace: SyncTrace = .{ .mutex = &active_theme_mutex };

pub noinline fn current() Theme {
    const snap = blk: {
        var guard = theme_trace.lock(&active_theme_mutex);
        defer guard.unlock();
        break :blk .{ .theme = active_theme, .tok = theme_trace.readGen(&guard) };
    };
    theme_trace.emitRead("theme.snapshot.read", snap.tok, snap.theme.light);
    return snap.theme;
}

pub noinline fn activate(theme: Theme) void {
    const tok = blk: {
        var guard = theme_trace.lock(&active_theme_mutex);
        defer guard.unlock();
        active_theme = theme;
        break :blk theme_trace.nextWrite(&guard);
    };
    theme_trace.emitWrite("theme.activate", tok, theme.light);
}

/// The terminal's own light or dark mode, as the ui last detected it at
/// startup or heard it from a terminal theme notification: 0 when it never
/// did, 1 for dark, 2 for light. The ui writes it, and an agent's thread
/// reads it for the programs that agent starts, so it is atomic.
var terminal_mode: std.atomic.Value(u8) = .init(0);

pub fn noteTerminalMode(light: bool) void {
    terminal_mode.store(if (light) 2 else 1, .release);
}

/// The terminal's mode, or null when fx never detected it: with no terminal,
/// as in ACP and libfx, or with the theme pinned to light or dark.
pub fn terminalLight() ?bool {
    return modeLight(terminal_mode.load(.acquire));
}

/// The mode of the background fx gives the terminal: 0 while it gives none,
/// 1 for a dark theme's, 2 for a light one's. Atomic as `terminal_mode`.
var shown_background_mode: std.atomic.Value(u8) = .init(0);

/// Records the background the ui shows: the theme's type while it gives the
/// terminal the theme's background, or null while the terminal shows its own.
pub fn noteShownBackground(light: ?bool) void {
    shown_background_mode.store(if (light) |l| (if (l) 2 else 1) else 0, .release);
}

/// The mode of the background the person sees, which the programs an
/// agent starts get as COLORFGBG: the theme's type while fx gives the
/// terminal the theme's background, else the terminal's own mode.
pub fn backgroundLight() ?bool {
    return modeLight(shown_background_mode.load(.acquire)) orelse terminalLight();
}

fn modeLight(mode: u8) ?bool {
    return switch (mode) {
        1 => false,
        2 => true,
        else => null,
    };
}

/// Test-only: forgets the detected mode, as a process that never asked the
/// terminal has none.
pub fn resetTerminalModeForTest() void {
    if (comptime !@import("builtin").is_test) @compileError("resetTerminalModeForTest is test-only");
    terminal_mode.store(0, .release);
    shown_background_mode.store(0, .release);
}

test "programs get the mode of the background the person sees" {
    defer resetTerminalModeForTest();
    resetTerminalModeForTest();
    try std.testing.expectEqual(@as(?bool, null), backgroundLight());
    noteTerminalMode(true);
    try std.testing.expectEqual(@as(?bool, true), backgroundLight());
    // A dark theme's background in a light terminal: the person sees dark.
    noteShownBackground(false);
    try std.testing.expectEqual(@as(?bool, false), backgroundLight());
    try std.testing.expectEqual(@as(?bool, true), terminalLight());
    noteShownBackground(null);
    try std.testing.expectEqual(@as(?bool, true), backgroundLight());
}

/// A theme the configuration fixes, which terminal light/dark flips leave
/// alone: fx's own light or dark colors, or `off`.
pub const Pin = enum { none, light, dark, off };

/// Where the active theme came from: the configured custom theme file key (so
/// live terminal flips can re-resolve it), and the pin the configuration
/// chose. Recorded once at startup by the app lifecycle, and by `/theme`.
/// The name is copied into bounded internal storage: callers never donate
/// memory, and the bound matches a theme name's (`themes.validThemeName`).
var source_name_buf: [64]u8 = undefined;
var source_name_len: usize = 0;
var source_name_set: bool = false;
var source_pin: Pin = .none;
/// Whether the theme on screen came from the named source, or is fx's own
/// shown in its place because the source did not load for the terminal's
/// mode. Whoever applies the theme records it with `noteSourceShown`.
var source_shown: bool = false;

/// `name` may be `sourceName()` itself, as when a running fx loads the
/// active theme again, so the copy allows the overlap.
pub fn setSource(name: ?[]const u8, pin: Pin) void {
    source_name_set = false;
    source_name_len = 0;
    source_shown = false;
    if (name) |value| {
        if (value.len <= source_name_buf.len) {
            @memmove(source_name_buf[0..value.len], value);
            source_name_len = value.len;
            source_name_set = true;
        } else {
            debug_trace.logf("theme", "theme_source_name_too_long len={d}", .{value.len});
        }
    }
    source_pin = pin;
}

pub fn sourceName() ?[]const u8 {
    if (!source_name_set) return null;
    return source_name_buf[0..source_name_len];
}

pub fn sourcePin() Pin {
    return source_pin;
}

/// Records whether the theme just applied is the named source's own.
pub fn noteSourceShown(shown: bool) void {
    source_shown = shown;
}

/// Whether a named source's theme is on screen. False with no named source,
/// and until the theme applied for the source is recorded.
pub fn sourceShown() bool {
    return source_name_set and source_shown;
}

/// The whole recorded source, kept by value so a switch that fails can put
/// it back with the theme it leaves on screen.
pub const Source = struct {
    name_buf: @TypeOf(source_name_buf) = undefined,
    name_len: usize = 0,
    name_set: bool = false,
    pin: Pin = .none,
    shown: bool = false,
};

pub fn currentSource() Source {
    var saved: Source = .{ .name_len = source_name_len, .name_set = source_name_set, .pin = source_pin, .shown = source_shown };
    @memcpy(saved.name_buf[0..source_name_len], source_name_buf[0..source_name_len]);
    return saved;
}

pub fn restoreSource(saved: Source) void {
    setSource(if (saved.name_set) saved.name_buf[0..saved.name_len] else null, saved.pin);
    source_shown = saved.shown;
}

pub fn variantPinned() bool {
    return source_pin != .none;
}

// --- Hex colors and terminal capability resolution ---

const HexColor = struct { rgb: Rgb, alpha: u8 };

/// Parses `#rgb`, `#rrggbb`, and `#rrggbbaa` (the forms VS Code themes use).
fn parseHexColor(bytes: []const u8) ?HexColor {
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
fn blendOver(fg: Rgb, alpha: u8, bg: Rgb) Rgb {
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
fn rgbToAnsi256(r: u8, g: u8, b: u8) u8 {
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
/// Parameters are read by value, as the terminal engine reads them
/// (`vt_emulator.Grid.applySgr`): `01` is bold, and an empty parameter, as in
/// `ESC[m`, is 0, so "0" finds it too; "" finds only an empty parameter. A
/// colon form is the parameter that does what it does, as tmux 3.6 reads it
/// (`colonParameterValue`): `38:5:1` is a 38 and `4:0` a 24, and a form that
/// does nothing, such as `0:1` or `1:0`, is none. The operands of a
/// foreground, background, or underline color are not parameters of their
/// own, but a 38 takes them only after a `5` or a `2` that as many follow, so
/// the 1 of `38;1` is bold. Handles slots built from multiple concatenated
/// SGR escapes.
pub fn sgrHasParam(open: []const u8, param: []const u8) bool {
    const wanted: ?u16 = if (param.len == 0) null else sgrParameterValue(param) orelse return false;
    var rest = open;
    while (std.mem.find(u8, rest, "\x1b[")) |start| {
        const after = rest[start + 2 ..];
        const end = std.mem.findScalar(u8, after, 'm') orelse return false;
        var parts = std.mem.splitScalar(u8, after[0..end], ';');
        while (parts.next()) |part| {
            if (std.mem.findScalar(u8, part, ':') != null) {
                const number = wanted orelse continue;
                if (colonParameterValue(part) == number) return true;
                continue;
            }
            const value = sgrParameterValue(part) orelse continue;
            if (if (wanted) |number| value == number else part.len == 0) return true;
            if (value != 38 and value != 48 and value != 58) continue;
            // Skipping the operands keeps RGB triples from reading as bold
            // or italic.
            for (0..semicolonColorOperands(parts.rest())) |_| _ = parts.next();
        }
        rest = after[end + 1 ..];
    }
    return false;
}

/// The value of an SGR parameter with no colon: an empty one is 0, and null
/// for one that is not a number fx can read.
fn sgrParameterValue(part: []const u8) ?u16 {
    if (part.len == 0) return 0;
    return std.fmt.parseUnsigned(u16, part, 10) catch null;
}

/// The parameter with no colon that does what `part`, a parameter with
/// colons, does (`colonParameter`), and null for one that does nothing.
fn colonParameterValue(part: []const u8) ?u16 {
    return switch (colonParameter(part)) {
        .nothing => null,
        .underline_off => 24,
        .underline_on => 4,
        .foreground => 38,
        .background => 48,
        .underline_color => 58,
    };
}

/// How many of the parameters in `rest`, the ones after a 38, 48, or 58 with
/// no colon, belong to its color: 2 for `5;N` and 4 for `2;R;G;B` when that
/// many are there and none of them holds a colon, and none otherwise. The
/// mode is read by value, so the `05` of `38;05;0` is a 5, as
/// `vt_emulator.Grid.extendedColorAt` reads it. A group with a colon is no
/// semicolon mode or operand, so the 0 of `38;5:1;0` and of `38;2;1:2;0;0`
/// resets, as tmux 3.6 reads it. `sgrHasParam`, `theme_retint`, the pacer's
/// SGR tracker, the terminal engine's colorless SGR writer, and the
/// transcript's `sgrEndsStyles` read colors with this one rule. It reads at
/// most 4 parameters, however long `rest` is.
pub fn semicolonColorOperands(rest: []const u8) usize {
    var parts = std.mem.splitScalar(u8, rest, ';');
    const mode = parts.next() orelse return 0;
    if (std.mem.findScalar(u8, mode, ':') != null) return 0;
    const operands: usize = switch (sgrParameterValue(mode) orelse return 0) {
        5 => 2,
        2 => 4,
        else => return 0,
    };
    var present: usize = 1;
    while (present < operands) : (present += 1) {
        const operand = parts.next() orelse return 0;
        if (std.mem.findScalar(u8, operand, ':') != null) return 0;
    }
    return operands;
}

/// The most colon-separated parts tmux 3.6 reads in one SGR parameter; it
/// ignores a parameter with more (`input_csi_dispatch_sgr_colon`).
const max_sgr_subparameters: usize = 7;

/// What one SGR parameter with colon subparameters does (`colonParameter`).
pub const ColonParameter = enum { nothing, underline_off, underline_on, foreground, background, underline_color };

/// Reads `parameter`, one SGR parameter with colon subparameters, as tmux
/// 3.6 reads one (`input_csi_dispatch_sgr_colon`), and as T.416 and xterm
/// define the underline form: `4:0` ends an underline, and `4:1` to `4:5`
/// set a style of it. `38:5:N` sets the foreground, with any index or none,
/// which tmux reads as the default color, and so does `38:2:R:G:B` with
/// each value up to 255, alone or after a color space (`38:2:S:R:G:B`); the
/// 48 forms set the background and the 58 forms the underline's color. Any
/// other form, such as `38:5`, `38:2:1:2`, `38:7:1`, `1:0`, or `:1`, more
/// than `max_sgr_subparameters` parts, or a part too large to read does
/// nothing, and none resets. The pacer's SGR tracker, `theme_retint`,
/// `sgrHasParam`, and the transcript's `sgrEndsStyles` read colon parameters
/// with this one rule.
pub fn colonParameter(parameter: []const u8) ColonParameter {
    // An empty part is null, as tmux reads it.
    var parts: [max_sgr_subparameters]?u31 = undefined;
    var count: usize = 0;
    var split = std.mem.splitScalar(u8, parameter, ':');
    while (split.next()) |part| {
        if (count == parts.len) return .nothing;
        parts[count] = if (part.len == 0) null else std.fmt.parseUnsigned(u31, part, 10) catch return .nothing;
        count += 1;
    }
    const introducer = parts[0] orelse return .nothing;
    switch (introducer) {
        4 => {
            if (count != 2) return .nothing;
            return switch (parts[1] orelse return .nothing) {
                0 => .underline_off,
                1...5 => .underline_on,
                else => .nothing,
            };
        },
        38, 48, 58 => {
            if (count < 3) return .nothing;
            switch (parts[1] orelse return .nothing) {
                5 => {},
                2 => if (!rgbInRange(parts[0..count])) return .nothing,
                else => return .nothing,
            }
            return switch (introducer) {
                38 => .foreground,
                48 => .background,
                else => .underline_color,
            };
        },
        else => return .nothing,
    }
}

/// Whether `parts`, a `38:2` form, holds R, G, and B values of at most 255,
/// right after the 2 when it has five parts, else after a color space.
fn rgbInRange(parts: []const ?u31) bool {
    const first_value: usize = if (parts.len == 5) 2 else 3;
    if (parts.len < first_value + 3) return false;
    for (parts[first_value .. first_value + 3]) |part| {
        if ((part orelse return false) > 255) return false;
    }
    return true;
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

/// True for one SGR that only ends styles, written as fx and programs write a
/// close, such as `ESC[39m`, `ESC[0m`, `ESC[m`, or `ESC[22;23m`. Text holds
/// such a close after every span, so a slot with its bytes cannot be told
/// apart from it. A parameter with a leading zero, as `off_palette` pads its
/// slots, is never such a close.
pub fn isPlainClose(escape: []const u8) bool {
    if (escape.len < 3 or !std.mem.startsWith(u8, escape, "\x1b[") or escape[escape.len - 1] != 'm') return false;
    var parameters = std.mem.splitScalar(u8, escape[2 .. escape.len - 1], ';');
    while (parameters.next()) |parameter| {
        if (parameter.len > 1 and parameter[0] == '0') return false;
        for (parameter) |byte| {
            if (!std.ascii.isDigit(byte)) return false;
        }
        const value = if (parameter.len == 0) 0 else std.fmt.parseUnsigned(u16, parameter, 10) catch return false;
        switch (value) {
            0, 22, 23, 24, 25, 27, 28, 29, 39, 49, 59 => {},
            else => return false,
        }
    }
    return true;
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

const ParseError = error{ InvalidTheme, OutOfMemory };
pub const ParseOptions = struct {
    truecolor: bool = true,
    /// Collects every problem of a theme in fx's own format, in place of
    /// stopping at the first. The parse still fails when one is an error.
    report: ?*Report = null,
};

/// The keys a theme file in fx's own format takes at its top level.
pub const top_level_keys = [_][]const u8{ "$schema", "type", "name", "background", "colors", "syntax" };

/// The keys `syntax` takes, in the order the docs list them.
pub const syntax_slot_names = [_][]const u8{ "keyword", "string", "number", "comment", "function", "variable", "operator", "constant", "type", "punctuation" };

/// The keys `colors` takes: each style field of `Theme` without its `_style`
/// or `_open` end, then the slots that take one color only.
pub const color_slot_names: []const []const u8 = &colorSlotNames();

/// The `colors` slots that take one color and no style.
pub const single_color_slots = [_][]const u8{ "diff_added_marker", "diff_removed_marker", "foreground" };

fn colorSlotNames() [colorSlotCount()][]const u8 {
    var names: [colorSlotCount()][]const u8 = undefined;
    var count: usize = 0;
    for (@typeInfo(Theme).@"struct".field_names, @typeInfo(Theme).@"struct".field_types) |field_name, field_type| {
        if (!isStyleField(field_name, field_type)) continue;
        names[count] = slotKey(field_name);
        count += 1;
    }
    for (single_color_slots) |name| {
        names[count] = name;
        count += 1;
    }
    return names;
}

fn colorSlotCount() usize {
    var count: usize = single_color_slots.len;
    for (@typeInfo(Theme).@"struct".field_names, @typeInfo(Theme).@"struct".field_types) |field_name, field_type| {
        if (isStyleField(field_name, field_type)) count += 1;
    }
    return count;
}

/// A `Theme` field a theme's `colors` sets by its own name: a style escape
/// that is not the name, nor one of the two forms fx derives from a marker
/// color.
fn isStyleField(comptime field_name: []const u8, comptime field_type: type) bool {
    if (field_type != []const u8 or std.mem.eql(u8, field_name, "name")) return false;
    return !std.mem.endsWith(u8, field_name, "_marker_truecolor") and !std.mem.endsWith(u8, field_name, "_marker_fallback");
}

fn slotKey(comptime field_name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, field_name, "_style")) return field_name[0 .. field_name.len - "_style".len];
    if (std.mem.endsWith(u8, field_name, "_open")) return field_name[0 .. field_name.len - "_open".len];
    return field_name;
}

fn isColorSlot(key: []const u8) bool {
    for (color_slot_names) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

/// What is wrong with one part of a theme file.
pub const Issue = enum {
    not_json,
    not_an_object,
    bad_type,
    bad_name,
    colors_not_an_object,
    syntax_not_an_object,
    not_a_color,
    color_has_alpha,
    style_needs_color,
    bad_style_field,
    color_only,
    not_a_plain_color,
    /// The one warning: fx loads the file and ignores the key.
    unknown_key,

    pub fn isError(self: Issue) bool {
        return self != .unknown_key;
    }

    /// What is wrong, as the end of a sentence that starts with the key.
    pub fn text(self: Issue) []const u8 {
        return switch (self) {
            .not_json => "is not valid JSON",
            .not_an_object => "is not a JSON object",
            .bad_type => "must be \"dark\" or \"light\"",
            .bad_name => "must be a string that is not empty",
            .colors_not_an_object => "must be an object of slots",
            .syntax_not_an_object => "must be an object of code slots, or false",
            .not_a_color => "is not a color: use \"#RGB\", \"#RRGGBB\", or {\"fg\", \"bg\", \"bold\", \"italic\"}",
            .color_has_alpha => "has an alpha part, which fx's own format does not take",
            .style_needs_color => "needs \"fg\" or \"bg\"",
            .bad_style_field => "must be a color for fg and bg, and true or false for bold and italic",
            .color_only => "takes one color and no other style",
            .not_a_plain_color => "is not a color: use \"#RGB\" or \"#RRGGBB\"",
            .unknown_key => "is not a key fx reads, so fx ignores it",
        };
    }
};

/// One problem in a theme file, by where it is.
pub const Finding = struct {
    /// Where, as `colors.divider` or `syntax.comment.fg`; empty for the
    /// whole file.
    path: []const u8,
    issue: Issue,
    /// The string the key holds, when it holds one.
    value: ?[]const u8 = null,
    /// The file the parse read, as `Report.file` named it then.
    file: []const u8 = "",
};

/// The problems that parses found, in memory from `arena`. Keeps at most
/// `max_findings` and counts the rest. When it is full, an error takes the
/// place of the last warning it kept, so the errors that fail a load stay
/// in view.
pub const Report = struct {
    arena: std.mem.Allocator,
    findings: std.ArrayList(Finding) = .empty,
    /// Problems counted and not kept.
    left_out: usize = 0,
    /// The errors among `left_out`.
    left_out_errors: usize = 0,
    /// The file the next parse reads, which each finding keeps. A report
    /// that one load fills for a theme and its sibling says which is which.
    file: []const u8 = "",

    const max_findings = 200;

    /// Every error found, kept or not.
    pub fn errorCount(self: *const Report) usize {
        var count: usize = self.left_out_errors;
        for (self.findings.items) |finding| {
            if (finding.issue.isError()) count += 1;
        }
        return count;
    }

    /// Every warning found, kept or not.
    pub fn warningCount(self: *const Report) usize {
        return self.findings.items.len + self.left_out - self.errorCount();
    }

    fn add(self: *Report, where: Where, issue: Issue, value: ?[]const u8) error{OutOfMemory}!void {
        if (self.findings.items.len == max_findings) {
            self.left_out += 1;
            if (!issue.isError()) return;
            const warning = self.lastWarning() orelse {
                self.left_out_errors += 1;
                return;
            };
            _ = self.findings.orderedRemove(warning);
        }
        const path = try where.join(self.arena);
        const kept_value = if (value) |text| try self.arena.dupe(u8, text) else null;
        try self.findings.append(self.arena, .{ .path = path, .issue = issue, .value = kept_value, .file = self.file });
    }

    fn lastWarning(self: *const Report) ?usize {
        var index = self.findings.items.len;
        while (index > 0) {
            index -= 1;
            if (!self.findings.items[index].issue.isError()) return index;
        }
        return null;
    }
};

test "a full report keeps the errors that fail a load in view" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var report: Report = .{ .arena = arena_state.allocator() };
    for (0..Report.max_findings) |_| try report.add(.{}, .unknown_key, null);
    try report.add(.{}, .not_a_color, "red");
    try std.testing.expectEqual(@as(usize, Report.max_findings), report.findings.items.len);
    try std.testing.expectEqual(@as(usize, 1), report.errorCount());
    try std.testing.expectEqual(Issue.not_a_color, report.findings.items[Report.max_findings - 1].issue);
    try std.testing.expectEqual(@as(usize, Report.max_findings), report.warningCount());

    // With no warning left to give up, an error is counted.
    var errors: Report = .{ .arena = arena_state.allocator() };
    for (0..Report.max_findings + 3) |_| try errors.add(.{}, .not_a_color, null);
    try std.testing.expectEqual(@as(usize, Report.max_findings + 3), errors.errorCount());
    try std.testing.expectEqual(@as(usize, 0), errors.warningCount());
}

/// The key a problem is at, up to three levels down.
const Where = struct {
    parts: [3][]const u8 = .{ "", "", "" },
    len: usize = 0,

    fn at(self: Where, key: []const u8) Where {
        var next = self;
        if (next.len < next.parts.len) {
            next.parts[next.len] = key;
            next.len += 1;
        }
        return next;
    }

    fn join(self: Where, alloc: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        return std.mem.join(alloc, ".", self.parts[0..self.len]);
    }
};

/// Notes `issue` at `where`. Without a report, an error ends the parse and a
/// warning is dropped, as fx loads a theme; with one, both are kept and the
/// parse goes on.
fn note(options: ParseOptions, where: Where, issue: Issue, value: ?[]const u8) ParseError!void {
    const report = options.report orelse {
        if (issue.isError()) return error.InvalidTheme;
        return;
    };
    try report.add(where, issue, value);
}

/// Parses a theme.json document, auto-detecting the native fx slot schema and
/// the VS Code theme schema. Slots the file does not mention inherit from the
/// matching builtin variant, so partial themes compose with the fx look.
///
/// The returned Theme borrows from `alloc`; themes are process-lifetime state,
/// so the caller keeps the allocation alive rather than freeing per theme.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8, options: ParseOptions) ParseError!Theme {
    const errors_before = if (options.report) |report| report.errorCount() else 0;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch {
        try note(options, .{}, .not_json, null);
        return error.InvalidTheme;
    };
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |object| object,
        else => {
            try note(options, .{}, .not_an_object, null);
            return error.InvalidTheme;
        },
    };
    var theme = if (looksLikeVsCode(root)) try parseVsCode(alloc, root, options) else try parseNative(alloc, root, options);
    if (options.report) |report| {
        if (report.errorCount() > errors_before) return error.InvalidTheme;
    }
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

/// A slot's value: a color, or an object of `fg`, `bg`, `bold`, and
/// `italic`. Null when it is wrong, which `note` has noted.
fn parseSlotSpec(value: std.json.Value, options: ParseOptions, where: Where) ParseError!?SlotSpec {
    switch (value) {
        .string => |text| {
            const rgb = try parseColor(text, options, where) orelse return null;
            return .{ .fg = rgb };
        },
        .object => |object| {
            var spec: SlotSpec = .{};
            var valid = true;
            var it = object.iterator();
            while (it.next()) |field| {
                const name = field.key_ptr.*;
                const field_where = where.at(name);
                if (std.mem.eql(u8, name, "fg") or std.mem.eql(u8, name, "bg")) {
                    const text = jsonString(field.value_ptr.*) orelse {
                        try note(options, field_where, .bad_style_field, null);
                        valid = false;
                        continue;
                    };
                    const rgb = try parseColor(text, options, field_where) orelse {
                        valid = false;
                        continue;
                    };
                    if (name[0] == 'f') spec.fg = rgb else spec.bg = rgb;
                } else if (std.mem.eql(u8, name, "bold") or std.mem.eql(u8, name, "italic")) {
                    if (field.value_ptr.* != .bool) {
                        try note(options, field_where, .bad_style_field, null);
                        valid = false;
                        continue;
                    }
                    if (name[0] == 'b') spec.bold = field.value_ptr.bool else spec.italic = field.value_ptr.bool;
                } else {
                    try note(options, field_where, .unknown_key, null);
                }
            }
            if (!valid) return null;
            if (spec.fg == null and spec.bg == null) {
                try note(options, where, .style_needs_color, null);
                return null;
            }
            return spec;
        },
        else => {
            try note(options, where, .not_a_color, null);
            return null;
        },
    }
}

/// A `#RGB` or `#RRGGBB` color. Null when it is not one, which `note` has
/// noted.
fn parseColor(text: []const u8, options: ParseOptions, where: Where) ParseError!?Rgb {
    const parsed = parseHexColor(text) orelse {
        try note(options, where, .not_a_color, text);
        return null;
    };
    if (parsed.alpha != 0xff) {
        try note(options, where, .color_has_alpha, text);
        return null;
    }
    return parsed.rgb;
}

fn applySlot(theme: *Theme, alloc: std.mem.Allocator, json_key: []const u8, spec: SlotSpec, options: ParseOptions, where: Where) ParseError!void {
    if (std.mem.eql(u8, json_key, "foreground")) {
        // The terminal's default color, not an escape fx writes before text,
        // so it takes one color and nothing else.
        if (spec.fg == null or spec.bg != null or spec.bold or spec.italic) return note(options, where, .color_only, null);
        theme.foreground = spec.fg.?;
        return;
    }
    if (std.mem.eql(u8, json_key, "diff_added_marker") or std.mem.eql(u8, json_key, "diff_removed_marker")) {
        // Markers resolve both capability forms from one color so the
        // terminal picks at render time, matching the builtin contract.
        if (spec.fg == null or spec.bg != null or spec.bold or spec.italic) return note(options, where, .color_only, null);
        const fg = spec.fg.?;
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
        const type_string = jsonString(type_value) orelse "";
        if (std.ascii.eqlIgnoreCase(type_string, "light")) {
            light = true;
        } else if (!std.ascii.eqlIgnoreCase(type_string, "dark")) {
            try note(options, Where.at(.{}, "type"), .bad_type, jsonString(type_value));
        }
    }
    var theme = builtin(light);
    if (root.get("name")) |name_value| {
        const name = jsonString(name_value) orelse "";
        if (name.len == 0) {
            try note(options, Where.at(.{}, "name"), .bad_name, null);
        } else {
            theme.name = try alloc.dupe(u8, name);
        }
    }
    if (root.get("background")) |background_value| {
        const where = Where.at(.{}, "background");
        if (jsonString(background_value)) |text| {
            if (parseHexColor(text) == null) {
                try note(options, where, .not_a_plain_color, text);
            } else if (try parseColor(text, options, where)) |rgb| {
                theme.background = rgb;
            }
        } else {
            try note(options, where, .not_a_plain_color, null);
        }
    }
    if (root.get("colors")) |colors_value| {
        if (colors_value == .object) {
            try applyColors(&theme, alloc, colors_value.object, options);
        } else {
            try note(options, Where.at(.{}, "colors"), .colors_not_an_object, null);
        }
    }
    if (root.get("syntax")) |syntax_value| {
        switch (syntax_value) {
            .object => |syntax_object| try applySyntax(&theme, alloc, syntax_object, options),
            .bool => |enabled| theme.syntax.enabled = enabled,
            else => try note(options, Where.at(.{}, "syntax"), .syntax_not_an_object, null),
        }
    }
    var keys = root.iterator();
    while (keys.next()) |entry| {
        if (!isKnownKey(entry.key_ptr.*, &top_level_keys)) try note(options, Where.at(.{}, entry.key_ptr.*), .unknown_key, null);
    }
    return theme;
}

fn applyColors(theme: *Theme, alloc: std.mem.Allocator, colors: std.json.ObjectMap, options: ParseOptions) ParseError!void {
    const section = Where.at(.{}, "colors");
    var it = colors.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const where = section.at(key);
        if (!isColorSlot(key)) {
            try note(options, where, .unknown_key, null);
            continue;
        }
        const spec = try parseSlotSpec(entry.value_ptr.*, options, where) orelse continue;
        try applySlot(theme, alloc, key, spec, options, where);
    }
    // Themes written before `accent` colored the activity marker
    // through `permission_auto`; keep that for them.
    if (colors.get("accent") == null and colors.get("permission_auto") != null) {
        theme.accent_style = theme.permission_auto_style;
    }
}

fn isKnownKey(key: []const u8, known: []const []const u8) bool {
    for (known) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

fn applySyntax(theme: *Theme, alloc: std.mem.Allocator, syntax: std.json.ObjectMap, options: ParseOptions) ParseError!void {
    defer followSyntaxSlots(theme, syntax.get("constant") != null);
    const section = Where.at(.{}, "syntax");
    var it = syntax.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const where = section.at(key);
        const field = syntaxField(theme, key) orelse {
            try note(options, where, .unknown_key, null);
            continue;
        };
        const spec = try parseSlotSpec(entry.value_ptr.*, options, where) orelse continue;
        field.* = try slotEscapeChecked(alloc, spec, options.truecolor);
    }
}

/// The style a `syntax` key sets, or null for a key fx does not read.
fn syntaxField(theme: *Theme, key: []const u8) ?*[]const u8 {
    inline for (syntax_slot_names) |name| {
        if (std.mem.eql(u8, key, name)) return &@field(theme.syntax, name ++ "_style");
    }
    return null;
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
        const type_string = jsonString(type_value) orelse {
            try note(options, Where.at(.{}, "type"), .bad_type, null);
            return error.InvalidTheme;
        };
        if (std.ascii.eqlIgnoreCase(type_string, "light") or std.ascii.eqlIgnoreCase(type_string, "hc-light")) {
            light = true;
        } else if (std.ascii.eqlIgnoreCase(type_string, "dark") or std.ascii.eqlIgnoreCase(type_string, "hc")) {
            light = false;
        } else {
            try note(options, Where.at(.{}, "type"), .bad_type, type_string);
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
        try applySlot(&theme, alloc, mapping.key, spec, options, .{});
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
                    try applySlot(&theme, alloc, target.slot, .{ .fg = match.rgb, .bold = match.bold, .italic = match.italic }, options, .{});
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
const NamedTheme = struct {
    name: []const u8,
    description: []const u8,
    index: u8,

    pub fn bytes(self: NamedTheme, light: bool) []const u8 {
        const slot: usize = @as(usize, self.index) * 2 + @intFromBool(light);
        return cold_blob.themes.slice(slot);
    }
};

fn shipped(comptime name: []const u8, comptime description: []const u8) NamedTheme {
    return .{
        .name = name,
        .description = description,
        .index = cold_blob.themeIndex(name),
    };
}

/// `json` without the spaces and line breaks between its tokens, used by unit
/// tests to verify that build-time theme packing matches byte for byte.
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

test "shipped themes drop JSON spacing and inflate byte for byte" {
    try std.testing.expectEqualStrings("{\"a\":\"x y\\\" z\",\"b\":[1,2]}", comptime withoutJsonSpace("{\n  \"a\": \"x y\\\" z\",\n  \"b\": [ 1, 2 ]\n}\n"));
    inline for (.{ "geist", "breadbin", "dotmatrix", "beige" }) |name| {
        const theme = namedTheme(name).?;
        try std.testing.expectEqualStrings(
            comptime withoutJsonSpace(@embedFile("themes/" ++ name ++ "-dark.json")),
            theme.bytes(false),
        );
        try std.testing.expectEqualStrings(
            comptime withoutJsonSpace(@embedFile("themes/" ++ name ++ "-light.json")),
            theme.bytes(true),
        );
    }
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

    /// Whether `theme` draws with the text of a kept copy, as a theme that
    /// `keep` returned does, so freeing the store would leave it pointing at
    /// freed memory.
    pub fn holds(self: *const AppliedThemes, theme: Theme) bool {
        for (self.kept.items) |kept| {
            if (sharesText(Theme, kept, theme)) return true;
        }
        return false;
    }
};

/// Whether any text field of `a` and `b` points at the same bytes.
fn sharesText(comptime T: type, a: T, b: T) bool {
    if (T == []const u8) return a.len > 0 and b.len > 0 and a.ptr == b.ptr;
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (sharesText(@FieldType(T, name), @field(a, name), @field(b, name))) return true;
            }
            return false;
        },
        else => {
            comptime assertPlainData(T);
            return false;
        },
    }
}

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

test "applied themes know a theme drawn from a kept copy, and not fx's own" {
    var applied: AppliedThemes = .{};
    defer applied.deinit();
    try std.testing.expect(!applied.holds(builtin(false)));
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const parsed = try parse(scratch.allocator(), namedTheme("geist").?.bytes(false), .{});
    const kept = try applied.keep(std.testing.allocator, parsed);
    try std.testing.expect(applied.holds(kept));
    // The theme it was copied from has text of its own.
    try std.testing.expect(!applied.holds(parsed));
    try std.testing.expect(!applied.holds(builtin(false)));
    try std.testing.expect(!applied.holds(off(false)));
}

test "applied themes keep one copy of each theme and outlive the memory it came from" {
    var applied: AppliedThemes = .{};
    defer applied.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    const first = try parse(scratch.allocator(), namedTheme("geist").?.bytes(false), .{});
    const kept = try applied.keep(std.testing.allocator, first);
    _ = scratch.reset(.free_all);
    for (0..20) |_| {
        const again = try parse(scratch.allocator(), namedTheme("geist").?.bytes(false), .{});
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

test "off draws every slot in the terminal's own colors, each with its own escape" {
    const theme = off(true);
    try std.testing.expect(theme.light);
    try std.testing.expect(!off(false).light);
    try std.testing.expect(theme.palette_only);
    try std.testing.expect(theme.foreground == null);
    try std.testing.expectEqualStrings("off", theme.name);
    for (0..style_slot_count) |index| {
        const escape = styleSlot(theme, index);
        try std.testing.expect(escape.len <= max_restorable_open_bytes);
        try std.testing.expect(std.mem.startsWith(u8, escape, "\x1b[") and std.mem.endsWith(u8, escape, "m"));
        var params = std.mem.splitScalar(u8, escape[2 .. escape.len - 1], ';');
        while (params.next()) |param| {
            const value = try std.fmt.parseUnsigned(u8, param, 10);
            const palette = (value >= 30 and value <= 37) or (value >= 90 and value <= 97);
            try std.testing.expect(palette or value == 39 or value == 1 or value == 7);
        }
        for (0..index) |earlier| {
            try std.testing.expect(!std.mem.eql(u8, escape, styleSlot(theme, earlier)));
        }
    }
    try std.testing.expectEqualStrings("\x1b[90m", theme.divider_style);
    try std.testing.expectEqualStrings("\x1b[090m", theme.statusline_style);
    try std.testing.expectEqualStrings("\x1b[1;39m", theme.tag_style);
    try std.testing.expectEqualStrings("\x1b[39m\x1b[22m", closingFor(theme.tag_style));
    // The first `39` slot is one zero apart from the foreground close.
    try std.testing.expectEqualStrings("\x1b[039m", theme.hint_style);
    try std.testing.expectEqualStrings("\x1b[0039m", theme.system_notice_text_style);
}

test "a plain close is an SGR that only ends styles, with no padded parameter" {
    for ([_][]const u8{ "\x1b[39m", "\x1b[49m", "\x1b[0m", "\x1b[m", "\x1b[22m", "\x1b[23m", "\x1b[24m", "\x1b[29m", "\x1b[22;23m" }) |close| {
        errdefer std.debug.print("close {s}\n", .{close[1..]});
        try std.testing.expect(isPlainClose(close));
    }
    for ([_][]const u8{ "\x1b[039m", "\x1b[00m", "\x1b[1;39m", "\x1b[38;5;0m", "\x1b[36m", "\x1b[39m\x1b[49m", "\x1b[?25m", "\x1b[39", "39m", "" }) |other| {
        errdefer std.debug.print("not a close {s}\n", .{other});
        try std.testing.expect(!isPlainClose(other));
    }
}

test "no builtin or shipped theme gives a slot the bytes of a close" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var themes: std.ArrayList(Theme) = .empty;
    try themes.appendSlice(arena.allocator(), &.{ fx_dark, fx_light, off(false), off(true) });
    for (named_themes) |named| {
        for ([_]bool{ false, true }) |light| {
            for ([_]bool{ false, true }) |truecolor| {
                try themes.append(arena.allocator(), try parse(arena.allocator(), named.bytes(light), .{ .truecolor = truecolor }));
            }
        }
    }
    for (themes.items) |theme| {
        for (0..style_slot_count) |index| {
            errdefer std.debug.print("{s} slot {d}\n", .{ theme.name, index });
            try std.testing.expect(!isPlainClose(styleSlot(theme, index)));
        }
    }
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

test "hasSlotEscape finds a slot's whole escape, a syntax slot's too, and no part of one" {
    var theme = fx_dark;
    theme.heading_open = "\x1b[1;38;2;255;0;0m";
    theme.syntax.keyword_style = "\x1b[3;38;2;1;2;3m";
    try std.testing.expect(hasSlotEscape(theme, "\x1b[1;38;2;255;0;0m"));
    try std.testing.expect(hasSlotEscape(theme, "\x1b[3;38;2;1;2;3m"));
    try std.testing.expect(!hasSlotEscape(theme, "\x1b[38;2;255;0;0m"));
    try std.testing.expect(!hasSlotEscape(theme, ""));
}

test "builtin themes pin the historical fx palette" {
    // A slot that repeats an earlier slot's color draws it in a padded form
    // (`withDistinctSlotEscapes`), so the pins are of the unpadded bytes.

    // Dark defaults.
    try expectUnpadded("\x1b[38;5;240m", fx_dark.divider_style);
    try expectUnpadded("\x1b[38;5;255m", fx_dark.hint_style);
    try expectUnpadded("\x1b[38;5;245m", fx_dark.statusline_style);
    try expectUnpadded("\x1b[38;5;255m", fx_dark.user_card_marker_style);
    try expectUnpadded("\x1b[38;5;252m", fx_dark.user_card_accent_style);
    try expectUnpadded("\x1b[38;5;255m", fx_dark.inline_code_open);
    try expectUnpadded("\x1b[38;5;252m", fx_dark.task_completed_open);
    try expectUnpadded("\x1b[38;5;245m", fx_dark.tool_stdout_style);
    try expectUnpadded("\x1b[38;5;252m", fx_dark.tool_stderr_style);
    try expectUnpadded("\x1b[38;5;252m", fx_dark.syntax.keyword_style);
    try expectUnpadded("\x1b[38;5;245m", fx_dark.syntax.comment_style);

    // Light defaults.
    try expectUnpadded("\x1b[38;5;250m", fx_light.divider_style);
    try expectUnpadded("\x1b[38;5;235m", fx_light.hint_style);
    try expectUnpadded("\x1b[38;5;241m", fx_light.statusline_style);
    try expectUnpadded("\x1b[38;5;235m", fx_light.user_card_marker_style);
    try expectUnpadded("\x1b[38;5;238m", fx_light.user_card_accent_style);
    try expectUnpadded("\x1b[38;5;235m", fx_light.inline_code_open);
    try expectUnpadded("\x1b[38;5;238m", fx_light.task_completed_open);
    // Tool text stays the pre-theme gray in both variants (parity guard).
    try expectUnpadded("\x1b[38;5;245m", fx_light.tool_stdout_style);
    try expectUnpadded("\x1b[38;5;252m", fx_light.tool_stderr_style);
    try expectUnpadded("\x1b[38;5;238m", fx_light.syntax.keyword_style);
    try expectUnpadded("\x1b[38;5;243m", fx_light.syntax.comment_style);

    // Diff markers read the same on light and dark in both capability modes.
    try expectUnpadded("\x1b[38;2;48;164;108m", fx_dark.diff_added_marker_truecolor);
    try expectUnpadded("\x1b[38;2;229;72;77m", fx_dark.diff_removed_marker_truecolor);
    try expectUnpadded("\x1b[38;5;71m", fx_dark.diff_added_marker_fallback);
    try expectUnpadded("\x1b[38;5;167m", fx_dark.diff_removed_marker_fallback);
    try std.testing.expectEqualStrings(fx_dark.diff_added_marker_truecolor, fx_light.diff_added_marker_truecolor);
    try std.testing.expectEqualStrings(fx_dark.diff_removed_marker_truecolor, fx_light.diff_removed_marker_truecolor);
    try std.testing.expectEqualStrings(fx_dark.diff_added_marker_fallback, fx_light.diff_added_marker_fallback);
    try std.testing.expectEqualStrings(fx_dark.diff_removed_marker_fallback, fx_light.diff_removed_marker_fallback);
}

fn expectUnpadded(want: []const u8, escape: []const u8) !void {
    const unpadded = try withoutPadding(std.testing.allocator, escape);
    defer std.testing.allocator.free(unpadded);
    try std.testing.expectEqualStrings(want, unpadded);
}

/// Expects `a` and `b` to be forms of one escape, as two slots that share a
/// color are in a builtin.
fn expectSameColor(a: []const u8, b: []const u8) !void {
    const unpadded = try withoutPadding(std.testing.allocator, a);
    defer std.testing.allocator.free(unpadded);
    try expectUnpadded(unpadded, b);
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
        for ([_]bool{ false, true }) |light| {
            const theme = try parse(alloc, named.bytes(light), .{});
            try std.testing.expectEqual(light, theme.light);
            // Every slot is set, so no part of the theme falls back to fx's grays.
            try std.testing.expect(!std.mem.eql(u8, theme.link_style, builtin(light).link_style));
            try std.testing.expect(!std.mem.eql(u8, theme.syntax.keyword_style, builtin(light).syntax.keyword_style));
        }
    }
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

test "sgrHasParam reads parameters by value, as the terminal engine does" {
    // Parameters compare by value, not as text, and the parameter after a
    // 38, 48, or 58 is not always its mode. A leading zero names the same parameter, and an empty one is 0.
    try std.testing.expect(sgrHasParam("\x1b[01m", "1"));
    try std.testing.expect(sgrHasParam("\x1b[00m", "0"));
    try std.testing.expect(sgrHasParam("\x1b[m", "0"));
    // A mode with a leading zero still takes the color's operands.
    try std.testing.expect(!sgrHasParam("\x1b[38;05;1m", "1"));
    try std.testing.expect(!sgrHasParam("\x1b[48;02;1;2;3m", "3"));
    try std.testing.expect(!sgrHasParam("\x1b[38;05;0m", "0"));
    try std.testing.expect(sgrHasParam("\x1b[48;02;1;2;3m", "48"));
    // A 38 with no `5` or `2` after it, or with too few operands, is the
    // introducer alone, and the parameters after it count on their own.
    try std.testing.expect(sgrHasParam("\x1b[38;1m", "1"));
    try std.testing.expect(sgrHasParam("\x1b[48;0m", "0"));
    try std.testing.expect(sgrHasParam("\x1b[38;2;1m", "1"));
    // A mode with a colon takes no operands, so the 0 after it is a reset.
    try std.testing.expect(sgrHasParam("\x1b[38;5:1;0m", "0"));
    // The colon form is the color it names, and holds its own operands.
    try std.testing.expect(sgrHasParam("\x1b[38:5:1m", "38"));
    try std.testing.expect(sgrHasParam("\x1b[38:2::1:2:3;1m", "1"));
    try std.testing.expect(!sgrHasParam("\x1b[38:2::1:2:3m", "1"));
    // A colon form is not read by the value before its colon, so `0:1` is
    // no reset and `1:0` no bold. It is the parameter that does what it does, as tmux 3.6 reads it, and a
    // form that does nothing is none.
    try std.testing.expect(!sgrHasParam("\x1b[38;2;1;2;0:1m", "0"));
    try std.testing.expect(!sgrHasParam("\x1b[0:1m", "0"));
    try std.testing.expect(!sgrHasParam("\x1b[:1m", "0"));
    try std.testing.expect(!sgrHasParam("\x1b[:m", ""));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;1:0m", "1"));
    try std.testing.expect(!sgrHasParam("\x1b[38:5m", "38"));
    try std.testing.expect(!sgrHasParam("\x1b[48:2:1:2m", "48"));
    try std.testing.expect(!sgrHasParam("\x1b[4:0m", "4"));
    try std.testing.expect(sgrHasParam("\x1b[4:0m", "24"));
    try std.testing.expect(sgrHasParam("\x1b[4:3m", "4"));
    try std.testing.expect(sgrHasParam("\x1b[48:5:236m", "48"));
    try std.testing.expect(sgrHasParam("\x1b[58:2::1:2:3m", "58"));
}

test "a colon parameter sets a color only with its mode and all its parts, as tmux reads it" {
    // The retint and the pacer's SGR tracker both read this one rule, as
    // tmux 3.6 does.
    const Case = struct { parameter: []const u8, want: ColonParameter };
    for ([_]Case{
        .{ .parameter = "38:5:1", .want = .foreground },
        .{ .parameter = "38:5:", .want = .foreground },
        .{ .parameter = "38:5:999", .want = .foreground },
        .{ .parameter = "38:2:1:2:3", .want = .foreground },
        .{ .parameter = "38:2::1:2:3", .want = .foreground },
        .{ .parameter = "38:2:0:1:2:3:4", .want = .foreground },
        .{ .parameter = "48:5:236", .want = .background },
        .{ .parameter = "58:2::1:2:3", .want = .underline_color },
        .{ .parameter = "4:0", .want = .underline_off },
        .{ .parameter = "4:1", .want = .underline_on },
        .{ .parameter = "4:5", .want = .underline_on },
        .{ .parameter = "38:5", .want = .nothing },
        .{ .parameter = "38:", .want = .nothing },
        .{ .parameter = "38:2:1:2", .want = .nothing },
        .{ .parameter = "38:2:1:256:3", .want = .nothing },
        .{ .parameter = "38:2::1::3", .want = .nothing },
        .{ .parameter = "38:7:1", .want = .nothing },
        .{ .parameter = "38::1", .want = .nothing },
        .{ .parameter = "38:2:1:2:3:4:5:6", .want = .nothing },
        .{ .parameter = "38:5:2147483648", .want = .nothing },
        .{ .parameter = "4:6", .want = .nothing },
        .{ .parameter = "4:1:1", .want = .nothing },
        .{ .parameter = "1:0", .want = .nothing },
        .{ .parameter = ":1", .want = .nothing },
        .{ .parameter = "0:1", .want = .nothing },
    }) |case| {
        errdefer std.debug.print("parameter {s}\n", .{case.parameter});
        try std.testing.expectEqual(case.want, colonParameter(case.parameter));
    }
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

test "every builtin slot has bytes of its own, drawn as its unpadded form" {
    // If fx-dark drew hint, user_card_marker, and inline_code in one escape,
    // a flip from fx-dark would give all three hint's new color.
    const vt_emulator = @import("../terminal/engine.zig");
    const alloc = std.testing.allocator;
    for ([_]Theme{ fx_dark, fx_light }) |theme| {
        for (0..style_slot_count) |index| {
            const slot = styleSlot(theme, index);
            if (slot.len == 0) continue;
            errdefer std.debug.print("{s} slot {d}: {f}\n", .{ theme.name, index, std.ascii.hexEscape(slot, .lower) });
            for (0..index) |earlier| try std.testing.expect(!std.mem.eql(u8, styleSlot(theme, earlier), slot));
            try std.testing.expect(slot.len <= max_slot_escape_bytes);
            if (!sgrHasParam(slot, "48")) try std.testing.expect(slot.len <= max_restorable_open_bytes);

            const unpadded = try withoutPadding(alloc, slot);
            defer alloc.free(unpadded);
            var styles: [2]vt_emulator.Style = undefined;
            for ([_][]const u8{ slot, unpadded }, &styles) |escape, *style| {
                var grid = try vt_emulator.Grid.init(alloc, 2, 1);
                defer grid.deinit();
                try grid.feed(escape);
                try grid.feed("x");
                style.* = grid.cellAt(1, 1).?.style;
            }
            try std.testing.expect(!styles[0].eql(.{}));
            try std.testing.expect(styles[0].eql(styles[1]));
        }
    }
}

test "a builtin draws its syntax slots in the shortest forms of the colors they share" {
    // In slot order, fx-dark's keyword_style would be the 11th slot in
    // palette 252 and take 10 zeros, which grows a highlighted code block 11.6%.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const syntax = comptime blk: {
        var flags: [style_slot_count]bool = undefined;
        for (offSlotNames(), &flags) |name, *flag| flag.* = !@hasField(Theme, name);
        break :blk flags;
    };
    for ([_]Theme{ fx_dark, fx_light }) |theme| {
        try std.testing.expectEqualStrings(try withoutPadding(alloc, theme.syntax.keyword_style), theme.syntax.keyword_style);
        for (0..style_slot_count) |index| {
            const slot = styleSlot(theme, index);
            if (slot.len == 0 or !syntax[index]) continue;
            const color = try withoutPadding(alloc, slot);
            for (0..style_slot_count) |other| {
                const other_slot = styleSlot(theme, other);
                if (syntax[other] or !std.mem.eql(u8, try withoutPadding(alloc, other_slot), color)) continue;
                errdefer std.debug.print("{s}: syntax slot {d} {f}, slot {d} {f}\n", .{ theme.name, index, std.ascii.hexEscape(slot, .lower), other, std.ascii.hexEscape(other_slot, .lower) });
                try std.testing.expect(slot.len <= other_slot.len);
            }
        }
    }
}

test "builtins leave the new slots at their historical look" {
    for ([_]Theme{ fx_dark, fx_light }) |theme| {
        try expectSameColor(theme.permission_auto_style, theme.accent_style);
        try expectSameColor(theme.syntax.number_style, theme.syntax.constant_style);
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

test "a saved source comes back whole" {
    defer setSource(null, .none);
    setSource("geist", .none);
    noteSourceShown(true);
    const saved = currentSource();
    setSource(null, .dark);
    restoreSource(saved);
    try std.testing.expectEqualStrings("geist", sourceName().?);
    try std.testing.expectEqual(Pin.none, sourcePin());
    try std.testing.expect(sourceShown());

    setSource(null, .off);
    const pinned = currentSource();
    setSource("geist", .none);
    restoreSource(pinned);
    try std.testing.expect(sourceName() == null);
    try std.testing.expectEqual(Pin.off, sourcePin());
}

test "a named source shows only once the theme applied for it is recorded as its own" {
    defer setSource(null, .none);
    setSource("pair-dark", .none);
    try std.testing.expect(!sourceShown());
    noteSourceShown(true);
    try std.testing.expect(sourceShown());
    // fx's own theme in its place, as when the file for this mode is broken.
    noteSourceShown(false);
    try std.testing.expect(!sourceShown());
    // A new source starts unshown, the same name too.
    noteSourceShown(true);
    setSource("pair-dark", .none);
    try std.testing.expect(!sourceShown());
    // With no name, nothing named shows.
    setSource(null, .none);
    noteSourceShown(true);
    try std.testing.expect(!sourceShown());
}

test "theme source copies the configured name and pin for live re-resolution" {
    defer setSource(null, .none);
    try std.testing.expect(sourceName() == null);
    try std.testing.expect(!variantPinned());

    // The donor buffer may be freed right after setSource; the source state
    // must not dangle (startup state is deinited before the event loop).
    const donated = try std.testing.allocator.dupe(u8, "cursor-dark");
    setSource(donated, .none);
    std.testing.allocator.free(donated);
    try std.testing.expectEqualStrings("cursor-dark", sourceName().?);
    try std.testing.expect(!variantPinned());

    setSource(null, .off);
    try std.testing.expect(sourceName() == null);
    try std.testing.expect(variantPinned());
    try std.testing.expectEqual(Pin.off, sourcePin());

    // The name it already holds, as a reload of the active theme passes.
    setSource("cursor-dark", .none);
    setSource(sourceName().?, .none);
    try std.testing.expectEqualStrings("cursor-dark", sourceName().?);

    const too_long = text_utils.repeat("x", 65);
    setSource(too_long, .none);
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
        // More repeats take more zeros, up to the restore limit: a 12-byte
        // open has room for twelve.
        .{ .escape = "\x1b[1;38;5;23m", .repeat = 3, .want = "\x1b[1;38;5;00023m" },
        .{ .escape = "\x1b[1;38;5;23m", .repeat = 12, .want = "\x1b[1;38;5;00000000000023m" },
        .{ .escape = "\x1b[1;38;5;23m", .repeat = 13, .want = null },
        .{ .escape = "\x1b[38;2;20;20;20m", .repeat = 10, .want = "\x1b[38;2;20;20;00020m" },
        // An open too long to restore pads up to `max_slot_escape_bytes`.
        .{ .escape = "\x1b[1;3;38;2;255;255;255;48;2;255;255;255m", .repeat = 9, .want = "\x1b[1;3;38;2;255;255;255;48;2;00255;255;255m" },
        .{ .escape = "\x1b[1;3;38;2;255;255;255;48;2;255;255;255m", .repeat = 10, .want = null },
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

test "padded forms of an escape stay distinct and the same color until the restore limit" {
    const alloc = std.testing.allocator;
    // A 19-byte truecolor open has room for five zeros, spread over its
    // three values in 55 ways; a 10-byte palette open for fourteen, one way
    // each.
    for ([_]struct { escape: []const u8, forms: usize }{
        .{ .escape = "\x1b[38;2;240;240;240m", .forms = 55 },
        .{ .escape = "\x1b[38;5;29m", .forms = 14 },
    }) |case| {
        var seen: [55][]u8 = undefined;
        var count: usize = 0;
        defer for (seen[0..count]) |value| alloc.free(value);
        for (1..case.forms + 1) |repeat| {
            const padded = (try zeroPaddedEscape(alloc, case.escape, repeat)).?;
            seen[count] = padded;
            count += 1;
            try std.testing.expect(padded.len <= max_restorable_open_bytes);
            const plain = try withoutPadding(alloc, padded);
            defer alloc.free(plain);
            try std.testing.expectEqualStrings(case.escape, plain);
            for (seen[0 .. count - 1]) |earlier| try std.testing.expect(!std.mem.eql(u8, earlier, padded));
        }
        try std.testing.expect(try zeroPaddedEscape(alloc, case.escape, case.forms + 1) == null);
    }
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

test "a set slot that quantizes onto inherited slots takes the next form no slot holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // #BCBCBC rounds to palette 250, which fx_dark gives three syntax slots
    // and system_notice_text, in the first four forms. By a count of
    // repeats, hint would take the second form, which number holds.
    const theme = try parse(alloc, "{ \"name\": \"probe-256\", \"colors\": { \"hint\": \"#BCBCBC\", \"dim\": \"#BCBCBC\" } }", .{ .truecolor = false });
    try std.testing.expectEqualStrings("\x1b[38;5;0000250m", theme.hint_style);
    try std.testing.expectEqualStrings("\x1b[38;5;00000250m", theme.dim_style);
    for (0..style_slot_count) |index| {
        const slot = styleSlot(theme, index);
        if (slot.len == 0) continue;
        for (0..index) |earlier| try std.testing.expect(!std.mem.eql(u8, styleSlot(theme, earlier), slot));
    }
    try std.testing.expectEqualStrings(fx_dark.system_notice_text_style, theme.system_notice_text_style);
    try std.testing.expectEqualStrings("\x1b[38;5;250m", theme.syntax.string_style);
    try std.testing.expectEqualStrings(fx_dark.syntax.constant_style, theme.syntax.constant_style);

    // #D0D0D0 rounds to palette 252, which fx_dark gives fourteen slots, in
    // every form within the restore limit: a set slot keeps the shared
    // escape.
    const full = try parse(alloc, "{ \"name\": \"probe-256\", \"colors\": { \"hint\": \"#D0D0D0\" } }", .{ .truecolor = false });
    try std.testing.expectEqualStrings("\x1b[38;5;252m", full.hint_style);
    try std.testing.expectEqualStrings(fx_dark.syntax.keyword_style, full.hint_style);
}

test "every shipped theme's slots fit the slot and restore byte limits in either color depth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (named_themes) |named| {
        for ([_]bool{ false, true }) |light| {
            for ([_]bool{ false, true }) |truecolor| {
                const theme = try parse(alloc, named.bytes(light), .{ .truecolor = truecolor });
                for (0..style_slot_count) |index| {
                    const slot = styleSlot(theme, index);
                    errdefer std.debug.print("{s} light={} truecolor={} slot {d}: {f}\n", .{ named.name, light, truecolor, index, std.ascii.hexEscape(slot, .lower) });
                    try std.testing.expect(slot.len <= max_slot_escape_bytes);
                    // A pacer restores a slot whose color has no background.
                    if (!sgrHasParam(slot, "48")) try std.testing.expect(slot.len <= max_restorable_open_bytes);
                }
            }
        }
    }
}

test "every slot a shipped theme sets has its own bytes in either color depth" {
    // The geist-light theme draws eleven set slots in palette 29 in 256
    // colors. With only three forms of a palette color, from the fourth on a
    // slot would keep another slot's bytes and a live switch would give it
    // that slot's new color.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (named_themes) |named| {
        for ([_]bool{ false, true }) |light| {
            for ([_]bool{ false, true }) |truecolor| {
                const theme = try parse(alloc, named.bytes(light), .{ .truecolor = truecolor });
                for (0..style_slot_count) |index| {
                    const slot = styleSlot(theme, index);
                    if (slot.len == 0) continue;
                    // Slots the file leaves to the builtin keep its bytes, so
                    // they share them only as the builtin's own slots do.
                    const inherited = std.mem.eql(u8, slot, styleSlot(builtin(light), index));
                    for (0..style_slot_count) |other| {
                        if (other == index or !std.mem.eql(u8, styleSlot(theme, other), slot)) continue;
                        errdefer std.debug.print("{s} light={} truecolor={}: slots {d} and {d} share {f}\n", .{ named.name, light, truecolor, index, other, std.ascii.hexEscape(slot, .lower) });
                        try std.testing.expect(inherited);
                        try std.testing.expectEqualStrings(slot, styleSlot(builtin(light), other));
                    }
                }
            }
        }
    }
    // The fourth slot in geist-light's palette 29, past the three forms a
    // palette color had: the color of the first, in bytes of its own.
    const geist_light = try parse(alloc, namedTheme("geist").?.bytes(true), .{ .truecolor = false });
    try std.testing.expectEqualStrings("\x1b[38;5;29m", geist_light.green_style);
    try std.testing.expectEqualStrings("\x1b[38;5;29m", try withoutPadding(alloc, geist_light.permission_auto_style));
    try std.testing.expect(!std.mem.eql(u8, geist_light.green_style, geist_light.permission_auto_style));
}

test "builtin themes pin the new slot bytes" {
    try std.testing.expectEqualStrings("\x1b[38;5;75m", fx_dark.link_style);
    try std.testing.expectEqualStrings("\x1b[38;5;25m", fx_light.link_style);
    // The split slots default to the keyword color so default rendering
    // draws as before the split.
    for ([_][]const u8{ fx_dark.syntax.function_style, fx_dark.syntax.variable_style, fx_dark.syntax.operator_style }) |style| {
        try expectSameColor(fx_dark.syntax.keyword_style, style);
    }
    for ([_][]const u8{ fx_light.syntax.function_style, fx_light.syntax.variable_style, fx_light.syntax.operator_style }) |style| {
        try expectSameColor(fx_light.syntax.keyword_style, style);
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

test "a theme report names every problem by its key, and the theme still loads when all are warnings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const camel = "{\"type\":\"dark\",\"palette\":\"#0b3d0b\",\"colors\":{\"statusLine\":\"#ff0000\",\"hint\":\"#00ff00\",\"dim\":{\"fg\":\"#888\",\"underline\":true}}}";

    // Loading ignores what it does not read, as before.
    const loaded = try parse(arena, camel, .{});
    try std.testing.expectEqualStrings("\x1b[38;2;0;255;0m", loaded.hint_style);

    var report: Report = .{ .arena = arena };
    _ = try parse(arena, camel, .{ .report = &report });
    try std.testing.expectEqual(@as(usize, 0), report.errorCount());
    var paths: [8][]const u8 = undefined;
    for (report.findings.items, 0..) |finding, i| {
        try std.testing.expectEqual(Issue.unknown_key, finding.issue);
        paths[i] = finding.path;
    }
    const found = paths[0..report.findings.items.len];
    try std.testing.expectEqual(@as(usize, 3), found.len);
    for ([_][]const u8{ "colors.statusLine", "colors.dim.underline", "palette" }) |want| {
        var seen = false;
        for (found) |path| seen = seen or std.mem.eql(u8, path, want);
        try std.testing.expect(seen);
    }
}

test "a theme's top-level background is one color, and a bad one is an error on its key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var clean: Report = .{ .arena = arena };
    const holly = try parse(arena, "{ \"type\": \"dark\", \"background\": \"#0B3D0B\" }", .{ .report = &clean });
    try std.testing.expectEqual(@as(usize, 0), clean.findings.items.len);
    try std.testing.expectEqual(Rgb{ .r = 0x0b, .g = 0x3d, .b = 0x0b }, holly.background.?);
    try std.testing.expect(fx_dark.background == null and fx_light.background == null);
    for (named_themes) |named| {
        try std.testing.expect((try parse(arena, named.bytes(false), .{})).background == null);
        try std.testing.expect((try parse(arena, named.bytes(true), .{})).background == null);
    }

    for ([_]struct { json: []const u8, value: ?[]const u8, issue: Issue }{
        .{ .json = "{ \"background\": \"red\" }", .value = "red", .issue = .not_a_plain_color },
        .{ .json = "{ \"background\": \"#0b3d0b80\" }", .value = "#0b3d0b80", .issue = .color_has_alpha },
        .{ .json = "{ \"background\": 5 }", .value = null, .issue = .not_a_plain_color },
        .{ .json = "{ \"background\": { \"fg\": \"#0b3d0b\" } }", .value = null, .issue = .not_a_plain_color },
    }) |case| {
        try std.testing.expectError(error.InvalidTheme, parse(arena, case.json, .{}));
        var report: Report = .{ .arena = arena };
        try std.testing.expectError(error.InvalidTheme, parse(arena, case.json, .{ .report = &report }));
        try std.testing.expectEqual(@as(usize, 1), report.findings.items.len);
        const finding = report.findings.items[0];
        try std.testing.expectEqualStrings("background", finding.path);
        try std.testing.expectEqual(case.issue, finding.issue);
        if (case.value) |value| try std.testing.expectEqualStrings(value, finding.value.?) else try std.testing.expect(finding.value == null);
    }
}

test "a theme report keeps every error, and the parse still fails" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad = "{\"type\":\"dim\",\"colors\":{\"divider\":\"red\",\"link\":\"#5AF8FF80\",\"foreground\":{\"fg\":\"#fff\",\"bold\":true},\"tag\":{\"bold\":\"yes\"}},\"syntax\":{\"keyword\":42}}";
    try std.testing.expectError(error.InvalidTheme, parse(arena, bad, .{}));

    var report: Report = .{ .arena = arena };
    try std.testing.expectError(error.InvalidTheme, parse(arena, bad, .{ .report = &report }));
    const Want = struct { path: []const u8, issue: Issue, value: ?[]const u8 = null };
    const wants = [_]Want{
        .{ .path = "type", .issue = .bad_type, .value = "dim" },
        .{ .path = "colors.divider", .issue = .not_a_color, .value = "red" },
        .{ .path = "colors.link", .issue = .color_has_alpha, .value = "#5AF8FF80" },
        .{ .path = "colors.foreground", .issue = .color_only },
        .{ .path = "colors.tag.bold", .issue = .bad_style_field },
        .{ .path = "syntax.keyword", .issue = .not_a_color },
    };
    try std.testing.expectEqual(wants.len, report.findings.items.len);
    for (wants) |want| {
        var seen = false;
        for (report.findings.items) |finding| {
            if (!std.mem.eql(u8, finding.path, want.path)) continue;
            try std.testing.expectEqual(want.issue, finding.issue);
            if (want.value) |value| try std.testing.expectEqualStrings(value, finding.value.?);
            seen = true;
        }
        try std.testing.expect(seen);
    }

    var not_json: Report = .{ .arena = arena };
    try std.testing.expectError(error.InvalidTheme, parse(arena, "{ \"colors\": ", .{ .report = &not_json }));
    try std.testing.expectEqual(Issue.not_json, not_json.findings.items[0].issue);
    try std.testing.expectEqualStrings("", not_json.findings.items[0].path);
}

test "a theme report holds at most max_findings and counts the rest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var json: std.Io.Writer.Allocating = .init(arena);
    try json.writer.writeAll("{\"colors\":{");
    for (0..Report.max_findings + 5) |i| {
        if (i > 0) try json.writer.writeByte(',');
        try json.writer.print("\"slot_{d}\":\"#fff\"", .{i});
    }
    try json.writer.writeAll("}}");
    var report: Report = .{ .arena = arena };
    _ = try parse(arena, json.written(), .{ .report = &report });
    try std.testing.expectEqual(Report.max_findings, report.findings.items.len);
    try std.testing.expectEqual(@as(usize, 5), report.left_out);
}

test "the color slots are the style fields a theme sets, and no derived one" {
    for ([_][]const u8{ "statusline", "accent", "inline_code", "heading", "agent_6", "foreground", "diff_added_marker", "diff_removed_word" }) |name| {
        try std.testing.expect(isColorSlot(name));
    }
    for ([_][]const u8{ "name", "light", "statusline_style", "diff_added_marker_truecolor", "diff_removed_marker_fallback", "syntax", "palette_only" }) |name| {
        try std.testing.expect(!isColorSlot(name));
    }
    // Every slot a VS Code theme maps to is one a file may set too.
    for (vscode_slot_map) |mapping| try std.testing.expect(isColorSlot(mapping.key));
}

test "a theme file loads the same with and without a report on fuzzed bytes" {
    const seeds = @import("fuzz_seed").slices(.{
        "{\"type\":\"dark\",\"colors\":{\"hint\":\"#00ff00\"}}",
        "{\"type\":\"dark\",\"colors\":{\"statusLine\":\"#f00\",\"divider\":\"red\",\"accentColor\":7}}",
        "{\"type\":\"light\",\"syntax\":{\"comment\":{\"fg\":\"#888\",\"italic\":true},\"nope\":1}}",
        "{\"type\":\"dark\",\"syntax\":false,\"colors\":{\"agent_1\":{\"fg\":\"#123\",\"bold\":\"yes\"}}}",
        "{\"colors\":{\"editor.background\":\"#000000\"},\"tokenColors\":[]}",
        "{\"type\":\"bogus\",\"tokenColors\":[]}",
        "[1,2]",
        "{",
    });
    try std.testing.fuzz({}, fuzzThemeParse, .{ .corpus = &(seeds ++ @import("fuzz_corpus").theme_parse.*) });
}

test "every saved input of the theme_parse fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").theme_parse, theme_parse_buffer_bytes);
}

/// The most bytes of a theme file that `fuzzThemeParse` reads. A saved
/// input past it reads as empty.
const theme_parse_buffer_bytes = 2048;

/// A report only records what a parse finds: a file loads with one exactly
/// when it loads without one, a reported error always fails the load, and
/// the report keeps at most `Report.max_findings`.
fn fuzzThemeParse(_: void, smith: *std.testing.Smith) !void {
    var buffer: [theme_parse_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..smith.slice(&buffer)];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const loads_plain = if (parse(arena, bytes, .{})) |_| true else |err| switch (err) {
        error.InvalidTheme => false,
        error.OutOfMemory => return err,
    };
    var report: Report = .{ .arena = arena };
    const loads_reported = if (parse(arena, bytes, .{ .report = &report })) |_| true else |err| switch (err) {
        error.InvalidTheme => false,
        error.OutOfMemory => return err,
    };
    try std.testing.expectEqual(loads_plain, loads_reported);
    // A file loads exactly when its report holds no error, so every
    // failure says where.
    try std.testing.expectEqual(report.errorCount() == 0, loads_reported);
    try std.testing.expect(report.findings.items.len <= Report.max_findings);
}

test "a VS Code theme with a type fx can't read reports it on its key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "{\"type\":\"bogus\",\"tokenColors\":[]}", "{\"type\":123,\"colors\":{\"editor.background\":\"#000\"}}" }) |bytes| {
        var report: Report = .{ .arena = arena };
        try std.testing.expectError(error.InvalidTheme, parse(arena, bytes, .{ .report = &report }));
        try std.testing.expectEqual(@as(usize, 1), report.errorCount());
        try std.testing.expectEqualStrings("type", report.findings.items[0].path);
        try std.testing.expectEqual(Issue.bad_type, report.findings.items[0].issue);
    }
}

pub const TestSync = if (@import("builtin").is_test) struct {
    const io = @import("io.zig");
    pub const resetTrace = debug_trace.resetForTest;
    const escapes = [8][]const u8{
        "\x1b[31m",         "\x1b[1;32m",         "\x1b[3;1;33m",         "\x1b[4;34;1;7m",
        "\x1b[7;35;1;3;4m", "\x1b[9;36;1;3;4;7m", "\x1b[38;5;200;1;3;4m", "\x1b[38;2;99;88;77;1;3;4;7m",
    };
    const Latch = struct {
        ready: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),
        count: std.atomic.Value(usize) = .init(0),
    };

    pub fn makeTheme(comptime T: type, v: usize, offset: usize) T {
        return switch (@typeInfo(T)) {
            .pointer => escapes[(v + offset) % escapes.len],
            .bool => (v & 1) != 0,
            .optional => .{ .r = @intCast(v * 20 + 1), .g = @intCast(v * 10 + 2), .b = @intCast(v + 3) },
            .@"struct" => |info| blk: {
                var out: T = undefined;
                inline for (info.field_names, 0..) |name, fi| {
                    @field(out, name) = makeTheme(@FieldType(T, name), v, offset + fi);
                }
                break :blk out;
            },
            else => @compileError(@typeName(T)),
        };
    }

    pub fn runFlips(
        pool: []const Theme,
        apply: *const fn (Theme) void,
        seed: ?u64,
        ctx: anytype,
        need_mask: u8,
        comptime step: anytype,
    ) !void {
        const Writer = struct {
            fn run(l: *Latch, f: *const fn (Theme) void, ts: []const Theme, s: ?u64) void {
                var prng = if (s) |v| std.Random.DefaultPrng.init(v) else null;
                f(ts[0]);
                l.ready.store(true, .release);
                var i: usize = 1;
                while (!l.stop.load(.acquire)) : (i += 1) {
                    f(ts[if (prng) |*p| p.random().uintLessThan(usize, ts.len) else i % ts.len]);
                    _ = l.count.fetchAdd(1, .release);
                }
            }
        };
        var latch: Latch = .{};
        var task = try std.testing.io.concurrent(Writer.run, .{ &latch, apply, pool, seed });
        defer {
            latch.stop.store(true, .release);
            task.await(std.testing.io);
        }
        while (!latch.ready.load(.acquire)) std.atomic.spinLoopHint();
        var seen: u8 = 0;
        var iters: usize = 0;
        while (iters < 2_000_000 and
            (iters < 20_000 or (seen & need_mask) != need_mask or latch.count.load(.acquire) < 2)) : (iters += 1)
        {
            const bit = step(ctx);
            if (bit == 0) return error.TornSnapshot;
            seen |= bit;
            if (iters % 4096 == 0) std.Thread.yield() catch {};
        }
        try std.testing.expect(latch.count.load(.acquire) >= 2 and (seen & need_mask) == need_mask);
    }

    pub fn verifyTrace(
        pool: []const Theme,
        apply: *const fn (Theme) void,
        comptime read_fn: anytype,
        writes: usize,
        pub_event: []const u8,
        read_event: []const u8,
    ) !void {
        const alloc = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
        defer alloc.free(path);
        resetTrace();
        defer resetTrace();
        try debug_trace.configureForTestWithScopes(alloc, path, "theme");

        const Reader = struct {
            fn run(l: *Latch) void {
                l.ready.store(true, .release);
                while (!l.stop.load(.acquire)) {
                    _ = read_fn();
                    _ = l.count.fetchAdd(1, .release);
                    std.Thread.yield() catch {};
                }
            }
        };
        var latch: Latch = .{};
        var joined = false;
        var task = try std.testing.io.concurrent(Reader.run, .{&latch});
        defer if (!joined) {
            latch.stop.store(true, .release);
            task.await(std.testing.io);
        };
        while (!latch.ready.load(.acquire)) std.atomic.spinLoopHint();
        for (0..writes) |i| {
            apply(pool[i % pool.len]);
            if (i % @max(1, writes / 4) == 0) {
                const before = latch.count.load(.acquire);
                while (latch.count.load(.acquire) == before) std.Thread.yield() catch {};
            }
        }
        latch.stop.store(true, .release);
        task.await(std.testing.io);
        joined = true;
        resetTrace();

        const bytes = try std.Io.Dir.cwd().readFileAlloc(io.getIo(), path, alloc, .limited(64 * 1024));
        defer alloc.free(bytes);
        var pub_count: usize = 0;
        var first_pub: u32 = 0;
        var last_pub: u32 = 0;
        var min_read: u32 = std.math.maxInt(u32);
        var max_read: u32 = 0;
        var seen: std.AutoHashMap(u32, void) = .init(alloc);
        defer seen.deinit();
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, "sync=none") != null) return error.UnsyncedTrace;
            const is_pub = std.mem.find(u8, line, pub_event) != null;
            if (!is_pub and std.mem.find(u8, line, read_event) == null) continue;
            try std.testing.expect(std.mem.find(u8, line, " v=1 ") != null);
            try std.testing.expect(std.mem.find(u8, line, " sync=mutex ") != null);
            const gen_pos = (std.mem.find(u8, line, " gen=") orelse return error.MissingGen) + 5;
            const gen = try std.fmt.parseInt(u32, std.mem.sliceTo(line[gen_pos..], ' '), 10);
            if (is_pub) {
                try std.testing.expect(pub_count == 0 or gen == last_pub +% 1);
                if (pub_count == 0) first_pub = gen;
                last_pub = gen;
                pub_count += 1;
            } else {
                try std.testing.expect(try seen.fetchPut(gen, {}) == null);
                min_read = @min(min_read, gen);
                max_read = @max(max_read, gen);
            }
        }
        try std.testing.expectEqual(writes, pub_count);
        try std.testing.expect(seen.count() >= 2 and first_pub > 0);
        try std.testing.expect(min_read +| 1 >= first_pub and max_read <= last_pub);
    }
} else struct {};

test "concurrent seeded theme pool stays coherent and traces sync" {
    var applied: AppliedThemes = .{};
    defer applied.deinit();
    const saved = current();
    defer activate(saved);
    TestSync.resetTrace();
    defer TestSync.resetTrace();

    var pool: [8]Theme = undefined;
    for (0..pool.len) |i| {
        const base = TestSync.makeTheme(Theme, i, 0);
        pool[i] = if (i < 4) base else try applied.keep(std.testing.allocator, base);
    }
    const step = struct {
        fn run(ps: *const [8]Theme) u8 {
            const snap = current();
            for (ps, 0..) |candidate, idx| {
                if (std.meta.eql(snap, candidate) and deepEql(Theme, snap, candidate)) {
                    return if (idx < 4) 1 else 2;
                }
            }
            return 0;
        }
    }.run;
    try TestSync.runFlips(&pool, &activate, 0x5f3759df, &pool, 0b11, step);
    try TestSync.verifyTrace(&pool, &activate, current, 24, "event=theme.activate ", "event=theme.snapshot.read ");
}
