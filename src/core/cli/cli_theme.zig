//! `fx theme`: the themes fx can show and the one a run uses, with no
//! interactive terminal, in text and JSON from one snapshot.

const std = @import("std");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("cli_flags.zig");
const output_contracts = @import("../output/output_contracts.zig");
const settings_messages = @import("settings_messages.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const themes = @import("../themes/themes.zig");

const Allocator = std.mem.Allocator;

pub const Verb = enum { list, show, check, schema };

pub const Options = struct {
    verb: Verb = .list,
    format: output_contracts.OutputFormat = .text,
    /// The name or path `check` reads.
    target: []const u8 = "",
};

pub fn parseArgs(args: []const [:0]const u8) error{InvalidThemeArgs}!Options {
    var options: Options = .{};
    var words: [2][]const u8 = undefined;
    var word_count: usize = 0;
    var parser: cli_flags.Parser = .init(builtin_commands.json_only_options, args);
    // `--json` is the only flag.
    while (parser.next() catch return error.InvalidThemeArgs) |item| switch (item) {
        .option => options.format = .json,
        .positional => |word| {
            if (word_count == words.len) return error.InvalidThemeArgs;
            words[word_count] = word;
            word_count += 1;
        },
    };
    if (word_count == 0) return options;
    options.verb = verbFor(words[0]) orelse return error.InvalidThemeArgs;
    const wants_target = options.verb == .check;
    if (wants_target != (word_count == 2)) return error.InvalidThemeArgs;
    if (wants_target) {
        if (words[1].len == 0) return error.InvalidThemeArgs;
        options.target = words[1];
    }
    return options;
}

fn verbFor(word: []const u8) ?Verb {
    for (builtin_commands.theme_subcommands) |subcommand| {
        if (subcommand.matches(word)) return std.meta.stringToEnum(Verb, subcommand.name());
    }
    return null;
}

/// The output of `options.verb` for a run whose `theme` setting is
/// `setting`, in `arena`, and whether the verb failed.
pub fn render(arena: Allocator, options: Options, setting: ?[]const u8) !Output {
    if (options.verb == .schema) {
        var text: std.Io.Writer.Allocating = .init(arena);
        try themes.writeSchema(&text.writer);
        return .{ .text = try text.toOwnedSlice(), .schema = true };
    }
    if (options.verb == .check) {
        const snapshot = try checkSnapshot(arena, options.target);
        return .{ .text = try snapshot.render(arena, options.format), .failed = !std.mem.eql(u8, snapshot.outcome, "loads") and !std.mem.eql(u8, snapshot.outcome, "shipped") };
    }
    var catalog = try themes.scanProfile(arena);
    defer catalog.deinit();
    const configured = themes.configured(setting);
    return .{ .text = switch (options.verb) {
        .list => try (try listSnapshot(arena, &catalog, configured.value)).render(arena, options.format),
        .show => try (try showSnapshot(arena, &catalog, configured, themes.terminalModeFromEnv())).render(arena, options.format),
        .check, .schema => unreachable,
    } };
}

pub const Output = struct {
    text: []u8,
    failed: bool = false,
    /// The text is the schema, which is JSON whatever the format.
    schema: bool = false,
};

/// A target that names a file, not a theme: it has a slash or ends in `.json`.
fn isPath(target: []const u8) bool {
    return std.mem.findScalar(u8, target, '/') != null or std.mem.endsWith(u8, target, ".json");
}

fn checkSnapshot(arena: Allocator, target: []const u8) !output_contracts.ThemeCheckSnapshot {
    var snapshot: output_contracts.ThemeCheckSnapshot = .{ .target = target, .outcome = "loads", .summary = "" };
    var file_checks: []const themes.FileCheck = undefined;
    if (isPath(target)) {
        const one = try arena.alloc(themes.FileCheck, 1);
        one[0] = try themes.checkPath(arena, target);
        file_checks = one;
    } else switch (try themes.checkName(arena, target)) {
        .files => |files| file_checks = files,
        .shipped => {
            snapshot.outcome = "shipped";
            snapshot.summary = try arena.print("{s} is a theme fx ships, with no file to check", .{target});
            return snapshot;
        },
        .in_two_mods => {
            snapshot.outcome = "in_two_mods";
            snapshot.summary = try arena.print("more than one enabled mod has {s}, so neither loads · disable or remove one of those mods", .{target});
            return snapshot;
        },
        .missing => {
            snapshot.outcome = "missing";
            var text: std.Io.Writer.Allocating = .init(arena);
            try text.writer.print("no theme is named {s} · themes: ", .{target});
            var catalog = try themes.scanProfile(arena);
            defer catalog.deinit();
            try themes.writeChoices(&text.writer, &catalog);
            snapshot.summary = text.written();
            return snapshot;
        },
    }
    const files = try arena.alloc(output_contracts.ThemeFileCheckSnapshot, file_checks.len);
    var loads = true;
    for (file_checks, files) |*checked, *file| {
        file.* = try fileSnapshot(arena, checked);
        if (!checked.loads()) loads = false;
        if (checked.problem != null) snapshot.errors += 1;
        for (file.findings) |finding| {
            if (std.mem.eql(u8, finding.level, "error")) snapshot.errors += 1 else snapshot.warnings += 1;
        }
    }
    snapshot.files = files;
    if (!loads) snapshot.outcome = "broken";
    snapshot.summary = try summaryText(arena, target, loads, snapshot.errors, snapshot.warnings);
    return snapshot;
}

fn fileSnapshot(arena: Allocator, checked: *const themes.FileCheck) !output_contracts.ThemeFileCheckSnapshot {
    const findings = try arena.alloc(output_contracts.ThemeFindingSnapshot, checked.report.findings.items.len);
    for (checked.report.findings.items, findings) |finding, *row| {
        const suggestion = nearestKey(finding);
        row.* = .{
            .path = finding.path,
            .level = if (finding.issue.isError()) "error" else "warning",
            .issue = @tagName(finding.issue),
            .message = try findingMessage(arena, finding, suggestion),
            .value = finding.value,
            .suggestion = suggestion,
        };
    }
    return .{
        .file = checked.file,
        .mode = if (checked.loads()) modeText(checked.light.?) else null,
        .problem = if (checked.problem) |problem| try arena.print("the file {s}", .{problem.text()}) else null,
        .findings = findings,
        .left_out = checked.report.left_out,
    };
}

/// `colors.divider "red" is not a color: ...`, with the closest known key
/// for one fx does not read.
fn findingMessage(arena: Allocator, finding: themes.Finding, suggestion: ?[]const u8) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    try w.writeAll(if (finding.path.len == 0) "the file" else finding.path);
    if (finding.value) |value| try w.print(" \"{s}\"", .{value});
    try w.print(" {s}", .{finding.issue.text()});
    if (suggestion) |name| try w.print("; did you mean {s}?", .{name});
    return text.written();
}

/// The known key closest to an unknown one, among the keys its place takes.
fn nearestKey(finding: themes.Finding) ?[]const u8 {
    if (finding.issue != .unknown_key) return null;
    const last_dot = std.mem.findScalarLast(u8, finding.path, '.');
    const key = if (last_dot) |dot| finding.path[dot + 1 ..] else finding.path;
    const parent = if (last_dot) |dot| finding.path[0..dot] else "";
    const style_fields = [_][]const u8{ "fg", "bg", "bold", "italic" };
    const known: []const []const u8 = if (parent.len == 0)
        &themes.top_level_keys
    else if (std.mem.eql(u8, parent, "colors"))
        themes.color_slot_names
    else if (std.mem.eql(u8, parent, "syntax"))
        &themes.syntax_slot_names
    else
        &style_fields;
    return settings_messages.closest(key, known);
}

fn summaryText(arena: Allocator, target: []const u8, loads: bool, errors: usize, warnings: usize) ![]const u8 {
    if (!loads) return arena.print("{s} does not load: {d} {s}, {d} {s}", .{ target, errors, plural(errors, "error"), warnings, plural(warnings, "warning") });
    if (warnings == 0) return arena.print("{s} loads", .{target});
    return arena.print("{s} loads, with {d} {s} for keys fx ignores", .{ target, warnings, plural(warnings, "warning") });
}

fn plural(count: usize, comptime word: []const u8) []const u8 {
    return if (count == 1) word else word ++ "s";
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
    const check = try parseArgs(&.{ "check", "./mine.json" });
    try std.testing.expectEqual(Verb.check, check.verb);
    try std.testing.expectEqualStrings("./mine.json", check.target);
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{"check"}));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "check", "a", "b" }));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "list", "geist" }));
    try std.testing.expectEqual(Verb.schema, (try parseArgs(&.{"schema"})).verb);
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "schema", "x" }));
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
