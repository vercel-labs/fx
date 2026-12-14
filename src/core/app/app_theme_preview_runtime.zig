//! The `/theme` list's live preview. While the list shows a theme other than
//! the one in use, every band a frame paints takes that theme's colors by the
//! retint a theme switch uses (`frame_surface.FrameSurface.shown_theme`), and
//! nothing else changes: the active theme, the
//! transcript, the scrollback, and `settings.json` stay as they are, so no
//! other chat and no other fx sees it. Enter on a row is the real choice,
//! which runs `/theme <name>`; Esc, or an edit that hides the list, shows
//! the theme in use again. Each frame derives the preview from the list
//! (`sync`), so no key needs a preview step of its own.

const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const shared_theme = @import("../shared/theme.zig");
const theme_retint = @import("../shared/theme_retint.zig");
const themes = @import("../themes/themes.zig");
const vt_emulator = @import("../terminal/engine.zig");
const ui_render = @import("../../ui/render.zig");
const render_engine = @import("../../ui/render_engine.zig");
const user_message_card = @import("../../ui/assistant/user_message_card.zig");
const input_completion_runtime = @import("input_completion_runtime.zig");

const ScreenColors = render_engine.terminal_diff.ScreenColors;

/// The longest theme name the preview keeps; a longer one is never a
/// theme's (`themes.validThemeName`).
const max_name_bytes = 64;

pub const State = struct {
    /// The theme the screen shows in place of the one in use, or null.
    shown: ?Shown = null,
    /// The last theme the list highlighted and what it resolved to, kept so
    /// a frame that highlights the same row reads no file.
    resolved: Resolved = .{},

    pub fn deinit(self: *State) void {
        if (self.shown) |*shown| shown.deinit();
        self.resolved.deinit();
        self.* = .{};
    }
};

const Shown = struct {
    /// The escape map from the theme in use to the shown theme, and the fill
    /// behind a sent message, which no slot holds. The map owns copies of its
    /// escapes in `escapes`, because the themes it was built from can be
    /// freed while it shows: the list frees a theme file's theme when it
    /// moves to another file with the same colors, which keeps this map.
    map_buf: [theme_retint.max_tokens + 1]theme_retint.Token = undefined,
    map_len: usize = 0,
    escapes: std.heap.ArenaAllocator,
    colors: ScreenColors,
    /// The themes the map is between, so a change of either, as when another
    /// surface chose a theme, builds it again.
    from_key: u64,
    to_key: u64,
    /// A frame scrolled rows off the screen while it showed this theme, so
    /// the scrollback holds rows in its colors.
    scrolled_into_history: bool = false,

    fn deinit(self: *Shown) void {
        self.escapes.deinit();
    }

    fn map(self: *const Shown) []const theme_retint.Token {
        return self.map_buf[0..self.map_len];
    }

    /// Adds `token` to the map as a copy, so it outlives the escapes it was
    /// built from.
    fn add(self: *Shown, token: theme_retint.Token) error{OutOfMemory}!void {
        const arena = self.escapes.allocator();
        const from = try arena.dupe(u8, token.from);
        const to = try arena.dupe(u8, token.to);
        self.map_buf[self.map_len] = .{ .from = from, .to = to };
        self.map_len += 1;
    }
};

const Resolved = struct {
    name_buf: [max_name_bytes]u8 = undefined,
    name_len: usize = 0,
    light: bool = false,
    truecolor: bool = false,
    /// Null when the name does not load, so Enter would keep the theme in use.
    theme: ?shared_theme.Theme = null,
    arena: ?std.heap.ArenaAllocator = null,

    fn deinit(self: *Resolved) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    fn holds(self: *const Resolved, name: []const u8, light: bool, truecolor: bool) bool {
        return self.name_len > 0 and std.mem.eql(u8, self.name_buf[0..self.name_len], name) and
            self.light == light and self.truecolor == truecolor;
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const Completion = input_completion_runtime.CompletionRuntime(App);
        const AppAgent = @FieldType(App, "main_agent");

        /// Puts the list's highlight on the theme in use until the person
        /// moves it, as `/model` starts on the model in use, and makes the
        /// screen show the highlighted theme. Runs before each frame.
        pub fn sync(app: *App, agent: *AppAgent) void {
            // A screen of its own, such as the full transcript, draws in the
            // theme in use (`screenTheme` gives it none), so nothing is
            // previewed under it.
            const list = if (alternateScreenDraws(app)) null else Completion.themeList(app, agent);
            if (list) |open| {
                // The footer draws the row the keys act on, scrolled into view.
                if (!open.moved) Completion.highlightSlashCompletion(app, agent, open.index);
            } else {
                // A theme file may change before the list opens again.
                app.theme_preview.resolved.deinit();
            }
            const wanted = if (list) |open| open.highlighted() else null;
            show(app, wanted) catch |err| {
                // The screen keeps the theme in use; the list still works.
                debug_trace.logf("theme", "theme_preview_failed err={s}", .{@errorName(err)});
                stopShowing(app);
            };
        }

        fn alternateScreenDraws(app: *const App) bool {
            if (comptime !@hasField(App, "terminal")) return false;
            return app.terminal.alternate_screen_owner != .none;
        }

        /// The theme the next frame shows in place of the one in use.
        pub fn screenTheme(app: *const App) ?render_engine.frame_builder.ScreenTheme {
            const shown = if (app.theme_preview.shown) |*shown| shown else return null;
            return .{ .map = shown.map(), .colors = shown.colors };
        }

        /// Records that a frame that showed the preview scrolled rows off
        /// the screen, which the terminal kept in their preview colors.
        pub fn noteScrolledIntoHistory(app: *App) void {
            if (app.theme_preview.shown) |*shown| shown.scrolled_into_history = true;
        }

        fn show(app: *App, wanted: ?[]const u8) !void {
            // Without colors every theme looks the same.
            const name = wanted orelse return stopShowing(app);
            if (!vt_emulator.colors_enabled) return stopShowing(app);
            const to = (try resolve(app, name)) orelse return stopShowing(app);
            const from = shared_theme.current();
            const from_key = themeKey(from);
            const to_key = themeKey(to);
            if (from_key == to_key) return stopShowing(app);
            var scrolled_into_history = false;
            if (app.theme_preview.shown) |shown| {
                if (shown.from_key == from_key and shown.to_key == to_key) return;
                scrolled_into_history = shown.scrolled_into_history and shown.from_key == from_key;
            }

            const next = try buildShown(app.alloc, from, to, from_key, to_key, scrolled_into_history);
            if (app.theme_preview.shown) |*old| old.deinit();
            // From here the state owns the map: a failed redraw leaves it
            // whole, and `sync` ends the preview, which frees it once.
            app.theme_preview.shown = next;
            // The agent's programs get the mode of the background shown
            // (`tests/tla/theme/TerminalColors.tla` OneMode).
            shared_theme.noteShownBackground(shownBackgroundLight(to));
            try redrawScreen(app);
        }

        /// The map that shows `to` in place of `from`. The caller owns it.
        fn buildShown(alloc: std.mem.Allocator, from: shared_theme.Theme, to: shared_theme.Theme, from_key: u64, to_key: u64, scrolled_into_history: bool) error{OutOfMemory}!Shown {
            var next: Shown = .{
                .escapes = .init(alloc),
                .colors = .of(to),
                .from_key = from_key,
                .to_key = to_key,
                .scrolled_into_history = scrolled_into_history,
            };
            errdefer next.deinit();
            var slot_buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
            for (theme_retint.tokens(from, to, &slot_buf)) |token| try next.add(token);
            const to_background = if (to.background) |rgb| ui_render.TerminalRgb{ .r = rgb.r, .g = rgb.g, .b = rgb.b } else ui_render.activeTerminalBackground();
            var fill_from_buf: [user_message_card.fill_style_bytes]u8 = undefined;
            var fill_to_buf: [user_message_card.fill_style_bytes]u8 = undefined;
            const fill: theme_retint.Token = .{
                .from = user_message_card.activeFillStyle(&fill_from_buf),
                .to = user_message_card.fillStyleFor(to, to_background, ui_render.truecolorIsEnabled(), &fill_to_buf),
            };
            if (fill.from.len > 0 and !std.mem.eql(u8, fill.from, fill.to)) try next.add(fill);
            return next;
        }

        fn stopShowing(app: *App) void {
            var shown = app.theme_preview.shown orelse return;
            defer shown.deinit();
            app.theme_preview.shown = null;
            const now = shared_theme.current();
            shared_theme.noteShownBackground(shownBackgroundLight(now));
            // A theme chosen meanwhile drew every row again in its colors.
            if (shown.from_key != themeKey(now)) return;
            const redraw = if (shown.scrolled_into_history) redrawWithScrollback(app) else redrawScreen(app);
            redraw catch |err| {
                debug_trace.logf("theme", "theme_preview_redraw_failed err={s}", .{@errorName(err)});
            };
        }

        /// Draws the scrollback again too, once, so no row keeps the
        /// preview's colors after it ends.
        fn redrawWithScrollback(app: *App) !void {
            debug_trace.logf("theme", "theme_preview_end_redraw scope=scrollback", .{});
            try app.shell.requestTerminalReset(&app.metrics);
            app.shell.render_requests.request(.transcript);
        }

        /// Every row of fx's screen is drawn again in the colors it shows
        /// now; rows in the scrollback stay.
        fn redrawScreen(app: *App) !void {
            const top: u16 = @max(app.shell.owned_top_row, 1);
            const bottom = app.shell.layout.rows;
            if (bottom < top) return;
            try app.shell.recordFrameInvalidation(.{ .reason = .screen_recolor, .top = top, .bottom = bottom });
            app.shell.render_requests.request(.transcript);
        }

        /// What `/theme <name>` would show now, or null when it would keep
        /// the theme in use because the name does not load.
        fn resolve(app: *App, name: []const u8) !?shared_theme.Theme {
            const light = ui_render.themeModeLight();
            const truecolor = ui_render.truecolorIsEnabled();
            const value = themes.parseValue(name) orelse return null;
            switch (value) {
                .off => return shared_theme.off(light),
                .fx => return shared_theme.builtin(light),
                .light => return shared_theme.builtin(true),
                .dark => return shared_theme.builtin(false),
                .named => {},
            }
            const cache = &app.theme_preview.resolved;
            if (cache.holds(name, light, truecolor)) return cache.theme;
            cache.deinit();
            if (name.len > max_name_bytes) return null;
            cache.arena = .init(app.alloc);
            var source: themes.Source = .{};
            defer source.deinit(app.alloc);
            const found = try source.resolve(app.alloc, cache.arena.?.allocator(), name, light, .{ .truecolor = truecolor });
            cache.theme = switch (found) {
                .theme => |theme| theme,
                // A theme with no file for this mode shows fx's own colors,
                // as the choice would.
                .other_mode => shared_theme.builtin(light),
                .missing, .broken => null,
            };
            @memcpy(cache.name_buf[0..name.len], name);
            cache.name_len = name.len;
            cache.light = light;
            cache.truecolor = truecolor;
            return cache.theme;
        }
    };
}

/// The mode of the background `theme` gives the terminal, or null when the
/// terminal keeps its own, as `ui_render.applyTheme` records it.
fn shownBackgroundLight(theme: shared_theme.Theme) ?bool {
    if (!vt_emulator.colors_enabled or theme.background == null) return null;
    return theme.light;
}

/// Tells two themes apart by everything a frame takes from them.
fn themeKey(theme: shared_theme.Theme) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (0..shared_theme.style_slot_count) |index| {
        const slot = shared_theme.styleSlot(theme, index);
        hasher.update(std.mem.asBytes(&slot.len));
        hasher.update(slot);
    }
    hasher.update(std.mem.asBytes(&theme.light));
    hasher.update(std.mem.asBytes(&theme.palette_only));
    for ([_]?shared_theme.Rgb{ theme.foreground, theme.background }) |color| {
        if (color) |rgb| hasher.update(&.{ 1, rgb.r, rgb.g, rgb.b }) else hasher.update(&.{0});
    }
    return hasher.final();
}

/// An app whose screen refuses every redraw, so a preview's redraw fails.
const RefusingRedrawApp = struct {
    alloc: std.mem.Allocator,
    theme_preview: State = .{},
    metrics: void = {},
    shell: Shell = .{},

    const Shell = struct {
        owned_top_row: u16 = 1,
        layout: struct { rows: u16 } = .{ .rows = 10 },
        render_requests: Requests = .{},

        const Invalidation = struct { reason: enum { screen_recolor }, top: u16, bottom: u16 };

        fn recordFrameInvalidation(_: *Shell, _: Invalidation) error{InvalidFrameInvalidationRange}!void {
            return error.InvalidFrameInvalidationRange;
        }

        fn requestTerminalReset(_: *Shell, _: *void) error{}!void {}
    };

    const Requests = struct {
        fn request(_: *Requests, _: @TypeOf(.transcript)) void {}
    };
};

test "a preview whose redraw fails keeps its map until the preview ends, and frees it once" {
    var app: RefusingRedrawApp = .{ .alloc = std.testing.allocator };
    defer app.theme_preview.deinit();
    const preview = Runtime(RefusingRedrawApp);
    try std.testing.expectError(error.InvalidFrameInvalidationRange, preview.show(&app, "light"));
    // The map stays whole for the frame that still shows it.
    const shown = app.theme_preview.shown orelse return error.TestExpectedShown;
    try std.testing.expect(shown.map().len > 0);
    for (shown.map()) |token| try std.testing.expect(std.mem.startsWith(u8, token.from, "\x1b["));
    // `sync` ends the preview after a failed show.
    preview.stopShowing(&app);
    try std.testing.expect(app.theme_preview.shown == null);
}

fn buildAndFreeShown(alloc: std.mem.Allocator) !void {
    var shown = try Runtime(RefusingRedrawApp).buildShown(alloc, shared_theme.fx_dark, shared_theme.fx_light, 1, 2, false);
    shown.deinit();
}

test "building a shown map frees what it took when an allocation fails" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, buildAndFreeShown, .{});
}

test "a shown map keeps its escapes after the themes it was built from are freed" {
    const alloc = std.testing.allocator;
    var shown: Shown = .{ .escapes = .init(alloc), .colors = .of(shared_theme.fx_dark), .from_key = 0, .to_key = 0 };
    defer shown.deinit();
    const from = try alloc.dupe(u8, "\x1b[38;5;245m");
    const to = try alloc.dupe(u8, "\x1b[38;2;200;160;240m");
    try shown.add(.{ .from = from, .to = to });
    @memset(from, 'x');
    @memset(to, 'x');
    alloc.free(from);
    alloc.free(to);
    try std.testing.expectEqualStrings("\x1b[38;5;245m", shown.map()[0].from);
    try std.testing.expectEqualStrings("\x1b[38;2;200;160;240m", shown.map()[0].to);
}

test "two themes that differ only in one slot are told apart, and a copy is not" {
    var other = shared_theme.fx_dark;
    try std.testing.expectEqual(themeKey(shared_theme.fx_dark), themeKey(other));
    other.divider_style = "\x1b[38;5;1m";
    try std.testing.expect(themeKey(shared_theme.fx_dark) != themeKey(other));
    other = shared_theme.fx_dark;
    other.background = .{ .r = 1, .g = 2, .b = 3 };
    try std.testing.expect(themeKey(shared_theme.fx_dark) != themeKey(other));
}
