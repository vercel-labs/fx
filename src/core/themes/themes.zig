//! The themes fx can show and the one way to load them. Outside code
//! imports only this file.

const std = @import("std");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const source = @import("source.zig");

pub const LoadError = source.LoadError;
pub const ModClash = source.ModClash;
pub const Problem = source.Problem;
pub const Broken = source.Broken;
pub const Resolved = source.Resolved;
pub const Source = source.PinnedSource;
pub const resolveNamed = source.resolveNamed;
pub const themeLoads = source.themeLoads;
pub const validThemeName = source.validThemeName;
pub const findModClashes = source.findModClashes;
pub const findModClashesIn = source.findModClashesIn;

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

/// Reads a `theme` value. Null for an empty one, which leaves the theme
/// unset. Reserved words match in any case.
pub fn parseValue(text: []const u8) ?Value {
    if (text.len == 0) return null;
    inline for (.{ "off", "fx", "light", "dark" }) |word| {
        if (std.ascii.eqlIgnoreCase(text, word)) return @field(Value, word);
    }
    return .{ .named = text };
}

/// Where a configured theme name came from.
pub const Origin = enum { settings, env };

/// Writes why fx shows its own colors in place of the theme `origin` names,
/// with how to fix it. Writes nothing and returns false when `resolved` is a
/// theme fx shows, or one for the other light/dark mode, which fx stands in
/// for with its own colors by design.
pub fn writeFallbackNotice(writer: *std.Io.Writer, origin: Origin, name: []const u8, resolved: *const Resolved) std.Io.Writer.Error!bool {
    const origin_text = switch (origin) {
        .settings => "settings.json",
        .env => "FX_THEME",
    };
    switch (resolved.*) {
        .theme, .other_mode => return false,
        .missing => {
            try writer.print("{s} names {f}, which this fx doesn't have, so fx uses its own colors · ", .{ origin_text, text_utils.terminalSafe(name) });
            try writer.writeAll(switch (origin) {
                .settings => "pick one with /theme, or run fx config set theme fx",
                .env => "unset FX_THEME, or set it to a theme /theme lists",
            });
        },
        .broken => |*broken| {
            try writer.print("{s} names {f}, but ", .{ origin_text, text_utils.terminalSafe(name) });
            if (broken.problem == .in_two_mods) {
                try writer.writeAll("more than one mod has it");
            } else {
                if (broken.mod()) |mod| {
                    try writer.print("mod {f}'s {s}.json", .{ text_utils.terminalSafe(mod), broken.file() });
                } else {
                    try writer.print("{s}/themes/{s}.json", .{ profile_paths.displayRoot(), broken.file() });
                }
                try writer.print(" {s}", .{broken.problem.text()});
            }
            try writer.writeAll(", so fx uses its own colors · ");
            const fix_file = broken.problem != .in_two_mods;
            try writer.writeAll(switch (origin) {
                .settings => if (fix_file) "fix the file, or pick another with /theme" else "pick another with /theme",
                .env => if (fix_file) "fix the file, or unset FX_THEME" else "unset FX_THEME, or set it to a theme /theme lists",
            });
        },
    }
    return true;
}

/// `writeFallbackNotice` into memory the caller owns, or null when there is
/// nothing to say.
pub fn fallbackNotice(alloc: std.mem.Allocator, origin: Origin, name: []const u8, resolved: *const Resolved) error{OutOfMemory}!?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const wrote = writeFallbackNotice(&out.writer, origin, name, resolved) catch return error.OutOfMemory;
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
    for (@import("../shared/theme.zig").named_themes) |named| try std.testing.expect(parseValue(named.name).? == .named);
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
    for (cases) |case| {
        const got = try fallbackNotice(alloc, case.origin, case.name, &case.resolved);
        defer if (got) |text| alloc.free(text);
        if (case.want) |want| {
            try std.testing.expectEqualStrings(want, got.?);
        } else {
            try std.testing.expect(got == null);
        }
    }
}

test {
    _ = source;
}
