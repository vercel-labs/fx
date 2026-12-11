//! Shows a frame in another theme's colors without drawing its rows again.
//! Each color that one theme gives a style slot becomes the color the other
//! theme gives the same slot, the pairs `theme_retint.tokens` names, so the
//! first slot wins when two slots share a color, as a theme switch's retint
//! does. The `/theme` list paints the screen through it while it previews a
//! theme, so the transcript, the saved theme, and the scrollback stay as
//! they are.

const std = @import("std");
const shared_theme = @import("../../core/shared/theme.zig");
const theme_retint = @import("../../core/shared/theme_retint.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;
const Color = vt_emulator.Color;
const Style = vt_emulator.Style;

/// Every slot pair, and one more for a pair the caller adds, such as the
/// fill behind a sent message, which no slot holds.
pub const max_pairs = theme_retint.max_tokens + 1;

const Pair = struct { from: Color, to: Color };

const Pairs = struct {
    items: [max_pairs]Pair = undefined,
    len: usize = 0,

    /// Keeps the first pair for a color, as `theme_retint.tokens` keeps the
    /// first slot for an escape.
    fn add(self: *Pairs, from: Color, to: Color) void {
        if (from == .default or self.len == self.items.len) return;
        for (self.items[0..self.len]) |pair| {
            if (pair.from.eql(from)) return;
        }
        self.items[self.len] = .{ .from = from, .to = to };
        self.len += 1;
    }

    fn map(self: *const Pairs, color: Color) Color {
        for (self.items[0..self.len]) |pair| {
            if (pair.from.eql(color)) return pair.to;
        }
        return color;
    }
};

pub const Recolor = struct {
    fg: Pairs = .{},
    bg: Pairs = .{},

    /// The map from `from`'s colors to `to`'s, then from `extra`'s first
    /// escape to its second. Reads each escape in `scratch`, which the
    /// caller may free as soon as this returns.
    pub fn between(scratch: Allocator, from: shared_theme.Theme, to: shared_theme.Theme, extra: ?theme_retint.Token) !Recolor {
        var reader = try EscapeReader.init(scratch);
        defer reader.deinit();
        var result: Recolor = .{};
        var buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
        for (theme_retint.tokens(from, to, &buf)) |token| try result.addToken(&reader, token);
        if (extra) |token| try result.addToken(&reader, token);
        return result;
    }

    fn addToken(self: *Recolor, reader: *EscapeReader, token: theme_retint.Token) !void {
        const old = try reader.style(token.from);
        const new = try reader.style(token.to);
        self.fg.add(old.fg, new.fg);
        self.bg.add(old.bg, new.bg);
    }

    pub fn isEmpty(self: *const Recolor) bool {
        return self.fg.len == 0 and self.bg.len == 0;
    }

    /// `old` in the other theme's colors; its emphasis and link stay.
    pub fn style(self: *const Recolor, old: Style) Style {
        var new = old;
        new.fg = self.fg.map(old.fg);
        new.bg = self.bg.map(old.bg);
        return new;
    }
};

/// Reads the style an escape sets, as a terminal would.
const EscapeReader = struct {
    grid: vt_emulator.Grid,

    fn init(alloc: Allocator) !EscapeReader {
        return .{ .grid = try vt_emulator.Grid.init(alloc, 1, 1) };
    }

    fn deinit(self: *EscapeReader) void {
        self.grid.deinit();
    }

    fn style(self: *EscapeReader, escape: []const u8) !Style {
        try self.grid.feed("\x1b[0m");
        try self.grid.feed(escape);
        return self.grid.current_style;
    }
};

test "a recolor gives each slot's color the other theme's color for that slot" {
    const alloc = std.testing.allocator;
    var from = shared_theme.fx_dark;
    from.name = "from";
    from.divider_style = "\x1b[38;2;1;2;3m";
    from.diff_added_word_style = "\x1b[48;2;10;20;30m";
    var to = from;
    to.name = "to";
    to.divider_style = "\x1b[38;5;99m";
    to.diff_added_word_style = "\x1b[48;2;40;50;60m";

    const recolor = try Recolor.between(alloc, from, to, null);
    const divider = recolor.style(.{ .fg = .{ .rgb = .{ .r = 1, .g = 2, .b = 3 } }, .flags = .{ .bold = true }, .hyperlink_id = 4 });
    try std.testing.expect(divider.fg.eql(.{ .indexed = 99 }));
    try std.testing.expect(divider.flags.bold);
    try std.testing.expectEqual(@as(u32, 4), divider.hyperlink_id);
    const word = recolor.style(.{ .bg = .{ .rgb = .{ .r = 10, .g = 20, .b = 30 } } });
    try std.testing.expect(word.bg.eql(.{ .rgb = .{ .r = 40, .g = 50, .b = 60 } }));
    // A color no slot of `from` gives, and the terminal's own, stay.
    const other: Style = .{ .fg = .{ .indexed = 7 } };
    try std.testing.expect(recolor.style(other).eql(other));
    try std.testing.expect(recolor.style(.{}).eql(.{}));
}

test "a recolor between one theme and itself changes nothing, and an extra pair maps too" {
    const alloc = std.testing.allocator;
    try std.testing.expect((try Recolor.between(alloc, shared_theme.fx_dark, shared_theme.fx_dark, null)).isEmpty());
    const fill = try Recolor.between(alloc, shared_theme.fx_dark, shared_theme.fx_dark, .{ .from = "\x1b[48;5;236m", .to = "\x1b[48;2;9;9;9m" });
    try std.testing.expect(fill.style(.{ .bg = .{ .indexed = 236 } }).bg.eql(.{ .rgb = .{ .r = 9, .g = 9, .b = 9 } }));
}

test "fx's dark theme recolors into a shipped theme's palette" {
    const alloc = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const dotmatrix = try shared_theme.parse(scratch.allocator(), shared_theme.namedTheme("dotmatrix").?.bytes(false), .{});
    const recolor = try Recolor.between(alloc, shared_theme.fx_dark, dotmatrix, null);
    try std.testing.expect(!recolor.isEmpty());
    var reader = try EscapeReader.init(alloc);
    defer reader.deinit();
    const old_divider = try reader.style(shared_theme.fx_dark.divider_style);
    const new_divider = try reader.style(dotmatrix.divider_style);
    try std.testing.expect(recolor.style(old_divider).fg.eql(new_divider.fg));
}
