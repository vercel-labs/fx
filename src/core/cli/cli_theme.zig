//! `fx theme`: the themes fx can show and the one a run uses, with no
//! interactive terminal, in text and JSON from one snapshot.

const std = @import("std");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("cli_flags.zig");
const output_contracts = @import("../output/output_contracts.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const themes = @import("../themes/themes.zig");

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

/// The output of `options.verb` for a run whose `theme` setting is
/// `setting`, in `arena`.
pub fn render(arena: Allocator, options: Options, setting: ?[]const u8) ![]u8 {
    var catalog = try themes.scanProfile(arena);
    defer catalog.deinit();
    const configured = themes.configured(setting);
    return switch (options.verb) {
        .list => (try listSnapshot(arena, &catalog, configured.value)).render(arena, options.format),
        .show => (try showSnapshot(arena, &catalog, configured, themes.terminalModeFromEnv())).render(arena, options.format),
    };
}

fn listSnapshot(arena: Allocator, catalog: *const themes.Catalog, current: themes.Value) !output_contracts.ThemeListSnapshot {
    const rows = try arena.alloc(output_contracts.ThemeEntrySnapshot, catalog.entries.len);
    for (catalog.entries, rows) |*entry, *row| {
        row.* = .{
            .name = entry.name,
            .source = @tagName(entry.kind),
            .mode = if (entry.problem != null) null else if (entry.light) |light| modeText(light) else "both",
            .about = try themes.describe(arena, entry),
            .file = if (entry.kind == .file) try filePath(arena, entry.name) else null,
            .mod = entry.mod,
            .problem = try problemText(arena, entry),
            .current = std.mem.eql(u8, entry.name, current.text()),
        };
    }
    return .{ .themes = rows };
}

fn showSnapshot(arena: Allocator, catalog: *const themes.Catalog, configured: themes.Configured, terminal: ?themes.Mode) !output_contracts.ThemeShowSnapshot {
    const mode = themes.shownMode(configured.value, terminal);
    var snapshot: output_contracts.ThemeShowSnapshot = .{
        .value = configured.value.text(),
        .origin = if (configured.origin) |origin| @tagName(origin) else "default",
        .shown = configured.value.text(),
        .source = "reserved",
        .mode = mode.text(),
        .mode_from = @tagName(mode.from),
    };
    const name = switch (configured.value) {
        .named => |name| name,
        .off, .fx, .light, .dark => return snapshot,
    };
    const resolved = themes.resolveNamed(arena, name, mode.light, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => themes.Resolved.missing,
    };
    switch (resolved) {
        .theme => {
            const entry = catalog.find(name) orelse return snapshot;
            snapshot.source = @tagName(entry.kind);
            snapshot.mod = entry.mod;
            if (entry.kind == .file) snapshot.file = try filePath(arena, try shownFile(arena, entry, mode));
        },
        .other_mode => {
            snapshot.shown = "fx";
            var text: std.Io.Writer.Allocating = .init(arena);
            try themes.writeOtherModeNotice(&text.writer, name, mode);
            snapshot.problem = text.written();
        },
        .missing, .broken => {
            snapshot.shown = "fx";
            // A named value always has an origin: only `fx` is a default.
            snapshot.problem = try themes.fallbackNotice(arena, configured.origin.?, name, &resolved, null);
        },
    }
    return snapshot;
}

/// The file whose colors show for `entry` in `mode`: its own, or its
/// sibling for the other mode, as the loader picks it.
fn shownFile(arena: Allocator, entry: *const themes.Entry, mode: themes.Mode) ![]const u8 {
    const light = entry.light orelse return entry.name;
    if (light == mode.light) return entry.name;
    return try themes.siblingName(arena, entry.name, mode.light) orelse entry.name;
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

fn modeText(light: bool) []const u8 {
    return if (light) "light" else "dark";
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

test "fx theme show says which mode shows and how fx knows it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var catalog = try themes.builtinCatalog(std.testing.allocator);
    defer catalog.deinit();

    const pinned = try showSnapshot(arena, &catalog, .{ .value = .light, .origin = .env }, .{ .light = false, .from = .colorfgbg });
    try std.testing.expectEqualStrings("light", pinned.mode);
    try std.testing.expectEqualStrings("pin", pinned.mode_from);
    try std.testing.expectEqualStrings("env", pinned.origin);

    const guessed = try showSnapshot(arena, &catalog, .{ .value = .fx, .origin = null }, null);
    try std.testing.expectEqualStrings("dark", guessed.mode);
    try std.testing.expectEqualStrings("assumed", guessed.mode_from);
    try std.testing.expectEqualStrings("default", guessed.origin);

    const shipped = try showSnapshot(arena, &catalog, .{ .value = .{ .named = "geist" }, .origin = .settings }, .{ .light = true, .from = .colorfgbg });
    try std.testing.expectEqualStrings("geist", shipped.shown);
    try std.testing.expectEqualStrings("shipped", shipped.source);
    try std.testing.expectEqualStrings("light", shipped.mode);
    try std.testing.expectEqualStrings("colorfgbg", shipped.mode_from);
    try std.testing.expect(shipped.problem == null);
}
