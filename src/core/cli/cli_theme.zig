//! `fx theme`: the themes fx can show and the one a run uses, with no
//! interactive terminal, in text and JSON from one snapshot.

const std = @import("std");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_config = @import("cli_config.zig");
const cli_flags = @import("cli_flags.zig");
const output_contracts = @import("../output/output_contracts.zig");
const settings_messages = @import("settings_messages.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const settings_keys = @import("../config/settings_keys.zig");
const themes = @import("../themes/themes.zig");
const text_utils = @import("../shared/text_utils.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

pub const Verb = enum { list, show, check, set, schema };

pub const Options = struct {
    verb: Verb = .list,
    format: output_contracts.OutputFormat = .text,
    /// The name or path `check` reads, or the name `set` saves.
    target: []const u8 = "",
};

/// The `fx config set theme <name>` that `fx theme set <name>` runs, so both
/// check and save the theme through one path. It borrows `options.target`.
pub fn configSetOptions(options: Options) cli_config.Options {
    return .{ .action = .set, .key = "theme", .value = options.target, .format = options.format };
}

pub fn parseArgs(args: []const [:0]const u8) error{InvalidThemeArgs}!Options {
    var options: Options = .{};
    var words: [2][]const u8 = undefined;
    var word_count: usize = 0;
    // A theme's name or path may start with a dash, as a value given to
    // `fx config set` may, such as `-dark`.
    var parser: cli_flags.Parser = .initDashOperands(builtin_commands.json_only_options, args);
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
    // The schema is already JSON, as for `fx config schema`.
    if (options.verb == .schema and options.format == .json) return error.InvalidThemeArgs;
    const wants_target = options.verb == .check or options.verb == .set;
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

/// Where a `theme` setting in settings.json is: the top level, or this
/// workspace's override.
pub const SettingOrigin = enum { global, workspace };

/// Most bytes of a theme value `fx theme show` repeats, after escapes.
const max_value_bytes = 256;

pub const Output = struct {
    text: []u8,
    failed: bool = false,
};

/// The output of `options.verb` for a run whose `theme` setting is
/// `setting`, found at `setting_origin`, in `arena`, and whether the verb
/// failed.
pub fn render(arena: Allocator, options: Options, setting: ?[]const u8, setting_origin: SettingOrigin) !Output {
    if (options.verb == .schema) {
        var text: std.Io.Writer.Allocating = .init(arena);
        try themes.writeSchema(&text.writer);
        return .{ .text = try text.toOwnedSlice() };
    }
    if (options.verb == .check) {
        const snapshot = try checkSnapshot(arena, options.target);
        const fine = for ([_][]const u8{ "loads", "shipped", "reserved" }) |outcome| {
            if (std.mem.eql(u8, snapshot.outcome, outcome)) break true;
        } else false;
        return .{ .text = try snapshot.render(arena, options.format), .failed = !fine };
    }
    var catalog = try themes.scanProfile(arena);
    defer catalog.deinit();
    const configured = themes.configured(setting);
    // `set` saves through `fx config set`, which prints its own output.
    return .{ .text = switch (options.verb) {
        .list => try (try listSnapshot(arena, &catalog, try shownName(arena, configured))).render(arena, options.format),
        .show => try (try showSnapshot(arena, &catalog, configured, setting_origin, themes.terminalModeFromEnv())).render(arena, options.format),
        .check, .set, .schema => unreachable,
    } };
}

/// A target that names a file, not a theme: it has a slash or ends in `.json`.
fn isPath(target: []const u8) bool {
    return std.mem.findScalar(u8, target, '/') != null or std.mem.endsWith(u8, target, ".json");
}

fn checkSnapshot(arena: Allocator, raw_target: []const u8) !output_contracts.ThemeCheckSnapshot {
    const target = try safeValue(arena, raw_target);
    var snapshot: output_contracts.ThemeCheckSnapshot = .{ .target = target, .outcome = "loads", .summary = "" };
    var file_checks: []const themes.FileCheck = undefined;
    const value = themes.parseValue(raw_target);
    if (value != null and value.? != .named) {
        snapshot.outcome = "reserved";
        snapshot.summary = try arena.print("{s} is one of fx's own theme values, with no file to check", .{target});
        return snapshot;
    }
    if (isPath(raw_target)) {
        const one = try arena.alloc(themes.FileCheck, 1);
        one[0] = try themes.checkPath(arena, raw_target);
        file_checks = one;
    } else switch (try themes.checkName(arena, raw_target)) {
        .files => |files| file_checks = files,
        .shipped => {
            snapshot.outcome = "shipped";
            snapshot.summary = try arena.print("{s} is a theme fx ships, with no file to check", .{target});
            return snapshot;
        },
        .in_two_mods => {
            snapshot.outcome = "in_two_mods";
            snapshot.summary = try arena.print("more than one enabled mod has {s}, so neither loads · disable or remove one of those mods", .{target});
            return withValueError(arena, snapshot, "in_two_mods");
        },
        .missing => {
            snapshot.outcome = "missing";
            if (io_mod.homeDir() == null) {
                snapshot.summary = try arena.print("{s}, so fx can't look for {s} in its themes folder", .{ io_mod.no_home_dir_reason, target });
                return withValueError(arena, snapshot, "missing");
            }
            var text: std.Io.Writer.Allocating = .init(arena);
            try text.writer.print("no theme is named {s} · themes: ", .{target});
            var catalog = try themes.scanProfile(arena);
            defer catalog.deinit();
            try themes.writeChoices(&text.writer, &catalog);
            snapshot.summary = text.written();
            return withValueError(arena, snapshot, "missing");
        },
    }
    const files = try arena.alloc(output_contracts.ThemeFileCheckSnapshot, file_checks.len);
    var loads = true;
    for (file_checks, files) |*checked, *file| {
        file.* = .{
            .file = try safePath(arena, checked.file),
            .mod = checked.mod,
            .mode = if (checked.loads()) themes.modeText(checked.light.?) else null,
            .problems = try fileProblems(arena, checked),
            .left_out = checked.report.left_out,
        };
        if (!checked.loads()) loads = false;
        snapshot.errors += checked.report.errorCount() + @intFromBool(checked.problem != null);
        snapshot.warnings += checked.report.warningCount();
    }
    snapshot.files = files;
    if (!loads) snapshot.outcome = "broken";
    snapshot.summary = try summaryText(arena, target, loads, snapshot.errors, snapshot.warnings);
    return snapshot;
}

/// `snapshot` with its summary as its one error, for a check that found no
/// file to read.
fn withValueError(arena: Allocator, snapshot: output_contracts.ThemeCheckSnapshot, issue: []const u8) !output_contracts.ThemeCheckSnapshot {
    var with = snapshot;
    with.errors = 1;
    with.problems = try arena.dupe(output_contracts.ThemeProblemSnapshot, &.{.{ .level = "error", .why = snapshot.summary, .issue = issue }});
    return with;
}

/// Every problem the check of one file found: why fx cannot read it at all,
/// or each key and value the parser reported.
fn fileProblems(arena: Allocator, checked: *const themes.FileCheck) ![]const output_contracts.ThemeProblemSnapshot {
    var problems: std.ArrayList(output_contracts.ThemeProblemSnapshot) = .empty;
    const file = try safePath(arena, checked.file);
    if (checked.problem) |problem| {
        try problems.append(arena, .{
            .file = file,
            .level = "error",
            .why = try arena.print("the file {s}", .{problem.text()}),
            .issue = @tagName(problem),
        });
    }
    for (checked.report.findings.items) |finding| try problems.append(arena, try findingProblem(arena, finding, file));
    return problems.toOwnedSlice(arena);
}

fn findingProblem(arena: Allocator, finding: themes.Finding, file: []const u8) !output_contracts.ThemeProblemSnapshot {
    const whole_file = finding.path.len == 0;
    return .{
        .file = file,
        .key = if (whole_file) null else try safeValue(arena, finding.path),
        .level = if (finding.issue.isError()) "error" else "warning",
        .why = if (whole_file) try arena.print("the file {s}", .{finding.issue.text()}) else finding.issue.text(),
        .issue = @tagName(finding.issue),
        .value = if (finding.value) |value| try safeValue(arena, value) else null,
        .suggestion = nearestKey(finding),
    };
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

/// The light or dark mode whose colors fx shows for `configured`: the one
/// its value fixes, or the terminal's, or dark when nothing says.
fn shownLight(configured: themes.Configured) bool {
    const terminal = themes.terminalMode(configured.value, themes.terminalModeFromEnv()) orelse return false;
    return terminal.light;
}

/// The value whose colors show, as `/theme` marks it current: the
/// configured value, or none when a named theme does not load for this
/// mode and fx shows its own colors in its place.
fn shownName(arena: Allocator, configured: themes.Configured) ![]const u8 {
    const name = switch (configured.value) {
        .named => |name| name,
        .off, .fx, .light, .dark => return configured.value.text(),
    };
    const resolved = themes.resolveNamed(arena, name, shownLight(configured), .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    return if (resolved == .theme) name else "";
}

fn listSnapshot(arena: Allocator, catalog: *const themes.Catalog, current: []const u8) !output_contracts.ThemeListSnapshot {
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
            .current = themes.isCurrent(entry, current),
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
    // The load's own parse fills the report, so each file is read once.
    var report: themes.Report = .{ .arena = arena };
    const found: themes.Found = themes.resolveNamedFound(arena, name, light, .{ .report = &report }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .{ .resolved = .missing, .source = .none },
    };
    var resolved = found.resolved;
    // A file /theme lists but cannot pick gets the reason the list gives.
    // The catalog keeps each such name whole and escaped, so the lookup
    // uses the whole name, not `value`, which is cut for display.
    if (resolved == .missing) {
        if (catalog.find(try safePath(arena, name))) |entry| {
            if (themes.brokenOf(entry)) |broken| resolved = .{ .broken = broken };
        }
    }
    switch (resolved) {
        .theme => |theme| {
            // A theme with its own background shows in its own mode in a
            // terminal of either.
            snapshot.mode = themes.modeText(theme.light);
            if (theme.background) |rgb| snapshot.background = try arena.print("#{x:0>2}{x:0>2}{x:0>2}", .{ rgb.r, rgb.g, rgb.b });
            // The loader says where the theme is, so a theme past the
            // list's cap of files in one folder is named right too.
            snapshot.source = @tagName(found.source);
            snapshot.mod = found.mod;
            // The loader reads the file whose colors show last.
            if (report.file.len > 0) snapshot.file = try safePath(arena, report.file);
            snapshot.problems = try reportProblems(arena, &report);
            snapshot.left_out = report.left_out;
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
                    try filePath(arena, try safePath(arena, broken.file()))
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

/// The problems a load's report found in a theme that loads, such as keys
/// fx ignores, as `fx theme check` lists them.
fn reportProblems(arena: Allocator, report: *const themes.Report) ![]const output_contracts.ThemeProblemSnapshot {
    const problems = try arena.alloc(output_contracts.ThemeProblemSnapshot, report.findings.items.len);
    for (report.findings.items, problems) |finding, *problem| problem.* = try findingProblem(arena, finding, try safePath(arena, finding.file));
    return problems;
}

fn originText(origin: ?themes.Origin, setting_origin: SettingOrigin) []const u8 {
    return switch (origin orelse return "default") {
        .env => "env",
        .settings => @tagName(setting_origin),
    };
}

/// A file name or path with bad UTF-8 and the bytes a terminal acts on
/// written as escapes, whole: a file system already bounds its length.
fn safePath(arena: Allocator, text: []const u8) ![]const u8 {
    return arena.print("{f}", .{text_utils.terminalSafe(text)});
}

/// `text` with bad UTF-8 and the bytes a terminal acts on written as
/// escapes, cut to `max_value_bytes` with an ellipsis.
fn safeValue(arena: Allocator, text: []const u8) ![]const u8 {
    const whole = try arena.print("{f}", .{text_utils.terminalSafe(text)});
    if (whole.len <= max_value_bytes) return whole;
    const buf = try arena.alloc(u8, max_value_bytes);
    return arena.print("{s}\u{2026}", .{text_utils.writeTerminalSafePrefix(buf, text)});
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
    const check = try parseArgs(&.{ "check", "./mine.json" });
    try std.testing.expectEqual(Verb.check, check.verb);
    try std.testing.expectEqualStrings("./mine.json", check.target);
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{"check"}));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "check", "a", "b" }));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "list", "geist" }));
    try std.testing.expectEqual(Verb.schema, (try parseArgs(&.{"schema"})).verb);
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "schema", "x" }));
}

test "fx theme set takes one name and runs the fx config set theme that names it" {
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{"set"}));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "set", "" }));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "set", "geist", "dark" }));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "set", "geist", "--workspace" }));

    try std.testing.expectEqualStrings("-dark", (try parseArgs(&.{ "set", "-dark" })).target);
    const checked = try parseArgs(&.{ "check", "--json", "-dark" });
    try std.testing.expectEqualStrings("-dark", checked.target);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, checked.format);
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{"-dark"}));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "show", "-dark" }));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "set", "-dark", "-x" }));
    try std.testing.expectError(error.InvalidThemeArgs, parseArgs(&.{ "set", "--dark" }));

    for ([_]bool{ false, true }) |json| {
        const theme_args: []const [:0]const u8 = if (json) &.{ "set", "geist", "--json" } else &.{ "set", "geist" };
        const config_args: []const [:0]const u8 = if (json) &.{ "set", "theme", "geist", "--json" } else &.{ "set", "theme", "geist" };
        const via_theme = configSetOptions(try parseArgs(theme_args));
        var unknown_key: ?settings_keys.UnknownPart = null;
        var problem: ?[]const u8 = null;
        const via_config = try cli_config.parseArgs(config_args, &unknown_key, &problem);
        try std.testing.expectEqual(via_config.action, via_theme.action);
        try std.testing.expectEqualStrings(via_config.key.?, via_theme.key.?);
        try std.testing.expectEqualStrings(via_config.value.?, via_theme.value.?);
        try std.testing.expectEqual(via_config.scope, via_theme.scope);
        try std.testing.expectEqual(via_config.format, via_theme.format);
        try std.testing.expectEqual(via_config.show_origin, via_theme.show_origin);
        try std.testing.expectEqual(via_config.project, via_theme.project);
    }
}

test "fx theme check names each key with the shape fx theme show uses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: themes.Report = .{ .arena = arena };
    try report.findings.append(arena, .{ .path = "colors.statusLine", .issue = .unknown_key });
    try report.findings.append(arena, .{ .path = "colors.divider", .issue = .not_a_color, .value = "red\x1b[2J" });
    const checked: themes.FileCheck = .{ .file = "~/.fx/themes/xmas.json", .report = report };
    const problems = try fileProblems(arena, &checked);
    try std.testing.expectEqual(@as(usize, 2), problems.len);
    try std.testing.expectEqualStrings("colors.statusLine", problems[0].key.?);
    try std.testing.expectEqualStrings("warning", problems[0].level);
    try std.testing.expectEqualStrings("unknown_key", problems[0].issue.?);
    try std.testing.expectEqualStrings("statusline", problems[0].suggestion.?);
    try std.testing.expectEqualStrings("error", problems[1].level);
    // A value from the file is safe text.
    try std.testing.expectEqualStrings("red\\x1b[2J", problems[1].value.?);
    try std.testing.expectEqualStrings("~/.fx/themes/xmas.json", problems[1].file.?);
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

    const list = try listSnapshot(arena, &listed, "my theme");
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
