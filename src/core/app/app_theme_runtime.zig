//! Keeps a running fx on the theme the profile names. Another surface can
//! change it, as `fx config set theme` or an edit to `settings.json` does, and
//! the active theme's file can change. The loop checks both every
//! `check_interval_ms`: one stat of `settings.json` and one of each file the
//! theme loads from, with a read only when one changed.

const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const shared_theme = @import("../shared/theme.zig");
const themes = @import("../themes/themes.zig");
const ui_render = @import("../../ui/render.zig");
const theme_monitor = @import("../../ui/terminal/theme_monitor.zig");
const profile_shortcuts = @import("../config/profile_shortcuts.zig");
const settings_store = @import("../config/settings_store.zig");

/// How often a running fx looks for a theme another surface chose. The
/// loop wakes every 250 ms anyway (`src/ui/loop_timeout.zig` `idle_ms`).
pub const check_interval_ms: i64 = 2_000;

pub const State = struct {
    next_check_ms: i64 = 0,
    /// The `settings.json` this fx last read the theme from. Null with
    /// `settings_seen` set means the profile had none.
    settings_stamp: ?profile_shortcuts.Stamp = null,
    settings_seen: bool = false,
    /// The active theme's files as last seen, and the theme they are for.
    files_stamp: ?u64 = null,
    files_for_buf: [themes.max_theme_name_bytes]u8 = undefined,
    files_for_len: usize = 0,
    /// The theme `/theme` chose while a finalize read the theme, which the
    /// loop applies once the hold ends (`main.zig` `collectThemeFacts`).
    held_choice: ?HeldChoice = null,

    /// Keeps `value`, a value `/theme` took, as the choice to apply once
    /// the hold ends, in place of one kept before.
    pub fn holdChoice(self: *State, value: []const u8) void {
        // A reserved word, or a name that loads, which `validThemeName` bounds.
        std.debug.assert(value.len <= themes.max_theme_name_bytes);
        var choice: HeldChoice = .{ .len = value.len };
        @memcpy(choice.buf[0..value.len], value);
        self.held_choice = choice;
    }

    /// The choice that waits, which the caller applies, and none after.
    pub fn takeHeldChoice(self: *State) ?HeldChoice {
        defer self.held_choice = null;
        return self.held_choice;
    }

    fn filesFor(self: *const State) []const u8 {
        return self.files_for_buf[0..self.files_for_len];
    }

    /// Records `stamp` as `name`'s files as last seen.
    fn noteFiles(self: *State, name: []const u8, stamp: ?u64) void {
        self.files_stamp = stamp;
        self.files_for_len = @min(name.len, self.files_for_buf.len);
        @memcpy(self.files_for_buf[0..self.files_for_len], name[0..self.files_for_len]);
    }

    /// Records the files of the theme that shows now, as `source` read them,
    /// so an edit made before the next check still applies. Startup and every
    /// theme switch call it once the source is in place.
    pub fn noteShownFiles(self: *State, source: *const themes.Source) void {
        const name = shared_theme.sourceName();
        self.noteFiles(name orelse "", if (name) |text| source.filesStamp(text) else null);
    }
};

const HeldChoice = struct {
    buf: [themes.max_theme_name_bytes]u8 = undefined,
    len: usize,

    pub fn text(self: *const HeldChoice) []const u8 {
        return self.buf[0..self.len];
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        /// Executes the wire writes planned by `Monitor.plan` in order: focus
        /// reporting first, then the theme probe. Never returns an error so the
        /// probe always executes or reports failure back to the monitor.
        pub fn executeAction(app: *App, action: theme_monitor.Action, now_ms: i64) void {
            const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
            switch (action.focus_mode) {
                .unchanged => {},
                .enable => {
                    if (app.terminal.enableFocusReporting()) {
                        monitor.noteFocusModeWritten(true);
                    } else |err| {
                        debug_trace.logf("theme", "theme_focus_reporting_enable_failed err={s}", .{@errorName(err)});
                    }
                },
                .disable => {
                    if (app.terminal.disableFocusReporting()) {
                        monitor.noteFocusModeWritten(false);
                    } else |err| {
                        debug_trace.logf("theme", "theme_focus_reporting_disable_failed err={s}", .{@errorName(err)});
                    }
                },
            }
            if (action.sent_held_scheme) {
                debug_trace.logf("theme", "theme_held_writes_sent", .{});
            }
            switch (action.probe) {
                .none => return,
                .rearm => {
                    debug_trace.logf("theme", "theme_notifications_rearmed", .{});
                    app.terminal.requestThemeRearm(action.include_scheme_query) catch |err| {
                        debug_trace.logf("theme", "theme_notifications_rearm_failed err={s}", .{@errorName(err)});
                    };
                },
                .fence => {
                    debug_trace.logf("theme", "theme_query_requested kind=response_fence", .{});
                    if (app.terminal.requestThemeResponseFence()) {
                        monitor.noteDa1Sent();
                    } else |err| {
                        monitor.noteDa1WriteUncertain();
                        monitor.failQuery(now_ms);
                        debug_trace.logf("theme", "theme_query_failed kind=response_fence err={s}", .{@errorName(err)});
                    }
                },
                .background => {
                    debug_trace.logf("theme", "theme_query_requested kind=background", .{});
                    if (app.terminal.requestThemeBackground()) {
                        monitor.noteDa1Sent();
                    } else |err| {
                        monitor.noteDa1WriteUncertain();
                        monitor.failQuery(now_ms);
                        debug_trace.logf("theme", "theme_query_failed kind=background err={s}", .{@errorName(err)});
                    }
                },
                .scheme => {
                    debug_trace.logf("theme", "theme_query_requested kind=scheme", .{});
                    if (app.terminal.requestThemeScheme(action.include_scheme_query)) {
                        monitor.noteDa1Sent();
                    } else |err| {
                        monitor.noteDa1WriteUncertain();
                        monitor.failQuery(now_ms);
                        debug_trace.logf("theme", "theme_query_failed kind=scheme err={s}", .{@errorName(err)});
                    }
                },
                .scheme_and_background => {
                    debug_trace.logf("theme", "theme_query_requested kind=background reason=combined", .{});
                    if (app.terminal.requestThemeSchemeAndBackground(action.include_scheme_query)) {
                        monitor.noteDa1Sent();
                    } else |err| {
                        monitor.noteDa1WriteUncertain();
                        monitor.failQuery(now_ms);
                        debug_trace.logf("theme", "theme_query_failed kind=background reason=combined err={s}", .{@errorName(err)});
                    }
                },
            }
        }

        /// Runs on the loop's tick, at most every `check_interval_ms`.
        pub fn collect(app: *App, now_ms: i64) void {
            const state = &app.theme_sync;
            if (now_ms < state.next_check_ms) return;
            state.next_check_ms = io_mod.addMillis(now_ms, check_interval_ms);
            followSettings(app) catch |err| {
                debug_trace.logf("theme", "theme_settings_check_failed err={s}", .{@errorName(err)});
            };
            followActiveFiles(app) catch |err| {
                debug_trace.logf("theme", "theme_file_check_failed err={s}", .{@errorName(err)});
            };
        }

        /// Applies the profile's theme when it differs from the one showing.
        /// `FX_THEME` wins over the setting, as it does when fx starts.
        fn followSettings(app: *App) !void {
            if (themes.envOverride() != null) return;
            const home = io_mod.homeDir() orelse return;
            const state = &app.theme_sync;
            const stamp = try profile_shortcuts.stampOf(app.alloc, home);
            if (state.settings_seen and std.meta.eql(stamp, state.settings_stamp)) return;
            const first = !state.settings_seen;
            state.settings_stamp = stamp;
            state.settings_seen = true;

            const saved = try readSettingsTheme(app.alloc, home);
            defer if (saved) |text| app.alloc.free(text);
            const value = (if (saved) |text| themes.parseValue(text) else null) orelse themes.Value.fx;
            const wanted = value.text();
            if (std.mem.eql(u8, wanted, themes.activeValue())) return;
            // The first look records what startup read; a change made since
            // startup still applies.
            debug_trace.logf("theme", "theme_setting_changed first_check={s}", .{if (first) "true" else "false"});

            if (value == .named) {
                const found = try themes.check(app.alloc, value.named, ui_render.themeModeLight());
                const resolved: ?themes.Resolved = switch (found) {
                    .loads => null,
                    .missing => .missing,
                    .broken => |broken| .{ .broken = broken },
                };
                if (resolved) |*result| {
                    const body = try themes.fallbackNotice(app.alloc, .settings, value.named, result, try themes.shownValue(app.alloc, ui_render.themeModeLight()));
                    defer if (body) |text| app.alloc.free(text);
                    if (body) |text| try app.writeDomainNotice(.{ .topic = "theme", .tone = .warning, .body = text }, true);
                    return;
                }
            }
            _ = try app.applyThemeSetting(wanted);
            const body = try app.alloc.print("{f} · from settings.json", .{text_utils.terminalSafe(wanted)});
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{ .topic = "theme", .tone = .neutral, .body = body }, true);
        }

        /// Marks `settings.json` as read when it names `value`, the held
        /// `/theme` choice that the caller just said does not load, so the
        /// next check does not say it again. A theme another surface saved
        /// since still applies.
        pub fn noteSettingsNaming(app: *App, value: []const u8) !void {
            const home = io_mod.homeDir() orelse return;
            // The stamp before the read, so a write between the two shows
            // as a change at the next check.
            const stamp = try profile_shortcuts.stampOf(app.alloc, home);
            const saved = try readSettingsTheme(app.alloc, home) orelse return;
            defer app.alloc.free(saved);
            const saved_value = themes.parseValue(saved) orelse return;
            if (!std.mem.eql(u8, saved_value.text(), value)) return;
            app.theme_sync.settings_stamp = stamp;
            app.theme_sync.settings_seen = true;
        }

        /// Draws the active theme again when one of its files changed, or
        /// keeps its colors and says why when the change broke it.
        fn followActiveFiles(app: *App) !void {
            if (comptime !@hasField(App, "theme_source")) return;
            const state = &app.theme_sync;
            const name = shared_theme.sourceName() orelse {
                state.noteFiles("", null);
                return;
            };
            const stamp = app.theme_source.filesStamp(name);
            if (!std.mem.eql(u8, state.filesFor(), name)) {
                state.noteFiles(name, stamp);
                return;
            }
            if (stamp == state.files_stamp) return;
            state.noteFiles(name, stamp);
            switch (try themes.check(app.alloc, name, ui_render.themeModeLight())) {
                .loads => _ = try app.applyThemeSetting(name),
                .missing => try writeKeptNotice(app, name, null),
                .broken => |broken| try writeKeptNotice(app, name, &broken),
            }
        }

        fn writeKeptNotice(app: *App, name: []const u8, broken: ?*const themes.Broken) !void {
            var body: std.Io.Writer.Allocating = .init(app.alloc);
            defer body.deinit();
            if (broken) |found| {
                try themes.writeBroken(&body.writer, found);
            } else {
                try body.writer.print("{f}'s file is gone", .{text_utils.terminalSafe(name)});
            }
            try body.writer.print(", so fx keeps {f}'s colors · fix the file, or pick another with /theme", .{text_utils.terminalSafe(name)});
            try app.writeDomainNotice(.{ .topic = "theme", .tone = .warning, .body = body.written() }, true);
        }
    };
}

/// The profile's `theme` value, or null when it sets none or cannot be
/// read. The caller owns the result.
fn readSettingsTheme(alloc: std.mem.Allocator, home: []const u8) !?[]u8 {
    var store = settings_store.Store.initFromHome(alloc, home, .read_only) catch |err| {
        // No profile folder, or one fx cannot open: no theme to follow.
        debug_trace.logf("theme", "theme_settings_unreadable err={s}", .{@errorName(err)});
        return null;
    };
    defer store.deinit(alloc);
    var primary = try store.loadPrimary(alloc);
    defer primary.deinit(alloc);
    const bytes = switch (primary) {
        .valid => |text| text,
        .absent, .invalid, .oversized => return null,
    };
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const value = parsed.value.object.get("theme") orelse return null;
    if (value != .string) return null;
    return try alloc.dupe(u8, value.string);
}

test "the settings theme reads only the theme key, and nothing from an unreadable profile" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try std.testing.expect(try readSettingsTheme(alloc, home) == null);
    try tmp.dir.createDirPath(io, ".fx");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/settings.json", .data = "{\"theme\":\"cursor-dark\",\"fast_mode\":true}" });
    const theme = (try readSettingsTheme(alloc, home)).?;
    defer alloc.free(theme);
    try std.testing.expectEqualStrings("cursor-dark", theme);
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/settings.json", .data = "{\"theme\":" });
    try std.testing.expect(try readSettingsTheme(alloc, home) == null);
}

test "a settings theme this fx does not have says so once while the file stays the same" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io, ".fx");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/settings.json", .data = "{\"theme\":\"nope\"}" });
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const FakeApp = struct {
        alloc: std.mem.Allocator,
        theme_sync: State = .{},
        notices: usize = 0,
        applied: usize = 0,

        pub fn writeDomainNotice(self: *@This(), _: anytype, _: bool) !void {
            self.notices += 1;
        }

        pub fn applyThemeSetting(self: *@This(), _: []const u8) !bool {
            self.applied += 1;
            return true;
        }
    };
    var app: FakeApp = .{ .alloc = alloc };
    Runtime(FakeApp).collect(&app, 0);
    try std.testing.expectEqual(@as(usize, 1), app.notices);
    // Later checks find the same file and say nothing more.
    Runtime(FakeApp).collect(&app, check_interval_ms);
    Runtime(FakeApp).collect(&app, 2 * check_interval_ms);
    try std.testing.expectEqual(@as(usize, 1), app.notices);
    try std.testing.expectEqual(@as(usize, 0), app.applied);
}
