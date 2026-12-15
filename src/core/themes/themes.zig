//! The themes fx can show and the one way to load them. Outside code
//! imports only this file.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const shared_theme = @import("../shared/theme.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const io_mod = @import("../shared/io.zig");
const terminal_env = @import("../shared/terminal_env.zig");
const source = @import("source.zig");
const catalog = @import("catalog.zig");
const schema = @import("schema.zig");

pub const LoadError = source.LoadError;
pub const Problem = source.Problem;
pub const Broken = source.Broken;
pub const Detail = source.Detail;
pub const Resolved = source.Resolved;
pub const Source = source.PinnedSource;
pub const resolveNamed = source.resolveNamed;
pub const Check = source.Check;
pub const check = source.check;
pub const validThemeName = source.validThemeName;
pub const max_theme_name_bytes = source.max_theme_name_bytes;
pub const siblingName = source.siblingName;
pub const FileCheck = source.FileCheck;
pub const NameCheck = source.NameCheck;
pub const checkName = source.checkName;
pub const checkPath = source.checkPath;
pub const Report = shared_theme.Report;
pub const Finding = shared_theme.Finding;
pub const Issue = shared_theme.Issue;
pub const top_level_keys = shared_theme.top_level_keys;
pub const color_slot_names = shared_theme.color_slot_names;
pub const syntax_slot_names = shared_theme.syntax_slot_names;
pub const writeSchema = schema.write;
pub const Found = source.Found;
pub const resolveNamedFound = source.resolveNamedFound;
pub const Catalog = catalog.Snapshot;
pub const Entry = catalog.Entry;
pub const EntryKind = catalog.Kind;
pub const Clash = catalog.Clash;
pub const Dirs = catalog.Dirs;
pub const Live = catalog.Live;
pub const describe = catalog.describe;
pub const menuOrder = catalog.menuOrder;
pub const isCurrent = catalog.isCurrent;
pub const max_files_per_folder = catalog.max_files_per_folder;

/// Lists the themes in `dirs` now, as `scanProfile` does for other folders.
pub fn scanIn(gpa: std.mem.Allocator, dirs: Dirs) !Catalog {
    return catalog.scan(gpa, dirs, null, null);
}

/// The themes that need no file: `off`, `fx`, and the ones fx ships.
pub fn builtinCatalog(gpa: std.mem.Allocator) !Catalog {
    return catalog.scan(gpa, .{}, null, null);
}

/// Lists the profile's themes now. For commands that may wait on the disk,
/// such as `fx config` and `fx doctor`; a running TUI reads `Live`.
pub fn scanProfile(gpa: std.mem.Allocator) !Catalog {
    var dirs_arena = std.heap.ArenaAllocator.init(gpa);
    defer dirs_arena.deinit();
    return catalog.scan(gpa, try Dirs.ofProfile(dirs_arena.allocator()), null, null);
}

/// Most names a list of choices spells out before it counts the rest.
const max_listed_choices = 24;

/// Writes the values a theme setting takes, as "off, fx, light, dark,
/// geist, ..., or beige": the reserved words, then every theme in `list`
/// that loads.
pub fn writeChoices(writer: *std.Io.Writer, list: *const Catalog) std.Io.Writer.Error!void {
    var names: [max_listed_choices + 1][]const u8 = undefined;
    var count: usize = 0;
    var more: usize = 0;
    for ([_][]const u8{ "off", "fx", "light", "dark" }) |word| {
        names[count] = word;
        count += 1;
    }
    for (list.entries) |entry| {
        if (entry.kind == .reserved or entry.problem != null) continue;
        if (count == max_listed_choices) {
            more += 1;
            continue;
        }
        names[count] = entry.name;
        count += 1;
    }
    for (names[0..count], 0..) |name, index| {
        if (index > 0) try writer.writeAll(if (index + 1 == count and more == 0) ", or " else ", ");
        try writer.writeAll(name);
    }
    if (more > 0) try fmt_rt.print(writer, ", or one of {d} more that /theme lists", .{more});
}

/// A `theme` value, as `settings.json`, `FX_THEME`, `fx config set theme`,
/// and `/theme` take it.
pub const Value = union(enum) {
    /// The terminal's own colors.
    off,
    /// fx's own colors, which follow the terminal's light or dark mode. The
    /// default.
    fx,
    light,
    dark,
    named: []const u8,

    /// The value as fx saves it: a reserved word in lower case, or the name.
    pub fn text(self: Value) []const u8 {
        return switch (self) {
            .named => |name| name,
            inline else => |_, tag| @tagName(tag),
        };
    }
};

/// The values that are not theme names, so a theme file cannot take one.
pub const reserved_values = [_][]const u8{ "off", "fx", "light", "dark" };

/// `FX_THEME`, which beats the `theme` setting: its text trimmed, or null
/// when it is unset or blank (`io_mod.envOverrideText`). Every reader of the
/// variable goes through it, so a padded or blank value reads the same in
/// `fx config`, the screen, and its notice.
pub fn envOverride() ?[]const u8 {
    return io_mod.envOverrideText("FX_THEME");
}

test "FX_THEME reads trimmed, and a blank value is unset" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    try std.testing.expect(envOverride() == null);
    for ([_][]const u8{ "", " ", " \t\r\n" }) |blank| {
        try env.put("FX_THEME", blank);
        try std.testing.expect(envOverride() == null);
    }
    for ([_][2][]const u8{ .{ "dark", "dark" }, .{ " dark ", "dark" }, .{ "\tsolarized light\n", "solarized light" } }) |case| {
        try env.put("FX_THEME", case[0]);
        try std.testing.expectEqualStrings(case[1], envOverride().?);
    }
    try env.put("FX_THEME", " Dark ");
    try std.testing.expectEqual(Value.dark, parseValue(envOverride().?).?);
}

/// Reads a `theme` value. Null for an empty one, which leaves the theme
/// unset. Reserved words match in any case.
pub fn parseValue(text: []const u8) ?Value {
    if (text.len == 0) return null;
    inline for (.{ "off", "fx", "light", "dark" }) |word| {
        if (std.ascii.eqlIgnoreCase(text, word)) return @field(Value, word);
    }
    return .{ .named = text };
}

/// The theme value in effect: the name `/theme` or startup chose, the
/// pinned `off`, `light`, or `dark`, or `fx`.
pub fn activeValue() []const u8 {
    if (shared_theme.sourceName()) |name| return name;
    return switch (shared_theme.sourcePin()) {
        .off => "off",
        .light => "light",
        .dark => "dark",
        .none => "fx",
    };
}

/// The theme value the `/theme` list marks current: `activeValue()`, or
/// none ("") while the active name does not show because its file for the
/// terminal's mode does not load. It reads no file, so the list can ask it
/// on every key.
pub fn markedValue() []const u8 {
    if (shared_theme.sourceName() != null and !shared_theme.sourceShown()) return "";
    return activeValue();
}

/// The theme value whose colors show, for a notice that says what fx keeps:
/// `activeValue()`, or null when the active name does not load and fx shows
/// its own colors in its place.
pub fn shownValue(gpa: std.mem.Allocator, terminal_light: bool) error{OutOfMemory}!?[]const u8 {
    const name = shared_theme.sourceName() orelse return activeValue();
    return switch (try check(gpa, name, terminal_light)) {
        .loads => name,
        .missing, .broken => null,
    };
}

/// Where a configured theme name came from.
pub const Origin = enum { settings, env };

/// The theme value a run uses, and where it came from.
pub const Configured = struct {
    value: Value,
    /// Null when neither `FX_THEME` nor the setting names one, so the value
    /// is the default, `fx`.
    origin: ?Origin,
};

/// The theme value a run uses: `FX_THEME` (`envOverride`), then the `theme`
/// setting, then `fx`.
pub fn configured(setting: ?[]const u8) Configured {
    if (envOverride()) |text| return .{ .value = parseValue(text).?, .origin = .env };
    if (setting) |text| {
        if (parseValue(text)) |value| return .{ .value = value, .origin = .settings };
    }
    return .{ .value = .fx, .origin = null };
}

/// How fx knows whether the terminal is light or dark.
pub const ModeFrom = enum {
    /// The theme value is `light` or `dark`, which fixes the mode.
    pin,
    /// `COLORFGBG` names the terminal's background.
    colorfgbg,
};

/// Whether the terminal is light or dark, and how fx knows.
pub const Mode = struct {
    light: bool,
    from: ModeFrom,
};

pub fn modeText(light: bool) []const u8 {
    return if (light) "light" else "dark";
}

/// The mode fx takes the terminal to be in for `value`: the one `light` or
/// `dark` fixes, or else `detected`. Null when nothing says; fx then shows
/// dark colors, as it does at startup when the terminal does not answer.
pub fn terminalMode(value: Value, detected: ?Mode) ?Mode {
    return switch (value) {
        .light => .{ .light = true, .from = .pin },
        .dark => .{ .light = false, .from = .pin },
        .off, .fx, .named => detected,
    };
}

/// The terminal's mode as this process's environment gives it, or null.
pub fn terminalModeFromEnv() ?Mode {
    const light = terminal_env.colorFgBgLightFromEnv() orelse return null;
    return .{ .light = light, .from = .colorfgbg };
}

/// Writes why fx shows its own colors for `name` on a terminal in `mode`,
/// when the theme has no file for that mode.
pub fn writeOtherModeNotice(writer: *std.Io.Writer, name: []const u8, light: bool) std.Io.Writer.Error!void {
    try writer.print("{f} has no {s} theme, so fx uses its own colors", .{ text_utils.terminalSafe(name), modeText(light) });
}

/// Writes why fx does not show the theme `origin` names, with how to fix
/// it: at startup fx shows its own colors, and a running fx keeps the theme
/// `kept` names. Writes nothing and returns false when `resolved` is a theme
/// fx shows, or one for the other light/dark mode, which fx stands in for
/// with its own colors by design.
pub fn writeFallbackNotice(writer: *std.Io.Writer, origin: Origin, name: []const u8, resolved: *const Resolved, kept: ?[]const u8) std.Io.Writer.Error!bool {
    const origin_text = switch (origin) {
        .settings => "settings.json",
        .env => "FX_THEME",
    };
    switch (resolved.*) {
        .theme, .other_mode => return false,
        .missing => {
            try writer.print("{s} names {f}, which this fx doesn't have, so ", .{ origin_text, text_utils.terminalSafe(name) });
            try writeOutcome(writer, kept);
            try writer.writeAll(" · ");
            try writer.writeAll(switch (origin) {
                .settings => "pick one with /theme, or run fx config set theme fx",
                .env => "unset FX_THEME, or set it to a theme /theme lists",
            });
        },
        .broken => |*broken| {
            try writer.print("{s} names {f}, but ", .{ origin_text, text_utils.terminalSafe(name) });
            try writeBroken(writer, broken);
            try writer.writeAll(", so ");
            try writeOutcome(writer, kept);
            try writer.writeAll(" · ");
            const fix_file = broken.problem != .in_two_mods;
            try writer.writeAll(switch (origin) {
                .settings => if (fix_file) "fix the file, or pick another with /theme" else "pick another with /theme",
                .env => if (fix_file) "fix the file, or unset FX_THEME" else "unset FX_THEME, or set it to a theme /theme lists",
            });
        },
    }
    return true;
}

/// Writes "fx keeps <kept>", or "fx uses its own colors" when `kept` is null.
pub fn writeOutcome(writer: *std.Io.Writer, kept: ?[]const u8) std.Io.Writer.Error!void {
    if (kept) |theme| return writer.print("fx keeps {f}", .{text_utils.terminalSafe(theme)});
    try writer.writeAll("fx uses its own colors");
}

/// Writes where a broken theme is and what is wrong with it, as
/// "~/.fx/themes/mine.json is not valid JSON".
pub fn writeBroken(writer: *std.Io.Writer, broken: *const Broken) std.Io.Writer.Error!void {
    if (broken.problem == .in_two_mods) return writer.writeAll("more than one mod has it");
    if (broken.mod()) |mod| {
        try writer.print("mod {f}'s {f}.json", .{ text_utils.terminalSafe(mod), text_utils.terminalSafe(broken.file()) });
    } else {
        try writer.print("{s}/themes/{f}.json", .{ profile_paths.displayRoot(), text_utils.terminalSafe(broken.file()) });
    }
    try fmt_rt.print(writer, " {s}", .{broken.problem.text()});
    if (broken.detail.text()) |detail| {
        // Escapes can make a detail four times its length; a notice keeps
        // it short.
        var buf: [max_detail_columns]u8 = undefined;
        // Room for one more escape, the longest `terminalSafe` writes.
        var wider: [max_detail_columns + 12]u8 = undefined;
        const shown = text_utils.writeTerminalSafePrefix(&buf, detail);
        const cut = text_utils.writeTerminalSafePrefix(&wider, detail).len > shown.len;
        try writer.print(" ({s}{s})", .{ shown, if (cut) "\u{2026}" else "" });
    }
}

/// Most bytes of a parser detail a notice shows, after escapes.
const max_detail_columns = 160;

/// The broken file a catalog entry lists, or null for a theme that loads.
pub fn brokenOf(entry: *const Entry) ?Broken {
    const problem = entry.problem orelse return null;
    return Broken.init(problem, entry.name, entry.mod).withDetail(.fromText(entry.detail));
}

/// `writeFallbackNotice` into memory the caller owns, or null when there is
/// nothing to say.
pub fn fallbackNotice(alloc: std.mem.Allocator, origin: Origin, name: []const u8, resolved: *const Resolved, kept: ?[]const u8) error{OutOfMemory}!?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const wrote = writeFallbackNotice(&out.writer, origin, name, resolved, kept) catch return error.OutOfMemory;
    if (!wrote) return null;
    return try out.toOwnedSlice();
}

test "theme values read the reserved words in any case and keep every other name" {
    try std.testing.expect(parseValue("") == null);
    try std.testing.expect(parseValue("off").? == .off);
    try std.testing.expect(parseValue("OFF").? == .off);
    try std.testing.expect(parseValue("Fx").? == .fx);
    try std.testing.expect(parseValue("light").? == .light);
    try std.testing.expect(parseValue("Dark").? == .dark);
    try std.testing.expectEqualStrings("cursor-dark", parseValue("cursor-dark").?.named);
    try std.testing.expectEqualStrings("off", parseValue("OFF").?.text());
    try std.testing.expectEqualStrings("geist", parseValue("geist").?.text());
    for (reserved_values) |word| try std.testing.expect(parseValue(word).? != .named);
    for (shared_theme.named_themes) |named| try std.testing.expect(parseValue(named.name).? == .named);
}

test "a theme fx cannot show says why and how to fix it, by where its name came from" {
    const alloc = std.testing.allocator;
    const Case = struct { origin: Origin, name: []const u8, resolved: Resolved, want: ?[]const u8 };
    const cases = [_]Case{
        .{ .origin = .settings, .name = "geist", .resolved = .missing, .want = "settings.json names geist, which this fx doesn't have, so fx uses its own colors · pick one with /theme, or run fx config set theme fx" },
        .{ .origin = .env, .name = "typo", .resolved = .missing, .want = "FX_THEME names typo, which this fx doesn't have, so fx uses its own colors · unset FX_THEME, or set it to a theme /theme lists" },
        .{ .origin = .settings, .name = "mine", .resolved = .{ .broken = .init(.not_json, "mine", null) }, .want = "settings.json names mine, but ~/.fx/themes/mine.json is not valid JSON, so fx uses its own colors · fix the file, or pick another with /theme" },
        .{ .origin = .settings, .name = "cursor-dark", .resolved = .{ .broken = .init(.too_large, "cursor-light", null) }, .want = "settings.json names cursor-dark, but ~/.fx/themes/cursor-light.json is over 1 MB, so fx uses its own colors · fix the file, or pick another with /theme" },
        .{ .origin = .env, .name = "ocean", .resolved = .{ .broken = .init(.not_a_theme, "ocean", "oceanpack") }, .want = "FX_THEME names ocean, but mod oceanpack's ocean.json is not a theme fx can read, so fx uses its own colors · fix the file, or unset FX_THEME" },
        .{ .origin = .settings, .name = "clash", .resolved = .{ .broken = .init(.in_two_mods, "clash", null) }, .want = "settings.json names clash, but more than one mod has it, so fx uses its own colors · pick another with /theme" },
        // An escape in a hand-edited name is shown, not run.
        .{ .origin = .settings, .name = "\x1b]0;x\x07", .resolved = .missing, .want = "settings.json names \\x1b]0;x\\x07, which this fx doesn't have, so fx uses its own colors · pick one with /theme, or run fx config set theme fx" },
        .{ .origin = .settings, .name = "geist", .resolved = .other_mode, .want = null },
    };
    const kept = try fallbackNotice(alloc, .settings, "geist", &.missing, "cursor-dark");
    defer alloc.free(kept.?);
    try std.testing.expectEqualStrings("settings.json names geist, which this fx doesn't have, so fx keeps cursor-dark · pick one with /theme, or run fx config set theme fx", kept.?);
    for (cases) |case| {
        const got = try fallbackNotice(alloc, case.origin, case.name, &case.resolved, null);
        defer if (got) |text| alloc.free(text);
        if (case.want) |want| {
            try std.testing.expectEqualStrings(want, got.?);
        } else {
            try std.testing.expect(got == null);
        }
    }
}

test "the choices name the reserved words and every theme that loads" {
    var list = try catalog.scan(std.testing.allocator, .{}, null, null);
    defer list.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeChoices(&out.writer, &list);
    try std.testing.expectEqualStrings("off, fx, light, dark, geist, breadbin, dotmatrix, or beige", out.written());
}

test {
    _ = source;
    _ = catalog;
    _ = schema;
}

test "the theme that shows is the active one, or none when the active name does not load" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io, ".fx/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/half.json", .data = "{ \"type\": \"dark\", \"colors\": " });
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer shared_theme.setSource(null, .none);

    shared_theme.setSource(null, .none);
    try std.testing.expectEqualStrings("fx", (try shownValue(alloc, false)).?);
    shared_theme.setSource(null, .off);
    try std.testing.expectEqualStrings("off", (try shownValue(alloc, false)).?);
    shared_theme.setSource("geist", .none);
    try std.testing.expectEqualStrings("geist", (try shownValue(alloc, false)).?);
    // A name no source has, and a file that does not load, show fx's colors.
    shared_theme.setSource("nope", .none);
    try std.testing.expect(try shownValue(alloc, false) == null);
    shared_theme.setSource("half", .none);
    try std.testing.expect(try shownValue(alloc, false) == null);
}

test "the /theme list marks a named theme current only while it shows" {
    defer shared_theme.setSource(null, .none);
    shared_theme.setSource(null, .none);
    try std.testing.expectEqualStrings("fx", markedValue());
    shared_theme.setSource(null, .off);
    try std.testing.expectEqualStrings("off", markedValue());
    // A named theme fx could not load for this terminal marks no row.
    shared_theme.setSource("pair-dark", .none);
    try std.testing.expectEqualStrings("", markedValue());
    shared_theme.noteSourceShown(true);
    try std.testing.expectEqualStrings("pair-dark", markedValue());
    shared_theme.noteSourceShown(false);
    try std.testing.expectEqualStrings("", markedValue());
}
