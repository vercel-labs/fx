//! `fx theme`: the themes fx can show and the one a run uses, with no
//! interactive terminal, in text and JSON from one snapshot.

const std = @import("std");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("cli_flags.zig");
const output_contracts = @import("../output/output_contracts.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const themes = @import("../themes/themes.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const Verb = enum { list, show };

pub const Options = struct {
    verb: Verb = .list,
    format: output_contracts.OutputFormat = .text,
};

pub fn parseArgs(args: []const [:0]const u8) error{InvalidThemeArgs}!Options {
    var options: Options = .{};
    var verb_word: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.json_only_options, args);
    // `--json` is the only flag.
    while (parser.next() catch return error.InvalidThemeArgs) |item| switch (item) {
        .option => options.format = .json,
        .positional => |word| {
            if (verb_word != null) return error.InvalidThemeArgs;
            verb_word = word;
        },
    };
    const word = verb_word orelse return options;
    options.verb = verbFor(word) orelse return error.InvalidThemeArgs;
    return options;
}

fn verbFor(word: []const u8) ?Verb {
    for (builtin_commands.theme_subcommands) |subcommand| {
        if (subcommand.matches(word)) return std.meta.stringToEnum(Verb, subcommand.name());
    }
    return null;
}

/// Where a `theme` setting in settings.json is: the top level, or this
/// workspace's override.
pub const SettingOrigin = enum { global, workspace };

/// Most bytes of a theme value `fx theme show` repeats, after escapes.
const max_value_bytes = 256;

/// The output of `options.verb` for a run whose `theme` setting is
/// `setting`, found at `setting_origin`, in `arena`.
pub fn render(arena: Allocator, options: Options, setting: ?[]const u8, setting_origin: SettingOrigin) ![]u8 {
    var catalog = try themes.scanProfile(arena);
    defer catalog.deinit();
    const configured = themes.configured(setting);
    return switch (options.verb) {
        .list => (try listSnapshot(arena, &catalog, configured.value)).render(arena, options.format),
        .show => (try showSnapshot(arena, &catalog, configured, setting_origin, themes.terminalModeFromEnv())).render(arena, options.format),
    };
}

fn listSnapshot(arena: Allocator, catalog: *const themes.Catalog, current: themes.Value) !output_contracts.ThemeListSnapshot {
    const ordered = try themes.menuOrder(arena, catalog.entries);
    const rows = try arena.alloc(output_contracts.ThemeEntrySnapshot, ordered.len);
    for (ordered, rows) |entry, *row| {
        row.* = .{
            .name = entry.name,
            .source = @tagName(entry.kind),
            .mode = if (entry.problem != null) null else if (entry.light) |light| themes.modeText(light) else "both",
            .about = try themes.describe(arena, entry),
            .file = if (entry.kind == .file) try filePath(arena, entry.name) else null,
            .mod = entry.mod,
            .problem = try problemText(arena, entry),
            .current = themes.isCurrent(entry, current.text()),
        };
    }
    return .{ .themes = rows, .capped = catalog.capped, .cap = themes.max_files_per_folder };
}

fn showSnapshot(
    arena: Allocator,
    catalog: *const themes.Catalog,
    configured: themes.Configured,
    setting_origin: SettingOrigin,
    detected: ?themes.Mode,
) !output_contracts.ThemeShowSnapshot {
    const terminal = themes.terminalMode(configured.value, detected);
    // With no word from the terminal, fx shows dark colors.
    const light = if (terminal) |mode| mode.light else false;
    const value = try safeValue(arena, configured.value.text());
    var snapshot: output_contracts.ThemeShowSnapshot = .{
        .value = value,
        .origin = originText(configured.origin, setting_origin),
        .variable = if (configured.origin == .env) "FX_THEME" else null,
        .shown = value,
        .source = "reserved",
        .mode = themes.modeText(light),
        .terminal_mode = if (terminal) |mode| themes.modeText(mode.light) else null,
        .terminal_mode_from = if (terminal) |mode| @tagName(mode.from) else "unknown",
    };
    const name = switch (configured.value) {
        .named => |name| name,
        .off, .fx, .light, .dark => return snapshot,
    };
    var resolved = themes.resolveNamed(arena, name, light, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => themes.Resolved.missing,
    };
    // A file /theme lists but cannot pick gets the reason the list gives.
    if (resolved == .missing) {
        if (catalog.find(value)) |entry| {
            if (themes.brokenOf(entry)) |broken| resolved = .{ .broken = broken };
        }
    }
    switch (resolved) {
        .theme => {
            const entry = catalog.find(name) orelse {
                // Past the list's cap of files in one folder, the loader
                // still finds a theme: the person's file, or else a mod's.
                if (try themes.hasProfileFile(arena, name)) {
                    snapshot.source = "file";
                    snapshot.file = try filePath(arena, name);
                } else {
                    snapshot.source = "mod";
                }
                return snapshot;
            };
            snapshot.source = @tagName(entry.kind);
            snapshot.mod = entry.mod;
            if (entry.kind == .file) snapshot.file = try filePath(arena, try shownFile(arena, entry, light));
        },
        .other_mode => {
            snapshot.shown = "fx";
            var text: std.Io.Writer.Allocating = .init(arena);
            try themes.writeOtherModeNotice(&text.writer, value, light);
            snapshot.problems = try arena.dupe(output_contracts.ThemeProblemSnapshot, &.{
                .{ .level = "warning", .why = text.written() },
            });
        },
        .missing, .broken => {
            snapshot.shown = "fx";
            // A named value always has an origin: only `fx` is a default.
            const why = (try themes.fallbackNotice(arena, configured.origin.?, value, &resolved, null)).?;
            const file: ?[]const u8 = switch (resolved) {
                .broken => |*broken| if (broken.mod() == null and broken.problem != .in_two_mods)
                    try filePath(arena, try safeValue(arena, broken.file()))
                else
                    null,
                else => null,
            };
            snapshot.problems = try arena.dupe(output_contracts.ThemeProblemSnapshot, &.{
                .{ .file = file, .level = "error", .why = why },
            });
        },
    }
    return snapshot;
}

fn originText(origin: ?themes.Origin, setting_origin: SettingOrigin) []const u8 {
    return switch (origin orelse return "default") {
        .env => "env",
        .settings => @tagName(setting_origin),
    };
}

/// `text` with bad UTF-8 and the bytes a terminal acts on written as
/// escapes, cut to `max_value_bytes` with an ellipsis.
fn safeValue(arena: Allocator, text: []const u8) ![]const u8 {
    const whole = try arena.print("{f}", .{text_utils.terminalSafe(text)});
    if (whole.len <= max_value_bytes) return whole;
    const buf = try arena.alloc(u8, max_value_bytes);
    return arena.print("{s}\u{2026}", .{text_utils.writeTerminalSafePrefix(buf, text)});
}

/// The file whose colors show for `entry` on a terminal in `light` mode:
/// its own, or its sibling for the other mode, as the loader picks it.
fn shownFile(arena: Allocator, entry: *const themes.Entry, light: bool) ![]const u8 {
    const entry_light = entry.light orelse return entry.name;
    if (entry_light == light) return entry.name;
    return try themes.siblingName(arena, entry.name, light) orelse entry.name;
}

fn filePath(arena: Allocator, stem: []const u8) ![]const u8 {
    return arena.print("{s}/themes/{s}.json", .{ profile_paths.displayRoot(), stem });
}

fn problemText(arena: Allocator, entry: *const themes.Entry) !?[]const u8 {
    var broken = themes.brokenOf(entry) orelse return null;
    var text: std.Io.Writer.Allocating = .init(arena);
    try themes.writeBroken(&text.writer, &broken);
    return text.written();
}

test "fx theme reads list as the default, ls as list, and show" {
    try std.testing.expectEqual(Verb.list, (try parseArgs(&.{})).verb);
    try std.testing.expectEqual(Verb.list, (try parseArgs(&.{"ls"})).verb);
    const show = try parseArgs(&.{ "show", "--json" });
    try std.testing.expectEqual(Verb.show, show.verb);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, show.format);
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{"current"}));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "show", "list" }));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{"--jsno"}));
}

test "fx theme show says which mode shows and how fx knows the terminal's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var catalog = try themes.builtinCatalog(std.testing.allocator);
    defer catalog.deinit();

    const pinned = try showSnapshot(arena, &catalog, .{ .value = .light, .origin = .env }, .global, .{ .light = false, .from = .colorfgbg });
    try std.testing.expectEqualStrings("light", pinned.mode);
    try std.testing.expectEqualStrings("light", pinned.terminal_mode.?);
    try std.testing.expectEqualStrings("pin", pinned.terminal_mode_from);
    try std.testing.expectEqualStrings("env", pinned.origin);
    try std.testing.expectEqualStrings("FX_THEME", pinned.variable.?);

    const unknown = try showSnapshot(arena, &catalog, .{ .value = .fx, .origin = null }, .global, null);
    try std.testing.expectEqualStrings("dark", unknown.mode);
    try std.testing.expect(unknown.terminal_mode == null);
    try std.testing.expectEqualStrings("unknown", unknown.terminal_mode_from);
    try std.testing.expectEqualStrings("default", unknown.origin);
    try std.testing.expect(unknown.variable == null);

    const shipped = try showSnapshot(arena, &catalog, .{ .value = .{ .named = "geist" }, .origin = .settings }, .workspace, .{ .light = true, .from = .colorfgbg });
    try std.testing.expectEqualStrings("geist", shipped.shown);
    try std.testing.expectEqualStrings("shipped", shipped.source);
    try std.testing.expectEqualStrings("workspace", shipped.origin);
    try std.testing.expectEqualStrings("light", shipped.mode);
    try std.testing.expectEqualStrings("light", shipped.terminal_mode.?);
    try std.testing.expectEqualStrings("colorfgbg", shipped.terminal_mode_from);
    try std.testing.expectEqual(@as(usize, 0), shipped.problems.len);

    const missing = try showSnapshot(arena, &catalog, .{ .value = .{ .named = "typo" }, .origin = .settings }, .global, null);
    try std.testing.expectEqualStrings("fx", missing.shown);
    try std.testing.expectEqual(@as(usize, 1), missing.problems.len);
    try std.testing.expectEqualStrings("error", missing.problems[0].level);
    try std.testing.expect(missing.problems[0].file == null);
}

test "fx theme show gives a file /theme cannot pick the reason the list gives" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var catalog = try themes.builtinCatalog(std.testing.allocator);
    defer catalog.deinit();
    const entries = try arena.alloc(themes.Entry, catalog.entries.len + 1);
    @memcpy(entries[0..catalog.entries.len], catalog.entries);
    entries[catalog.entries.len] = .{ .name = "my theme", .kind = .file, .problem = .bad_name };
    var listed = catalog;
    listed.entries = entries;

    const shown = try showSnapshot(arena, &listed, .{ .value = .{ .named = "my theme" }, .origin = .settings }, .global, null);
    try std.testing.expectEqual(@as(usize, 1), shown.problems.len);
    try std.testing.expect(std.mem.find(u8, shown.problems[0].why, "has a name /theme can't take") != null);
    try std.testing.expect(std.mem.endsWith(u8, shown.problems[0].file.?, "/themes/my theme.json"));

    const list = try listSnapshot(arena, &listed, .{ .named = "my theme" });
    const row = list.themes[list.themes.len - 1];
    try std.testing.expectEqualStrings("my theme", row.name);
    try std.testing.expect(std.mem.find(u8, row.problem.?, "has a name /theme can't take") != null);
    try std.testing.expect(!row.current);
}

test "fx theme show writes a value of bad UTF-8 or of any length as short, safe text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("bad\\xff\\xfe", try safeValue(arena, "bad\xff\xfe"));
    const long = try arena.alloc(u8, 100 * 1024);
    @memset(long, 'a');
    const cut = try safeValue(arena, long);
    try std.testing.expect(cut.len <= max_value_bytes + "\u{2026}".len);
    try std.testing.expect(std.mem.endsWith(u8, cut, "\u{2026}"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
}
