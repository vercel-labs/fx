// Renders submitted user turns and owns their row collection and wrapping.
const std = @import("std");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const link_rows = @import("../../core/shared/link_rows.zig");
const display_width = @import("../../core/shared/display_width.zig");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const image_attachments = @import("../../core/images/image_attachments.zig");
const visual_layout = @import("../input/visual_layout.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

const shared_theme = @import("../../core/shared/theme.zig");

const reset_style = "\x1b[0m";
const prompt_text_style = "\x1b[1m";
const erase_cells_format = "\x1b[{d}X";
const default_background_style = "\x1b[49m";
/// The terminal's own text color and background, for text that leaves a
/// fill which set a text color of its own.
const default_colors_style = "\x1b[39;49m";
const user_turn_rail = "┃";
const parent_turn_rail = "┇";
const osc8_prefix = "\x1b]8;;";
const osc8_terminator = "\x1b\\";
const osc8_close = osc8_prefix ++ osc8_terminator;

// The fill behind a sent message's text, for terminals without truecolor.
const dark_fill_fallback = "\x1b[48;5;236m";
const light_fill_fallback = "\x1b[48;5;255m";
// Without the terminal's background color, fx only guesses its side, so the
// gray brings its own text color: the text stays readable when the guess is
// wrong, such as FX_THEME=dark in a light terminal.
const guessed_dark_fill = dark_fill_fallback ++ "\x1b[38;5;255m";
const guessed_light_fill = light_fill_fallback ++ "\x1b[38;5;235m";
// How far the truecolor fill moves from the terminal's own background:
// toward white on a dark background, toward black on a light one.
const dark_tint_percent: u16 = 8;
const light_tint_percent: u16 = 5;
const fill_style_capacity = @max("\x1b[48;2;255;255;255m".len, guessed_dark_fill.len, guessed_light_fill.len);

/// The colors of a sent message's card. The main thread replaces them on a
/// theme or setting change while the Ctrl+O worker builds cards on its own
/// thread, so both go through `styles_mutex`, and each build works from one
/// copy.
const CardStyles = struct {
    marker: []const u8,
    accent: []const u8,
    rail: []const u8 = user_turn_rail,
    sender_dot: []const u8 = shared_theme.fx_dark.accent_style,
    sender_label: []const u8 = shared_theme.fx_dark.dim_style,
    sender_name: []const u8 = shared_theme.fx_dark.system_notice_text_style,
    /// The `message_background` setting. Off draws the card as it was
    /// before the fill: the rail and the text, with no fill bytes at all.
    filled: bool = false,
    /// Whether the fill sets a text color of its own, as a guessed fill does.
    /// Text that leaves the fill must then take the terminal's color back.
    fill_sets_foreground: bool = false,
    /// The theme uses only the terminal's own colors, so it draws no fill.
    palette_only: bool = false,
    /// Changes with every change to these styles, so a cache of drawn
    /// cards can tell that they are stale.
    generation: u32 = 0,
    fill_buf: [fill_style_capacity]u8,
    fill_len: usize,

    fn init(marker: []const u8, accent: []const u8, fill_style: []const u8) CardStyles {
        var styles: CardStyles = .{ .marker = marker, .accent = accent, .fill_buf = undefined, .fill_len = fill_style.len };
        @memcpy(styles.fill_buf[0..fill_style.len], fill_style);
        return styles;
    }

    fn fill(self: *const CardStyles) []const u8 {
        if (!self.filled) return "";
        return self.fill_buf[0..self.fill_len];
    }
};

var styles_mutex: std.Io.Mutex = .init;
var active_styles: CardStyles = .init(
    shared_theme.fx_dark.user_card_marker_style,
    shared_theme.fx_dark.user_card_accent_style,
    dark_fill_fallback,
);

pub fn setStyle(light: bool, terminal_bg: ?Rgb) void {
    applyTheme(shared_theme.builtin(light), terminal_bg, true);
}

pub fn applyTheme(theme: shared_theme.Theme, terminal_bg: ?Rgb, truecolor: bool) void {
    var fill_buf: [fill_style_capacity]u8 = undefined;
    var styles: CardStyles = .init(
        theme.user_card_marker_style,
        theme.user_card_accent_style,
        cardFillStyle(theme.light, terminal_bg, truecolor, &fill_buf),
    );
    // Only a guessed fill sets a text color; the others leave the text as
    // the terminal draws it.
    styles.fill_sets_foreground = terminal_bg == null;
    styles.palette_only = theme.palette_only;
    styles.sender_dot = theme.accent_style;
    styles.sender_label = theme.dim_style;
    styles.sender_name = theme.system_notice_text_style;
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    const filled = active_styles.filled;
    const generation = active_styles.generation;
    active_styles = styles;
    active_styles.filled = filled;
    active_styles.generation = generation +% 1;
}

pub fn setFillEnabled(enabled: bool) void {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    if (active_styles.filled == enabled) return;
    active_styles.filled = enabled;
    active_styles.generation +%= 1;
}

/// Changes whenever the card's styles change.
pub fn stylesGeneration() u32 {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    return active_styles.generation;
}

pub fn fillEnabled() bool {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    return active_styles.filled;
}

/// One copy of the styles for a card build. NO_COLOR draws no fill even
/// with the setting on, so the card's bytes match a card without it.
fn currentStyles() CardStyles {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    var styles = active_styles;
    if (!vt_emulator.colors_enabled or styles.palette_only) styles.filled = false;
    return styles;
}

pub fn promptMarkerStyle() []const u8 {
    return currentStyles().marker;
}

/// The escape that fills a sent message's text: the terminal background
/// tinted a little in truecolor, or a fixed gray. With a background color the
/// theme is on its side, since a named theme resolves to the side the
/// terminal reports. Returns a slice of `buf` or of a constant.
fn cardFillStyle(
    light: bool,
    terminal_bg: ?Rgb,
    truecolor: bool,
    buf: *[fill_style_capacity]u8,
) []const u8 {
    const bg = terminal_bg orelse return if (light) guessed_light_fill else guessed_dark_fill;
    const fallback = if (light) light_fill_fallback else dark_fill_fallback;
    if (!truecolor) return fallback;
    const target: u8 = if (light) 0 else 255;
    const percent = if (light) light_tint_percent else dark_tint_percent;
    var writer: std.Io.Writer = .fixed(buf);
    writer.print("\x1b[48;2;{d};{d};{d}m", .{
        tintChannel(bg.r, target, percent),
        tintChannel(bg.g, target, percent),
        tintChannel(bg.b, target, percent),
    }) catch return fallback;
    return writer.buffered();
}

/// The escape the fill behind a sent message's text uses now, or "" when
/// cards draw no fill. Returns a slice of `buf`.
pub fn activeFillStyle(buf: *[fill_style_capacity]u8) []const u8 {
    const fill = currentStyles().fill();
    @memcpy(buf[0..fill.len], fill);
    return buf[0..fill.len];
}

/// The escape the fill would use under `theme` on a terminal whose
/// background is `terminal_bg`, as `applyTheme` would set it, or "" when
/// cards would draw no fill. Changes nothing. Returns a slice of `buf` or of
/// a constant.
pub fn fillStyleFor(theme: shared_theme.Theme, terminal_bg: ?Rgb, truecolor: bool, buf: *[fill_style_capacity]u8) []const u8 {
    if (!fillEnabled() or !vt_emulator.colors_enabled or theme.palette_only) return "";
    return cardFillStyle(theme.light, terminal_bg, truecolor, buf);
}

/// The most bytes a fill escape takes, for the buffers the two above write.
pub const fill_style_bytes = fill_style_capacity;

fn tintChannel(value: u8, target: u8, percent: u16) u8 {
    const kept: u16 = 100 - percent;
    return @intCast((@as(u16, value) * kept + @as(u16, target) * percent) / 100);
}

/// The columns a message's text may use: from the column after the rail's
/// space to the screen's last column, or, with the fill, to the column where
/// the fill ends, so that no character lands in the column the fill leaves
/// clear. Zero when the screen is too narrow for a text column.
fn cardTextWidth(cols: u16, filled: bool) usize {
    const last_text_column = if (filled) cols -| fill_edge_columns else cols;
    return if (last_text_column >= text_start_column) last_text_column - text_start_column + 1 else 0;
}

/// The columns the fill leaves on the terminal's background at each side of
/// a row: the rail's on the left, and the same count before the right edge.
const fill_edge_columns: u16 = 1;

/// Ends a card row. With the fill, the blank cells up to the fill's last
/// column take the fill's color by an erase that keeps the cursor still, and
/// text in a column past it takes the terminal's own colors back. The text
/// stays where it wraps.
fn emitRow(writer: *std.Io.Writer, content: []const u8, cols: u16, styles: *const CardStyles) !void {
    if (!styles.filled) {
        try writer.writeAll(content);
    } else {
        const fill_end = cols - fill_edge_columns;
        const width = display_width.visibleWidthIgnoringAnsi(content);
        if (width <= fill_end) {
            try writer.writeAll(content);
            if (width < fill_end) try writer.print(erase_cells_format, .{fill_end - width});
        } else {
            // The sequences right before the first character past the fill
            // are for it, so they come after the switch to the terminal's
            // colors, as at a row's cut (`hardCutEnd`). The fill among them,
            // which ends a skill token, stays before the switch: after it,
            // it would bring the fill back on the character.
            const prefix_len = display_width.prefixByWidthIgnoringAnsi(content, fill_end).len;
            var cut = hardCutEnd(content, prefix_len);
            const fill = styles.fill();
            if (fill.len > 0) {
                if (std.mem.findLast(u8, content[cut..prefix_len], fill)) |at| cut += at + fill.len;
            }
            try writer.writeAll(content[0..cut]);
            try writer.writeAll(if (styles.fill_sets_foreground) default_colors_style else default_background_style);
            try writer.writeAll(content[cut..]);
        }
    }
    try writer.writeAll(reset_style);
    try writer.writeByte('\n');
}

fn isBreakSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

/// The last space or tab in `slice` that is not part of a sequence, such as
/// a space in an OSC 8 URL or the last byte of `ESC` and a tab.
fn lastSpaceIn(slice: []const u8) ?usize {
    var last: ?usize = null;
    var i: usize = 0;
    while (i < slice.len) {
        if (slice[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(slice, i);
            continue;
        }
        if (isBreakSpace(slice[i])) last = i;
        i += @max(display_width.displayUnitAt(slice, i).byte_len, 1);
    }
    return last;
}

/// Whether `slice` draws anything but spaces and tabs.
fn hasVisibleText(slice: []const u8) bool {
    var i: usize = 0;
    while (i < slice.len) {
        if (slice[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(slice, i);
            continue;
        }
        if (!isBreakSpace(slice[i])) return true;
        i += 1;
    }
    return false;
}

// Returns display-safe keep and skip boundaries, preferring whitespace. A
// zero `keep_bytes` with a nonzero `skip_bytes` is whitespace at a wrap
// point, which draws no row.
const WrapCut = struct { keep_bytes: usize, skip_bytes: usize };

fn wrapCut(text: []const u8, row_budget: usize) WrapCut {
    if (row_budget == 0) return .{ .keep_bytes = 0, .skip_bytes = 0 };
    const prefix = display_width.prefixByWidthIgnoringAnsi(text, row_budget);
    if (prefix.len == text.len) return .{ .keep_bytes = prefix.len, .skip_bytes = prefix.len };

    // The space right after the row's last column is a break too, so a word
    // that ends in that column stays on the row. A break with only spaces
    // before it, inside a line's indentation, would leave them alone on a
    // row, so the row is cut instead.
    const space = if (isBreakSpace(text[prefix.len])) prefix.len else lastSpaceIn(prefix);
    if (space) |sp| {
        // The row ends at its last word: the spaces before the break stay
        // off it too.
        const kept = display_width.withoutSpacesAtEnd(text[0..sp]);
        if (hasVisibleText(text[0..sp])) return .{ .keep_bytes = kept.len, .skip_bytes = sp + 1 };
    }

    // Force one display unit, with the sequences before it, when no break
    // point fits so the loop advances. A row that starts with the sequences
    // before a character wider than it holds only them in its prefix.
    var first: usize = 0;
    while (first < text.len and text[first] == 0x1b) {
        first = display_width.ansiSequenceEnd(text, first);
    }
    if (first >= prefix.len) {
        const unit = display_width.displayUnitAt(text, first);
        if (unit.byte_len == 0) return .{ .keep_bytes = 0, .skip_bytes = text.len };
        return .{ .keep_bytes = first + unit.byte_len, .skip_bytes = first + unit.byte_len };
    }
    // An indentation wider than the row is a wrap point itself. The
    // sequences after it are for the character that does not fit, so they
    // start the next row with it.
    if (!hasVisibleText(prefix)) return .{ .keep_bytes = 0, .skip_bytes = hardCutEnd(text, prefix.len) };
    const end = hardCutEnd(text, prefix.len);
    return .{ .keep_bytes = end, .skip_bytes = end };
}

/// Where a row cut inside a word ends, for a cut at `prefix_len`, the end of
/// `prefixByWidthIgnoringAnsi`: the sequences right before the character
/// that does not fit go to the next row with it, so a skill token's color or
/// a badge's link that opens for it starts that row and does not end this
/// one. The link closes among them end the text before the cut, so they stay
/// on this row. A zero-width mark after the sequences marks the character
/// before them, so it keeps them on this row too.
fn hardCutEnd(text: []const u8, prefix_len: usize) usize {
    var index: usize = 0;
    var sequences_start: ?usize = null;
    while (index < prefix_len) {
        if (text[index] == 0x1b) {
            if (sequences_start == null) sequences_start = index;
            index = display_width.ansiSequenceEnd(text, index);
            continue;
        }
        sequences_start = null;
        index += display_width.displayUnitAt(text, index).byte_len;
    }
    var end = sequences_start orelse return prefix_len;
    while (end < prefix_len) {
        const sequence_end = display_width.ansiSequenceEnd(text, end);
        if (sequence_end <= end or sequence_end > prefix_len or !link_rows.isLinkClose(text[end..sequence_end])) break;
        end = sequence_end;
    }
    return end;
}

pub fn buildUserPromptCard(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
) ![]u8 {
    return buildUserPromptCardWithSkillTokens(alloc, text, images, cols, &.{});
}

pub fn buildUserPromptCardWithSkillTokens(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinks(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        false,
    );
}

pub fn buildTranscriptPromptCard(
    alloc: std.mem.Allocator,
    user: types.UserTurn,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        user.text,
        user.images,
        cols,
        skill_tokens,
        true,
        checkpoint,
        null,
        if (user.author == .parent) user.sender_name orelse "parent agent" else null,
    );
}

pub fn buildUserPromptCardWithSkillTokensForTerminalPresentation(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        true,
        checkpoint,
        null,
        null,
    );
}

pub fn buildUserPromptCardTailForTerminalPresentationInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    max_rows: usize,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    // The pending-frame path retains only the newest rows that fit its current
    // transcript band; canonical formatting remains shared with ordinary turns.
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        true,
        checkpoint,
        max_rows,
        null,
    );
}

fn buildUserPromptCardWithSkillTokensAndLinks(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    linked_images: bool,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        linked_images,
        null,
        null,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn buildUserPromptCardWithSkillTokensAndLinksInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    linked_images: bool,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    max_rows: ?usize,
    sender: ?[]const u8,
) ![]u8 {
    var styles = currentStyles();
    if (sender != null) styles.rail = parent_turn_rail;
    // The fill leaves one clear column on each side of the text, so it needs
    // a screen wide enough for a text column between them. A narrower screen
    // draws the card without it, exactly as it draws with the setting off.
    if (cardTextWidth(cols, true) == 0) styles.filled = false;
    const window = cardTextWidth(cols, styles.filled);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    if (window == 0) {
        try build_checkpoint.consume(checkpoint, text.len +| images.len);
        return out.toOwnedSlice();
    }
    if (text.len == 0 and images.len == 0) {
        return out.toOwnedSlice();
    }

    // A prompt can carry another agent's words, such as a parent's task for
    // a subagent, so its own control bytes show as escapes instead of
    // reaching the terminal.
    const safe = try terminalSafePrompt(alloc, text, skill_tokens);
    defer safe.deinit(alloc);
    const token_text = if (safe.tokens.len > 0)
        try renderSkillTokensForCard(alloc, safe.text, safe.tokens, &styles)
    else
        safe.text;
    defer if (safe.tokens.len > 0) alloc.free(token_text);

    var expanded_buf: std.Io.Writer.Allocating = .init(alloc);
    defer expanded_buf.deinit();
    if (images.len > 0) {
        _ = if (linked_images)
            try image_attachments.expandPlaceholdersWithLinkedBadges(
                alloc,
                &expanded_buf.writer,
                token_text,
                images,
                null,
            )
        else
            try image_attachments.expandPlaceholdersWithBadges(
                alloc,
                &expanded_buf.writer,
                token_text,
                images,
                null,
            );
    } else {
        try expanded_buf.writer.writeAll(token_text);
    }
    const display_text = expanded_buf.written();

    var rows: std.ArrayList([]const u8) = .empty;
    defer {
        for (rows.items) |r| alloc.free(r);
        rows.deinit(alloc);
    }

    var row_buf: std.Io.Writer.Allocating = .init(alloc);
    defer row_buf.deinit();

    try collectLogicalLinesWithFirstPrefix(
        alloc,
        &rows,
        &row_buf,
        display_text,
        cols,
        window,
        &styles,
        checkpoint,
        max_rows,
    );

    if (sender) |name| try writeSenderHeading(&out.writer, cols, &styles, name);
    for (rows.items) |content| {
        try emitRow(&out.writer, content, cols, &styles);
    }

    return out.toOwnedSlice();
}

fn writeSenderHeading(writer: *std.Io.Writer, cols: u16, styles: *const CardStyles, name: []const u8) !void {
    const label = " sent by ";
    if (cols <= 1 + label.len) return;
    var safe_buf: [256]u8 = undefined;
    const safe = text_utils.writeTerminalSafePrefix(&safe_buf, if (name.len > 0) name else "parent agent");
    const width = cols - 1 - label.len;
    const clipped = safe.len < name.len or display_width.visibleWidthIgnoringAnsi(safe) > width;
    const prefix = display_width.prefixByWidth(safe, width - @intFromBool(clipped));
    try writer.print("{s}●{s}{s}{s}{s}{s}{s}{s}{s}\n", .{
        styles.sender_dot,  reset_style, styles.sender_label, label, reset_style,
        styles.sender_name, prefix,
        if (clipped) "…" else "",
        reset_style,
    });
}

/// A prompt's text ready to draw, with its skill tokens moved to match.
const SafePrompt = struct {
    text: []const u8,
    tokens: []const visual_layout.SkillTokenSpan,
    owned: bool = false,

    fn deinit(self: SafePrompt, alloc: std.mem.Allocator) void {
        if (!self.owned) return;
        alloc.free(self.text);
        alloc.free(self.tokens);
    }
};

/// `text` with every control byte but line breaks and tabs shown as its
/// escape, by `text_utils.appendTerminalSafeText`, and each of `tokens`
/// moved onto the same characters. Borrows both when nothing needs escaping.
fn terminalSafePrompt(
    alloc: std.mem.Allocator,
    text: []const u8,
    tokens: []const visual_layout.SkillTokenSpan,
) !SafePrompt {
    if (text_utils.isTerminalSafeText(text)) return .{ .text = text, .tokens = tokens };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const moved = try alloc.alloc(visual_layout.SkillTokenSpan, tokens.len);
    errdefer alloc.free(moved);
    var pos: usize = 0;
    for (tokens, moved) |token, *slot| {
        slot.* = token;
        // renderSkillTokensForCard skips a span out of order or out of
        // range; an empty span keeps it skipped.
        if (token.raw_start < pos or token.raw_end > text.len or token.raw_start >= token.raw_end) {
            slot.raw_start = 0;
            slot.raw_end = 0;
            continue;
        }
        try text_utils.appendTerminalSafeText(alloc, &out, text[pos..token.raw_start]);
        slot.raw_start = out.items.len;
        try text_utils.appendTerminalSafeText(alloc, &out, text[token.raw_start..token.raw_end]);
        slot.raw_end = out.items.len;
        pos = token.raw_end;
    }
    try text_utils.appendTerminalSafeText(alloc, &out, text[pos..]);
    return .{ .text = try out.toOwnedSlice(alloc), .tokens = moved, .owned = true };
}

fn renderSkillTokensForCard(
    alloc: std.mem.Allocator,
    text: []const u8,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    styles: *const CardStyles,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var pos: usize = 0;
    for (skill_tokens) |token| {
        if (token.raw_start < pos or token.raw_end > text.len or token.raw_start >= token.raw_end) continue;
        if (token.name.len == 0) continue;

        try out.writer.writeAll(text[pos..token.raw_start]);
        try out.writer.writeAll(styles.accent);
        try out.writer.writeAll(token.name);
        try out.writer.writeAll(reset_style);
        try out.writer.writeAll(styles.fill());
        try out.writer.writeAll(prompt_text_style);
        pos = token.raw_end;
    }
    try out.writer.writeAll(text[pos..]);
    return try out.toOwnedSlice();
}

// Dupes `content` into the row list.
fn appendRow(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    content: []const u8,
) !void {
    const dup = try alloc.dupe(u8, content);
    errdefer alloc.free(dup);
    try rows.append(alloc, dup);
}

fn appendVisibleRow(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    content: []const u8,
    max_rows: ?usize,
) !void {
    if (max_rows) |limit| {
        if (limit == 0) return;
        if (rows.items.len == limit) {
            alloc.free(rows.orderedRemove(0));
        }
    }
    try appendRow(alloc, rows, content);
}

// The rail keeps the terminal's own background; the fill starts at the
// column right after it.
fn writeRowPrefix(writer: *std.Io.Writer, styles: *const CardStyles) !void {
    try writer.writeAll(styles.marker);
    try writer.writeAll(styles.rail);
    try writer.writeAll(reset_style);
    try writer.writeAll(styles.fill());
    try writer.writeByte(' ');
    try writer.writeAll(prompt_text_style);
}

/// The column where a card row's text starts, after the rail and its space.
const text_start_column: u16 = 3;

/// One card row of a line that has tabs, with each tab as the spaces a
/// terminal skips to its next tab stop. A terminal leaves the cells a tab
/// skips unpainted, so a raw tab leaves a gap in the fill, and `emitRow`
/// could not count its width.
const TabExpandedRow = struct {
    text: std.ArrayList(u8) = .empty,
    /// For each byte of `text`, how many bytes of the line it ends.
    line_ends: std.ArrayList(usize) = .empty,
    /// How many bytes of the line `text` covers.
    line_bytes: usize = 0,

    fn deinit(self: *TabExpandedRow, alloc: std.mem.Allocator) void {
        self.text.deinit(alloc);
        self.line_ends.deinit(alloc);
    }

    /// Expands the start of `line` up to one display unit past `window`
    /// columns, so `wrapCut` sees where the row must break. A tab at a full
    /// row is one space past it, the row's wrap point. Returns the text; it
    /// lives until the next call.
    fn expand(self: *TabExpandedRow, alloc: std.mem.Allocator, line: []const u8, window: usize, cols: u16) ![]const u8 {
        self.text.clearRetainingCapacity();
        self.line_ends.clearRetainingCapacity();
        var width: usize = 0;
        var index: usize = 0;
        while (index < line.len and width <= window) {
            if (line[index] == 0x1b) {
                const end = display_width.ansiSequenceEnd(line, index);
                try self.append(alloc, line[index..end], end);
                index = end;
                continue;
            }
            if (line[index] == '\t') {
                if (width >= window) {
                    // The row is full, so the tab is whitespace at the wrap
                    // point. It stays one space past the row, so `wrapCut`
                    // breaks there as it breaks at a space: after text the
                    // tab ends the row, and after only indentation no row is
                    // drawn. The next row starts with the text after it.
                    try self.append(alloc, " ", index + 1);
                    self.line_bytes = index + 1;
                    return self.text.items;
                }
                // `width < window` keeps the column inside the screen.
                const column: u16 = @intCast(text_start_column + width);
                // A tab that starts in the last column the row can fill
                // covers no column of this row, since the tab stops stop at
                // the right margin. It stays one space, so the row still
                // breaks at the tab as it does without the fill.
                const advance = @max(1, display_width.nextTabStopColumn(column, cols) - column);
                for (0..advance) |_| try self.append(alloc, " ", index + 1);
                width += advance;
                index += 1;
                continue;
            }
            const unit = display_width.displayUnitAt(line, index);
            try self.append(alloc, line[index .. index + unit.byte_len], index + unit.byte_len);
            width += unit.cell_width;
            index += unit.byte_len;
        }
        self.line_bytes = index;
        return self.text.items;
    }

    fn append(self: *TabExpandedRow, alloc: std.mem.Allocator, bytes: []const u8, line_end: usize) !void {
        try self.text.appendSlice(alloc, bytes);
        try self.line_ends.appendNTimes(alloc, line_end, bytes.len);
    }

    /// How many bytes of the line the first `text_bytes` bytes of `text`
    /// cover. A cut inside a tab's spaces takes the whole tab.
    fn lineBytesFor(self: *const TabExpandedRow, text_bytes: usize) usize {
        if (text_bytes == self.text.items.len) return self.line_bytes;
        if (text_bytes == 0) return 0;
        return self.line_ends.items[text_bytes - 1];
    }
};

/// Sets `active` to the link open after `fragment` (`link_rows.updateLink`).
/// A link the fragment opens is kept as a copy in `copy`: the fragment can
/// be the tab expansion's text, which the next row's expansion writes over.
fn followLink(alloc: std.mem.Allocator, fragment: []const u8, active: *?[]const u8, copy: *std.ArrayList(u8)) !void {
    var after = active.*;
    link_rows.updateLink(fragment, &after);
    const opener = after orelse {
        active.* = null;
        return;
    };
    // An opener the fragment did not change is the copy already.
    if (opener.ptr != copy.items.ptr) {
        copy.clearRetainingCapacity();
        try copy.appendSlice(alloc, opener);
    }
    active.* = copy.items;
}

// Wraps `text` onto rows and repeats the rail so adjacent rows stay connected.
fn collectLogicalLinesWithFirstPrefix(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    row_buf: *std.Io.Writer.Allocating,
    text: []const u8,
    cols: u16,
    window: usize,
    styles: *const CardStyles,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    max_rows: ?usize,
) !void {
    var tabs: TabExpandedRow = .{};
    defer tabs.deinit(alloc);
    // The link a row leaves open, which the next row opens again. It is a
    // copy: a row's fragment can be the tab expansion's text, which the next
    // row's expansion writes over.
    var opener_copy: std.ArrayList(u8) = .empty;
    defer opener_copy.deinit(alloc);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try build_checkpoint.tick(checkpoint);
        var active_hyperlink: ?[]const u8 = null;
        var remaining = line;
        var line_rows: usize = 0;
        // Without the fill a raw tab draws as it always did.
        const line_has_tab = styles.filled and std.mem.findScalar(u8, line, '\t') != null;
        while (true) {
            // A row after a wrap starts at its first character, never at the
            // spaces of the wrap point.
            if (remaining.len < line.len) remaining = display_width.trimBreakWhitespace(remaining);
            if (remaining.len == 0) break;
            const row_text = if (line_has_tab) try tabs.expand(alloc, remaining, window, cols) else remaining;
            const c = wrapCut(row_text, window);
            const used = if (line_has_tab) tabs.lineBytesFor(c.skip_bytes) else c.skip_bytes;
            try build_checkpoint.consume(checkpoint, @max(c.keep_bytes, used));
            if (c.keep_bytes == 0) {
                // An indentation wider than the row draws no row, but a link
                // it opens or closes still counts.
                try followLink(alloc, row_text[0..c.skip_bytes], &active_hyperlink, &opener_copy);
                remaining = remaining[used..];
                continue;
            }
            const fragment = row_text[0..c.keep_bytes];
            // The sequences left after a line's last character, such as a
            // skill token's reset after a character forced onto its own
            // row, draw nothing, so they make no row of their own; a link
            // they close or open still counts.
            if (line_rows > 0 and display_width.visibleWidthIgnoringAnsi(fragment) == 0) {
                try followLink(alloc, fragment, &active_hyperlink, &opener_copy);
                remaining = remaining[used..];
                continue;
            }
            // A first row of only zero-width characters, such as a combining
            // mark before a break, goes with the break when more of the line
            // follows it. A line of only such characters keeps its row
            // (`display_width.zeroWidthRowsLenAtLineStart`).
            if (line_rows == 0 and display_width.onlyZeroWidthCharacters(fragment) and
                display_width.trimBreakWhitespace(remaining[used..]).len > 0)
            {
                remaining = remaining[used..];
                continue;
            }
            row_buf.clearRetainingCapacity();
            try writeRowPrefix(&row_buf.writer, styles);
            // The row takes the link back only when its first cell is in
            // it, and leaves out each close that then closes nothing and
            // each opener after its last cell.
            var held: ?[]const u8 = null;
            if (active_hyperlink) |opener| {
                const first = link_rows.rowFirstCell(fragment, 0, fragment.len);
                if (link_rows.rowTakesLinkBack(opener, fragment[0..first], first < fragment.len)) {
                    try row_buf.writer.writeAll(opener);
                    held = opener;
                }
            }
            try link_rows.writeRowText(&row_buf.writer, fragment, &held);
            try followLink(alloc, fragment, &active_hyperlink, &opener_copy);
            if (held != null) try row_buf.writer.writeAll(osc8_close);
            try appendVisibleRow(alloc, rows, row_buf.written(), max_rows);
            line_rows += 1;
            remaining = remaining[used..];
        }
        // An empty line, or one of only spaces wider than the row, still
        // draws its rail.
        if (line_rows == 0) {
            row_buf.clearRetainingCapacity();
            try writeRowPrefix(&row_buf.writer, styles);
            try appendVisibleRow(alloc, rows, row_buf.written(), max_rows);
        }
    }
}

// From #5639's deep review (FXC-4027): a line that starts with a combining
// mark before a break drew the mark alone on a blank first row.
test "a card line that starts with a zero-width character before a break draws no blank row" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    const Case = struct { text: []const u8, shown: []const u8 };
    const cases = [_]Case{
        .{ .text = "\u{301} cd", .shown = "\u{2503} cd" },
        .{ .text = "\u{301}  \u{302} \u{200b} cd", .shown = "\u{2503} cd" },
        .{ .text = "ab\n\u{301} cd", .shown = "\u{2503} ab\n\u{2503} cd" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |filled| {
        // The text has 2 columns: at 4 columns, or at 5 with the fill.
        if (filled) useFill(false, dark_terminal, false) else resetCardStyles();
        const cols: u16 = if (filled) 5 else 4;
        const card = try buildUserPromptCard(alloc, case.text, &.{}, cols);
        defer alloc.free(card);
        const shown = try cardRowsText(alloc, card, cols, 8);
        defer alloc.free(shown);
        errdefer std.debug.print("text {f}, filled={}: {f}\n", .{ std.zig.fmtString(case.text), filled, std.zig.fmtString(shown) });
        try std.testing.expectEqualStrings(case.shown, shown);
        try std.testing.expectEqual(std.mem.count(u8, case.shown, "\n") + 1, countRows(card));
    };
    // A line of only zero-width characters keeps its row, as an empty line
    // does.
    resetCardStyles();
    for ([_][]const u8{ "ab\n\u{301}\ncd", "ab\n\u{301}   \ncd", "ab\n\u{301} \u{302}   \ncd" }) |text| {
        const card = try buildUserPromptCard(alloc, text, &.{}, 4);
        defer alloc.free(card);
        errdefer std.debug.print("text {f}: {f}\n", .{ std.zig.fmtString(text), std.zig.fmtString(card) });
        try std.testing.expectEqual(@as(usize, 3), countRows(card));
    }
}

test "a card row takes its link back only when its first cell is in it, at every width" {
    // From #5305's deep review (FXC-3693): a row after a wrap opened the
    // link again before its text whatever that text's first cell was in,
    // so a zero-width character before a close or another link held the
    // link with no cell in it. A card's links come from its image badges.
    const alloc = std.testing.allocator;
    for (link_rows.test_texts ++ link_rows.test_cut_mark_texts) |case| {
        const text = case.text;
        // Each line of a card starts with no link, so the texts that go on
        // past a line break are left out.
        if (std.mem.findAny(u8, text, "\r\n\t") != null) continue;
        for (1..33) |cols_usize| {
            const cols: u16 = @intCast(cols_usize);
            var styles = currentStyles();
            if (cardTextWidth(cols, true) == 0) styles.filled = false;
            const window = cardTextWidth(cols, styles.filled);
            if (window == 0) continue;
            var rows: std.ArrayList([]const u8) = .empty;
            defer {
                for (rows.items) |row| alloc.free(row);
                rows.deinit(alloc);
            }
            var row_buf: std.Io.Writer.Allocating = .init(alloc);
            defer row_buf.deinit();
            try collectLogicalLinesWithFirstPrefix(alloc, &rows, &row_buf, text, cols, window, &styles, null, null);
            var card: std.Io.Writer.Allocating = .init(alloc);
            defer card.deinit();
            for (rows.items) |content| try emitRow(&card.writer, content, cols, &styles);
            errdefer std.debug.print("{d} columns: text {any}\nrows: {any}\n", .{ cols, text, card.written() });
            if (case.row_rule) try link_rows.expectRowsLinkTheirOwnText(card.written());
            try link_rows.expectCellsLinkedAsTheirText(alloc, card.written(), cols, .{ .linked_spaces = case.linked_spaces });
        }
    }
}

test "minimum-width prompt wrapping remains interruptible" {
    const Probe = struct {
        polls: usize = 0,

        fn pending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return true;
        }
    };
    const alloc = std.testing.allocator;
    const text = try alloc.alloc(u8, 2 * build_checkpoint.work_quota);
    defer alloc.free(text);
    @memset(text, 'x');
    var probe = Probe{};
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.pending);

    try std.testing.expectError(
        error.InputPending,
        buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
            alloc,
            text,
            &.{},
            2,
            &.{},
            &checkpoint,
        ),
    );
}

fn assertRowStructure(card: []const u8) !void {
    var it = std.mem.splitScalar(u8, card, '\n');
    while (it.next()) |row| {
        if (row.len == 0) continue;
        try std.testing.expect(std.mem.find(u8, row, user_turn_rail) != null);
        try std.testing.expect(std.mem.find(u8, row, "❯") == null);
        try std.testing.expect(std.mem.find(u8, row, "\x1b[48;") == null);
        try std.testing.expect(std.mem.find(u8, row, "\x1b[K") == null);
        try std.testing.expect(std.mem.endsWith(u8, row, reset_style));
    }
}

fn countRows(card: []const u8) usize {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, card, '\n');
    while (it.next()) |row| {
        if (row.len > 0) count += 1;
    }
    return count;
}

test "current presentation removes the card background and accents only the rail" {
    const alloc = std.testing.allocator;
    defer setStyle(false, null);

    setStyle(false, null);
    const card = try buildUserPromptCard(alloc, "hello", &.{}, 80);
    defer alloc.free(card);

    try std.testing.expect(std.mem.startsWith(u8, card, shared_theme.fx_dark.user_card_marker_style ++ "┃\x1b[0m \x1b[1mhello"));
    try std.testing.expect(std.mem.endsWith(u8, card, "\x1b[0m\n"));
    try std.testing.expect(std.mem.find(u8, card, "\x1b[48;") == null);
    try std.testing.expect(std.mem.find(u8, card, "\x1b[K") == null);
}

test "current presentation uses a connected rail on every prompt row" {
    const alloc = std.testing.allocator;
    defer setStyle(false, null);

    setStyle(false, null);
    const card = try buildUserPromptCard(alloc, "line one\nline two", &.{}, 80);
    defer alloc.free(card);

    try std.testing.expectEqualStrings(
        shared_theme.fx_dark.user_card_marker_style ++ "┃\x1b[0m \x1b[1mline one\x1b[0m\n" ++
            shared_theme.fx_dark.user_card_marker_style ++ "┃\x1b[0m \x1b[1mline two\x1b[0m\n",
        card,
    );
    try std.testing.expect(std.mem.find(u8, card, "❯") == null);
}

test "current presentation uses a theme-aware prompt rail" {
    const alloc = std.testing.allocator;
    defer setStyle(false, null);

    setStyle(false, null);
    const dark_card = try buildUserPromptCard(alloc, "hello", &.{}, 80);
    defer alloc.free(dark_card);
    try std.testing.expect(std.mem.startsWith(u8, dark_card, shared_theme.fx_dark.user_card_marker_style ++ "┃\x1b[0m \x1b[1mhello"));

    setStyle(true, null);
    const light_card = try buildUserPromptCard(alloc, "hello", &.{}, 80);
    defer alloc.free(light_card);
    try std.testing.expect(std.mem.startsWith(u8, light_card, shared_theme.fx_light.user_card_marker_style ++ "┃\x1b[0m \x1b[1mhello"));
}

test "current presentation restores bold prompt text after skill tokens" {
    const alloc = std.testing.allocator;
    defer setStyle(false, null);

    setStyle(false, null);
    const tokens = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = 4,
        .raw_end = 11,
        .name = "review",
        .path = "/tmp/review",
    }};
    const card = try buildUserPromptCardWithSkillTokens(
        alloc,
        "use $review now",
        &.{},
        80,
        &tokens,
    );
    defer alloc.free(card);

    try std.testing.expect(std.mem.find(u8, card, shared_theme.fx_dark.user_card_accent_style ++ "review\x1b[0m\x1b[1m now") != null);
    try std.testing.expect(std.mem.endsWith(u8, card, "\x1b[0m\n"));
}

test "a prompt's control bytes show as escapes and never reach the terminal" {
    const alloc = std.testing.allocator;
    defer setStyle(false, null);
    setStyle(false, null);
    const tokens = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = 16,
        .raw_end = 23,
        .name = "review",
        .path = "/tmp/review",
    }};
    // A task as a parent might send it, with a title change, a color, a C1
    // control, and a skill token after them.
    const text = "task \x1b]2;pwned\x07 $review \x1b[31mred\xc2\x9b2J\nline two";
    try std.testing.expectEqualStrings("$review", text[tokens[0].raw_start..tokens[0].raw_end]);
    const card = try buildUserPromptCardWithSkillTokensForTerminalPresentation(alloc, text, &.{}, 80, &tokens);
    defer alloc.free(card);

    try std.testing.expect(std.mem.find(u8, card, "\x1b]2;") == null);
    try std.testing.expect(std.mem.find(u8, card, "\x07") == null);
    try std.testing.expect(std.mem.find(u8, card, "\x1b[31m") == null);
    try std.testing.expect(std.mem.find(u8, card, "\xc2\x9b") == null);
    try std.testing.expect(std.mem.find(u8, card, "task \\x1b]2;pwned\\x07 ") != null);
    try std.testing.expect(std.mem.find(u8, card, shared_theme.fx_dark.user_card_accent_style ++ "review\x1b[0m\x1b[1m \\x1b[31mred\\u{009b}2J") != null);
    try std.testing.expect(std.mem.find(u8, card, "line two") != null);
    try std.testing.expectEqual(@as(usize, 2), countRows(card));
}

test "a prompt with nothing to escape draws as it did" {
    const alloc = std.testing.allocator;
    const plain = try buildUserPromptCardWithSkillTokensForTerminalPresentation(alloc, "hello\tthere\nline two", &.{}, 80, &.{});
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "hello\tthere") != null);
    try std.testing.expect(std.mem.find(u8, plain, "\\x") == null);
}

test "buildUserPromptCard row content width hugs message" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const card = try buildUserPromptCard(alloc, "hello", &.{}, 80);
    defer alloc.free(card);

    var it = std.mem.splitScalar(u8, card, '\n');
    const row = it.next() orelse return error.TestMissingRow;
    const visible_width = display_width.visibleWidthIgnoringAnsi(row);
    try std.testing.expectEqual(@as(usize, 7), visible_width);
    try std.testing.expect(visible_width < 80);
}

test "buildUserPromptCard handles degenerate cols" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const card = try buildUserPromptCard(alloc, "anything", &.{}, 1);
    defer alloc.free(card);

    try std.testing.expectEqual(@as(usize, 0), card.len);
}

test "buildUserPromptCard handles empty input" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const card = try buildUserPromptCard(alloc, "", &.{}, 80);
    defer alloc.free(card);

    try std.testing.expectEqual(@as(usize, 0), card.len);
}

test "buildUserPromptCard preserves multi-line text via \\n" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const card = try buildUserPromptCard(alloc, "line one\nline two", &.{}, 80);
    defer alloc.free(card);

    try assertRowStructure(card);
    try std.testing.expectEqual(@as(usize, 2), countRows(card));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, card, user_turn_rail));
    try std.testing.expect(std.mem.find(u8, card, "line one") != null);
    try std.testing.expect(std.mem.find(u8, card, "line two") != null);
}

test "buildUserPromptCardWithSkillTokens colors selected skills without dollar prefix" {
    setStyle(false, null);
    const alloc = std.testing.allocator;
    const tokens = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = 4,
        .raw_end = 11,
        .name = "review",
        .path = "/tmp/review",
    }};
    const card = try buildUserPromptCardWithSkillTokens(alloc, "use $review now", &.{}, 80, &tokens);
    defer alloc.free(card);

    try std.testing.expect(std.mem.find(u8, card, currentStyles().accent) != null);
    try std.testing.expect(std.mem.find(u8, card, "review") != null);
    try std.testing.expect(std.mem.find(u8, card, "$review") == null);
}

test "buildUserPromptCardWithSkillTokens hides an ambiguous source" {
    setStyle(false, null);
    const alloc = std.testing.allocator;
    const tokens = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = 4,
        .raw_end = 11,
        .name = "review",
        .path = "/tmp/review",
        .display_source = .workspace_agents,
    }};
    const card = try buildUserPromptCardWithSkillTokens(alloc, "use $review now", &.{}, 80, &tokens);
    defer alloc.free(card);

    try std.testing.expect(std.mem.find(u8, card, "review") != null);
    try std.testing.expect(std.mem.find(u8, card, "workspace .codex") == null);
    try std.testing.expect(std.mem.find(u8, card, "$review") == null);
}

test "buildUserPromptCardWithSkillTokens only strips selected duplicate skill spans" {
    setStyle(false, null);
    const alloc = std.testing.allocator;
    const text = "raw $review then $review";
    const tokens = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = "raw $review then ".len,
        .raw_end = text.len,
        .name = "review",
        .path = "/tmp/review",
    }};
    const card = try buildUserPromptCardWithSkillTokens(alloc, text, &.{}, 80, &tokens);
    defer alloc.free(card);

    try std.testing.expect(std.mem.find(u8, card, "$review then ") != null);
    try std.testing.expect(std.mem.find(u8, card, currentStyles().accent) != null);
    try std.testing.expect(std.mem.find(u8, card, "$review then $review") == null);
}

test "buildUserPromptCard wraps on word boundary" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const cols: u16 = 20;
    const card = try buildUserPromptCard(alloc, "the quick brown fox jumps over the lazy dog", &.{}, cols);
    defer alloc.free(card);

    try assertRowStructure(card);
    var it = std.mem.splitScalar(u8, card, '\n');
    while (it.next()) |row| {
        if (row.len == 0) continue;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= @as(usize, cols));
    }
}

test "buildUserPromptCard cuts within wide-char grapheme by display width" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const card = try buildUserPromptCard(alloc, "a😀b", &.{}, 5);
    defer alloc.free(card);

    try assertRowStructure(card);
    var it = std.mem.splitScalar(u8, card, '\n');
    while (it.next()) |row| {
        if (row.len == 0) continue;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= 5);
    }
    try std.testing.expect(std.mem.find(u8, card, "😀") != null);
}

test "buildUserPromptCard terminates when a wide glyph exceeds window" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const card = try buildUserPromptCard(alloc, "😀", &.{}, 3);
    defer alloc.free(card);

    try std.testing.expect(card.len > 0);
}

test "buildUserPromptCard handles image-only input" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const image = types.ImageAttachment{
        .id = 1,
        .path = @constCast("/tmp/x.png"),
        .media_type = @constCast("image/png"),
    };
    const images = [_]types.ImageAttachment{image};

    const card = try buildUserPromptCard(alloc, "[Image #1]", &images, 80);
    defer alloc.free(card);

    try assertRowStructure(card);
    try std.testing.expect(std.mem.find(u8, card, "[Image 1]") != null);
    try std.testing.expect(std.mem.find(u8, card, "file://") == null);
    try std.testing.expect(std.mem.find(u8, card, "/tmp/x.png") == null);
}

test "buildUserPromptCard handles image + text inline" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const image = types.ImageAttachment{
        .id = 1,
        .path = @constCast("/tmp/x.png"),
        .media_type = @constCast("image/png"),
    };
    const images = [_]types.ImageAttachment{image};

    const card = try buildUserPromptCard(alloc, "before [Image #1] after", &images, 80);
    defer alloc.free(card);

    try assertRowStructure(card);
    try std.testing.expect(std.mem.find(u8, card, "[Image 1]") != null);
    try std.testing.expect(std.mem.find(u8, card, "before ") != null);
    try std.testing.expect(std.mem.find(u8, card, " after") != null);
    try std.testing.expectEqual(@as(usize, 1), countRows(card));
}

test "buildUserPromptCard wraps when badge + text overflows" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const image = types.ImageAttachment{
        .id = 1,
        .path = @constCast("/tmp/x.png"),
        .media_type = @constCast("image/png"),
    };
    const images = [_]types.ImageAttachment{image};

    const cols: u16 = 20;
    const card = try buildUserPromptCard(alloc, "[Image #1] the quick brown fox", &images, cols);
    defer alloc.free(card);

    try assertRowStructure(card);

    var it = std.mem.splitScalar(u8, card, '\n');
    const first_content = it.next() orelse return error.TestMissingContentRow;
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(first_content) <= @as(usize, cols));

    try std.testing.expect(std.mem.count(u8, card, user_turn_rail) > 1);
}

test "a badge's link that crosses rows in a filled line with a tab opens again from its own bytes" {
    // From #4732's ship gate (FXC-3440): the link a row carried to the next
    // was a slice of the row's text, which in a filled line with a tab is the
    // tab expansion's buffer. The next row's expansion wrote over it, so the
    // card drew stale memory where the link should open again.
    const alloc = std.testing.allocator;
    useFill(false, dark_terminal, true);
    defer resetCardStyles();
    const images = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/x.png"),
        .media_type = @constCast("image/png"),
    }};
    const opener = osc8_prefix ++ "file:///tmp/x.png" ++ osc8_terminator;
    const texts = [_][]const u8{
        "\u{6f22}\u{5b57}[Image #1]\u{1f600} \t ",
        "ab\t[Image #1] cd\tef",
        "\t\t[Image #1][Image #1]\tx",
    };
    for (texts) |text| {
        var cols: u16 = 4;
        while (cols <= 40) : (cols += 1) {
            const card = try buildUserPromptCardWithSkillTokensForTerminalPresentation(alloc, text, &images, cols, &.{});
            defer alloc.free(card);
            // Undefined memory in a test build; no UTF-8 text has four
            // continuation bytes in a row.
            try std.testing.expect(std.mem.find(u8, card, "\xaa\xaa\xaa\xaa") == null);
            var at: usize = 0;
            while (std.mem.findPos(u8, card, at, osc8_prefix)) |start| {
                const rest = card[start..];
                try std.testing.expect(std.mem.startsWith(u8, rest, osc8_close) or std.mem.startsWith(u8, rest, opener));
                at = start + osc8_prefix.len;
            }
            var rows = std.mem.splitScalar(u8, card, '\n');
            while (rows.next()) |row| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= cols);
        }
    }
}

test "terminal image badges balance hyperlinks across narrow card rows" {
    setStyle(false, null);
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/x.png"),
        .media_type = @constCast("image/png"),
    }};

    const card = try buildUserPromptCardWithSkillTokensForTerminalPresentation(
        alloc,
        "AA [Image #1] ZZZ",
        &images,
        7,
        &.{},
    );
    defer alloc.free(card);

    var linked_cells: usize = 0;
    var rows = std.mem.splitScalar(u8, card, '\n');
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        const links = linkCountsForTest(row);
        try std.testing.expectEqual(links.openers, links.closes);

        var grid = try vt_emulator.Grid.init(alloc, 80, 1);
        defer grid.deinit();
        try grid.feed(row);
        try std.testing.expectEqual(@as(u32, 0), grid.current_style.hyperlink_id);

        var col: u16 = 1;
        while (col <= grid.cols) : (col += 1) {
            const cell = grid.cellAt(1, col).?;
            if (cell.style.hyperlink_id != 0) {
                linked_cells += 1;
                try std.testing.expectEqualStrings(
                    "file:///tmp/x.png",
                    grid.hyperlinkUrl(cell.style.hyperlink_id).?,
                );
            }
            if (cell.codepoint == '┃' or cell.codepoint == 'Z' or cell.codepoint == 'A') {
                try std.testing.expectEqual(@as(u32, 0), cell.style.hyperlink_id);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, "[Image 1]".len), linked_cells);
}

test "buildUserPromptCard renders multiple inline placeholders" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const images = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/tmp/a.png"), .media_type = @constCast("image/png") },
        .{ .id = 2, .path = @constCast("/tmp/b.png"), .media_type = @constCast("image/png") },
        .{ .id = 3, .path = @constCast("/tmp/c.png"), .media_type = @constCast("image/png") },
    };

    const card = try buildUserPromptCard(alloc, "[Image #1] [Image #2] [Image #3]", &images, 80);
    defer alloc.free(card);

    try assertRowStructure(card);
    try std.testing.expect(std.mem.find(u8, card, "[Image 1]") != null);
    try std.testing.expect(std.mem.find(u8, card, "[Image 2]") != null);
    try std.testing.expect(std.mem.find(u8, card, "[Image 3]") != null);
}

test "buildUserPromptCard labels each turn's image with its own id" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const first_images = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/tmp/one.png"), .media_type = @constCast("image/png") },
    };
    const second_images = [_]types.ImageAttachment{
        .{ .id = 2, .path = @constCast("/tmp/two.png"), .media_type = @constCast("image/png") },
    };

    const first = try buildUserPromptCard(alloc, "[Image #1] first turn", &first_images, 80);
    defer alloc.free(first);
    const second = try buildUserPromptCard(alloc, "[Image #2] second turn", &second_images, 80);
    defer alloc.free(second);

    try assertRowStructure(first);
    try assertRowStructure(second);
    try std.testing.expect(std.mem.find(u8, first, "[Image 1]") != null);
    try std.testing.expect(std.mem.find(u8, second, "[Image 2]") != null);
    try std.testing.expect(std.mem.find(u8, second, "[Image 1]") == null);
}

test "buildUserPromptCard handles leading newline with image" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const image = types.ImageAttachment{
        .id = 1,
        .path = @constCast("/tmp/x.png"),
        .media_type = @constCast("image/png"),
    };
    const images = [_]types.ImageAttachment{image};

    const card = try buildUserPromptCard(alloc, "\n[Image #1] after", &images, 80);
    defer alloc.free(card);

    try assertRowStructure(card);
    try std.testing.expect(std.mem.find(u8, card, "[Image 1]") != null);
    try std.testing.expect(std.mem.find(u8, card, "after") != null);
}

/// Feeds `card` into a fresh grid; the card ends rows with a bare line feed,
/// which a terminal gets as CR LF from the transcript writer.
fn gridWithCard(alloc: std.mem.Allocator, card: []const u8, cols: u16, rows: u16) !vt_emulator.Grid {
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    errdefer grid.deinit();
    var lines = std.mem.splitScalar(u8, card, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try grid.feed("\r\n");
        first = false;
        try grid.feed(line);
    }
    return grid;
}

/// The rail keeps the terminal background and `rail_fg`; every cell from the
/// column after the rail to the column before the right edge has `fill`, and
/// the last column stays an empty plain cell.
fn expectFilledCardRow(
    grid: *const vt_emulator.Grid,
    row: u16,
    rail_fg: vt_emulator.Color,
    fill: vt_emulator.Color,
) !void {
    const rail = grid.cellAt(row, 1).?;
    try std.testing.expectEqual(@as(u21, '┃'), rail.codepoint);
    try std.testing.expect(rail.style.bg.eql(.default));
    try std.testing.expect(rail.style.fg.eql(rail_fg));
    var col: u16 = 2;
    while (col < grid.cols) : (col += 1) {
        try std.testing.expect(grid.cellAt(row, col).?.style.bg.eql(fill));
    }
    const gap = grid.cellAt(row, grid.cols).?;
    try std.testing.expect(gap.codepoint == ' ' and gap.style.eql(.{}));
}

fn expectUnfilledRow(grid: *const vt_emulator.Grid, row: u16) !void {
    var col: u16 = 1;
    while (col <= grid.cols) : (col += 1) {
        try std.testing.expect(grid.cellAt(row, col).?.style.bg.eql(.default));
    }
}

const dark_fill_256: vt_emulator.Color = .{ .indexed = 236 };
const light_fill_256: vt_emulator.Color = .{ .indexed = 255 };
const dark_terminal: Rgb = .{ .r = 30, .g = 30, .b = 30 };
const light_terminal: Rgb = .{ .r = 250, .g = 250, .b = 250 };

/// Turns the `message_background` setting on under `light`'s fx theme, on a
/// terminal whose background fx read as `terminal_bg`. Tests undo it with
/// `resetCardStyles`.
fn useFill(light: bool, terminal_bg: ?Rgb, truecolor: bool) void {
    applyTheme(shared_theme.builtin(light), terminal_bg, truecolor);
    setFillEnabled(true);
}

fn resetCardStyles() void {
    setFillEnabled(false);
    setStyle(false, null);
}

test "the message background starts off and a card draws its rail only" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    try std.testing.expect(!fillEnabled());

    const cols: u16 = 20;
    const card = try buildUserPromptCardWithSkillTokensForTerminalPresentation(alloc, "hello", &.{}, cols, &.{});
    defer alloc.free(card);
    try std.testing.expectEqualStrings(shared_theme.fx_dark.user_card_marker_style ++ "┃\x1b[0m \x1b[1mhello\x1b[0m\n", card);
    var grid = try gridWithCard(alloc, card, cols, 2);
    defer grid.deinit();
    try expectUnfilledRow(&grid, 1);
}

test "with the message background on, the fill starts in the column after the rail" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);

    const cols: u16 = 20;
    const card = try buildUserPromptCard(alloc, "hello", &.{}, cols);
    defer alloc.free(card);
    try std.testing.expectEqualStrings(shared_theme.fx_dark.user_card_marker_style ++ "┃\x1b[0m\x1b[48;5;236m \x1b[1mhello\x1b[12X\x1b[0m\n", card);
    var grid = try gridWithCard(alloc, card, cols, 2);
    defer grid.deinit();
    try expectFilledCardRow(&grid, 1, .{ .indexed = 255 }, dark_fill_256);
    // A background fx read keeps the terminal's own text color.
    try std.testing.expect(grid.cellAt(1, 3).?.style.fg.eql(.default));
}

test "turning the message background on and off changes the next card at once" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    applyTheme(shared_theme.fx_dark, dark_terminal, false);

    const off = try buildUserPromptCard(alloc, "hello", &.{}, 20);
    defer alloc.free(off);
    setFillEnabled(true);
    const on = try buildUserPromptCard(alloc, "hello", &.{}, 20);
    defer alloc.free(on);
    setFillEnabled(false);
    const off_again = try buildUserPromptCard(alloc, "hello", &.{}, 20);
    defer alloc.free(off_again);

    try std.testing.expect(std.mem.find(u8, off, "\x1b[48;") == null);
    try std.testing.expect(std.mem.find(u8, on, "┃\x1b[0m\x1b[48;5;236m ") != null);
    try std.testing.expectEqualStrings(off, off_again);
}

test "with NO_COLOR the card draws no fill even with the message background on" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    vt_emulator.colors_enabled = false;
    defer vt_emulator.colors_enabled = true;

    const text = "use $review now\n\tand a tab";
    const tokens = [_]visual_layout.SkillTokenSpan{.{ .raw_start = 4, .raw_end = 11, .name = "review", .path = "/tmp/review" }};
    applyTheme(shared_theme.fx_dark, dark_terminal, true);
    const off = try buildUserPromptCardWithSkillTokensForTerminalPresentation(alloc, text, &.{}, 20, &tokens);
    defer alloc.free(off);
    setFillEnabled(true);
    const on = try buildUserPromptCardWithSkillTokensForTerminalPresentation(alloc, text, &.{}, 20, &tokens);
    defer alloc.free(on);

    try std.testing.expectEqualStrings(off, on);
    try std.testing.expect(std.mem.find(u8, on, "\x1b[48;") == null);
    try std.testing.expect(std.mem.find(u8, on, "\x1b[K") == null);
    var grid = try gridWithCard(alloc, on, 20, 3);
    defer grid.deinit();
    try expectUnfilledRow(&grid, 1);
    try expectUnfilledRow(&grid, 2);
    try std.testing.expectEqual(@as(u21, '┃'), grid.cellAt(1, 1).?.codepoint);
    try std.testing.expect(grid.cellAt(1, 3).?.style.flags.bold);
}

test "user card fill runs from the column after the rail to the right edge" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, null, true);

    const cols: u16 = 24;
    const card = try buildUserPromptCardWithSkillTokensForTerminalPresentation(
        alloc,
        "the quick brown fox jumps over the lazy dog\n\nend",
        &.{},
        cols,
        &.{},
    );
    defer alloc.free(card);
    // Three wrapped rows, the blank line, and the last line.
    try std.testing.expectEqual(@as(usize, 5), countRows(card));

    var grid = try gridWithCard(alloc, card, cols, 6);
    defer grid.deinit();
    var row: u16 = 1;
    while (row <= 5) : (row += 1) {
        try expectFilledCardRow(&grid, row, .{ .indexed = 255 }, dark_fill_256);
    }
    // The blank line inside the message is filled too.
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAt(4, 3).?.codepoint);
    const text_cell = grid.cellAt(1, 3).?;
    try std.testing.expectEqual(@as(u21, 't'), text_cell.codepoint);
    try std.testing.expect(text_cell.style.flags.bold);
    // Without the terminal's background fx only guesses its side, so the
    // gray brings its own text color.
    try std.testing.expect(text_cell.style.fg.eql(.{ .indexed = 255 }));
}

test "user card fill uses the light gray under a light theme" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(true, null, true);

    const card = try buildUserPromptCard(alloc, "hello", &.{}, 16);
    defer alloc.free(card);
    var grid = try gridWithCard(alloc, card, 16, 2);
    defer grid.deinit();
    try expectFilledCardRow(&grid, 1, .{ .indexed = 235 }, light_fill_256);
    try std.testing.expect(grid.cellAt(1, 3).?.style.fg.eql(.{ .indexed = 235 }));
}

test "user card fill tints the terminal background in truecolor" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();

    const Case = struct { light: bool, bg: Rgb, truecolor: bool, fill: vt_emulator.Color };
    const cases = [_]Case{
        .{ .light = false, .bg = .{ .r = 30, .g = 30, .b = 30 }, .truecolor = true, .fill = .{ .rgb = .{ .r = 48, .g = 48, .b = 48 } } },
        .{ .light = false, .bg = .{ .r = 20, .g = 80, .b = 140 }, .truecolor = true, .fill = .{ .rgb = .{ .r = 38, .g = 94, .b = 149 } } },
        .{ .light = true, .bg = .{ .r = 255, .g = 255, .b = 255 }, .truecolor = true, .fill = .{ .rgb = .{ .r = 242, .g = 242, .b = 242 } } },
        // One, two, and three digit channels.
        .{ .light = true, .bg = .{ .r = 0, .g = 12, .b = 200 }, .truecolor = true, .fill = .{ .rgb = .{ .r = 0, .g = 11, .b = 190 } } },
        // A terminal without truecolor keeps the fixed gray even when it
        // answered the background query.
        .{ .light = false, .bg = .{ .r = 30, .g = 30, .b = 30 }, .truecolor = false, .fill = dark_fill_256 },
        .{ .light = true, .bg = .{ .r = 255, .g = 255, .b = 255 }, .truecolor = false, .fill = light_fill_256 },
    };
    for (cases) |case| {
        useFill(case.light, case.bg, case.truecolor);
        const card = try buildUserPromptCard(alloc, "hello", &.{}, 16);
        defer alloc.free(card);
        var grid = try gridWithCard(alloc, card, 16, 2);
        defer grid.deinit();
        const rail_fg: vt_emulator.Color = .{ .indexed = if (case.light) 235 else 255 };
        try expectFilledCardRow(&grid, 1, rail_fg, case.fill);
        try std.testing.expect(grid.cellAt(1, 3).?.style.fg.eql(.default));
    }
}

test "the fill ends one column before the screen's edge, and the text wraps inside it" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);

    const cols: u16 = 12;
    const card = try buildUserPromptCard(alloc, "abcdefghij", &.{}, cols);
    defer alloc.free(card);
    // Nine characters fill the fill's width; the tenth wraps, so no row
    // reaches the screen's last column and no row needs an erase there.
    try std.testing.expectEqual(@as(usize, 2), countRows(card));
    // The full row erases nothing, since an erase at its last cell would
    // clear that cell on a real terminal; the short row fills to the end.
    const first_row = card[0..std.mem.findScalar(u8, card, '\n').?];
    try std.testing.expect(std.mem.find(u8, first_row, "X") == null);
    const shown = try cardRowsText(alloc, card, cols, 3);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("┃ abcdefghi\n┃ j", shown);

    var grid = try gridWithCard(alloc, card, cols, 3);
    defer grid.deinit();
    try expectFillEndsWithTheText(&grid, 2, .{ .indexed = 255 }, dark_fill_256);
    try std.testing.expectEqual(@as(u21, 'j'), grid.cellAt(2, 3).?.codepoint);
    try std.testing.expect(grid.cellAt(2, 3).?.style.flags.bold);
}

/// The characters of `text` a card drew, in order: each row's rail, the
/// spaces that pad rows, and the line breaks left out.
fn cardCharacters(alloc: std.mem.Allocator, card: []const u8, cols: u16, rows: u16) ![]u8 {
    const shown = try cardRowsText(alloc, card, cols, rows);
    defer alloc.free(shown);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var lines = std.mem.splitScalar(u8, shown, '\n');
    while (lines.next()) |line| {
        var index: usize = 0;
        if (std.mem.startsWith(u8, line, user_turn_rail)) index = user_turn_rail.len;
        while (index < line.len) {
            if (line[index] == ' ') {
                index += 1;
                continue;
            }
            const unit = display_width.displayUnitAt(line, index);
            try out.appendSlice(alloc, line[index .. index + unit.byte_len]);
            index += unit.byte_len;
        }
    }
    return out.toOwnedSlice(alloc);
}

/// `text` without its spaces, tabs, and line breaks: the characters a card
/// must draw.
fn textCharacters(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == ' ' or text[index] == '\t' or text[index] == '\n') {
            index += 1;
            continue;
        }
        const unit = display_width.displayUnitAt(text, index);
        try out.appendSlice(alloc, text[index .. index + unit.byte_len]);
        index += unit.byte_len;
    }
    return out.toOwnedSlice(alloc);
}

test "the fill keeps one column at each side at every width, and draws every character on it" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    const text = "the quick brown fox jumps over the lazy dog, then wraps again and ends\n\nlast";
    const wide_text = "你好世界 the quick brown fox 你好 世界 jumps over the lazy dog";
    for ([_]u16{ 3, 4, 12, 23, 40, 80, 200 }) |cols| {
        errdefer std.debug.print("cols={d}\n", .{cols});
        useFill(false, dark_terminal, false);
        const filled = try buildUserPromptCard(alloc, text, &.{}, cols);
        defer alloc.free(filled);
        setFillEnabled(false);
        const plain = try buildUserPromptCard(alloc, text, &.{}, cols);
        defer alloc.free(plain);
        setFillEnabled(true);

        if (cols <= 3) {
            // No text column is left between the rail and the gap.
            try std.testing.expectEqualStrings(plain, filled);
            continue;
        }
        const rows: u16 = @intCast(countRows(filled));
        var grid = try gridWithCard(alloc, filled, cols, rows + 1);
        defer grid.deinit();
        try expectFillEndsWithTheText(&grid, rows, .{ .indexed = 255 }, dark_fill_256);

        // Every character is drawn, in order, and none is lost to the wrap.
        const drawn = try cardCharacters(alloc, filled, cols, rows + 1);
        defer alloc.free(drawn);
        const wanted = try textCharacters(alloc, text);
        defer alloc.free(wanted);
        try std.testing.expectEqualStrings(wanted, drawn);

        // Wide characters, where the text has room for two columns.
        if (cols >= 5) {
            const wide = try buildUserPromptCard(alloc, wide_text, &.{}, cols);
            defer alloc.free(wide);
            const wide_rows: u16 = @intCast(countRows(wide));
            var wide_grid = try gridWithCard(alloc, wide, cols, wide_rows + 1);
            defer wide_grid.deinit();
            try expectFillEndsWithTheText(&wide_grid, wide_rows, .{ .indexed = 255 }, dark_fill_256);
            const wide_drawn = try cardCharacters(alloc, wide, cols, wide_rows + 1);
            defer alloc.free(wide_drawn);
            const wide_wanted = try textCharacters(alloc, wide_text);
            defer alloc.free(wide_wanted);
            try std.testing.expectEqualStrings(wide_wanted, wide_drawn);
        }
    }
}

test "a wrapped prompt row never ends in the spaces of its wrap point" {
    // The run crosses the cut.
    try std.testing.expectEqual(WrapCut{ .keep_bytes = 4, .skip_bytes = 6 }, wrapCut("aaaa  bbbb", 5));
    // The run comes before the last space that fits.
    try std.testing.expectEqual(WrapCut{ .keep_bytes = 2, .skip_bytes = 4 }, wrapCut("aa  bbbbbb", 7));
    // A tab before the break stays off the row too.
    try std.testing.expectEqual(WrapCut{ .keep_bytes = 4, .skip_bytes = 6 }, wrapCut("aaaa\t bbbb", 5));
}

test "a row cut inside a word leaves the sequences before the cut to the next row" {
    // From #4663's deep review: a hard wrap kept the sequences right before
    // the character that does not fit, so a skill token's color ended the row
    // above its name, and a badge's link opened and closed with no text.
    const accent = "\x1b[38;5;252m";
    try std.testing.expectEqual(WrapCut{ .keep_bytes = 4, .skip_bytes = 4 }, wrapCut("aaaa" ++ accent ++ "skill", 4));
    const opener = osc8_prefix ++ "file:///tmp/x.png" ++ osc8_terminator;
    try std.testing.expectEqual(WrapCut{ .keep_bytes = 4, .skip_bytes = 4 }, wrapCut("aaaa" ++ opener ++ "[Image", 4));
    // A link that closes before the cut closes on the row, and the next row
    // opens no link only to close it.
    const linked = opener ++ "abcd" ++ osc8_close;
    try std.testing.expectEqual(WrapCut{ .keep_bytes = linked.len, .skip_bytes = linked.len }, wrapCut(linked ++ accent ++ "efgh", 4));
    // From #5491's deep review (FXC-3834): so does a close that ends in BEL
    // or has parameters, which the cut left to the next row.
    inline for (.{ "\x1b]8;;\x07", "\x1b]8;id=k1;" ++ osc8_terminator }) |close| {
        const closed = opener ++ "abcd" ++ close;
        try std.testing.expectEqual(WrapCut{ .keep_bytes = closed.len, .skip_bytes = closed.len }, wrapCut(closed ++ accent ++ "efgh", 4));
    }
    // A zero-width mark after the sequences marks the character before them,
    // so they stay on the row.
    const marked = "abcd\x1b[1m\u{0301}";
    try std.testing.expectEqual(WrapCut{ .keep_bytes = marked.len, .skip_bytes = marked.len }, wrapCut(marked ++ "ef", 4));
    // A row that starts with the sequences before a character wider than it
    // takes the character with them; before, the sequences were dropped.
    const wide = accent ++ "\u{6f22}";
    try std.testing.expectEqual(WrapCut{ .keep_bytes = wide.len, .skip_bytes = wide.len }, wrapCut(wide ++ "x", 1));
}

test "a skill token at a cut inside a word keeps its color on the row with its name" {
    // From #4732's review: the drawn cells show the color, with the fill off
    // and on.
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    for ([_]bool{ false, true }) |filled| for ([_]u16{ 9, 10, 14 }) |cols| {
        errdefer std.debug.print("{d} columns, filled {}\n", .{ cols, filled });
        if (filled) useFill(false, dark_terminal, false) else resetCardStyles();
        // The text before the token fills its row, and no space comes before
        // the token, so the row is cut right before it.
        const window = cardTextWidth(cols, currentStyles().filled and cardTextWidth(cols, true) > 0);
        const text = try std.mem.concat(alloc, u8, &.{ "aaaaaaaaaaaaaaaa"[0..window], "$review" });
        defer alloc.free(text);
        const tokens = [_]visual_layout.SkillTokenSpan{.{ .raw_start = window, .raw_end = window + "$review".len, .name = "review", .path = "/tmp/review" }};
        // The same card on a wide screen shows how the token draws.
        const wide = try buildUserPromptCardWithSkillTokens(alloc, text, &.{}, 60, &tokens);
        defer alloc.free(wide);
        const want = (try tokenCellForTest(alloc, wide, 60, 'r')).?;
        const card = try buildUserPromptCardWithSkillTokens(alloc, text, &.{}, cols, &tokens);
        defer alloc.free(card);
        const got = (try tokenCellForTest(alloc, card, cols, 'r')).?;
        try std.testing.expect(got.style.fg.eql(want.style.fg));
        // The row the cut ends draws none of its text in the token's color.
        var grid = try gridWithCard(alloc, card, cols, 12);
        defer grid.deinit();
        var plain: usize = 0;
        for (1..13) |row| for (3..@as(usize, cols) + 1) |col| {
            const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
            if (cell.codepoint != 'a') continue;
            plain += 1;
            try std.testing.expect(!cell.style.fg.eql(want.style.fg));
        };
        try std.testing.expectEqual(window, plain);
    };
}

test "an image badge at a cut inside a word opens its link on the row with its text" {
    // From #4732's review: the badge's link opener goes to the next row with
    // the badge, so the row the cut ends opens no link with no text.
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    const images = [_]types.ImageAttachment{.{ .id = 1, .path = @constCast("/tmp/x.png"), .media_type = @constCast("image/png") }};
    for ([_]bool{ false, true }) |filled| for ([_]u16{ 12, 14, 20 }) |cols| {
        errdefer std.debug.print("{d} columns, filled {}\n", .{ cols, filled });
        if (filled) useFill(false, dark_terminal, false) else resetCardStyles();
        // The text before the badge fills its row, and no space comes before
        // the badge, so the row is cut right before it.
        const window = cardTextWidth(cols, currentStyles().filled and cardTextWidth(cols, true) > 0);
        const text = try std.mem.concat(alloc, u8, &.{ "aaaaaaaaaaaaaaaaaaaa"[0..window], "[Image #1]" });
        defer alloc.free(text);
        const card = try buildUserPromptCardWithSkillTokensForTerminalPresentation(alloc, text, &images, cols, &.{});
        defer alloc.free(card);
        // The badge's text, as the rows link it.
        var linked: std.ArrayList(u8) = .empty;
        defer linked.deinit(alloc);
        var rows = std.mem.splitScalar(u8, card, '\n');
        while (rows.next()) |row| {
            if (row.len == 0) continue;
            var grid = try vt_emulator.Grid.init(alloc, cols, 1);
            defer grid.deinit();
            try grid.feed(row);
            // Each row closes the link it opens.
            try std.testing.expectEqual(@as(u32, 0), grid.current_style.hyperlink_id);
            const linked_before = linked.items.len;
            for (1..@as(usize, cols) + 1) |col| {
                const cell = grid.cellAt(1, @intCast(col)).?;
                if (cell.style.hyperlink_id == 0) continue;
                try linked.append(alloc, if (cell.codepoint < 0x80) @intCast(cell.codepoint) else '?');
            }
            // A row that opens the link links some of its text.
            if (linkCountsForTest(row).openers > 0) try std.testing.expect(linked.items.len > linked_before);
        }
        try std.testing.expectEqualStrings("[Image 1]", linked.items);
    };
}

const LinkCounts = struct { openers: usize = 0, closes: usize = 0 };

/// The OSC 8 sequences in `row` that open a link and those that close one,
/// as the terminal reads them (`link_rows.linkSequence`).
fn linkCountsForTest(row: []const u8) LinkCounts {
    var counts: LinkCounts = .{};
    var at: usize = 0;
    while (std.mem.findPos(u8, row, at, link_rows.osc8_prefix)) |start| {
        const end = display_width.ansiSequenceEnd(row, start);
        if (end <= start) break;
        at = end;
        switch (link_rows.linkSequence(row[start..end]) orelse continue) {
            .open => counts.openers += 1,
            .close => counts.closes += 1,
        }
    }
    return counts;
}

// From #5970's review (FXC-4269): the rows counted openers as the `ESC ]8;;`
// sequences less the closes that end in `ESC \`, so an opener with
// parameters did not count, and a close that ends in BEL counted as one.
test "a card row's links count as the terminal reads them" {
    try std.testing.expectEqual(LinkCounts{ .openers = 1, .closes = 1 }, linkCountsForTest("\x1b]8;id=1;file:///x.png\x1b\\ab\x1b]8;;\x07"));
    try std.testing.expectEqual(LinkCounts{}, linkCountsForTest("\x1b]8;file:///x.png\x1b\\ab"));
}

/// The cell where `token`'s first character draws in `card`, at `cols`.
fn tokenCellForTest(alloc: std.mem.Allocator, card: []const u8, cols: u16, first: u21) !?vt_emulator.Cell {
    var grid = try gridWithCard(alloc, card, cols, 12);
    defer grid.deinit();
    var row: u16 = 1;
    while (row <= 12) : (row += 1) {
        var col: u16 = 3;
        while (col <= cols) : (col += 1) {
            const cell = grid.cellAt(row, col).?;
            if (cell.codepoint == first) return cell;
        }
    }
    return null;
}

test "a skill token or a badge after an indent wider than the row keeps its color and link" {
    // From #4732's review: the indent's skip took the token's color and the
    // badge's link opener with it, so the next row drew them plain.
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    const image = types.ImageAttachment{ .id = 1, .path = @constCast("/tmp/x.png"), .media_type = @constCast("image/png") };
    const images = [_]types.ImageAttachment{image};
    const Case = struct { indent: []const u8, token: []const u8, first: u21, cols: u16, image: bool };
    for ([_]Case{
        .{ .indent = "      ", .token = "$review", .first = 'r', .cols = 8, .image = false },
        .{ .indent = "\t\t", .token = "$review", .first = 'r', .cols = 13, .image = false },
        .{ .indent = "     ", .token = "$\u{6f22}", .first = 0x6f22, .cols = 8, .image = false },
        .{ .indent = "      ", .token = "[Image #1]", .first = '[', .cols = 8, .image = true },
        .{ .indent = "\t\t", .token = "[Image #1]", .first = '[', .cols = 13, .image = true },
    }) |case| for ([_]bool{ false, true }) |filled| {
        errdefer std.debug.print("{s}{s} at {d} columns, filled {}\n", .{ case.indent, case.token, case.cols, filled });
        if (filled) useFill(false, dark_terminal, false) else resetCardStyles();
        const text = try std.mem.concat(alloc, u8, &.{ case.indent, case.token });
        defer alloc.free(text);
        const tokens = [_]visual_layout.SkillTokenSpan{.{ .raw_start = case.indent.len, .raw_end = text.len, .name = case.token[1..], .path = "/tmp/review" }};
        const skill: []const visual_layout.SkillTokenSpan = if (case.image) &.{} else &tokens;
        const attached: []const types.ImageAttachment = if (case.image) &images else &.{};
        // The same card on a wide screen shows how the token draws.
        const wide = try buildUserPromptCardWithSkillTokensForTerminalPresentation(alloc, text, attached, 60, skill);
        defer alloc.free(wide);
        const want = (try tokenCellForTest(alloc, wide, 60, case.first)).?;
        const narrow = try buildUserPromptCardWithSkillTokensForTerminalPresentation(alloc, text, attached, case.cols, skill);
        defer alloc.free(narrow);
        const got = (try tokenCellForTest(alloc, narrow, case.cols, case.first)).?;
        try std.testing.expect(got.style.fg.eql(want.style.fg));
        try std.testing.expectEqual(want.style.hyperlink_id != 0, got.style.hyperlink_id != 0);
    };
}

test "a skill token's character past the fill keeps the token's color with the guessed fill" {
    // From #4732's review: the split at the fill's end took the token's
    // color before the switch to the terminal's colors, which then reset it.
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, null, false);
    const tokens = [_]visual_layout.SkillTokenSpan{.{ .raw_start = 1, .raw_end = "a$\u{6f22}".len, .name = "\u{6f22}", .path = "/tmp/skill" }};
    const wide = try buildUserPromptCardWithSkillTokens(alloc, "a$\u{6f22}", &.{}, 40, &tokens);
    defer alloc.free(wide);
    const want = (try tokenCellForTest(alloc, wide, 40, 0x6f22)).?;
    const narrow = try buildUserPromptCardWithSkillTokens(alloc, "a$\u{6f22}", &.{}, 4, &tokens);
    defer alloc.free(narrow);
    const got = (try tokenCellForTest(alloc, narrow, 4, 0x6f22)).?;
    try std.testing.expect(!want.style.fg.eql(.default));
    try std.testing.expect(got.style.fg.eql(want.style.fg));
}

test "a wide character past the fill right after a skill token takes the terminal's colors, and the token's own keeps its color" {
    // From #4793's review: the reset and the fill that end a token moved past
    // the switch to the terminal's colors with the sequences for the next
    // character, so the fill came back on a wide character past the fill,
    // into the last column, and with a guessed fill its text color too.
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    const Token = visual_layout.SkillTokenSpan;
    // `first` is the first character a token draws, and `token_wide` says,
    // for each wide character in order, whether a token draws it.
    const Case = struct { text: []const u8, tokens: []const Token, first: u21, wide: u21, token_wide: []const bool };
    const cases = [_]Case{
        .{ .text = "$a\u{6f22}", .tokens = &.{.{ .raw_start = 0, .raw_end = 2, .name = "a", .path = "/tmp/skill" }}, .first = 'a', .wide = 0x6f22, .token_wide = &.{false} },
        .{ .text = "$\u{6f22}\u{6f22}", .tokens = &.{.{ .raw_start = 0, .raw_end = 4, .name = "\u{6f22}", .path = "/tmp/skill" }}, .first = 0x6f22, .wide = 0x6f22, .token_wide = &.{ true, false } },
        .{ .text = "$a$\u{6f22}", .tokens = &.{
            .{ .raw_start = 0, .raw_end = 2, .name = "a", .path = "/tmp/skill" },
            .{ .raw_start = 2, .raw_end = 6, .name = "\u{6f22}", .path = "/tmp/skill" },
        }, .first = 'a', .wide = 0x6f22, .token_wide = &.{true} },
        .{ .text = "$review\u{3001}", .tokens = &.{.{ .raw_start = 0, .raw_end = 7, .name = "review", .path = "/tmp/skill" }}, .first = 'r', .wide = 0x3001, .token_wide = &.{false} },
    };
    const Mode = struct { light: bool, terminal: ?Rgb, truecolor: bool };
    const modes = [_]Mode{
        .{ .light = false, .terminal = dark_terminal, .truecolor = false },
        .{ .light = false, .terminal = dark_terminal, .truecolor = true },
        .{ .light = false, .terminal = null, .truecolor = false },
        .{ .light = true, .terminal = light_terminal, .truecolor = false },
        .{ .light = true, .terminal = null, .truecolor = false },
    };
    // Four columns leave the text one column on the fill, so each wide
    // character is past it.
    const cols: u16 = 4;
    for (cases) |case| for (modes) |mode| {
        errdefer std.debug.print("{s}, light {}, terminal {any}, truecolor {}\n", .{ case.text, mode.light, mode.terminal, mode.truecolor });
        useFill(mode.light, mode.terminal, mode.truecolor);
        const wide_card = try buildUserPromptCardWithSkillTokens(alloc, case.text, &.{}, 40, case.tokens);
        defer alloc.free(wide_card);
        const accent = (try tokenCellForTest(alloc, wide_card, 40, case.first)).?.style.fg;
        try std.testing.expect(!accent.eql(.default));
        const card = try buildUserPromptCardWithSkillTokens(alloc, case.text, &.{}, cols, case.tokens);
        defer alloc.free(card);
        var grid = try gridWithCard(alloc, card, cols, 12);
        defer grid.deinit();
        var seen: usize = 0;
        var row: u16 = 1;
        while (row <= grid.rows) : (row += 1) {
            try std.testing.expect(grid.cellAt(row, cols).?.style.bg.eql(.default));
            const cell = grid.cellAt(row, 3).?;
            if (cell.codepoint != case.wide) continue;
            try std.testing.expect(seen < case.token_wide.len);
            try std.testing.expect(cell.style.bg.eql(.default));
            if (case.token_wide[seen]) {
                try std.testing.expect(cell.style.fg.eql(accent));
            } else {
                try std.testing.expect(cell.style.fg.eql(.default));
            }
            seen += 1;
        }
        try std.testing.expectEqual(case.token_wide.len, seen);
    };
}

test "a skill token's wide character forced onto its own row leaves no blank row after it" {
    // From #4732's review: the token's reset after the character drew a rail
    // row of its own.
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    const Case = struct { text: []const u8, cols: u16, rows: usize };
    for ([_]Case{
        .{ .text = "$\u{6f22}", .cols = 3, .rows = 1 },
        .{ .text = "a$\u{6f22}", .cols = 4, .rows = 2 },
    }) |case| for ([_]bool{ false, true }) |filled| {
        errdefer std.debug.print("{s} at {d} columns, filled {}\n", .{ case.text, case.cols, filled });
        if (filled) useFill(false, dark_terminal, false) else resetCardStyles();
        const start = std.mem.findScalar(u8, case.text, '$').?;
        const tokens = [_]visual_layout.SkillTokenSpan{.{ .raw_start = start, .raw_end = case.text.len, .name = "\u{6f22}", .path = "/tmp/skill" }};
        const card = try buildUserPromptCardWithSkillTokens(alloc, case.text, &.{}, case.cols, &tokens);
        defer alloc.free(card);
        var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, card, "\n"), '\n');
        var count: usize = 0;
        while (rows.next()) |row| {
            count += 1;
            // Each row draws text after its rail and space.
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) > 2);
        }
        try std.testing.expectEqual(case.rows, count);
    };
}

test "a space at the wrap point never makes a row of its own, with the fill on and off" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    const Case = struct { text: []const u8, expected: []const u8 };
    const cases = [_]Case{
        // A word that ends in the last column, then a space.
        .{ .text = "abcdefghij klmnopqrst", .expected = "┃ abcdefghij\n┃ klmnopqrst" },
        .{ .text = "abcd efghi jklm", .expected = "┃ abcd efghi\n┃ jklm" },
        .{ .text = "你好世界你 好", .expected = "┃ 你好世界你\n┃ 好" },
        // More than one space at the wrap point.
        .{ .text = "abcdefghij   klm", .expected = "┃ abcdefghij\n┃ klm" },
        .{ .text = "abcdefghij" ++ text_utils.repeat(" ", 12) ++ "x", .expected = "┃ abcdefghij\n┃ x" },
        // A raw tab at the wrap point without the fill, its spaces with it.
        .{ .text = "abcdefghij\tklm", .expected = "┃ abcdefghij\n┃ klm" },
        // A line's own indentation stays, and a long word after it is cut
        // rather than leaving the indentation alone on a row.
        .{ .text = "  ab cd", .expected = "┃   ab cd" },
        .{ .text = "  verylongword", .expected = "┃   verylong\n┃ word" },
        // An indentation wider than the row is a wrap point itself, with a
        // tab at the wrap point too.
        .{ .text = text_utils.repeat(" ", 12) ++ "foo", .expected = "┃ foo" },
        .{ .text = text_utils.repeat(" ", 10) ++ "\tfoo", .expected = "┃ foo" },
        .{ .text = text_utils.repeat(" ", 10) ++ "\t   foo", .expected = "┃ foo" },
        // A line of only spaces still draws one rail row.
        .{ .text = "a\n" ++ text_utils.repeat(" ", 14) ++ "\nb", .expected = "┃ a\n┃\n┃ b" },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |filled| {
            errdefer std.debug.print("text=\"{s}\" filled={}\n", .{ case.text, filled });
            // Ten text columns either way: the fill leaves one more column
            // clear at the right.
            const cols: u16 = if (filled) 13 else 12;
            applyTheme(shared_theme.fx_dark, dark_terminal, false);
            setFillEnabled(filled);
            const card = try buildUserPromptCard(alloc, case.text, &.{}, cols);
            defer alloc.free(card);
            const shown = try cardRowsText(alloc, card, cols, @intCast(countRows(card) + 1));
            defer alloc.free(shown);
            try std.testing.expectEqualStrings(case.expected, shown);
        }
    }
}

test "a tab at the wrap point of a filled message's indentation makes no row of its own" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);
    const Case = struct { cols: u16, text: []const u8, expected: []const u8 };
    const cases = [_]Case{
        // Ten text columns: the fill draws each tab as the spaces to its tab
        // stop, so these indentations fill the row before the last tab.
        .{ .cols = 13, .text = "\t\t\tfoo", .expected = "┃ foo" },
        .{ .cols = 13, .text = text_utils.repeat(" ", 8) ++ "\t\tfoo", .expected = "┃ foo" },
        // 77 text columns: ten tabs reach the row's last column.
        .{ .cols = 80, .text = text_utils.repeat("\t", 11) ++ "foo", .expected = "┃ foo" },
        // A tab after text that fills the row is still the row's break.
        .{ .cols = 13, .text = "abcdefghij\t\tklm", .expected = "┃ abcdefghij\n┃ klm" },
        // A line of only tabs wider than the row still draws its rail.
        .{ .cols = 13, .text = "a\n\t\t\t\nb", .expected = "┃ a\n┃\n┃ b" },
    };
    for (cases) |case| {
        errdefer std.debug.print("cols={d} text=\"{s}\"\n", .{ case.cols, case.text });
        const card = try buildUserPromptCard(alloc, case.text, &.{}, case.cols);
        defer alloc.free(card);
        const shown = try cardRowsText(alloc, card, case.cols, @intCast(countRows(card) + 1));
        defer alloc.free(shown);
        try std.testing.expectEqualStrings(case.expected, shown);
    }
}

test "a tab in a filled message fills every cell it skips, and a full row's tab is its break" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);
    const cols: u16 = 20;

    // 'a' is in column 3 and the tab goes to the tab stop at column 9.
    const short = try buildUserPromptCard(alloc, "a\tb", &.{}, cols);
    defer alloc.free(short);
    var short_grid = try gridWithCard(alloc, short, cols, 2);
    defer short_grid.deinit();
    try expectFilledCardRow(&short_grid, 1, .{ .indexed = 255 }, dark_fill_256);
    try std.testing.expectEqual(@as(u21, 'a'), short_grid.cellAt(1, 3).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'b'), short_grid.cellAt(1, 9).?.codepoint);

    // The tab's spaces and the digits after it overflow the fill's width, so
    // the row breaks inside them and no character is drawn in the last
    // column.
    const full = try buildUserPromptCard(alloc, "a\t123456789012", &.{}, cols);
    defer alloc.free(full);
    const rows: u16 = @intCast(countRows(full));
    try std.testing.expectEqual(@as(u16, 2), rows);
    var full_grid = try gridWithCard(alloc, full, cols, rows + 1);
    defer full_grid.deinit();
    try expectFillEndsWithTheText(&full_grid, rows, .{ .indexed = 255 }, dark_fill_256);
    try std.testing.expectEqual(@as(u21, 'a'), full_grid.cellAt(1, 3).?.codepoint);
    const drawn = try cardCharacters(alloc, full, cols, rows + 1);
    defer alloc.free(drawn);
    const wanted = try textCharacters(alloc, "a\t123456789012");
    defer alloc.free(wanted);
    try std.testing.expectEqualStrings(wanted, drawn);

    // A row breaks at a tab, and a tab on the next row goes to that row's
    // tab stop, as on a terminal.
    const wrapped = try buildUserPromptCard(alloc, "aaaaaaaaaaaaaaaa\tbb\tc", &.{}, cols);
    defer alloc.free(wrapped);
    const wrapped_rows: u16 = @intCast(countRows(wrapped));
    try std.testing.expectEqual(@as(u16, 2), wrapped_rows);
    var wrapped_grid = try gridWithCard(alloc, wrapped, cols, wrapped_rows + 1);
    defer wrapped_grid.deinit();
    try expectFillEndsWithTheText(&wrapped_grid, wrapped_rows, .{ .indexed = 255 }, dark_fill_256);
    try std.testing.expectEqual(@as(u21, 'a'), wrapped_grid.cellAt(1, 18).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'b'), wrapped_grid.cellAt(2, 3).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'c'), wrapped_grid.cellAt(2, 9).?.codepoint);
}

/// The visible rows of `card` on a grid of `cols`, trailing spaces cut and
/// empty rows left out, joined by line breaks. Owned by the caller.
fn cardRowsText(alloc: std.mem.Allocator, card: []const u8, cols: u16, rows: u16) ![]u8 {
    var grid = try gridWithCard(alloc, card, cols, rows);
    defer grid.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var row: u16 = 1;
    while (row <= rows) : (row += 1) {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        try grid.rowTextTrimmed(row, &text);
        if (text.items.len == 0) continue;
        if (out.items.len > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, text.items);
    }
    return out.toOwnedSlice(alloc);
}

/// Every row of a filled message keeps the rail's column on the terminal
/// background, fills the columns between the rail and the last column, and
/// leaves the last column an empty plain cell: the fill and the text end at
/// the same column, and the two gaps are one column each.
fn expectFillEndsWithTheText(
    grid: *const vt_emulator.Grid,
    rows: u16,
    rail_fg: vt_emulator.Color,
    fill: vt_emulator.Color,
) !void {
    var row: u16 = 1;
    while (row <= rows) : (row += 1) {
        const rail = grid.cellAt(row, 1).?;
        try std.testing.expectEqual(@as(u21, '┃'), rail.codepoint);
        try std.testing.expect(rail.style.bg.eql(.default));
        try std.testing.expect(rail.style.fg.eql(rail_fg));
        var col: u16 = 2;
        while (col < grid.cols) : (col += 1) {
            try std.testing.expect(grid.cellAt(row, col).?.style.bg.eql(fill));
        }
        const gap = grid.cellAt(row, grid.cols).?;
        try std.testing.expectEqual(@as(u21, ' '), gap.codepoint);
        try std.testing.expect(gap.style.eql(.{}));
    }
}

test "every character of a filled message stays on the fill, in word-wrapped rows" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);
    const cols: u16 = 24;
    // A line whose last word ends in the column the fill leaves clear: the
    // wrap without the fill puts "klmnopqrstu" there, and the fill must not.
    const text = "abcdefghi klmnopqrstuv";
    const expected = "┃ abcdefghi\n┃ klmnopqrstuv";

    const card = try buildUserPromptCard(alloc, text, &.{}, cols);
    defer alloc.free(card);
    const rows: u16 = @intCast(countRows(card));
    try std.testing.expectEqual(@as(u16, 2), rows);
    const shown = try cardRowsText(alloc, card, cols, rows + 1);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings(expected, shown);

    var grid = try gridWithCard(alloc, card, cols, rows + 1);
    defer grid.deinit();
    try expectFillEndsWithTheText(&grid, rows, .{ .indexed = 255 }, dark_fill_256);
}

test "a long unbreakable token in a filled message wraps inside the fill" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);
    const cols: u16 = 24;
    // 46 characters with no space to break at, so every row is a hard cut.
    const text = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ";
    const expected = "┃ abcdefghijklmnopqrstu\n┃ vwxyz0123456789ABCDEF\n┃ GHIJ";

    const card = try buildUserPromptCard(alloc, text, &.{}, cols);
    defer alloc.free(card);
    const rows: u16 = @intCast(countRows(card));
    const shown = try cardRowsText(alloc, card, cols, rows + 1);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings(expected, shown);

    var grid = try gridWithCard(alloc, card, cols, rows + 1);
    defer grid.deinit();
    try expectFillEndsWithTheText(&grid, rows, .{ .indexed = 255 }, dark_fill_256);
}

test "a filled line that exactly fills the fill takes one row, and one more character wraps" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);
    const cols: u16 = 24;
    // The rail, its space, 21 characters, and the gap fill the screen.
    const exact = try buildUserPromptCard(alloc, "abcdefghijklmnopqrstu", &.{}, cols);
    defer alloc.free(exact);
    try std.testing.expectEqual(@as(usize, 1), countRows(exact));
    var exact_grid = try gridWithCard(alloc, exact, cols, 2);
    defer exact_grid.deinit();
    try expectFillEndsWithTheText(&exact_grid, 1, .{ .indexed = 255 }, dark_fill_256);

    // One character more, and the last one moves to the next row.
    const over = try buildUserPromptCard(alloc, "abcdefghijklmnopqrstuv", &.{}, cols);
    defer alloc.free(over);
    try std.testing.expectEqual(@as(usize, 2), countRows(over));
    const shown = try cardRowsText(alloc, over, cols, 3);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("┃ abcdefghijklmnopqrstu\n┃ v", shown);
    var over_grid = try gridWithCard(alloc, over, cols, 3);
    defer over_grid.deinit();
    try expectFillEndsWithTheText(&over_grid, 2, .{ .indexed = 255 }, dark_fill_256);
}

test "a wide character at the fill's edge wraps whole and stays on the fill" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);
    const cols: u16 = 24;
    // Twelve glyphs, two columns each: ten fit the fill's width, two wrap.
    const text = "你好世界你好世界你好世界";
    const expected = "┃ 你好世界你好世界你好\n┃ 世界";

    const card = try buildUserPromptCard(alloc, text, &.{}, cols);
    defer alloc.free(card);
    const rows: u16 = @intCast(countRows(card));
    const shown = try cardRowsText(alloc, card, cols, rows + 1);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings(expected, shown);

    var grid = try gridWithCard(alloc, card, cols, rows + 1);
    defer grid.deinit();
    try expectFillEndsWithTheText(&grid, rows, .{ .indexed = 255 }, dark_fill_256);
    // No part of a wide glyph reaches the last column.
    var row: u16 = 1;
    while (row <= rows) : (row += 1) {
        var col: u16 = 2;
        while (col < cols) : (col += 1) {
            const cell = grid.cellAt(row, col).?;
            if (cell.width == 2) try std.testing.expect(col + 1 < cols);
        }
    }
}

test "an image badge at the fill's edge wraps whole and stays on the fill" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);
    const images = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/x.png"),
        .media_type = @constCast("image/png"),
    }};
    const cols: u16 = 24;
    const card = try buildUserPromptCardWithSkillTokensForTerminalPresentation(
        alloc,
        "[Image #1] 123456789012",
        &images,
        cols,
        &.{},
    );
    defer alloc.free(card);
    const rows: u16 = @intCast(countRows(card));
    const shown = try cardRowsText(alloc, card, cols, rows + 1);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("┃ [Image 1]\n┃ 123456789012", shown);

    var grid = try gridWithCard(alloc, card, cols, rows + 1);
    defer grid.deinit();
    try expectFillEndsWithTheText(&grid, rows, .{ .indexed = 255 }, dark_fill_256);
}

test "a queued message wraps inside the fill too" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);
    const cols: u16 = 24;
    const card = try buildUserPromptCardTailForTerminalPresentationInterruptible(
        alloc,
        "abcdefghi klmnopqrstuv",
        &.{},
        cols,
        &.{},
        8,
        null,
    );
    defer alloc.free(card);
    const rows: u16 = @intCast(countRows(card));
    var grid = try gridWithCard(alloc, card, cols, rows + 1);
    defer grid.deinit();
    try expectFillEndsWithTheText(&grid, rows, .{ .indexed = 255 }, dark_fill_256);
}

test "with the message background off the text wraps as it did before the fill" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    applyTheme(shared_theme.fx_dark, dark_terminal, false);
    const cols: u16 = 24;
    // The same 22 characters the fill wraps: without it they use the last
    // column, as they always did.
    const card = try buildUserPromptCard(alloc, "abcdefghijklmnopqrstuv", &.{}, cols);
    defer alloc.free(card);
    try std.testing.expectEqual(@as(usize, 1), countRows(card));
    const shown = try cardRowsText(alloc, card, cols, 2);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("┃ abcdefghijklmnopqrstuv", shown);
}

test "a filled message on a very narrow screen keeps the fill's promise or drops it" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    for ([_]u16{ 1, 2, 3, 4, 5, 6 }) |cols| {
        errdefer std.debug.print("cols={d}\n", .{cols});
        useFill(false, dark_terminal, false);
        const text = "ab cd";
        const card = try buildUserPromptCard(alloc, text, &.{}, cols);
        defer alloc.free(card);
        if (cols <= 3) {
            // No column is left between the rail and the gap, so the card
            // draws without the fill, exactly as it does with the setting off.
            setFillEnabled(false);
            const plain = try buildUserPromptCard(alloc, text, &.{}, cols);
            defer alloc.free(plain);
            try std.testing.expectEqualStrings(plain, card);
            setFillEnabled(true);
            continue;
        }
        const rows: u16 = @intCast(countRows(card));
        var grid = try gridWithCard(alloc, card, cols, rows + 1);
        defer grid.deinit();
        try expectFillEndsWithTheText(&grid, rows, .{ .indexed = 255 }, dark_fill_256);
    }

    // At four columns the text has one column, so a glyph two columns wide
    // cannot be on the fill at all. It is drawn from the text's column and
    // takes the terminal's own colors rather than being dropped or hidden.
    useFill(false, dark_terminal, false);
    const narrow = try buildUserPromptCard(alloc, "\u{4f60}", &.{}, 4);
    defer alloc.free(narrow);
    var narrow_grid = try gridWithCard(alloc, narrow, 4, 2);
    defer narrow_grid.deinit();
    const head = narrow_grid.cellAt(1, 3).?;
    try std.testing.expectEqual(@as(u21, 0x4f60), head.codepoint);
    try std.testing.expect(head.style.bg.eql(.default));
    try std.testing.expect(head.style.fg.eql(.default));
}

test "a glyph too wide for the fill's text area takes the terminal's own colors" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    const Case = struct { light: bool, terminal: Rgb, terminal_fg: Rgb, fill: vt_emulator.Color, fill_fg: vt_emulator.Color };
    // No background answer, and a theme on either side of the terminal: fx
    // guesses, so the fill brings its own text color, and text that leaves
    // the fill must go back to the terminal's.
    const cases = [_]Case{
        .{ .light = false, .terminal = .{ .r = 255, .g = 255, .b = 255 }, .terminal_fg = .{ .r = 0, .g = 0, .b = 0 }, .fill = dark_fill_256, .fill_fg = .{ .indexed = 255 } },
        .{ .light = true, .terminal = .{ .r = 0, .g = 0, .b = 0 }, .terminal_fg = .{ .r = 255, .g = 255, .b = 255 }, .fill = light_fill_256, .fill_fg = .{ .indexed = 235 } },
    };
    // Four columns leave the text one column, so a glyph two columns wide
    // cannot be on the fill: the only text that can leave it.
    const cols: u16 = 4;
    for (cases) |case| {
        useFill(case.light, null, false);
        const card = try buildUserPromptCard(alloc, "ab\u{4f60}", &.{}, cols);
        defer alloc.free(card);
        var grid = try gridWithCard(alloc, card, cols, 4);
        defer grid.deinit();
        // The letters stay on the fill with its text color.
        const body = grid.cellAt(1, 3).?;
        try std.testing.expect(body.style.bg.eql(case.fill));
        try std.testing.expect(body.style.fg.eql(case.fill_fg));

        // The wide glyph starts in the text's column and takes the terminal's
        // colors back for both of its cells.
        var glyph_row: u16 = 1;
        var found = false;
        while (glyph_row <= grid.rows) : (glyph_row += 1) {
            if (grid.cellAt(glyph_row, 3).?.codepoint != 0x4f60) continue;
            found = true;
            var col: u16 = 3;
            while (col <= cols) : (col += 1) {
                const cell = grid.cellAt(glyph_row, col).?;
                try std.testing.expect(cell.style.bg.eql(.default));
                try std.testing.expect(cell.style.fg.eql(.default));
            }
            const ratio = contrast(shownRgb(.default, case.terminal), shownRgb(.default, case.terminal_fg));
            try std.testing.expect(ratio >= 4.5);
        }
        try std.testing.expect(found);
    }
}

test "a tab at the last column of a filled row keeps its line break" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    const cols: u16 = 24;
    // The tab starts in the last column the fill can reach, so the spaces it
    // covers fall past this row.
    const text = "123456789012345678901\tbar";
    const expected = "┃ 123456789012345678901\n┃ bar";

    useFill(false, dark_terminal, false);
    const filled = try buildUserPromptCard(alloc, text, &.{}, cols);
    defer alloc.free(filled);
    const filled_rows = try cardRowsText(alloc, filled, cols, 3);
    defer alloc.free(filled_rows);

    setFillEnabled(false);
    const plain = try buildUserPromptCard(alloc, text, &.{}, cols);
    defer alloc.free(plain);
    const plain_rows = try cardRowsText(alloc, plain, cols, 3);
    defer alloc.free(plain_rows);

    // The fill draws the tab as spaces, and the text stays where it wraps
    // without it.
    try std.testing.expectEqualStrings(expected, plain_rows);
    try std.testing.expectEqualStrings(expected, filled_rows);
}

test "a theme change never tears the fill of a card built on another thread" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    const white: Rgb = .{ .r = 255, .g = 255, .b = 255 };
    // A fill of another length than white's.
    const blue: Rgb = .{ .r = 0, .g = 12, .b = 200 };
    useFill(true, white, true);

    const Flipper = struct {
        stop: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This(), first: Rgb, second: Rgb) void {
            var flip = false;
            while (!self.stop.load(.acquire)) : (flip = !flip) {
                applyTheme(shared_theme.fx_light, if (flip) second else first, true);
            }
        }
    };
    var flipper: Flipper = .{};
    const thread = try std.Thread.spawn(.{}, Flipper.run, .{ &flipper, white, blue });
    var joined = false;
    defer if (!joined) {
        flipper.stop.store(true, .release);
        thread.join();
    };

    const rows = [_][]const u8{
        shared_theme.fx_light.user_card_marker_style ++ "┃\x1b[0m\x1b[48;2;242;242;242m \x1b[1mhello\x1b[32X\x1b[0m\n",
        shared_theme.fx_light.user_card_marker_style ++ "┃\x1b[0m\x1b[48;2;0;11;190m \x1b[1mhello\x1b[32X\x1b[0m\n",
    };
    var torn: usize = 0;
    for (0..20_000) |_| {
        const card = try buildUserPromptCard(alloc, "hello", &.{}, 40);
        defer alloc.free(card);
        if (!std.mem.eql(u8, card, rows[0]) and !std.mem.eql(u8, card, rows[1])) torn += 1;
    }
    flipper.stop.store(true, .release);
    thread.join();
    joined = true;
    try std.testing.expectEqual(@as(usize, 0), torn);
}

test "user card fill continues after a skill name" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);

    const tokens = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = 4,
        .raw_end = 11,
        .name = "review",
        .path = "/tmp/review",
    }};
    const cols: u16 = 30;
    const card = try buildUserPromptCardWithSkillTokens(alloc, "use $review now", &.{}, cols, &tokens);
    defer alloc.free(card);
    try std.testing.expect(std.mem.find(u8, card, shared_theme.fx_dark.user_card_accent_style ++ "review\x1b[0m\x1b[48;5;236m\x1b[1m now") != null);
    var grid = try gridWithCard(alloc, card, cols, 2);
    defer grid.deinit();
    try expectFilledCardRow(&grid, 1, .{ .indexed = 255 }, dark_fill_256);
    const after_token = grid.cellAt(1, 3 + "use review ".len).?;
    try std.testing.expectEqual(@as(u21, 'n'), after_token.codepoint);
    try std.testing.expect(after_token.style.flags.bold);
}

test "user card fill reaches the right edge on a row with a linked image badge" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);

    const images = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/x.png"),
        .media_type = @constCast("image/png"),
    }};
    const cols: u16 = 30;
    const card = try buildUserPromptCardWithSkillTokensForTerminalPresentation(
        alloc,
        "[Image #1] the footer jumps",
        &images,
        cols,
        &.{},
    );
    defer alloc.free(card);
    var grid = try gridWithCard(alloc, card, cols, 2);
    defer grid.deinit();
    try expectFilledCardRow(&grid, 1, .{ .indexed = 255 }, dark_fill_256);
    try std.testing.expect(grid.cellAt(1, 3).?.style.hyperlink_id != 0);
}

test "user card fill stops at the end of the message" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);

    const cols: u16 = 20;
    const card = try buildUserPromptCard(alloc, "hello", &.{}, cols);
    defer alloc.free(card);
    var grid = try gridWithCard(alloc, card, cols, 3);
    defer grid.deinit();
    try grid.feed("next");
    try expectFilledCardRow(&grid, 1, .{ .indexed = 255 }, dark_fill_256);
    try expectUnfilledRow(&grid, 2);
}

test "user card fill is the same on a queued message" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    useFill(false, dark_terminal, false);

    const cols: u16 = 20;
    const card = try buildUserPromptCardTailForTerminalPresentationInterruptible(
        alloc,
        "also check the light theme",
        &.{},
        cols,
        &.{},
        8,
        null,
    );
    defer alloc.free(card);
    try std.testing.expectEqual(@as(usize, 2), countRows(card));
    var grid = try gridWithCard(alloc, card, cols, 3);
    defer grid.deinit();
    try expectFilledCardRow(&grid, 1, .{ .indexed = 255 }, dark_fill_256);
    try expectFilledCardRow(&grid, 2, .{ .indexed = 255 }, dark_fill_256);
}

/// The color a terminal shows for `color`, with `default` as its own
/// default; xterm's palette for the indexed colors fx writes.
fn shownRgb(color: vt_emulator.Color, default: Rgb) Rgb {
    return switch (color) {
        .default => default,
        .rgb => |rgb| .{ .r = rgb.r, .g = rgb.g, .b = rgb.b },
        .indexed => |index| if (index >= 232) blk: {
            const level: u8 = 8 + 10 * (index - 232);
            break :blk .{ .r = level, .g = level, .b = level };
        } else if (index >= 16) blk: {
            const steps = [_]u8{ 0, 95, 135, 175, 215, 255 };
            const cube = index - 16;
            break :blk .{ .r = steps[cube / 36], .g = steps[(cube / 6) % 6], .b = steps[cube % 6] };
        } else default,
    };
}

/// WCAG relative luminance.
fn luminance(rgb: Rgb) f64 {
    const channels = [_]u8{ rgb.r, rgb.g, rgb.b };
    const weights = [_]f64{ 0.2126, 0.7152, 0.0722 };
    var total: f64 = 0;
    for (channels, weights) |channel, weight| {
        const value = @as(f64, @floatFromInt(channel)) / 255.0;
        const linear = if (value <= 0.03928) value / 12.92 else std.math.pow(f64, (value + 0.055) / 1.055, 2.4);
        total += weight * linear;
    }
    return total;
}

fn contrast(a: Rgb, b: Rgb) f64 {
    const la = luminance(a);
    const lb = luminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

test "sent messages stay readable and keep the rail clear under every theme and terminal" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    // A theme file that sets the user card colors but, like every theme, no
    // fill: the fill comes from the terminal's background, not the theme.
    const custom_dark = try shared_theme.parse(arena.allocator(), "{\"type\":\"dark\",\"colors\":{\"user_card_marker\":\"#FFB86C\",\"user_card_accent\":\"#8BE9FD\"}}", .{});
    const custom_light = try shared_theme.parse(arena.allocator(), "{\"type\":\"light\",\"colors\":{\"user_card_marker\":\"#005CC5\"}}", .{});
    const vscode_dark = try shared_theme.parse(arena.allocator(), "{\"colors\":{\"editor.background\":\"#1E1E1E\",\"editor.foreground\":\"#D4D4D4\"},\"tokenColors\":[]}", .{});

    const Terminal = struct { bg: Rgb, fg: Rgb };
    const dark: Terminal = .{ .bg = .{ .r = 30, .g = 30, .b = 30 }, .fg = .{ .r = 220, .g = 220, .b = 220 } };
    const black: Terminal = .{ .bg = .{ .r = 0, .g = 0, .b = 0 }, .fg = .{ .r = 255, .g = 255, .b = 255 } };
    const light: Terminal = .{ .bg = .{ .r = 250, .g = 250, .b = 250 }, .fg = .{ .r = 30, .g = 30, .b = 30 } };
    const white: Terminal = .{ .bg = .{ .r = 255, .g = 255, .b = 255 }, .fg = .{ .r = 0, .g = 0, .b = 0 } };
    const Case = struct {
        name: []const u8,
        theme: shared_theme.Theme,
        terminal: Terminal,
        // Whether fx read the terminal's background: off for FX_THEME pins
        // and terminals that do not answer.
        answered: bool,
    };
    const cases = [_]Case{
        .{ .name = "fx dark, dark terminal", .theme = shared_theme.fx_dark, .terminal = dark, .answered = true },
        .{ .name = "fx dark, black terminal", .theme = shared_theme.fx_dark, .terminal = black, .answered = true },
        .{ .name = "fx light, light terminal", .theme = shared_theme.fx_light, .terminal = light, .answered = true },
        .{ .name = "fx light, white terminal", .theme = shared_theme.fx_light, .terminal = white, .answered = true },
        .{ .name = "custom dark", .theme = custom_dark, .terminal = dark, .answered = true },
        .{ .name = "custom light", .theme = custom_light, .terminal = light, .answered = true },
        .{ .name = "VS Code dark", .theme = vscode_dark, .terminal = dark, .answered = true },
        .{ .name = "dark guess, dark terminal", .theme = shared_theme.fx_dark, .terminal = dark, .answered = false },
        .{ .name = "light guess, light terminal", .theme = shared_theme.fx_light, .terminal = white, .answered = false },
        .{ .name = "FX_THEME=dark, light terminal", .theme = shared_theme.fx_dark, .terminal = white, .answered = false },
        .{ .name = "FX_THEME=light, dark terminal", .theme = shared_theme.fx_light, .terminal = black, .answered = false },
    };
    const cols: u16 = 24;
    for (cases) |case| {
        for ([_]bool{ true, false }) |truecolor| {
            for ([_]bool{ true, false }) |colors| {
                errdefer std.debug.print("theme matrix case: {s}, truecolor={}, colors={}\n", .{ case.name, truecolor, colors });
                vt_emulator.colors_enabled = colors;
                defer vt_emulator.colors_enabled = true;
                applyTheme(case.theme, if (case.answered) case.terminal.bg else null, truecolor);
                setFillEnabled(true);

                const card = try buildUserPromptCard(alloc, "hello world", &.{}, cols);
                defer alloc.free(card);
                // A terminal with colors shows what reaches it.
                vt_emulator.colors_enabled = true;
                var grid = try gridWithCard(alloc, card, cols, 2);
                defer grid.deinit();
                vt_emulator.colors_enabled = colors;

                const rail = grid.cellAt(1, 1).?;
                try std.testing.expectEqual(@as(u21, '┃'), rail.codepoint);
                try std.testing.expect(rail.style.bg.eql(.default));
                if (!colors) {
                    try std.testing.expect(std.mem.find(u8, card, "\x1b[48;") == null);
                    continue;
                }
                const fill = grid.cellAt(1, 2).?.style.bg;
                try std.testing.expect(!fill.eql(.default));
                var col: u16 = 2;
                while (col < cols) : (col += 1) {
                    try std.testing.expect(grid.cellAt(1, col).?.style.bg.eql(fill));
                }
                const gap = grid.cellAt(1, cols).?;
                try std.testing.expect(gap.codepoint == ' ' and gap.style.eql(.{}));
                const fill_rgb = shownRgb(fill, case.terminal.bg);
                const text_rgb = shownRgb(grid.cellAt(1, 3).?.style.fg, case.terminal.fg);
                // WCAG AA for body text.
                try std.testing.expect(contrast(fill_rgb, text_rgb) >= 4.5);
            }
        }
    }
}

test "pending terminal card keeps only the visible tail rows" {
    const alloc = std.testing.allocator;
    const card = try buildUserPromptCardTailForTerminalPresentationInterruptible(
        alloc,
        "row0\nrow1\nrow2\nrow3\nrow4",
        &.{},
        80,
        &.{},
        2,
        null,
    );
    defer alloc.free(card);

    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, card, "\n"));
    try std.testing.expect(std.mem.find(u8, card, "row0") == null);
    try std.testing.expect(std.mem.find(u8, card, "row2") == null);
    try std.testing.expect(std.mem.find(u8, card, "row3") != null);
    try std.testing.expect(std.mem.find(u8, card, "row4") != null);
}

test "a card row breaks only at a space outside a sequence, and keeps the sequence whole" {
    // From #4741's review: the break search and the trim before it read raw
    // bytes, so a space in an OSC 8 URL was taken as a break, and the trim
    // took the tab off `ESC` and a tab: either row ended inside a sequence.
    const linked = "aaaa \x1b]8;;file:///x y\x1b\\bbbb\x1b]8;;\x1b\\";
    const link_cut = wrapCut(linked, 6);
    try std.testing.expectEqualStrings("aaaa", linked[0..link_cut.keep_bytes]);
    try std.testing.expectEqual(@as(usize, 5), link_cut.skip_bytes);
    const tabbed = "ab\x1b\t cd";
    const tab_cut = wrapCut(tabbed, 2);
    try std.testing.expectEqualStrings("ab\x1b\t", tabbed[0..tab_cut.keep_bytes]);
    try std.testing.expectEqual(@as(usize, 5), tab_cut.skip_bytes);
}

test "transcript parent prompt shows typed sender and heavy dashed rail" {
    const alloc = std.testing.allocator;
    defer resetCardStyles();
    resetCardStyles();
    const text = @constCast("check retries\ncheck cancellation");
    const parent = try buildTranscriptPromptCard(alloc, .{
        .text = text,
        .author = .parent,
        .sender_name = "cool-agent",
    }, 48, &.{}, null);
    defer alloc.free(parent);
    try std.testing.expect(std.mem.startsWith(u8, parent, shared_theme.fx_dark.accent_style ++ "●"));
    try std.testing.expect(std.mem.find(u8, parent, shared_theme.fx_dark.dim_style ++ " sent by ") != null);
    try std.testing.expect(std.mem.find(u8, parent, shared_theme.fx_dark.system_notice_text_style ++ "cool-agent") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, parent, parent_turn_rail ++ reset_style ++ " " ++ prompt_text_style));

    const human = try buildTranscriptPromptCard(alloc, .{ .text = text, .sender_name = "cool-agent" }, 48, &.{}, null);
    defer alloc.free(human);
    const unchanged = try buildUserPromptCardWithSkillTokensForTerminalPresentation(alloc, text, &.{}, 48, &.{});
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(unchanged, human);
}

test "transcript parent prompt bounds and sanitizes the sender heading" {
    const alloc = std.testing.allocator;
    const unknown = try buildTranscriptPromptCard(alloc, .{ .text = @constCast("retry"), .author = .parent }, 48, &.{}, null);
    defer alloc.free(unknown);
    try std.testing.expect(std.mem.find(u8, unknown, "parent agent") != null);
    const card = try buildTranscriptPromptCard(alloc, .{
        .text = @constCast("retry"),
        .author = .parent,
        .sender_name = "bad\x1b[2J\nextra-long-name",
    }, 22, &.{}, null);
    defer alloc.free(card);
    const heading = card[0..std.mem.findScalar(u8, card, '\n').?];
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(heading) <= 22);
    try std.testing.expect(std.mem.find(u8, heading, "\x1b[2J") == null);
    try std.testing.expect(std.mem.endsWith(u8, heading, "…" ++ reset_style));
}
