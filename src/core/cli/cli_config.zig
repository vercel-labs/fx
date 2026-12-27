//! `fx config`: show the values set in fx's settings files in git's
//! `key=value` format, and set or unset the plain preferences in the profile.

const std = @import("std");
const collections = @import("../shared/collections.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("cli_flags.zig");
const startup_state = @import("../config/startup_state.zig");
const config_runtime = @import("../config/config_runtime.zig");
const permissions = @import("../permissions/permissions.zig");
const env_settings = @import("../config/env_settings.zig");
const experiment_build = @import("../config/experiment_build.zig");
const experiments = @import("../config/experiments.zig");
const json_depth = @import("../shared/json_depth.zig");
const model_provider = @import("../config/model_provider.zig");
const output_contracts = @import("../output/output_contracts.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const settings_entries = @import("../config/settings_entries.zig");
const settings_keys = @import("../config/settings_keys.zig");
const settings_messages = @import("settings_messages.zig");
const settings_store = @import("../config/settings_store.zig");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const text_utils = @import("../shared/text_utils.zig");
const theme = @import("../shared/theme.zig");
const themes = @import("../themes/themes.zig");
const types = @import("../shared/types.zig");
const update_target = @import("../upgrade/update_target.zig");
const compactor = @import("../compactor/compactor.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");

const Allocator = std.mem.Allocator;

fn profileDisplay() []const u8 {
    return profile_paths.displayText("~/.fx/settings.json");
}
const project_display = ".fx.json";

pub const Action = enum { list, get, set, unset, schema };

pub const Options = struct {
    action: Action = .list,
    /// The key `get`, `set`, or `unset` names; null for `list`.
    key: ?[]const u8 = null,
    /// The value `set` writes, as typed.
    value: ?[]const u8 = null,
    scope: settings_entries.Scope = .all,
    show_origin: bool = false,
    format: output_contracts.OutputFormat = .text,
    /// `schema --project`: describe `.fx.json` instead of `settings.json`.
    project: bool = false,
};

const ConfigFlag = enum { global, workspace, show_origin, json, project };
const config_flag_ids = cli_flags.idTable(ConfigFlag, builtin_commands.config_parse_options);

/// Parses `fx config [list|get <key>|set <key> <value>|unset <key>]` and its
/// flags. On a key that names no setting, sets `unknown_key` to the part that
/// isn't known; on other mistakes in the words, sets `problem` to what is
/// wrong. A value may start with a dash, as `-5` does. Slices borrow from
/// `args`.
pub fn parseArgs(
    args: []const [:0]const u8,
    unknown_key: *?settings_keys.UnknownPart,
    problem: *?[]const u8,
) error{ InvalidConfigArgs, UnknownConfigSetting, WorkspaceConfigWrite }!Options {
    var options: Options = .{};
    var words: [3][]const u8 = undefined;
    var word_count: usize = 0;
    var parser: cli_flags.Parser = .initDashOperands(builtin_commands.config_parse_options, args);
    while (parser.next() catch return error.InvalidConfigArgs) |item| switch (item) {
        .positional => |word| {
            if (word_count == words.len) return wordsProblem(problem, "takes at most a command, a key, and a value; quote a value with spaces");
            words[word_count] = word;
            word_count += 1;
        },
        .option => |match| switch (config_flag_ids[match.index].?) {
            .global => options.scope = .global,
            .workspace => options.scope = .workspace,
            .show_origin => options.show_origin = true,
            .json => options.format = .json,
            .project => options.project = true,
        },
    };

    if (word_count == 0) {
        if (options.project) return wordsProblem(problem, "--project goes with fx config schema");
        return options;
    }
    options.action = std.meta.stringToEnum(Action, words[0]) orelse
        return wordsProblem(problem, "the first word is list, get, set, unset, or schema");
    if (options.project and options.action != .schema) return wordsProblem(problem, "--project goes with fx config schema");
    switch (options.action) {
        .list, .schema => if (word_count > 1) return wordsProblem(problem, "list and schema take no key"),
        .get, .unset => {
            if (word_count < 2) return wordsProblem(problem, "get and unset need a key, as in fx config get fast_mode");
            if (word_count > 2) return wordsProblem(problem, "get and unset take one key");
        },
        .set => if (word_count < 3) return wordsProblem(problem, if (std.mem.findScalar(u8, words[word_count - 1], '=') != null)
            "set takes the key and the value as two words, as in fx config set fast_mode true"
        else
            "set needs a key and a value, as in fx config set fast_mode true"),
    }
    if (options.action == .list) return options;
    // The schema is already JSON and describes files, not one scope's values.
    if (options.action == .schema) {
        if (options.scope != .all or options.show_origin or options.format == .json) return wordsProblem(problem, "schema takes only --project");
        return options;
    }

    // An older name, such as `statusLine.context`, means its current one.
    const key = settings_keys.currentPath(words[1]);
    if (key.len == 0) return wordsProblem(problem, "the key is empty");
    if (settings_keys.unknownPart(key)) |part| {
        unknown_key.* = part;
        return error.UnknownConfigSetting;
    }
    options.key = key;
    if (options.action == .get) return options;

    // Writes go to the profile's top level only: fx treats preferences in a
    // workspace override as legacy and removes them when it saves.
    if (options.show_origin) return wordsProblem(problem, "--show-origin goes with list and get");
    if (options.scope == .workspace) return error.WorkspaceConfigWrite;
    if (options.action == .set) options.value = words[2];
    return options;
}

/// The plain preferences `set` and `unset` change, named by their dotted keys.
/// Security and account keys aren't here on purpose: an agent can run
/// `fx config` through its shell tool, so it must not be able to raise its own
/// permissions or swap the model behind permission reviews.
const Writable = enum {
    auto_compact_percent,
    auto_upgrade,
    cache_warming,
    collapse_tool_calls,
    context,
    effort,
    @"experimental.hooks",
    @"experimental.intercom",
    @"experimental.monitor",
    @"experimental.respond_style_short",
    @"experimental.sandbox_execution",
    fast_mode,
    max_agent_steps,
    max_tool_result_bytes,
    message_background,
    @"prompt_history.enabled",
    provider_strict,
    rex_resume_rule,
    rex_session_rename,
    sandbox_project,
    sandbox_team,
    session_titles,
    slash_menu_categories,
    @"sound.attention_required",
    @"sound.max",
    @"sound.turn_end",
    @"status_line.context",
    @"status_line.session",
    @"status_line.workspace",
    theme,
    ultrafast_mode,
    update_channel,
};

fn includedKey(comptime key: []const u8) bool {
    const head = key[0 .. std.mem.findScalar(u8, key, '.') orelse key.len];
    return experiment_build.included or !settings_keys.isExperimentalOnlyKey(head);
}

fn writableKey(key: []const u8) ?Writable {
    if (comptime experiment_build.included) return std.meta.stringToEnum(Writable, key);
    @setEvalBranchQuota(10_000);
    inline for (@typeInfo(Writable).@"enum".field_names) |name| {
        if (comptime includedKey(name)) {
            if (std.mem.eql(u8, key, name)) return @field(Writable, name);
        }
    }
    return null;
}

pub const Change = struct {
    patch: settings_store.UserSettingsPatch,
    /// The value as it will be saved, or null for `unset`. Strings borrow from
    /// the arguments.
    value: ?std.json.Value,
};

pub const WriteProblem = union(enum) {
    none,
    /// The key isn't changed with `fx config`; what to use instead.
    refused: []const u8,
    /// The value doesn't fit the key; what the key takes.
    invalid_value: []const u8,
    /// The chord is one fx keeps for itself; the chord module says why.
    reserved: shortcut_rules.Reserved,
};

const agent_refusal_reason = "only a person can change this setting, not fx's own agent";

/// The profile change `set` or `unset` makes for `options`. Sets `problem` and
/// fails for a key `fx config` doesn't change, an authority key requested by
/// fx's own agent, or a value the key can't take.
pub fn change(options: Options, agent_is_fx: bool, problem: *WriteProblem) error{ RefusedConfigSetting, InvalidConfigValue }!Change {
    const key = options.key.?;
    if (agent_is_fx and permissions.isAuthorityKey(settings_keys.currentPath(key))) {
        problem.* = .{ .refused = agent_refusal_reason };
        return error.RefusedConfigSetting;
    }
    if (shortcutKeyOf(key)) |chord_key| return shortcutChange(options, chord_key, problem);
    if (config_runtime.tool_placement.toolOfKey(key)) |tool| {
        if (options.action == .unset) return .{ .patch = .{ .remove = key }, .value = null };
        const placement = config_runtime.tool_placement.read(options.value.?) orelse return invalid(problem, "always or on_demand");
        // An older word is saved as an older word, so that an older fx,
        // which refuses the new words and with them the whole file, still
        // reads it. `olderWordOf` warns about it.
        const word = if (placement.older) placement.placement.olderWord() else @tagName(placement.placement);
        return .{
            .patch = .{ .tool_placement = .{ .tool = @tagName(tool), .placement = word } },
            .value = .{ .string = word },
        };
    }
    if (comptime experiment_build.included) {
        if (secretExperiment(key)) |experiment| return secretChange(options, experiment, problem);
    }
    const writable = writableKey(key) orelse {
        problem.* = .{ .refused = ownerHint(key) };
        return error.RefusedConfigSetting;
    };
    if (options.action == .unset) return .{ .patch = .{ .remove = key }, .value = null };

    const raw = options.value.?;
    var patch: settings_store.UserSettingsPatch = .{};
    switch (writable) {
        .effort => {
            patch.effort = types.ReasoningEffort.parse(raw) orelse
                return invalid(problem, "auto or an effort name such as high");
            return .{ .patch = patch, .value = .{ .string = raw } };
        },
        .update_channel => {
            patch.update_channel = update_target.Channel.parse(raw) orelse return invalid(problem, "stable or dev");
            return .{ .patch = patch, .value = .{ .string = patch.update_channel.?.label() } };
        },
        .sandbox_team => if (comptime experiment_build.included) {
            if (!settings_keys.fitsText(.resource_name, raw)) return invalid(problem, resource_name_values);
            patch.sandbox_team = raw;
            return .{ .patch = patch, .value = .{ .string = raw } };
        },
        .sandbox_project => if (comptime experiment_build.included) {
            if (!settings_keys.fitsText(.resource_name, raw)) return invalid(problem, resource_name_values);
            patch.sandbox_project = raw;
            return .{ .patch = patch, .value = .{ .string = raw } };
        },
        .theme => {
            const value = themes.parseValue(raw) orelse return invalid(problem, profile_paths.displayText(theme_values));
            if (value == .named and !themes.validThemeName(value.named)) return invalid(problem, profile_paths.displayText(theme_values));
            const saved = value.text();
            patch.theme = saved;
            return .{ .patch = patch, .value = .{ .string = saved } };
        },
        .max_agent_steps => {
            const steps = std.fmt.parseUnsigned(u32, raw, 10) catch
                return invalid(problem, "a whole number of steps; 0 means no limit");
            patch.max_agent_steps = steps;
            return .{ .patch = patch, .value = .{ .integer = steps } };
        },
        .max_tool_result_bytes => {
            const bytes = std.fmt.parseUnsigned(u32, raw, 10) catch 0;
            if (bytes < tool_result_limits.min_configured_tool_result_bytes) {
                return invalid(problem, "a whole number of bytes, at least 1024");
            }
            patch.max_tool_result_bytes = bytes;
            return .{ .patch = patch, .value = .{ .integer = bytes } };
        },
        .auto_compact_percent => {
            const percent = std.fmt.parseUnsigned(u8, raw, 10) catch 0;
            if (!compactor.isValidPercent(percent)) return invalid(problem, "a whole number from 10 to 80");
            patch.auto_compact_percent = percent;
            return .{ .patch = patch, .value = .{ .integer = percent } };
        },
        else => {},
    }

    const enabled = parseSwitch(raw) orelse return invalid(problem, "true or false");
    switch (writable) {
        .auto_upgrade => patch.auto_upgrade = enabled,
        .cache_warming => patch.cache_warming = enabled,
        .collapse_tool_calls => patch.collapse_tool_calls = enabled,
        .context => patch.context = enabled,
        .@"experimental.hooks" => if (comptime experiment_build.included) {
            patch.experimental_hooks = enabled;
        },
        .@"experimental.intercom" => if (comptime experiment_build.included) {
            patch.experimental_intercom = enabled;
        },
        .@"experimental.monitor" => if (comptime experiment_build.included) {
            patch.experimental_monitor = enabled;
        },
        .@"experimental.respond_style_short" => if (comptime experiment_build.included) {
            patch.experimental_respond_style_short = enabled;
        },
        .@"experimental.sandbox_execution" => if (comptime experiment_build.included) {
            patch.experimental_sandbox_execution = enabled;
        },
        .fast_mode => patch.fast_mode = enabled,
        .message_background => patch.message_background = enabled,
        .@"prompt_history.enabled" => patch.prompt_history_enabled = enabled,
        .provider_strict => patch.provider_strict = enabled,
        .rex_resume_rule => patch.rex_resume_rule = enabled,
        .rex_session_rename => patch.rex_session_rename = enabled,
        .session_titles => patch.session_titles = enabled,
        .slash_menu_categories => patch.slash_menu_categories = enabled,
        .@"sound.attention_required" => patch.notification_attention_required = enabled,
        .@"sound.max" => patch.notification_max = enabled,
        .@"sound.turn_end" => patch.notification_turn_end = enabled,
        .@"status_line.context" => patch.statusline_item = .{ .item = .context, .enabled = enabled },
        .@"status_line.session" => patch.statusline_item = .{ .item = .session, .enabled = enabled },
        .@"status_line.workspace" => patch.statusline_item = .{ .item = .workspace, .enabled = enabled },
        .ultrafast_mode => patch.ultrafast_mode = enabled,
        .effort, .update_channel, .theme, .max_agent_steps, .max_tool_result_bytes, .auto_compact_percent, .sandbox_team, .sandbox_project => unreachable,
    }
    return .{ .patch = patch, .value = .{ .bool = enabled } };
}

const theme_values = settings_keys.find("theme").?.description;
const resource_name_values = "1 to 100 letters, digits, -, _, or .; the names . and .. are not allowed";

const secret_prefix = "experimental.";

/// The experiment a secret `experimental.<name>` key names, or null. These keys
/// stay out of `Writable`, which completion, hints, and `settable` read.
fn secretExperiment(key: []const u8) ?experiments.Experiment {
    if (!std.mem.startsWith(u8, key, secret_prefix)) return null;
    return std.meta.stringToEnum(experiments.Experiment, key[secret_prefix.len..]);
}

fn secretChange(options: Options, experiment: experiments.Experiment, problem: *WriteProblem) error{InvalidConfigValue}!Change {
    if (options.action == .unset) return .{ .patch = .{ .remove = options.key.? }, .value = null };
    const enabled = parseSwitch(options.value.?) orelse return invalid(problem, "true or false");
    var patch: settings_store.UserSettingsPatch = .{};
    switch (experiment) {
        .inline_tool_images => patch.experimental_inline_tool_images = enabled,
        .child_cooperation => patch.experimental_child_cooperation = enabled,
        .remove_env_secrets => patch.experimental_remove_env_secrets = enabled,
        .provider_usage => patch.experimental_provider_usage = enabled,
        .live_steering => patch.experimental_live_steering = enabled,
    }
    return .{ .patch = patch, .value = .{ .bool = enabled } };
}

fn invalid(problem: *WriteProblem, expected: []const u8) error{InvalidConfigValue} {
    problem.* = .{ .invalid_value = expected };
    return error.InvalidConfigValue;
}

fn parseSwitch(raw: []const u8) ?bool {
    if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "on")) return true;
    if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "off")) return false;
    return null;
}

fn wordsProblem(problem: *?[]const u8, text: []const u8) error{InvalidConfigArgs} {
    problem.* = text;
    return error.InvalidConfigArgs;
}

/// Whether `fx config set` and `unset` change `key`.
pub fn settable(key: []const u8) bool {
    return writableKey(key) != null or
        config_runtime.tool_placement.toolOfKey(key) != null or
        shortcutKeyOf(key) != null;
}

const shortcut_prefix = "shortcuts.";
const shortcut_json_buffer_bytes = 16 * 1024;
const shortcut_value_expected = "an fx command line such as \"/fast\", or a model preset {\"provider\",\"model\",\"effort\",\"fast_mode\"}";

/// The entry key a `shortcuts.<key>` setting names, or null for any other key.
/// `shortcuts` alone is not an entry, so the whole object can't be replaced.
fn shortcutKeyOf(key: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, key, shortcut_prefix)) return null;
    const rest = key[shortcut_prefix.len..];
    return if (rest.len == 0) null else rest;
}

/// A chord travels in the patch as a value, and the store spells it when it
/// writes, so no slice points at a buffer that this function is about to lose.
/// A key that is no chord, such as a malformed entry, is removed as written.
/// The value is either one command line, such as `/fast`, or a preset's JSON.
fn shortcutChange(options: Options, entry: []const u8, problem: *WriteProblem) error{ RefusedConfigSetting, InvalidConfigValue }!Change {
    if (options.action == .unset) {
        const patch: settings_store.ShortcutPatch = if (unsetChord(entry)) |chord|
            .{ .chord = chord, .action_json = null, .check = checkShortcutMap }
        else
            .{ .key = entry, .action_json = null, .check = checkShortcutMap };
        return .{ .patch = .{ .shortcut = patch }, .value = null };
    }
    const chord = shortcut_rules.Chord.parseChecked(entry) catch |err| switch (err) {
        error.Malformed => return invalid(problem, "a key chord such as ctrl+1 or alt+m"),
        error.Reserved => return refuseReserved(problem, entry),
    };
    const raw = options.value.?;
    if (startsPreset(raw)) {
        try validatePresetText(raw, problem);
        const patch: settings_store.ShortcutPatch = .{ .chord = chord, .action_json = raw, .check = checkShortcutMap };
        return .{ .patch = .{ .shortcut = patch }, .value = .{ .string = raw } };
    }
    shortcut_rules.validateAction(.{ .string = raw }, builtin_commands.shortcutMayBind) catch |err| switch (err) {
        error.RefusedCommand => {
            problem.* = .{ .refused = "this command is not available from shortcuts; type it yourself if you intend to run it" };
            return error.RefusedConfigSetting;
        },
        else => return invalid(problem, shortcut_value_expected),
    };
    const patch: settings_store.ShortcutPatch = .{ .chord = chord, .action_json = null, .command = raw, .check = checkShortcutMap };
    return .{ .patch = .{ .shortcut = patch }, .value = .{ .string = raw } };
}

/// The chord an unset removes by identity. A reserved chord is found in the
/// table, so an entry spelled in another case is still removed; a key that is no
/// chord at all is removed by its raw name.
fn unsetChord(entry: []const u8) ?shortcut_rules.Chord {
    return shortcut_rules.Chord.parseChecked(entry) catch |err| switch (err) {
        error.Malformed => null,
        error.Reserved => if (shortcut_rules.reservedEntry(entry)) |reserved| reserved.chord else null,
    };
}

/// Refuses a chord fx keeps for itself, with the reason from the chord module.
fn refuseReserved(problem: *WriteProblem, entry: []const u8) error{RefusedConfigSetting} {
    problem.* = if (shortcut_rules.reservedEntry(entry)) |reserved|
        WriteProblem{ .reserved = reserved }
    else
        WriteProblem{ .refused = "that key is reserved for fx" };
    return error.RefusedConfigSetting;
}

/// Whether a set value is a preset object rather than a command line.
fn startsPreset(raw: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trim(u8, raw, " \t\r\n"), "{");
}

fn validatePresetText(raw: []const u8, problem: *WriteProblem) error{InvalidConfigValue}!void {
    var buffer: [shortcut_json_buffer_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const value = std.json.parseFromSliceLeaky(std.json.Value, fixed.allocator(), raw, .{}) catch
        return invalid(problem, shortcut_value_expected);
    shortcut_rules.validateAction(value, builtin_commands.shortcutMayBind) catch return invalid(problem, shortcut_value_expected);
}

/// The check the settings store runs on the whole `shortcuts` object after a
/// write: the same grammar `parseJsonObjectInto` applies at load time.
fn checkShortcutMap(shortcuts: std.json.Value) bool {
    shortcut_rules.validateJsonObject(shortcuts, builtin_commands.shortcutMayBind) catch return false;
    return true;
}

/// "set a, b, or c" for every key in `Writable` under `group`, such as
/// `sound`, so a switch added to `Writable` shows in its group's hint without
/// a second list.
fn groupHint(comptime group: []const u8) []const u8 {
    return comptime blk: {
        var names: []const []const u8 = &.{};
        for (@typeInfo(Writable).@"enum".field_names) |name| {
            if (std.mem.startsWith(u8, name, group ++ ".")) names = names ++ .{name};
        }
        if (names.len == 0) @compileError("fx config sets no key under " ++ group);
        var text: []const u8 = "set ";
        for (names, 0..) |name, index| {
            if (index > 0) text = text ++ if (index + 1 < names.len) ", " else if (names.len > 2) ", or " else " or ";
            text = text ++ name;
        }
        const hint = text;
        break :blk hint;
    };
}

/// What to use instead of `fx config` for a setting it doesn't change.
fn ownerHint(key: []const u8) []const u8 {
    if (comptime experiment_build.included) {
        if (std.mem.eql(u8, key, "experimental")) return groupHint("experimental");
    }
    const head = key[0 .. std.mem.findScalar(u8, key, '.') orelse key.len];
    const hints = [_]struct { keys: []const []const u8, hint: []const u8 }{
        .{ .keys = &.{ "model", "models", "codex_model", "grok_model" }, .hint = "use /model in a session" },
        .{ .keys = &.{"provider"}, .hint = "use fx provider <name>" },
        .{ .keys = &.{"permission_mode"}, .hint = "use /permissions in a session, or --permission-mode for one run" },
        .{ .keys = &.{"permission"}, .hint = "use /permissions in a session" },
        .{ .keys = &.{"credential_source"}, .hint = "use fx login" },
        .{ .keys = &.{"review_model"}, .hint = profile_paths.displayText("edit ~/.fx/settings.json, or set FX_REVIEW_MODEL for one run") },
        .{ .keys = &.{ "workspaces", "additional_directories" }, .hint = "use fx workspace" },
        .{ .keys = &.{ "enabledMcpjsonServers", "disabledMcpjsonServers" }, .hint = "use fx mcp approve or reject" },
        .{ .keys = &.{"enableAllProjectMcpServers"}, .hint = "use /trust in a session" },
        .{ .keys = &.{"context_limits"}, .hint = profile_paths.displayText("use --context-limit for one run, or edit ~/.fx/settings.json") },
        .{ .keys = &.{"provider_order"}, .hint = profile_paths.displayText("use --provider-order for one run, or edit ~/.fx/settings.json") },
        .{ .keys = &.{ "yolo_acknowledged", "fast_mode_model_bound", "skill_match_fuzzy" }, .hint = "fx manages it" },
        .{ .keys = &.{"status_line"}, .hint = groupHint("status_line") },
        .{ .keys = &.{"sound"}, .hint = groupHint("sound") },
        .{ .keys = &.{"prompt_history"}, .hint = groupHint("prompt_history") },
        .{ .keys = &.{"tool_placement"}, .hint = "set tool_placement.<tool> to always or on_demand, for one of " ++ config_runtime.tool_placement.movable_list },
        .{ .keys = &.{"shortcuts"}, .hint = "set shortcuts.<chord> to a command such as /fast or a model preset, or unset it" },
    };
    for (hints) |entry| {
        for (entry.keys) |name| {
            if (std.mem.eql(u8, name, head)) return entry.hint;
        }
    }
    return profile_paths.displayText("edit ~/.fx/settings.json");
}

/// `can't change permission_mode with fx config; use /permissions ...` or
/// `invalid value for fast_mode: maybe (use true or false)`, where `via` names
/// the surface, such as `fx config` or `--config`. Caller owns the result.
/// Why `fx config set theme` must not save `patch`'s theme, or null when it
/// can: a name no theme source has, or a theme file that does not load. It
/// reads the theme folders, which `change` leaves alone. The caller owns the
/// message.
pub fn checkThemeValue(alloc: Allocator, patch: settings_store.UserSettingsPatch) !?[]u8 {
    const raw = patch.theme orelse return null;
    const value = themes.parseValue(raw) orelse return null;
    if (value != .named) return null;
    // No terminal to ask: the setting is checked as a dark terminal reads it.
    const result = try themes.check(alloc, value.named, false);
    if (result == .loads) return null;
    var message: std.Io.Writer.Allocating = .init(alloc);
    errdefer message.deinit();
    try message.writer.print("invalid value for theme: {f} (", .{text_utils.terminalSafe(value.named)});
    switch (result) {
        .broken => |*broken| {
            try themes.writeBroken(&message.writer, broken);
            try message.writer.print("; fx theme check {s} says where, or use another theme)", .{value.named});
        },
        else => {
            var list = try themes.scanProfile(alloc);
            defer list.deinit();
            try message.writer.writeAll("use ");
            try themes.writeChoices(&message.writer, &list);
            try message.writer.writeAll(")");
        },
    }
    return try message.toOwnedSlice();
}

/// What `fx config set theme` says after it saves a theme whose files hold
/// keys fx ignores, or null when they hold none. The caller owns the message.
pub fn themeWarning(alloc: Allocator, patch: settings_store.UserSettingsPatch) !?[]u8 {
    const raw = patch.theme orelse return null;
    const value = themes.parseValue(raw) orelse return null;
    if (value != .named) return null;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const files = switch (try themes.checkName(arena_state.allocator(), value.named)) {
        .files => |files| files,
        .missing, .shipped => return null,
    };
    // A sibling for the other mode that does not load leaves that mode
    // with fx's own colors.
    for (files) |*file| {
        if (file.loads()) continue;
        return try alloc.print("{s} is saved, but {f} does not load, so a terminal in its mode shows fx's own colors · fx theme check {s} says where", .{ value.named, text_utils.terminalSafe(file.file), value.named });
    }
    var ignored: usize = 0;
    for (files) |file| ignored += file.report.warningCount();
    if (ignored == 0) return null;
    return try alloc.print("{s} loads, but fx ignores {d} of its keys · fx theme check {s} names them", .{ value.named, ignored, value.named });
}

pub fn formatWriteProblem(alloc: Allocator, key: []const u8, value: ?[]const u8, problem: WriteProblem, via: []const u8) ![]u8 {
    return switch (problem) {
        .none => alloc.dupe(u8, key),
        .refused => |hint| alloc.print("can't change {f} with {s}; {s}", .{ text_utils.terminalSafe(key), via, hint }),
        .invalid_value => |expected| alloc.print("invalid value for {f}: {f} (use {s})", .{ text_utils.terminalSafe(key), text_utils.terminalSafe(value orelse ""), expected }),
        .reserved => |entry| formatReserved(alloc, key, via, entry),
    };
}

fn formatReserved(alloc: Allocator, key: []const u8, via: []const u8, entry: shortcut_rules.Reserved) ![]u8 {
    var buffer: [shortcut_rules.max_reason_bytes]u8 = undefined;
    const why = entry.chord.reservedMessage(&buffer) orelse "that key is reserved for fx";
    return alloc.print("can't change {f} with {s}; {s}", .{ text_utils.terminalSafe(key), via, why });
}

pub const OverrideProblem = union(enum) {
    none,
    /// The argument isn't `key=value`.
    malformed,
    unknown: settings_keys.UnknownPart,
    write: struct { key: []const u8, value: []const u8, problem: WriteProblem },
};

const one_run_sandbox_keys = [_][]const u8{
    settings_keys.sandbox_team_key,
    settings_keys.sandbox_project_key,
};
const one_run_sandbox_reason = "the sandbox destination is saved with fx config set, never for one run";

fn oneRunOverrideRefusal(key: []const u8) ?[]const u8 {
    if (shortcutKeyOf(key) != null) return "shortcuts are saved with fx config set, never for one run";
    if (comptime experiment_build.included) {
        // fx reads these once from the profile file, so a one-run value would do nothing.
        if (secretExperiment(key) != null) return "this setting is saved with fx config set, never for one run";
        for (one_run_sandbox_keys) |name| {
            if (std.mem.eql(u8, key, name)) return one_run_sandbox_reason;
        }
    }
    return null;
}

/// The older word `set` was given for a `tool_placement` key, such as
/// `toolbox`, which it saves as written, with a warning that names the new
/// word.
pub fn olderWordOf(key: []const u8, value: ?[]const u8) config_runtime.tool_placement.OlderWords {
    var words: config_runtime.tool_placement.OlderWords = .{};
    if (config_runtime.tool_placement.toolOfKey(key) == null) return words;
    const placement = config_runtime.tool_placement.read(value orelse return words) orelse return words;
    if (placement.older) words.note(placement.placement);
    return words;
}

/// Parses one `--config key=value` for `fx ask`, with the keys, values, and
/// checks of `fx config set`. On failure, `problem` says why. Slices borrow
/// from `text` or the settings list.
pub fn parseOverride(text: []const u8, agent_is_fx: bool, problem: *OverrideProblem) error{InvalidConfigOverride}!config_runtime.SettingOverride {
    const at = std.mem.findScalar(u8, text, '=') orelse return overrideProblem(problem, .malformed);
    const key = settings_keys.currentPath(text[0..at]);
    const value = text[at + 1 ..];
    if (key.len == 0) return overrideProblem(problem, .malformed);
    if (settings_keys.unknownPart(key)) |part| return overrideProblem(problem, .{ .unknown = part });
    if (if (agent_is_fx and permissions.isAuthorityKey(key)) agent_refusal_reason else oneRunOverrideRefusal(key)) |reason| {
        return overrideProblem(problem, .{ .write = .{
            .key = key,
            .value = value,
            .problem = .{ .refused = reason },
        } });
    }
    var write_problem: WriteProblem = .none;
    const planned = change(.{ .action = .set, .key = key, .value = value }, agent_is_fx, &write_problem) catch
        return overrideProblem(problem, .{ .write = .{ .key = key, .value = value, .problem = write_problem } });
    return .{ .key = key, .value = planned.value.? };
}

fn overrideProblem(problem: *OverrideProblem, why: OverrideProblem) error{InvalidConfigOverride} {
    problem.* = why;
    return error.InvalidConfigOverride;
}

/// The message for a rejected `--config` value, such as `--config needs
/// key=value` or `unknown setting fast_mdoe (did you mean fast_mode?)`.
/// Caller owns the result.
pub fn formatOverrideProblem(alloc: Allocator, problem: OverrideProblem) ![]u8 {
    return switch (problem) {
        .none, .malformed => alloc.dupe(u8, "--config needs key=value, such as --config fast_mode=on"),
        .unknown => |part| settings_messages.formatUnknownPath(alloc, part),
        .write => |bad| formatWriteProblem(alloc, bad.key, bad.value, bad.problem, "--config"),
    };
}

pub const Loaded = struct {
    profile: ?std.json.Parsed(std.json.Value) = null,
    project: ?std.json.Parsed(std.json.Value) = null,
    entries: settings_entries.Entries,
    unknown: []output_contracts.ConfigUnknownSetting,
    /// Holds the values of the `FX_*` entries.
    env: std.heap.ArenaAllocator,

    pub fn deinit(self: *Loaded, alloc: Allocator) void {
        alloc.free(self.unknown);
        self.entries.deinit(alloc);
        self.env.deinit();
        if (self.project) |*parsed| parsed.deinit();
        if (self.profile) |*parsed| parsed.deinit();
        self.* = undefined;
    }
};

/// Reads the settings files in `paths` and collects the entries and unknown
/// keys for `scope`. Without a scope, the `FX_*` setting overrides set in this
/// process come last, as fx applies them. When a file can't be read or parsed,
/// sets `failed_file` to its display name and returns the error. Caller deinits
/// the result.
pub fn load(
    alloc: Allocator,
    paths: config_runtime.Paths,
    workspace_root: []const u8,
    scope: settings_entries.Scope,
    failed_file: *?[]const u8,
) !Loaded {
    var profile: ?std.json.Parsed(std.json.Value) = null;
    errdefer if (profile) |*parsed| parsed.deinit();
    if (paths.user_settings) |path| {
        failed_file.* = profileDisplay();
        profile = try config_runtime.readSettingsFileJsonBounded(alloc, path);
    }
    var project: ?std.json.Parsed(std.json.Value) = null;
    errdefer if (project) |*parsed| parsed.deinit();
    if (scope == .all) {
        failed_file.* = project_display;
        project = try config_runtime.readSettingsFileJsonBounded(alloc, paths.workspace_settings);
    }
    failed_file.* = null;

    var entries = try settings_entries.collect(alloc, .{
        .profile = if (profile) |parsed| parsed.value else null,
        .project = if (project) |parsed| parsed.value else null,
        .workspace_root = workspace_root,
    }, scope);
    errdefer entries.deinit(alloc);

    var env: std.heap.ArenaAllocator = .init(alloc);
    errdefer env.deinit();
    if (scope == .all) {
        const overrides = try env_settings.collect(env.allocator(), savedProvider(entries.items));
        try settings_entries.appendEnv(alloc, &entries, overrides);
    }

    var unknown: std.ArrayList(output_contracts.ConfigUnknownSetting) = .empty;
    errdefer unknown.deinit(alloc);
    if (profile) |parsed| {
        const found = try settings_keys.findUnknown(alloc, parsed.value, .profile);
        defer alloc.free(found);
        for (found) |key| {
            const shown = if (key.workspace) |workspace|
                scope != .global and std.mem.eql(u8, workspace, workspace_root)
            else
                scope != .workspace;
            if (shown) try unknown.append(alloc, unknownSetting(key, profileDisplay()));
        }
    }
    if (project) |parsed| {
        const found = try settings_keys.findUnknown(alloc, parsed.value, .project);
        defer alloc.free(found);
        for (found) |key| try unknown.append(alloc, unknownSetting(key, project_display));
    }

    return .{
        .profile = profile,
        .project = project,
        .entries = entries,
        .unknown = try unknown.toOwnedSlice(alloc),
        .env = env,
    };
}

/// A key's value in a run, as `fx config` reports it.
const Effective = union(enum) {
    /// fx resolves the key where `fx config` doesn't look, so it reports the
    /// value the files set.
    unresolved,
    /// fx uses no value, such as an unset theme.
    none,
    value: std.json.Value,
};

fn includedKeys(comptime keys: []const []const u8) []const []const u8 {
    comptime {
        @setEvalBranchQuota(10_000);
        var names: []const []const u8 = &.{};
        for (keys) |key| {
            if (includedKey(key)) names = names ++ .{key};
        }
        return names;
    }
}

/// The keys `fx config` reads from the resolved state instead of the files.
/// A test checks that each plain key is here or in `files_only_keys`.
const resolved_keys = includedKeys(&.{
    "auto_compact_percent",             "auto_upgrade",                   "cache_warming",
    "collapse_tool_calls",              "context",                        "effort",
    "experimental.hooks",               "experimental.intercom",          "experimental.monitor",
    "experimental.respond_style_short", "experimental.sandbox_execution", "experimental.workspace_capture",
    "fast_mode",                        "first_call_tool_choice",         "max_agent_steps",
    "max_tool_result_bytes",            "message_background",             "permission_mode",
    "prompt_history.enabled",           "provider",                       "provider_order",
    "provider_strict",                  "review_model",                   "rex_resume_rule",
    "rex_session_rename",               "sandbox_project",                "sandbox_team",
    "session_titles",                   "slash_menu_categories",          "sound.attention_required",
    "sound.max",                        "sound.turn_end",                 "status_line.context",
    "status_line.session",              "status_line.workspace",          "theme",
    "ultrafast_mode",                   "update_channel",
});

/// Keys `fx config` shows as the files set them: objects fx checks with its
/// own rules, model choices, editor hints, and values fx manages itself.
const files_only_keys = includedKeys(&.{
    "$schema",                    "additional_directories", "codex_model",
    "context_limits",             "credential_source",      "disabledMcpjsonServers",
    "enableAllProjectMcpServers", "enabledMcpjsonServers",  "env_allow",
    "fast_mode_model_bound",      "fast_talker",            "gateway_endpoint",
    "grok_model",                 "model",                  "models",
    "permission",                 "providers",              "shortcuts",
    "skill_symlink_authorities",  "tool_placement",         "workspaces",
    "yolo_acknowledged",
});

/// The value a run uses for `key`, read from a state that
/// `startup_state.resolveSettings` filled; `provider` is the provider the run
/// selects. Strings borrow from `state`, and `arena` holds anything built here.
fn effectiveValue(
    arena: Allocator,
    state: *const startup_state.StartupState,
    provider: model_provider.ProviderId,
    key: []const u8,
) Allocator.Error!Effective {
    const eql = std.mem.eql;
    if (eql(u8, key, "auto_compact_percent")) return integer(arena, state.auto_compact_percent);
    if (eql(u8, key, "auto_upgrade")) return boolean(state.auto_upgrade);
    if (eql(u8, key, "collapse_tool_calls")) return boolean(state.collapse_tool_calls);
    if (eql(u8, key, "context")) return boolean(state.context_enabled);
    if (eql(u8, key, "effort")) return string(state.effort.label());
    if (comptime experiment_build.included) {
        if (eql(u8, key, "experimental.intercom")) return boolean(state.intercom);
        if (eql(u8, key, "experimental.monitor")) return boolean(state.monitor);
        if (eql(u8, key, "experimental.respond_style_short")) return boolean(state.respond_style_short);
        if (eql(u8, key, "experimental.sandbox_execution")) return boolean(state.sandbox_execution);
        if (eql(u8, key, "experimental.workspace_capture")) return boolean(state.workspace_capture);
    }
    if (eql(u8, key, "fast_mode")) return boolean(state.fast_mode);
    if (eql(u8, key, "first_call_tool_choice")) return string(state.first_call_tool_choice.label());
    if (eql(u8, key, "max_agent_steps")) return integer(arena, state.agent_step_limit);
    if (eql(u8, key, "max_tool_result_bytes")) return integer(arena, state.max_tool_result_bytes);
    if (eql(u8, key, "permission_mode")) return string(state.permission_mode.label());
    if (comptime experiment_build.included) {
        if (eql(u8, key, "experimental.hooks")) return boolean(state.experimental_hooks);
    }
    if (eql(u8, key, "prompt_history.enabled")) return boolean(state.prompt_history_enabled);
    if (eql(u8, key, "provider")) return string(try arena.dupe(u8, provider.label()));
    if (eql(u8, key, "provider_order")) {
        if (state.provider_order.len == 0) return .none;
        var array: std.json.Array = .init(arena);
        for (state.provider_order) |slug| try array.append(.{ .string = slug });
        return .{ .value = .{ .array = array } };
    }
    if (eql(u8, key, "provider_strict")) return boolean(state.provider_strict);
    if (eql(u8, key, "review_model")) return if (state.review_model.len == 0) .none else string(state.review_model);
    if (eql(u8, key, "rex_resume_rule")) return boolean(state.rex_resume_rule);
    if (comptime experiment_build.included) {
        if (eql(u8, key, settings_keys.sandbox_project_key)) return if (state.sandbox_project.len == 0) .none else string(state.sandbox_project);
        if (eql(u8, key, settings_keys.sandbox_team_key)) return if (state.sandbox_team.len == 0) .none else string(state.sandbox_team);
    }
    if (eql(u8, key, "session_titles")) return boolean(state.session_title_generation);
    if (eql(u8, key, "cache_warming")) return boolean(state.cache_warming);
    if (eql(u8, key, "rex_session_rename")) return boolean(state.rex_session_rename);
    if (eql(u8, key, "message_background")) return boolean(state.message_background);
    if (eql(u8, key, "slash_menu_categories")) return boolean(state.slash_menu_categories);
    if (eql(u8, key, "sound.attention_required")) return boolean(state.notification_attention_required);
    if (eql(u8, key, "sound.max")) return boolean(state.notification_max);
    if (eql(u8, key, "sound.turn_end")) return boolean(state.notification_turn_end);
    if (eql(u8, key, "status_line.context")) return boolean(state.statusline_context);
    if (eql(u8, key, "status_line.session")) return boolean(state.statusline_session);
    if (eql(u8, key, "status_line.workspace")) return boolean(state.statusline_workspace);
    if (eql(u8, key, "theme")) {
        if (themes.envOverride()) |value| return string(value);
        return if (state.theme) |value| string(value) else .none;
    }
    if (eql(u8, key, "ultrafast_mode")) return boolean(state.ultrafast_mode);
    if (eql(u8, key, "update_channel")) return string(state.update_channel.label());
    if (config_runtime.tool_placement.toolOfKey(key)) |tool| {
        return string(@tagName(config_runtime.tool_placement.placementOf(state.tool_placement, tool)));
    }
    if (shortcutKeyOf(key)) |entry| {
        // The file's lines show only for a chord a run uses; an entry fx ignores
        // shows nothing, and `fx doctor` names it.
        const split = splitShortcutEntry(entry) orelse return .none;
        return if (state.personal_shortcuts) |map| (if (map.find(split.chord) != null) .unresolved else .none) else .none;
    }
    return .unresolved;
}

/// A `shortcuts.` entry split into its chord and the field after it. A chord
/// may end in a dot, so the whole text is tried as a chord first; otherwise the
/// field starts at the last dot, as in `ctrl+..action`. `suffix` is "" or
/// ".field", borrowed from the text.
const ShortcutEntry = struct {
    chord: shortcut_rules.Chord,
    suffix: []const u8,
};

fn splitShortcutEntry(entry: []const u8) ?ShortcutEntry {
    if (shortcut_rules.Chord.parse(entry)) |chord| return .{ .chord = chord, .suffix = "" };
    const dot = std.mem.findScalarLast(u8, entry, '.') orelse return null;
    const chord = shortcut_rules.Chord.parse(entry[0..dot]) orelse return null;
    return .{ .chord = chord, .suffix = entry[dot..] };
}

/// The text after `shortcuts.` in `key`, or null when `key` isn't under it.
fn shortcutRest(key: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, key, shortcut_prefix)) return null;
    return key[shortcut_prefix.len..];
}

pub fn sameEntryKey(entry_key: []const u8, requested_key: []const u8) bool {
    if (std.mem.eql(u8, entry_key, requested_key)) return true;
    const entry = splitShortcutEntry(shortcutRest(entry_key) orelse return false) orelse return false;
    const query = splitShortcutEntry(shortcutRest(requested_key) orelse return false) orelse return false;
    return entry.chord.eql(query.chord) and std.mem.eql(u8, entry.suffix, query.suffix);
}

/// The entries `fx config get <key>` shows. A shortcut key matches by its chord
/// in any spelling, such as `ALT+ctrl+k`, and by its field; the file's own
/// keys are shown as written. Any other key uses the plain dotted lookup.
pub fn lookupEntries(alloc: Allocator, entries: []const settings_entries.Entry, key: []const u8) ![]settings_entries.Entry {
    const rest = shortcutRest(key) orelse return settings_entries.lookup(alloc, entries, key);
    const query = splitShortcutEntry(rest) orelse return settings_entries.lookup(alloc, entries, key);
    var found: std.ArrayList(settings_entries.Entry) = .empty;
    errdefer found.deinit(alloc);
    for (entries, 0..) |entry, index| {
        if (!shortcutEntryMatches(entry.key, query)) continue;
        if (overriddenByLater(entries[index + 1 ..], entry.key)) continue;
        try found.append(alloc, entry);
    }
    return found.toOwnedSlice(alloc);
}

fn shortcutEntryMatches(entry_key: []const u8, query: ShortcutEntry) bool {
    const rest = shortcutRest(entry_key) orelse return false;
    const split = splitShortcutEntry(rest) orelse return false;
    if (!split.chord.eql(query.chord)) return false;
    if (query.suffix.len == 0) return true;
    if (!std.mem.startsWith(u8, split.suffix, query.suffix)) return false;
    return split.suffix.len == query.suffix.len or split.suffix[query.suffix.len] == '.';
}

fn overriddenByLater(later: []const settings_entries.Entry, key: []const u8) bool {
    for (later) |entry| {
        if (sameEntryKey(entry.key, key)) return true;
    }
    return false;
}

fn boolean(value: bool) Effective {
    return .{ .value = .{ .bool = value } };
}

fn string(value: []const u8) Effective {
    return .{ .value = .{ .string = value } };
}

fn integer(arena: Allocator, value: usize) Allocator.Error!Effective {
    if (std.math.cast(i64, value)) |fits| return .{ .value = .{ .integer = fits } };
    return .{ .value = .{ .number_string = try arena.print("{d}", .{value}) } };
}

/// The layers a run took each value from, as the loader merged them
/// (`config_runtime.LayerUses`): a layer merged whole gives each key it reads,
/// a refused layer gives only the provider routing the loader salvaged, and a
/// file fx could not read gives none. Only such a layer can be a value's
/// origin.
pub const Applied = struct {
    layers: config_runtime.LayerUses = .all_merged,

    pub fn of(detailed: *const config_runtime.DetailedSettings) Applied {
        return .{ .layers = detailed.layer_uses };
    }

    fn sets(self: Applied, origin: settings_entries.Origin, key: []const u8) bool {
        return switch (origin) {
            .global => self.layers.sets(.user_global, key),
            .workspace => self.layers.sets(.user_workspace, key),
            .project => self.layers.sets(.project, key),
            .env, .default => true,
        };
    }
};

/// The entries `fx config get` looks a key up in when no scope is chosen.
/// `set` holds the values the files and `FX_*` variables set, lowest
/// precedence first, and `applied` the layers the run took values from.
/// Every resolved key gets the value a run uses, labeled with the highest
/// applied layer that sets that value, or `default` when none does, as when
/// nothing sets it or fx rejects or ignores what a file says. A key fx
/// doesn't resolve keeps its last entry in `set`. Everything is in `arena`.
pub fn effectiveEntries(
    arena: Allocator,
    state: *const startup_state.StartupState,
    provider: model_provider.ProviderId,
    set: []const settings_entries.Entry,
    applied: Applied,
) ![]settings_entries.Entry {
    var out: std.ArrayList(settings_entries.Entry) = .empty;
    var seen: collections.StringArrayMap(void) = .empty;
    for (set) |entry| {
        if (seen.contains(entry.key)) continue;
        try seen.put(arena, entry.key, {});
        switch (try effectiveValue(arena, state, provider, entry.key)) {
            .unresolved => try out.append(arena, lastEntry(set, entry.key)),
            .none => {},
            .value => |value| try out.append(arena, labeled(set, applied, entry.key, value)),
        }
    }
    for (resolved_keys ++ &config_runtime.tool_placement.setting_keys) |key| {
        if (seen.contains(key)) continue;
        switch (try effectiveValue(arena, state, provider, key)) {
            .value => |value| try out.append(arena, .{ .key = key, .value = value, .origin = .default }),
            .none, .unresolved => {},
        }
    }
    return out.toOwnedSlice(arena);
}

fn lastEntry(set: []const settings_entries.Entry, key: []const u8) settings_entries.Entry {
    var index = set.len;
    while (index > 0) {
        index -= 1;
        if (std.mem.eql(u8, set[index].key, key)) return set[index];
    }
    unreachable;
}

/// `value` labeled with the highest layer in `set` that the run applied for
/// `key` and that sets it.
fn labeled(set: []const settings_entries.Entry, applied: Applied, key: []const u8, value: std.json.Value) settings_entries.Entry {
    var index = set.len;
    while (index > 0) {
        index -= 1;
        const entry = set[index];
        if (!std.mem.eql(u8, entry.key, key)) continue;
        if (!applied.sets(entry.origin, key)) continue;
        if (sameValue(key, entry.value, value)) return .{ .key = key, .value = value, .origin = entry.origin, .variable = entry.variable };
    }
    return .{ .key = key, .value = value, .origin = .default };
}

/// Whether a layer's `raw` value is the resolved `value`, read the way the
/// settings reader reads it (`config_runtime.valueAsRead`), so an older
/// spelling such as `yolo` matches `full-access`, and `DEV` matches `dev`.
fn sameValue(key: []const u8, raw: std.json.Value, value: std.json.Value) bool {
    const read = config_runtime.valueAsRead(key, raw) orelse return false;
    return jsonEqual(read, value);
}

fn jsonEqual(a: std.json.Value, b: std.json.Value) bool {
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and b.bool == x,
        .integer => |x| b == .integer and b.integer == x,
        .float => |x| b == .float and b.float == x,
        .number_string => |x| b == .number_string and std.mem.eql(u8, x, b.number_string),
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (b != .array or b.array.items.len != x.items.len) break :blk false;
            for (x.items, b.array.items) |left, right| if (!jsonEqual(left, right)) break :blk false;
            break :blk true;
        },
        .object => false,
    };
}

/// The provider the settings files choose, which `FX_MODEL` applies to unless
/// `FX_PROVIDER` picks another.
fn savedProvider(entries: []const settings_entries.Entry) model_provider.ProviderId {
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (!std.mem.eql(u8, entries[index].key, "provider")) continue;
        return model_provider.parse_saved(entries[index].value) catch .gateway;
    }
    return .gateway;
}

fn unknownSetting(key: settings_keys.UnknownKey, file: []const u8) output_contracts.ConfigUnknownSetting {
    return .{ .key = key, .file = file, .suggestion = settings_messages.closest(key.name, key.known) };
}

/// Why a settings file couldn't be loaded, in words, as in
/// `~/.fx/settings.json can't be read: permission denied`.
pub fn loadFailureReason(err: anyerror) []const u8 {
    return switch (err) {
        error.StreamTooLong => "is larger than 64 KiB",
        error.SettingsTooDeep => too_deep_reason,
        error.SyntaxError, error.UnexpectedEndOfInput, error.InvalidNumber => "isn't valid JSON",
        error.DurablePathUnsafe => "can't be read: " ++ unsafe_settings_path,
        error.AccessDenied, error.PermissionDenied => "can't be read: permission denied",
        error.NotDir => "can't be read: a folder in its path is a file",
        else => "can't be read",
    };
}

/// Why saving the profile's settings file failed, in words, with what to do
/// where there is something, as in `failed to save ~/.fx/settings.json:
/// another fx is saving settings; try again`.
pub fn saveFailureReason(err: anyerror) []const u8 {
    return switch (err) {
        error.DurablePathUnsafe => unsafe_settings_path,
        error.SettingsPrimaryTooLarge, error.FileTooBig => "it is larger than 64 KiB; remove settings you no longer use",
        error.SettingsTooDeep => "it " ++ too_deep_reason,
        error.SettingsLockBusy => "another fx is saving settings; try again",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.ReadOnlyFileSystem => "the disk is read-only",
        error.NoSpaceLeft => "the disk is full",
        error.NotDir => "a folder in its path is a file",
        error.PrivateStatePermissionsUnsupported => "the file system can't keep the file private",
        error.InvalidSettingsFormat => "it isn't valid JSON; fix it or move it aside",
        error.ShortcutOccupied => "that key already has a shortcut; unset it first",
        error.ShortcutsMalformed => "shortcuts isn't an object; edit ~/.fx/settings.json",
        error.ShortcutInvalid => "the shortcuts would not load; fix or unset the invalid entry first",
        else => @errorName(err),
    };
}

const too_deep_reason = std.fmt.comptimePrint("is nested more than {d} levels deep; flatten it by hand first", .{json_depth.max_depth});
const unsafe_settings_path = "fx keeps settings only in a regular file in a folder it owns, not through a symlink or a hard link";

test "settings failures name the cause in words" {
    try std.testing.expectEqualStrings("can't be read: permission denied", loadFailureReason(error.AccessDenied));
    try std.testing.expectEqualStrings(too_deep_reason, loadFailureReason(error.SettingsTooDeep));
    try std.testing.expectEqualStrings("can't be read", loadFailureReason(error.Unexpected));
    try std.testing.expectEqualStrings("another fx is saving settings; try again", saveFailureReason(error.SettingsLockBusy));
    try std.testing.expectEqualStrings("it " ++ too_deep_reason, saveFailureReason(error.SettingsTooDeep));
    try std.testing.expect(std.mem.find(u8, saveFailureReason(error.DurablePathUnsafe), "symlink") != null);
    try std.testing.expectEqualStrings("Unexpected", saveFailureReason(error.Unexpected));
}

fn parseForTest(args: []const [:0]const u8) error{ InvalidConfigArgs, UnknownConfigSetting, WorkspaceConfigWrite }!Options {
    var unknown: ?settings_keys.UnknownPart = null;
    var problem: ?[]const u8 = null;
    return parseArgs(args, &unknown, &problem);
}

test "config args default to list and take scope, origin, and json flags" {
    const bare = try parseForTest(&.{});
    try std.testing.expect(bare.key == null and bare.scope == .all and !bare.show_origin);

    const listed = try parseForTest(&.{ "list", "--global", "--workspace", "--show-origin", "--json" });
    try std.testing.expectEqual(settings_entries.Scope.workspace, listed.scope);
    try std.testing.expect(listed.show_origin);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, listed.format);

    // An older name means its current one.
    const got = try parseForTest(&.{ "get", "statusLine.context", "--global" });
    try std.testing.expectEqualStrings("status_line.context", got.key.?);
    try std.testing.expectEqual(settings_entries.Scope.global, got.scope);
}

test "config args reject extra words, missing keys, and unknown flags" {
    const bad = [_][]const [:0]const u8{
        &.{"set"},
        &.{ "list", "extra" },
        &.{"get"},
        &.{ "get", "" },
        &.{ "get", "model", "extra" },
        &.{"--globl"},
    };
    for (bad) |args| try std.testing.expectError(error.InvalidConfigArgs, parseForTest(args));
}

test "config set and unset take a key, and set takes a value" {
    const set = try parseForTest(&.{ "set", "fast_mode", "on", "--global" });
    try std.testing.expectEqual(Action.set, set.action);
    try std.testing.expectEqualStrings("fast_mode", set.key.?);
    try std.testing.expectEqualStrings("on", set.value.?);

    const unset = try parseForTest(&.{ "unset", "status_line.context", "--json" });
    try std.testing.expectEqual(Action.unset, unset.action);
    try std.testing.expect(unset.value == null);

    for ([_][]const [:0]const u8{ &.{ "set", "fast_mode" }, &.{ "unset", "fast_mode", "x" }, &.{ "set", "fast_mode", "on", "--show-origin" } }) |args| {
        try std.testing.expectError(error.InvalidConfigArgs, parseForTest(args));
    }
    try std.testing.expectError(error.WorkspaceConfigWrite, parseForTest(&.{ "set", "fast_mode", "on", "--workspace" }));
    try std.testing.expectError(error.WorkspaceConfigWrite, parseForTest(&.{ "unset", "fast_mode", "--workspace" }));
}

fn changeForTest(args: []const [:0]const u8, problem: *WriteProblem) !Change {
    return change(try parseForTest(args), false, problem);
}

test "config set turns each value into the patch the save path writes" {
    var problem: WriteProblem = .none;
    const fast = try changeForTest(&.{ "set", "fast_mode", "off" }, &problem);
    try std.testing.expectEqual(false, fast.patch.fast_mode.?);
    try std.testing.expect(!fast.value.?.bool);

    const hook = try changeForTest(&.{ "set", "experimental.hooks", "true" }, &problem);
    try std.testing.expectEqual(true, hook.patch.experimental_hooks.?);
    try std.testing.expect(hook.value.?.bool);
    const monitor_on = try changeForTest(&.{ "set", "experimental.monitor", "true" }, &problem);
    try std.testing.expectEqual(true, monitor_on.patch.experimental_monitor.?);
    try std.testing.expect(monitor_on.value.?.bool);
    const monitor_off = try changeForTest(&.{ "set", "experimental.monitor", "false" }, &problem);
    try std.testing.expectEqual(false, monitor_off.patch.experimental_monitor.?);

    const sandbox_on = try changeForTest(&.{ "set", "experimental.sandbox_execution", "true" }, &problem);
    try std.testing.expectEqual(true, sandbox_on.patch.experimental_sandbox_execution.?);
    try std.testing.expect(sandbox_on.value.?.bool);
    const sandbox_off = try changeForTest(&.{ "set", "experimental.sandbox_execution", "false" }, &problem);
    try std.testing.expectEqual(false, sandbox_off.patch.experimental_sandbox_execution.?);

    const status = try changeForTest(&.{ "set", "status_line.workspace", "true" }, &problem);
    try std.testing.expectEqual(settings_store.StatuslineItem.workspace, status.patch.statusline_item.?.item);

    const steps = try changeForTest(&.{ "set", "max_agent_steps", "0" }, &problem);
    try std.testing.expectEqual(@as(u32, 0), steps.patch.max_agent_steps.?);

    const pinned = try changeForTest(&.{ "set", "theme", "LIGHT" }, &problem);
    try std.testing.expectEqualStrings("light", pinned.patch.theme.?);

    const channel = try changeForTest(&.{ "set", "update_channel", "dev" }, &problem);
    try std.testing.expectEqualStrings("dev", channel.value.?.string);

    const removed = try changeForTest(&.{ "unset", "sound.max" }, &problem);
    try std.testing.expectEqualStrings("sound.max", removed.patch.remove.?);
    try std.testing.expect(removed.value == null);

    const unset_hook = try changeForTest(&.{ "unset", "experimental.hooks" }, &problem);
    try std.testing.expectEqualStrings("experimental.hooks", unset_hook.patch.remove.?);
    try std.testing.expect(unset_hook.value == null);
}

test "config set experimental.intercom saves a boolean for on, off, true, or false and refuses any other word" {
    var problem: WriteProblem = .none;
    for ([_]struct { word: [:0]const u8, enabled: bool }{
        .{ .word = "on", .enabled = true },
        .{ .word = "true", .enabled = true },
        .{ .word = "off", .enabled = false },
        .{ .word = "false", .enabled = false },
    }) |case| {
        const set = try changeForTest(&.{ "set", "experimental.intercom", case.word }, &problem);
        try std.testing.expectEqual(case.enabled, set.patch.experimental_intercom.?);
        try std.testing.expectEqual(case.enabled, set.value.?.bool);
    }
    for ([_][:0]const u8{ "yes", "1", "TRUE", "enabled" }) |word| {
        problem = .none;
        try std.testing.expectError(error.InvalidConfigValue, changeForTest(&.{ "set", "experimental.intercom", word }, &problem));
        try std.testing.expectEqualStrings("true or false", problem.invalid_value);
    }
    const unset = try changeForTest(&.{ "unset", "experimental.intercom" }, &problem);
    try std.testing.expectEqualStrings("experimental.intercom", unset.patch.remove.?);
    try std.testing.expect(unset.value == null);
}

test "tool_placement set saves the word it was given, new or older, and get shows the new word" {
    var problem: WriteProblem = .none;
    const on_demand = try changeForTest(&.{ "set", "tool_placement.web_search", "On_Demand" }, &problem);
    try std.testing.expectEqualStrings("on_demand", on_demand.patch.tool_placement.?.placement);
    try std.testing.expectEqualStrings("on_demand", on_demand.value.?.string);
    try std.testing.expectEqual(@as(usize, 0), olderWordOf("tool_placement.web_search", "On_Demand").count());
    // An older word stays an older word in the file, so an older fx still
    // reads it, and it is spelled in lower case.
    const older = try changeForTest(&.{ "set", "tool_placement.shell", "Direct" }, &problem);
    try std.testing.expectEqualStrings("direct", older.patch.tool_placement.?.placement);
    try std.testing.expectEqualStrings("direct", older.value.?.string);
    try std.testing.expectEqual(@as(usize, 1), olderWordOf("tool_placement.shell", "direct").count());
    try std.testing.expectEqual(@as(usize, 0), olderWordOf("theme", "direct").count());
    try std.testing.expectEqual(@as(usize, 0), olderWordOf("tool_placement.shell", null).count());

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var state = startup_state.StartupState{ .agent_step_limit = 25 };
    // A file's older word reads as the new one, as the run uses it.
    state.tool_placement.set(.web_search, config_runtime.tool_placement.read("toolbox").?.placement);
    for ([_]struct { key: []const u8, shown: []const u8 }{
        .{ .key = "tool_placement.web_search", .shown = "on_demand" },
        .{ .key = "tool_placement.monitor", .shown = "on_demand" },
        .{ .key = "tool_placement.shell", .shown = "always" },
    }) |case| switch (try effectiveValue(arena_state.allocator(), &state, .gateway, case.key)) {
        .value => |value| try std.testing.expectEqualStrings(case.shown, value.string),
        else => return error.TestUnexpectedResult,
    };
}

test "experimental.respond_style_short get reads the value in use, off by default" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var state = startup_state.StartupState{ .agent_step_limit = 25 };
    const absent = try effectiveValue(arena_state.allocator(), &state, .gateway, "experimental.respond_style_short");
    switch (absent) {
        .value => |value| try std.testing.expectEqual(false, value.bool),
        else => return error.TestUnexpectedResult,
    }
    state.respond_style_short = true;
    const on = try effectiveValue(arena_state.allocator(), &state, .gateway, "experimental.respond_style_short");
    switch (on) {
        .value => |value| try std.testing.expectEqual(true, value.bool),
        else => return error.TestUnexpectedResult,
    }
}

test "rex_resume_rule set writes the profile and get reads the value in use" {
    var problem: WriteProblem = .none;
    const off = try changeForTest(&.{ "set", "rex_resume_rule", "false" }, &problem);
    try std.testing.expectEqual(false, off.patch.rex_resume_rule.?);
    try std.testing.expectEqual(false, off.value.?.bool);

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var state = startup_state.StartupState{ .agent_step_limit = 25 };
    state.rex_resume_rule = false;
    const effective = try effectiveValue(arena_state.allocator(), &state, .gateway, "rex_resume_rule");
    switch (effective) {
        .value => |value| try std.testing.expectEqual(false, value.bool),
        else => return error.TestUnexpectedResult,
    }
}

test "experimental.sandbox_execution resolves from settings.json as the boolean it holds" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { text: []const u8, expected: bool }{
        .{ .text = "{\"experimental\":{\"sandbox_execution\":true}}", .expected = true },
        .{ .text = "{\"experimental\":{\"sandbox_execution\":false}}", .expected = false },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "settings.json", .data = case.text });
        var paths: config_runtime.Paths = .{
            .user_settings = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "settings.json"),
            .workspace_settings = try alloc.dupe(u8, "/nonexistent/.fx.json"),
            .workspace_root = try alloc.dupe(u8, "/w"),
        };
        defer paths.deinit(alloc);
        var failed: ?[]const u8 = null;
        var global = try load(alloc, paths, "/w", .global, &failed);
        defer global.deinit(alloc);
        var found = false;
        for (global.entries.items) |entry| {
            if (!std.mem.eql(u8, entry.key, "experimental.sandbox_execution")) continue;
            try std.testing.expectEqual(case.expected, entry.value.bool);
            found = true;
        }
        try std.testing.expect(found);
    }
}

test "a group's hint names every key fx config sets in it" {
    try std.testing.expectEqualStrings("set experimental.hooks, experimental.intercom, experimental.monitor, experimental.respond_style_short, or experimental.sandbox_execution", ownerHint("experimental"));
    try std.testing.expectEqualStrings("set status_line.context, status_line.session, or status_line.workspace", ownerHint("status_line"));
    try std.testing.expectEqualStrings("set sound.attention_required, sound.max, or sound.turn_end", ownerHint("sound"));
    try std.testing.expectEqualStrings("set prompt_history.enabled", ownerHint("prompt_history"));
    // A key under a group that fx config doesn't set keeps the general hint.
    try std.testing.expect(std.mem.find(u8, ownerHint("experimental.workspace_capture"), "edit") != null);
}

test "config set explains a bad value or a key it doesn't change" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { args: []const [:0]const u8, err: anyerror, message: []const u8 }{
        .{ .args = &.{ "set", "fast_mode", "maybe" }, .err = error.InvalidConfigValue, .message = "invalid value for fast_mode: maybe (use true or false)" },
        .{ .args = &.{ "set", "experimental.sandbox_execution", "maybe" }, .err = error.InvalidConfigValue, .message = "invalid value for experimental.sandbox_execution: maybe (use true or false)" },
        .{ .args = &.{ "set", "experimental.workspace_capture", "true" }, .err = error.RefusedConfigSetting, .message = "can't change experimental.workspace_capture with fx config; edit ~/.fx/settings.json" },
        .{ .args = &.{ "set", "experimental", "true" }, .err = error.RefusedConfigSetting, .message = "can't change experimental with fx config; set experimental.hooks, experimental.intercom, experimental.monitor, experimental.respond_style_short, or experimental.sandbox_execution" },
        .{ .args = &.{ "set", "max_tool_result_bytes", "12" }, .err = error.InvalidConfigValue, .message = "invalid value for max_tool_result_bytes: 12 (use a whole number of bytes, at least 1024)" },
        .{ .args = &.{ "set", "permission_mode", "full-access" }, .err = error.RefusedConfigSetting, .message = "can't change permission_mode with fx config; use /permissions in a session, or --permission-mode for one run" },
        .{ .args = &.{ "unset", "review_model" }, .err = error.RefusedConfigSetting, .message = "can't change review_model with fx config; edit ~/.fx/settings.json, or set FX_REVIEW_MODEL for one run" },
        .{ .args = &.{ "set", "models.codex", "gpt" }, .err = error.RefusedConfigSetting, .message = "can't change models.codex with fx config; use /model in a session" },
        .{ .args = &.{ "set", "yolo_acknowledged", "true" }, .err = error.RefusedConfigSetting, .message = "can't change yolo_acknowledged with fx config; fx manages it" },
        .{ .args = &.{ "set", "enableAllProjectMcpServers", "true" }, .err = error.RefusedConfigSetting, .message = "can't change enableAllProjectMcpServers with fx config; use /trust in a session" },
        .{ .args = &.{ "unset", "disabledMcpjsonServers" }, .err = error.RefusedConfigSetting, .message = "can't change disabledMcpjsonServers with fx config; use fx mcp approve or reject" },
        .{ .args = &.{ "set", "tool_placement.shell", "hidden" }, .err = error.InvalidConfigValue, .message = "invalid value for tool_placement.shell: hidden (use always or on_demand)" },
        .{ .args = &.{ "set", "tool_placement", "always" }, .err = error.RefusedConfigSetting, .message = "can't change tool_placement with fx config; set tool_placement.<tool> to always or on_demand, for one of " ++ config_runtime.tool_placement.movable_list },
    };
    for (cases) |case| {
        const options = try parseForTest(case.args);
        var problem: WriteProblem = .none;
        try std.testing.expectError(case.err, change(options, false, &problem));
        const message = try formatWriteProblem(alloc, options.key.?, options.value, problem, "fx config");
        defer alloc.free(message);
        try std.testing.expectEqualStrings(case.message, message);
    }
}

test "experimental.respond_style_short is a public switch: set true or false, refused for other values" {
    var problem: WriteProblem = .none;
    const on = try changeForTest(&.{ "set", "experimental.respond_style_short", "true" }, &problem);
    try std.testing.expectEqual(true, on.patch.experimental_respond_style_short.?);
    try std.testing.expect(on.value.?.bool);
    const off = try changeForTest(&.{ "set", "experimental.respond_style_short", "off" }, &problem);
    try std.testing.expectEqual(false, off.patch.experimental_respond_style_short.?);
    try std.testing.expect(!off.value.?.bool);
    // Only true, false, on, and off are values; anything else is refused and writes nothing.
    try std.testing.expectError(error.InvalidConfigValue, changeForTest(&.{ "set", "experimental.respond_style_short", "maybe" }, &problem));
    try std.testing.expectError(error.InvalidConfigValue, changeForTest(&.{ "set", "experimental.respond_style_short", "1" }, &problem));
    const removed = try changeForTest(&.{ "unset", "experimental.respond_style_short" }, &problem);
    try std.testing.expect(removed.value == null);
}

test "--config takes experimental.respond_style_short true or false for one run" {
    const alloc = std.testing.allocator;
    var problem: OverrideProblem = .none;
    const on = try parseOverride("experimental.respond_style_short=true", false, &problem);
    try std.testing.expectEqualStrings("experimental.respond_style_short", on.key);
    try std.testing.expect(on.value.bool);
    const off = try parseOverride("experimental.respond_style_short=false", false, &problem);
    try std.testing.expectEqualStrings("experimental.respond_style_short", off.key);
    try std.testing.expect(!off.value.bool);

    try std.testing.expectError(error.InvalidConfigOverride, parseOverride("experimental.respond_style_short=maybe", false, &problem));
    const message = try formatOverrideProblem(alloc, problem);
    defer alloc.free(message);
    try std.testing.expectEqualStrings("invalid value for experimental.respond_style_short: maybe (use true or false)", message);
}

test "--config takes key=value with the keys and checks of config set" {
    const alloc = std.testing.allocator;
    var problem: OverrideProblem = .none;
    const fast = try parseOverride("fast_mode=on", false, &problem);
    try std.testing.expectEqualStrings("fast_mode", fast.key);
    try std.testing.expect(fast.value.bool);
    const status = try parseOverride("status_line.context=false", false, &problem);
    try std.testing.expectEqualStrings("status_line.context", status.key);
    const older = try parseOverride("notifications.max=true", false, &problem);
    try std.testing.expectEqualStrings("sound.max", older.key);

    const cases = [_]struct { text: []const u8, message: []const u8 }{
        .{ .text = "fast_mode", .message = "--config needs key=value, such as --config fast_mode=on" },
        .{ .text = "=on", .message = "--config needs key=value, such as --config fast_mode=on" },
        .{ .text = "fast_mdoe=on", .message = "unknown setting fast_mdoe (did you mean fast_mode?)" },
        .{ .text = "fast_mode=maybe", .message = "invalid value for fast_mode: maybe (use true or false)" },
        .{ .text = "permission_mode=full-access", .message = "can't change permission_mode with --config; use /permissions in a session, or --permission-mode for one run" },
    };
    for (cases) |case| {
        problem = .none;
        try std.testing.expectError(error.InvalidConfigOverride, parseOverride(case.text, false, &problem));
        const message = try formatOverrideProblem(alloc, problem);
        defer alloc.free(message);
        try std.testing.expectEqualStrings(case.message, message);
    }
}

test "every key config set writes is a plain setting in the list" {
    inline for (@typeInfo(Writable).@"enum".field_names) |name| {
        try std.testing.expect(settings_keys.unknownPart(name) == null);
        const dot = comptime std.mem.findScalar(u8, name, '.');
        const key = settings_keys.find(name[0 .. dot orelse name.len]).?;
        try std.testing.expect(!key.map and key.where != .retired and key.renamedTo() == null);
    }
}

test "config get names the part of a key that isn't a setting" {
    var unknown: ?settings_keys.UnknownPart = null;
    var problem: ?[]const u8 = null;
    try std.testing.expectError(error.UnknownConfigSetting, parseArgs(&.{ "get", "status_line.contxt" }, &unknown, &problem));
    try std.testing.expectEqualStrings("contxt", unknown.?.name);
    try std.testing.expectEqualStrings("status_line", unknown.?.parent.?);
}

test "load reads both files and keeps unknown keys for the scope" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{
        .sub_path = "settings.json",
        .data = "{\"fast_mode\":true,\"fast_mdoe\":1,\"workspaces\":{\"/w\":{\"efort\":\"x\",\"effort\":\"high\"},\"/other\":{\"nope\":1}}}",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx.json", .data = "{\"max_agent_steps\":3,\"max_agent_step\":4}" });
    const settings_path = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "settings.json");
    const project_path = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, ".fx.json");
    var paths: config_runtime.Paths = .{
        .user_settings = settings_path,
        .workspace_settings = project_path,
        .workspace_root = try alloc.dupe(u8, "/w"),
    };
    defer paths.deinit(alloc);

    var failed: ?[]const u8 = null;
    var all = try load(alloc, paths, "/w", .all, &failed);
    defer all.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), all.entries.items.len);
    try std.testing.expectEqual(@as(usize, 3), all.unknown.len);
    try std.testing.expectEqualStrings("fast_mdoe", all.unknown[0].key.name);
    try std.testing.expectEqualStrings("fast_mode", all.unknown[0].suggestion.?);
    try std.testing.expectEqualStrings("efort", all.unknown[1].key.name);
    try std.testing.expectEqualStrings(".fx.json", all.unknown[2].file);

    var global = try load(alloc, paths, "/w", .global, &failed);
    defer global.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), global.unknown.len);
    try std.testing.expectEqualStrings("fast_mdoe", global.unknown[0].key.name);
}

test "load ends with the FX_* overrides fx applies, only without a scope" {
    const alloc = std.testing.allocator;
    const io_mod = @import("../shared/io.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "settings.json", .data = "{\"provider\":\"codex\",\"max_agent_steps\":3}" });
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var paths: config_runtime.Paths = .{
        .user_settings = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "settings.json"),
        .workspace_settings = try std.mem.concat(alloc, u8, &.{ dir, "/missing.fx.json" }),
        .workspace_root = try alloc.dupe(u8, "/w"),
    };
    defer paths.deinit(alloc);

    const restore = io_mod.environMap() orelse try env_settings.emptyTestEnviron();
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    try env.put("FX_MAX_AGENT_STEPS", "9");
    try env.put("FX_MODEL", "gpt-env");
    io_mod.setEnvironMap(&env);
    defer io_mod.setEnvironMap(restore);

    var failed: ?[]const u8 = null;
    var all = try load(alloc, paths, "/w", .all, &failed);
    defer all.deinit(alloc);
    const steps = try settings_entries.lookup(alloc, all.entries.items, "max_agent_steps");
    defer alloc.free(steps);
    try std.testing.expectEqual(settings_entries.Origin.env, steps[0].origin);
    try std.testing.expectEqualStrings("FX_MAX_AGENT_STEPS", steps[0].variable.?);
    try std.testing.expectEqual(@as(i64, 9), steps[0].value.integer);
    // The saved provider decides which model FX_MODEL replaces.
    const models = try settings_entries.lookup(alloc, all.entries.items, "models.codex");
    defer alloc.free(models);
    try std.testing.expectEqualStrings("gpt-env", models[0].value.string);

    var global = try load(alloc, paths, "/w", .global, &failed);
    defer global.deinit(alloc);
    for (global.entries.items) |entry| try std.testing.expect(entry.origin != .env);
}

test "load names the file it can't parse" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "settings.json", .data = "{\"fast_mode\":" });
    var paths: config_runtime.Paths = .{
        .user_settings = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "settings.json"),
        .workspace_settings = try alloc.dupe(u8, "/nonexistent/.fx.json"),
        .workspace_root = try alloc.dupe(u8, "/w"),
    };
    defer paths.deinit(alloc);

    var failed: ?[]const u8 = null;
    if (load(alloc, paths, "/w", .all, &failed)) |loaded| {
        var unexpected = loaded;
        unexpected.deinit(alloc);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqualStrings(profileDisplay(), failed.?);
        try std.testing.expectEqualStrings("isn't valid JSON", loadFailureReason(err));
    }
}

test "load rejects settings nested past max_depth and names the failing file" {
    const alloc = std.testing.allocator;
    const io_mod = @import("../shared/io.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const deep = "{\"extra\":" ++ text_utils.repeat("[", 257) ++ text_utils.repeat("]", 257) ++ "}";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "settings.json", .data = deep });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".fx.json", .data = deep });
    var paths: config_runtime.Paths = .{
        .user_settings = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "settings.json"),
        .workspace_settings = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".fx.json"),
        .workspace_root = try alloc.dupe(u8, "/w"),
    };
    defer paths.deinit(alloc);

    var failed: ?[]const u8 = null;
    if (load(alloc, paths, "/w", .all, &failed)) |loaded| {
        var unexpected = loaded;
        unexpected.deinit(alloc);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.SettingsTooDeep, err);
        try std.testing.expectEqualStrings(profileDisplay(), failed.?);
    }

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "settings.json", .data = "{}" });
    failed = null;
    if (load(alloc, paths, "/w", .all, &failed)) |loaded| {
        var unexpected = loaded;
        unexpected.deinit(alloc);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.SettingsTooDeep, err);
        try std.testing.expectEqualStrings(project_display, failed.?);
    }
}

test "fx config set writes each key with the type the settings list gives it" {
    inline for (@typeInfo(Writable).@"enum".field_names) |path| {
        errdefer std.debug.print("key {s}\n", .{path});
        const dot = comptime std.mem.findScalar(u8, path, '.');
        const key = settings_keys.find(path[0 .. dot orelse path.len]).?;
        // Every child of an object setting is a switch.
        const kind: settings_keys.Kind = if (dot != null) .boolean else key.kind;
        var buffer: [32]u8 = undefined;
        const sample: []const u8 = switch (kind) {
            .boolean => "true",
            .integer => try std.mem.print(&buffer, "{d}", .{key.minimum() orelse 0}),
            .string => if (key.values().len > 0) key.values()[0] else "dark",
            .string_or_null => "auto",
            else => return error.TestUnexpectedResult,
        };
        var problem: WriteProblem = .none;
        const planned = try change(.{ .action = .set, .key = path, .value = sample }, false, &problem);
        const want: std.meta.Tag(std.json.Value) = switch (kind) {
            .boolean => .bool,
            .integer => .integer,
            else => .string,
        };
        try std.testing.expectEqual(want, std.meta.activeTag(planned.value.?));
    }
}

test "sandbox names set, unset, and read as plain strings" {
    var problem: WriteProblem = .none;
    const team = try changeForTest(&.{ "set", "sandbox_team", "acme" }, &problem);
    try std.testing.expectEqualStrings("acme", team.patch.sandbox_team.?);
    try std.testing.expectEqualStrings("acme", team.value.?.string);
    const project = try changeForTest(&.{ "set", "sandbox_project", "fx.sandbox-2_b" }, &problem);
    try std.testing.expectEqualStrings("fx.sandbox-2_b", project.patch.sandbox_project.?);
    const removed = try changeForTest(&.{ "unset", "sandbox_team" }, &problem);
    try std.testing.expectEqualStrings("sandbox_team", removed.patch.remove.?);
    try std.testing.expect(removed.value == null);
}

test "a sandbox name that is not a Vercel name is refused with the rule" {
    const alloc = std.testing.allocator;
    const too_long = text_utils.repeat("a", 101);
    for ([_][]const u8{ "", "acme corp", "acme/corp", "acme;rm", too_long }) |value| {
        var problem: WriteProblem = .none;
        try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "sandbox_project", .value = value }, false, &problem));
    }
    var problem: WriteProblem = .none;
    try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "sandbox_team", .value = "acme corp" }, false, &problem));
    const message = try formatWriteProblem(alloc, "sandbox_team", "acme corp", problem, "fx config");
    defer alloc.free(message);
    try std.testing.expectEqualStrings("invalid value for sandbox_team: acme corp (use 1 to 100 letters, digits, -, _, or .; the names . and .. are not allowed)", message);

    for ([_][]const u8{ ".", ".." }) |dots| {
        var dots_problem: WriteProblem = .none;
        try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "sandbox_project", .value = dots }, false, &dots_problem));
        const dots_message = try formatWriteProblem(alloc, "sandbox_project", dots, dots_problem, "fx config");
        defer alloc.free(dots_message);
        try std.testing.expect(std.mem.find(u8, dots_message, "the names . and .. are not allowed") != null);
    }
}

fn saveForTest(alloc: Allocator, store: *settings_store.Store, planned: Change) !void {
    var outcome = try store.applyUserPatch(alloc, planned.patch);
    defer outcome.deinit(alloc);
    try std.testing.expect(outcome == .committed);
}

fn loadGlobalForTest(alloc: Allocator, paths: config_runtime.Paths) !Loaded {
    var failed: ?[]const u8 = null;
    return load(alloc, paths, "/w", .global, &failed);
}

test "sandbox names round trip through settings.json: set, list, get, unset" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = "{}\n" });
    const io_mod = @import("../shared/io.zig");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const settings_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/settings.json");
    defer alloc.free(settings_path);
    var paths: config_runtime.Paths = .{
        .user_settings = try alloc.dupe(u8, settings_path),
        .workspace_settings = try alloc.dupe(u8, "/nonexistent/.fx.json"),
        .workspace_root = try alloc.dupe(u8, "/w"),
    };
    defer paths.deinit(alloc);
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    var problem: WriteProblem = .none;

    try saveForTest(alloc, &store, try change(.{ .action = .set, .key = "sandbox_team", .value = "acme" }, false, &problem));
    var saved = try loadGlobalForTest(alloc, paths);
    defer saved.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), saved.entries.items.len);
    try std.testing.expectEqualStrings("sandbox_team", saved.entries.items[0].key);
    try std.testing.expectEqualStrings("acme", saved.entries.items[0].value.string);

    try saveForTest(alloc, &store, try change(.{ .action = .unset, .key = "sandbox_team" }, false, &problem));
    var removed = try loadGlobalForTest(alloc, paths);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), removed.entries.items.len);
}

test "fx config schema takes only --project" {
    var unknown: ?settings_keys.UnknownPart = null;
    var problem: ?[]const u8 = null;
    const plain = try parseForTest(&.{"schema"});
    try std.testing.expectEqual(Action.schema, plain.action);
    try std.testing.expect(!plain.project);
    try std.testing.expect((try parseForTest(&.{ "schema", "--project" })).project);
    for ([_][]const [:0]const u8{
        &.{"--project"},
        &.{ "list", "--project" },
        &.{ "schema", "--json" },
        &.{ "schema", "--global" },
        &.{ "schema", "--show-origin" },
        &.{ "schema", "extra" },
    }) |args| try std.testing.expectError(error.InvalidConfigArgs, parseArgs(args, &unknown, &problem));
}

test "fx config names what is wrong with its words" {
    var unknown: ?settings_keys.UnknownPart = null;
    for ([_]struct { args: []const [:0]const u8, problem: []const u8 }{
        .{ .args = &.{ "set", "fast_mode" }, .problem = "set needs a key and a value, as in fx config set fast_mode true" },
        .{ .args = &.{ "set", "fast_mode=true" }, .problem = "set takes the key and the value as two words, as in fx config set fast_mode true" },
        .{ .args = &.{"get"}, .problem = "get and unset need a key, as in fx config get fast_mode" },
        .{ .args = &.{"sett"}, .problem = "the first word is list, get, set, unset, or schema" },
        .{ .args = &.{ "set", "theme", "--show-origin", "dark" }, .problem = "--show-origin goes with list and get" },
    }) |case| {
        var problem: ?[]const u8 = null;
        try std.testing.expectError(error.InvalidConfigArgs, parseArgs(case.args, &unknown, &problem));
        try std.testing.expectEqualStrings(case.problem, problem.?);
    }
    // A value may start with a dash; the value check rejects it later.
    const negative = try parseForTest(&.{ "set", "max_agent_steps", "-5" });
    try std.testing.expectEqualStrings("-5", negative.value.?);
}

test "every plain setting is resolved or deliberately shown from the files" {
    for (settings_keys.keys) |key| {
        switch (key.where) {
            .retired => continue,
            else => {},
        }
        if (key.kind == .refused or key.renamedTo() != null) continue;
        if (key.kind == .switches) {
            for (key.children()) |child| {
                var buf: [96]u8 = undefined;
                const path = try std.mem.print(&buf, "{s}.{s}", .{ key.name, child });
                try std.testing.expect(inList(resolved_keys, path) or inList(files_only_keys, key.name));
            }
            continue;
        }
        if (!inList(resolved_keys, key.name) and !inList(files_only_keys, key.name)) {
            std.debug.print("unclassified setting {s}\n", .{key.name});
            return error.TestUnexpectedResult;
        }
    }
}

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

test "effective entries show the value in use and the layer that set it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var state = startup_state.StartupState{ .agent_step_limit = 25 };
    state.permission_mode = .yolo;
    state.agent_step_limit = 25;
    const set = [_]settings_entries.Entry{
        // A rejected file value: the run uses the default.
        .{ .key = "max_agent_steps", .value = .{ .integer = -3 }, .origin = .global },
        // An older spelling of the value in use.
        .{ .key = "permission_mode", .value = .{ .string = "yolo" }, .origin = .global },
        .{ .key = "models.codex", .value = .{ .string = "m" }, .origin = .global },
        .{ .key = "tool_placement.web_search", .value = .{ .string = "Toolbox" }, .origin = .global },
    };
    state.tool_placement.set(.web_search, .on_demand);
    const all = try effectiveEntries(arena, &state, .gateway, &set, .{});
    // The keys something sets come first, in order.
    try std.testing.expectEqualStrings("max_agent_steps", all[0].key);
    try std.testing.expectEqual(@as(i64, 25), all[0].value.integer);
    try std.testing.expectEqual(settings_entries.Origin.default, all[0].origin);
    try std.testing.expectEqualStrings("full-access", all[1].value.string);
    try std.testing.expectEqual(settings_entries.Origin.global, all[1].origin);
    try std.testing.expectEqualStrings("m", all[2].value.string);
    try std.testing.expectEqualStrings("tool_placement.web_search", all[3].key);
    try std.testing.expectEqualStrings("on_demand", all[3].value.string);
    try std.testing.expectEqual(settings_entries.Origin.global, all[3].origin);
    var fast_mode: ?settings_entries.Entry = null;
    for (all) |entry| if (std.mem.eql(u8, entry.key, "fast_mode")) {
        fast_mode = entry;
    };
    try std.testing.expect(!fast_mode.?.value.bool);
    try std.testing.expectEqual(settings_entries.Origin.default, fast_mode.?.origin);
}

test "a file value the reader reads in another case, with spaces, or as null is the file's, not the default" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var review_model = "openai/gpt-5".*;
    var state = startup_state.StartupState{ .agent_step_limit = 25 };
    state.first_call_tool_choice = .none;
    state.update_channel = .dev;
    state.review_model = &review_model;
    state.effort = .auto;
    const set = [_]settings_entries.Entry{
        .{ .key = "provider", .value = .{ .string = "Codex" }, .origin = .global },
        .{ .key = "first_call_tool_choice", .value = .{ .string = " None " }, .origin = .global },
        .{ .key = "update_channel", .value = .{ .string = "DEV" }, .origin = .global },
        .{ .key = "review_model", .value = .{ .string = " openai/gpt-5 " }, .origin = .global },
        .{ .key = "effort", .value = .null, .origin = .global },
    };
    const all = try effectiveEntries(arena, &state, .codex, &set, .{});
    for ([_]struct { key: []const u8, shown: []const u8 }{
        .{ .key = "provider", .shown = "codex" },
        .{ .key = "first_call_tool_choice", .shown = "none" },
        .{ .key = "update_channel", .shown = "dev" },
        .{ .key = "review_model", .shown = "openai/gpt-5" },
        .{ .key = "effort", .shown = "auto" },
    }) |case| {
        const entry = for (all) |entry| {
            if (std.mem.eql(u8, entry.key, case.key)) break entry;
        } else return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(case.shown, entry.value.string);
        try std.testing.expectEqual(settings_entries.Origin.global, entry.origin);
    }
}

test "a value from a settings file fx ignored, or a key a workspace entry does not set, is the default's, however it is written" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Every value here is the default, so only the layers decide the origin.
    var state = startup_state.StartupState{ .agent_step_limit = 25 };
    state.effort = .auto;
    const Case = struct { set: []const settings_entries.Entry, applied: Applied, key: []const u8, origin: settings_entries.Origin };
    // A profile fx could not read at all: neither its top level nor its workspace entry was merged.
    const ignored_profile: Applied = .{ .layers = .{ .user_global = .none, .user_workspace = .none, .project = .merged } };
    // A refused top level whose provider routing the loader salvaged, beside a merged workspace entry.
    const salvaged_top: Applied = .{ .layers = .{ .user_global = .routing_only, .user_workspace = .merged, .project = .merged } };
    // A refused workspace entry, nothing salvaged, beside a merged top level.
    const refused_entry: Applied = .{ .layers = .{ .user_global = .merged, .user_workspace = .none, .project = .merged } };
    for ([_]Case{
        // A file fx ignored whole: loose and exact spellings, top level and workspace entry.
        .{ .set = &.{.{ .key = "provider", .value = .{ .string = "GATEWAY" }, .origin = .global }}, .applied = ignored_profile, .key = "provider", .origin = .default },
        .{ .set = &.{.{ .key = "provider", .value = .{ .string = "gateway" }, .origin = .global }}, .applied = ignored_profile, .key = "provider", .origin = .default },
        .{ .set = &.{.{ .key = "effort", .value = .null, .origin = .global }}, .applied = ignored_profile, .key = "effort", .origin = .default },
        .{ .set = &.{.{ .key = "first_call_tool_choice", .value = .{ .string = " Auto " }, .origin = .global }}, .applied = ignored_profile, .key = "first_call_tool_choice", .origin = .default },
        .{ .set = &.{.{ .key = "update_channel", .value = .{ .string = "STABLE" }, .origin = .global }}, .applied = ignored_profile, .key = "update_channel", .origin = .default },
        .{ .set = &.{.{ .key = "provider", .value = .{ .string = "GATEWAY" }, .origin = .workspace }}, .applied = ignored_profile, .key = "provider", .origin = .default },
        .{ .set = &.{.{ .key = "max_agent_steps", .value = .{ .integer = 25 }, .origin = .project }}, .applied = .{ .layers = .{ .user_global = .merged, .user_workspace = .merged, .project = .none } }, .key = "max_agent_steps", .origin = .default },
        // A refused top level gives only its salvaged provider routing, and its merged workspace entry stays applied.
        .{ .set = &.{.{ .key = "provider", .value = .{ .string = "GATEWAY" }, .origin = .global }}, .applied = salvaged_top, .key = "provider", .origin = .global },
        .{ .set = &.{.{ .key = "effort", .value = .null, .origin = .global }}, .applied = salvaged_top, .key = "effort", .origin = .default },
        .{ .set = &.{.{ .key = "max_agent_steps", .value = .{ .integer = 25 }, .origin = .workspace }}, .applied = salvaged_top, .key = "max_agent_steps", .origin = .workspace },
        // A refused workspace entry gives nothing, and the merged top level stays applied.
        .{ .set = &.{
            .{ .key = "max_agent_steps", .value = .{ .integer = 25 }, .origin = .global },
            .{ .key = "max_agent_steps", .value = .{ .integer = 25 }, .origin = .workspace },
        }, .applied = refused_entry, .key = "max_agent_steps", .origin = .global },
        // A key a workspace entry does not set, in any spelling.
        .{ .set = &.{.{ .key = "update_channel", .value = .{ .string = "STABLE" }, .origin = .workspace }}, .applied = .{}, .key = "update_channel", .origin = .default },
        .{ .set = &.{.{ .key = "update_channel", .value = .{ .string = "stable" }, .origin = .workspace }}, .applied = .{}, .key = "update_channel", .origin = .default },
        .{ .set = &.{.{ .key = "status_line.workspace", .value = .{ .bool = true }, .origin = .workspace }}, .applied = .{}, .key = "status_line.workspace", .origin = .default },
        // The same values from layers the run applied keep their origin.
        .{ .set = &.{.{ .key = "provider", .value = .{ .string = "GATEWAY" }, .origin = .global }}, .applied = .{}, .key = "provider", .origin = .global },
        .{ .set = &.{.{ .key = "update_channel", .value = .{ .string = "STABLE" }, .origin = .global }}, .applied = .{}, .key = "update_channel", .origin = .global },
        .{ .set = &.{.{ .key = "provider", .value = .{ .string = "GATEWAY" }, .origin = .workspace }}, .applied = .{}, .key = "provider", .origin = .workspace },
        .{ .set = &.{.{ .key = "max_agent_steps", .value = .{ .integer = 25 }, .origin = .project }}, .applied = .{}, .key = "max_agent_steps", .origin = .project },
        // An FX_* variable applies even when the file is ignored, and a lower
        // applied layer is found under an ignored workspace key.
        .{ .set = &.{.{ .key = "provider", .value = .{ .string = "gateway" }, .origin = .env, .variable = "FX_PROVIDER" }}, .applied = ignored_profile, .key = "provider", .origin = .env },
        .{ .set = &.{
            .{ .key = "update_channel", .value = .{ .string = "stable" }, .origin = .global },
            .{ .key = "update_channel", .value = .{ .string = "STABLE" }, .origin = .workspace },
        }, .applied = .{}, .key = "update_channel", .origin = .global },
    }) |case| {
        const all = try effectiveEntries(arena, &state, .gateway, case.set, case.applied);
        const entry = for (all) |entry| {
            if (std.mem.eql(u8, entry.key, case.key)) break entry;
        } else return error.TestExpectedEqual;
        // The key shows in a failure, so a row that fails names itself.
        try std.testing.expectEqualStrings(
            try arena.print("{s}={t}", .{ case.key, case.origin }),
            try arena.print("{s}={t}", .{ entry.key, entry.origin }),
        );
    }
}

test "effectiveValue and effectiveEntries drop rejected sandbox_team and sandbox_project values" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const state = startup_state.StartupState{ .agent_step_limit = 25 };
    try std.testing.expect((try effectiveValue(arena, &state, .gateway, settings_keys.sandbox_team_key)) == .none);
    try std.testing.expect((try effectiveValue(arena, &state, .gateway, settings_keys.sandbox_project_key)) == .none);

    const rejected_set = [_]settings_entries.Entry{
        .{ .key = settings_keys.sandbox_team_key, .value = .{ .string = "bad team" }, .origin = .global },
        .{ .key = settings_keys.sandbox_project_key, .value = .{ .string = "bad/proj" }, .origin = .global },
    };
    const entries = try effectiveEntries(arena, &state, .gateway, &rejected_set, .{});
    for (entries) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.key, settings_keys.sandbox_team_key));
        try std.testing.expect(!std.mem.eql(u8, entry.key, settings_keys.sandbox_project_key));
    }

    var resolved = startup_state.StartupState{
        .agent_step_limit = 25,
        .sandbox_team = @constCast("acme"),
        .sandbox_project = @constCast("fx-sandbox"),
    };
    const team_val = try effectiveValue(arena, &resolved, .gateway, settings_keys.sandbox_team_key);
    try std.testing.expectEqualStrings("acme", team_val.value.string);
    const proj_val = try effectiveValue(arena, &resolved, .gateway, settings_keys.sandbox_project_key);
    try std.testing.expectEqualStrings("fx-sandbox", proj_val.value.string);

    const valid_set = [_]settings_entries.Entry{
        .{ .key = settings_keys.sandbox_team_key, .value = .{ .string = "acme" }, .origin = .global },
        .{ .key = settings_keys.sandbox_project_key, .value = .{ .string = "fx-sandbox" }, .origin = .workspace },
    };
    const valid_entries = try effectiveEntries(arena, &resolved, .gateway, &valid_set, .{});
    try std.testing.expectEqualStrings(settings_keys.sandbox_team_key, valid_entries[0].key);
    try std.testing.expectEqualStrings("acme", valid_entries[0].value.string);
    try std.testing.expectEqual(settings_entries.Origin.global, valid_entries[0].origin);
    try std.testing.expectEqualStrings(settings_keys.sandbox_project_key, valid_entries[1].key);
    try std.testing.expectEqualStrings("fx-sandbox", valid_entries[1].value.string);
    try std.testing.expectEqual(settings_entries.Origin.workspace, valid_entries[1].origin);
}

test "a step count past a JSON integer is shown, not cast" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const effective = try integer(arena_state.allocator(), std.math.maxInt(usize));
    try std.testing.expectEqualStrings("18446744073709551615", effective.value.number_string);
}

/// The entry name a shortcut patch writes, spelled canonically in `buffer`.
fn keyTextOf(patch: settings_store.ShortcutPatch, buffer: *[shortcut_rules.max_key_bytes]u8) []const u8 {
    if (patch.chord) |chord| return chord.format(buffer).?;
    return patch.key;
}

test "a shortcut set or unset names one entry, with the chord spelled canonically" {
    var problem: WriteProblem = .none;
    var buffer: [shortcut_rules.max_key_bytes]u8 = undefined;
    const set = try change(.{ .action = .set, .key = "shortcuts.CTRL+2", .value = "/model" }, false, &problem);
    try std.testing.expectEqualStrings("ctrl+2", keyTextOf(set.patch.shortcut.?, &buffer));
    try std.testing.expectEqualStrings("/model", set.patch.shortcut.?.command.?);
    try std.testing.expect(set.patch.shortcut.?.action_json == null);
    try std.testing.expectEqualStrings("/model", set.value.?.string);

    const preset = try change(.{ .action = .set, .key = "shortcuts.ctrl+3", .value = "{\"provider\":\"gateway\",\"model\":\"openai/gpt-5\",\"effort\":\"high\",\"fast_mode\":true}" }, false, &problem);
    try std.testing.expect(preset.patch.shortcut.?.command == null);
    try std.testing.expect(preset.patch.shortcut.?.action_json != null);

    const unset = try change(.{ .action = .unset, .key = "shortcuts.ctrl+2" }, false, &problem);
    try std.testing.expectEqualStrings("ctrl+2", keyTextOf(unset.patch.shortcut.?, &buffer));
    try std.testing.expect(unset.patch.shortcut.?.action_json == null);
    try std.testing.expect(unset.patch.shortcut.?.command == null);
    try std.testing.expect(unset.value == null);
}

test "an unset of a key that is no chord removes it as written" {
    var problem: WriteProblem = .none;
    var buffer: [shortcut_rules.max_key_bytes]u8 = undefined;
    const unset = try change(.{ .action = .unset, .key = "shortcuts.ctrl+p+" }, false, &problem);
    try std.testing.expectEqualStrings("ctrl+p+", keyTextOf(unset.patch.shortcut.?, &buffer));
    try std.testing.expect(unset.patch.shortcut.?.chord == null);
}

test "a dotted chord and its command spell out the whole entry, not a field" {
    var problem: WriteProblem = .none;
    var buffer: [shortcut_rules.max_key_bytes]u8 = undefined;
    const set = try change(.{ .action = .set, .key = "shortcuts.ctrl+.", .value = "/fast" }, false, &problem);
    try std.testing.expectEqualStrings("ctrl+.", keyTextOf(set.patch.shortcut.?, &buffer));
    try std.testing.expectEqualStrings("/fast", set.patch.shortcut.?.command.?);
    const unset = try change(.{ .action = .unset, .key = "shortcuts.ctrl+alt+k" }, false, &problem);
    try std.testing.expectEqualStrings("ctrl+alt+k", keyTextOf(unset.patch.shortcut.?, &buffer));
}

test "a shortcut set refuses plain typing as a chord, a bad value, and the whole object" {
    var problem: WriteProblem = .none;
    try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "shortcuts.1", .value = "/model" }, false, &problem));
    try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "shortcuts.ctrl+", .value = "/model" }, false, &problem));
    try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "shortcuts.alt+m", .value = "fast" }, false, &problem));
    try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "shortcuts.alt+m", .value = "open_model_picker" }, false, &problem));
    try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "shortcuts.alt+m", .value = "\"/model\"" }, false, &problem));
    try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "shortcuts.alt+m", .value = "{\"action\":\"open_model_picker\"}" }, false, &problem));
    try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "shortcuts.alt+m", .value = "{\"action\":\"run_shell\"}" }, false, &problem));
    try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "shortcuts.alt+m", .value = "{\"provider\":" }, false, &problem));
    try std.testing.expectError(error.InvalidConfigValue, change(.{ .action = .set, .key = "shortcuts.ctrl+1", .value = "{\"provider\":\"gateway\",\"model\":\"m\",\"effort\":\"high\",\"fast_mode\":true,\"ultrafast_mode\":true}" }, false, &problem));
    try std.testing.expectError(error.RefusedConfigSetting, change(.{ .action = .set, .key = "shortcuts", .value = "{}" }, false, &problem));
    try std.testing.expect(settable("shortcuts.ctrl+2"));
    try std.testing.expect(!settable("shortcuts"));
}

test "a command the shortcuts refuse is refused at set, and nothing is patched" {
    var problem: WriteProblem = .none;
    try std.testing.expectError(error.RefusedConfigSetting, change(.{ .action = .set, .key = "shortcuts.ctrl+2", .value = "/permissions ask" }, false, &problem));
    try std.testing.expect(problem == .refused);
}

test "a run's --config never saves a shortcut" {
    var problem: OverrideProblem = .none;
    try std.testing.expectError(error.InvalidConfigOverride, parseOverride("shortcuts.ctrl+2=/model", false, &problem));
    try std.testing.expect(problem == .write);
}

test "a run's --config refuses sandbox_team and sandbox_project while keeping experimental.sandbox_execution" {
    const alloc = std.testing.allocator;
    var problem: OverrideProblem = .none;
    const enabled = try parseOverride("experimental.sandbox_execution=true", false, &problem);
    try std.testing.expectEqualStrings("experimental.sandbox_execution", enabled.key);
    try std.testing.expect(enabled.value.bool);

    for ([_][]const u8{
        settings_keys.sandbox_team_key ++ "=acme",
        settings_keys.sandbox_project_key ++ "=web",
    }) |arg| {
        problem = .none;
        try std.testing.expectError(error.InvalidConfigOverride, parseOverride(arg, false, &problem));
        const message = try formatOverrideProblem(alloc, problem);
        defer alloc.free(message);
        try std.testing.expect(std.mem.find(u8, message, "the sandbox destination is saved with fx config set, never for one run") != null);
    }
}

test "config set and unset change the secret experiments without naming them anywhere" {
    var problem: WriteProblem = .none;
    for ([_][:0]const u8{ "experimental.inline_tool_images", "experimental.child_cooperation", "experimental.remove_env_secrets", "experimental.provider_usage", "experimental.live_steering" }) |key| {
        const options = try parseForTest(&.{ "set", key, "true" });
        const set = try change(options, false, &problem);
        try std.testing.expect(set.value.?.bool);
        const switched = if (std.mem.eql(u8, key, "experimental.inline_tool_images"))
            set.patch.experimental_inline_tool_images
        else if (std.mem.eql(u8, key, "experimental.child_cooperation"))
            set.patch.experimental_child_cooperation
        else if (std.mem.eql(u8, key, "experimental.remove_env_secrets"))
            set.patch.experimental_remove_env_secrets
        else if (std.mem.eql(u8, key, "experimental.provider_usage"))
            set.patch.experimental_provider_usage
        else
            set.patch.experimental_live_steering;
        try std.testing.expect(switched.?);

        const unset = try change(try parseForTest(&.{ "unset", key }), false, &problem);
        try std.testing.expectEqualStrings(key, unset.patch.remove.?);
        try std.testing.expect(unset.value == null);

        try std.testing.expectError(error.InvalidConfigValue, change(try parseForTest(&.{ "set", key, "maybe" }), false, &problem));
        // Completion offers only settable keys, and hints name only `Writable`.
        try std.testing.expect(!settable(key));
    }
    const off = try change(try parseForTest(&.{ "set", "experimental.inline_tool_images", "off" }), false, &problem);
    try std.testing.expectEqual(false, off.patch.experimental_inline_tool_images.?);
    try std.testing.expect(std.mem.find(u8, ownerHint("experimental"), "inline_tool_images") == null);
    try std.testing.expect(std.mem.find(u8, ownerHint("experimental"), "google") == null);
}

test "the retired experimental.google is an unknown setting, as any retired key is" {
    for ([_][]const [:0]const u8{ &.{ "set", "experimental.google", "true" }, &.{ "get", "experimental.google" }, &.{ "set", "maxxing_mode", "true" } }) |args| {
        var unknown: ?settings_keys.UnknownPart = null;
        var problem: ?[]const u8 = null;
        try std.testing.expectError(error.UnknownConfigSetting, parseArgs(args, &unknown, &problem));
    }
}

test "a run's --config refuses the secret experiments" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{"experimental.inline_tool_images=true"}) |arg| {
        var problem: OverrideProblem = .none;
        try std.testing.expectError(error.InvalidConfigOverride, parseOverride(arg, false, &problem));
        const message = try formatOverrideProblem(alloc, problem);
        defer alloc.free(message);
        try std.testing.expect(std.mem.find(u8, message, "saved with fx config set, never for one run") != null);
    }
}

test "the shortcuts check accepts an object fx loads and refuses one it would drop" {
    const alloc = std.testing.allocator;
    var good = try std.json.parseFromSlice(std.json.Value, alloc, "{\"ctrl+1\":\"/model\"}", .{});
    defer good.deinit();
    try std.testing.expect(checkShortcutMap(good.value));
    var bad = try std.json.parseFromSlice(std.json.Value, alloc, "{\"ctrl+1\":\"/model\",\"ctrl+0\":{}}", .{});
    defer bad.deinit();
    try std.testing.expect(!checkShortcutMap(bad.value));
}

test "get matches a shortcut by its chord in any spelling and shows the file's spelling" {
    const alloc = std.testing.allocator;
    const entries = [_]settings_entries.Entry{
        .{ .key = "shortcuts.Alt+Ctrl+K", .value = .{ .string = "/model" }, .origin = .global },
        .{ .key = "shortcuts.F8.provider", .value = .{ .string = "gateway" }, .origin = .global },
        .{ .key = "shortcuts.F8.model", .value = .{ .string = "openai/gpt-5" }, .origin = .global },
    };
    const alias = try lookupEntries(alloc, &entries, "shortcuts.ALT+ctrl+k");
    defer alloc.free(alias);
    try std.testing.expectEqual(@as(usize, 1), alias.len);
    try std.testing.expectEqualStrings("shortcuts.Alt+Ctrl+K", alias[0].key);

    const both = try lookupEntries(alloc, &entries, "shortcuts.F8");
    defer alloc.free(both);
    try std.testing.expectEqual(@as(usize, 2), both.len);

    const field = try lookupEntries(alloc, &entries, "shortcuts.f8.provider");
    defer alloc.free(field);
    try std.testing.expectEqual(@as(usize, 1), field.len);

    const absent_field = try lookupEntries(alloc, &entries, "shortcuts.F8.effort");
    defer alloc.free(absent_field);
    try std.testing.expectEqual(@as(usize, 0), absent_field.len);
}

test "a reserved chord is refused by set with its reason, and unset still clears its raw entry" {
    const alloc = std.testing.allocator;
    var problem: WriteProblem = .none;
    try std.testing.expectError(error.RefusedConfigSetting, change(.{ .action = .set, .key = "shortcuts.ctrl+c", .value = "/fast" }, false, &problem));
    const message = try formatWriteProblem(alloc, "shortcuts.ctrl+c", "/fast", problem, "fx config");
    defer alloc.free(message);
    try std.testing.expectEqualStrings(
        "can't change shortcuts.ctrl+c with fx config; ctrl+c is reserved for fx: interrupts a running turn and exits",
        message,
    );
    try std.testing.expectError(error.RefusedConfigSetting, change(.{ .action = .set, .key = "shortcuts.Ctrl+P", .value = "/model" }, false, &problem));
    const unset = try change(.{ .action = .unset, .key = "shortcuts.ctrl+c" }, false, &problem);
    var buffer: [shortcut_rules.max_key_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("ctrl+c", keyTextOf(unset.patch.shortcut.?, &buffer));
    try std.testing.expect(unset.patch.shortcut.?.chord != null);
}

test "change and parseOverride refuse every authority key for fx's own agent and never write one" {
    const alloc = std.testing.allocator;
    const io_mod = @import("../shared/io.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    inline for (@typeInfo(Writable).@"enum".field_names) |path| {
        const dot = comptime std.mem.findScalar(u8, path, '.');
        const key_info = settings_keys.find(path[0 .. dot orelse path.len]).?;
        const kind: settings_keys.Kind = if (dot != null) .boolean else key_info.kind;
        var buffer: [32]u8 = undefined;
        const sample: []const u8 = switch (kind) {
            .boolean => "true",
            .integer => try std.mem.print(&buffer, "{d}", .{key_info.minimum() orelse 0}),
            .string => if (key_info.values().len > 0) key_info.values()[0] else "dark",
            .string_or_null => "auto",
            else => return error.TestUnexpectedResult,
        };
        if (permissions.isAuthorityKey(path)) {
            var set_problem: WriteProblem = .none;
            try std.testing.expectError(error.RefusedConfigSetting, change(.{ .action = .set, .key = path, .value = sample }, true, &set_problem));
            try std.testing.expectEqualStrings(agent_refusal_reason, set_problem.refused);
            var bad_problem: WriteProblem = .none;
            try std.testing.expectError(error.RefusedConfigSetting, change(.{ .action = .set, .key = path, .value = "not-a-valid-value!" }, true, &bad_problem));
            try std.testing.expectEqualStrings(agent_refusal_reason, bad_problem.refused);
            var unset_problem: WriteProblem = .none;
            try std.testing.expectError(error.RefusedConfigSetting, change(.{ .action = .unset, .key = path }, true, &unset_problem));
            try std.testing.expectEqualStrings(agent_refusal_reason, unset_problem.refused);

            const override_text = try alloc.print("{s}={s}", .{ path, sample });
            defer alloc.free(override_text);
            var ov_problem: OverrideProblem = .none;
            try std.testing.expectError(error.InvalidConfigOverride, parseOverride(override_text, true, &ov_problem));
            try std.testing.expectEqualStrings(agent_refusal_reason, ov_problem.write.problem.refused);

            // Person still succeeds on set and unset.
            var person_problem: WriteProblem = .none;
            _ = try change(.{ .action = .set, .key = path, .value = sample }, false, &person_problem);
            _ = try change(.{ .action = .unset, .key = path }, false, &person_problem);
        } else {
            // Harmless key: accepted for the agent, and writing it does not change any authority key.
            var ok_problem: WriteProblem = .none;
            const planned = try change(.{ .action = .set, .key = path, .value = sample }, true, &ok_problem);
            _ = try change(.{ .action = .unset, .key = path }, true, &ok_problem);
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/.fx/settings.json", .data = "{}\n" });
            var store = try settings_store.Store.initFromHome(alloc, home, .writable);
            defer store.deinit(alloc);
            var outcome = try store.applyUserPatch(alloc, planned.patch);
            defer outcome.deinit(alloc);
            const after = try tmp.dir.readFileAlloc(std.testing.io, "home/.fx/settings.json", alloc, .limited(64 * 1024));
            defer alloc.free(after);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, after, .{});
            defer parsed.deinit();
            var it = parsed.value.object.iterator();
            while (it.next()) |entry| {
                try std.testing.expect(!permissions.isAuthorityKey(entry.key_ptr.*));
            }
        }
    }

    // Every secret experiment under `experimental.*` is refused for the agent and allowed for a person.
    inline for (@typeInfo(experiments.Experiment).@"enum".field_names) |name| {
        const key = "experimental." ++ name;
        var problem: WriteProblem = .none;
        try std.testing.expectError(error.RefusedConfigSetting, change(.{ .action = .set, .key = key, .value = "false" }, true, &problem));
        try std.testing.expectEqualStrings(agent_refusal_reason, problem.refused);
        try std.testing.expectError(error.RefusedConfigSetting, change(.{ .action = .unset, .key = key }, true, &problem));
        try std.testing.expectEqualStrings(agent_refusal_reason, problem.refused);
        var ov_problem: OverrideProblem = .none;
        try std.testing.expectError(error.InvalidConfigOverride, parseOverride(key ++ "=false", true, &ov_problem));
        try std.testing.expectEqualStrings(agent_refusal_reason, ov_problem.write.problem.refused);

        _ = try change(.{ .action = .set, .key = key, .value = "false" }, false, &problem);
        _ = try change(.{ .action = .unset, .key = key }, false, &problem);
    }

    // Non-writable authority keys return the agent refusal for the agent and keep the owner hint for a person.
    var p_agent: WriteProblem = .none;
    try std.testing.expectError(error.RefusedConfigSetting, change(.{ .action = .set, .key = "permission_mode", .value = "full-access" }, true, &p_agent));
    try std.testing.expectEqualStrings(agent_refusal_reason, p_agent.refused);
    var p_person: WriteProblem = .none;
    try std.testing.expectError(error.RefusedConfigSetting, change(.{ .action = .set, .key = "permission_mode", .value = "full-access" }, false, &p_person));
    try std.testing.expect(std.mem.find(u8, p_person.refused, "/permissions") != null);
}

const cli_config_authority_buffer_bytes = 512;

fn checkAuthorityAgentInput(raw: []const u8) !void {
    var ov_problem: OverrideProblem = .none;
    if (parseOverride(raw, true, &ov_problem)) |override| {
        try std.testing.expect(!permissions.isAuthorityKey(override.key));
        try std.testing.expect(!permissions.isAuthorityKey(settings_keys.currentPath(override.key)));
    } else |_| {}

    const sep = std.mem.findScalar(u8, raw, '=') orelse raw.len;
    const key = raw[0..sep];
    const value = if (sep < raw.len) raw[sep + 1 ..] else "true";
    const canonical = settings_keys.currentPath(key);
    const is_auth = permissions.isAuthorityKey(canonical);

    for ([_]Action{ .set, .unset }) |action| {
        var problem: WriteProblem = .none;
        const result = change(.{ .action = action, .key = key, .value = if (action == .set) value else null }, true, &problem);
        if (is_auth) {
            try std.testing.expectError(error.RefusedConfigSetting, result);
            try std.testing.expectEqualStrings(agent_refusal_reason, problem.refused);
        } else if (result) |_| {
            try std.testing.expect(!permissions.isAuthorityKey(key));
        } else |_| {}
    }
}

fn fuzzConfigAuthority(_: void, smith: *std.testing.Smith) !void {
    var input: [cli_config_authority_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&input));
    try checkAuthorityAgentInput(input[0..len]);
}

test "cli_config_authority: change and parseOverride never accept an authority key for fx's own agent on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzConfigAuthority, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "auto_upgrade=false",
            "update_channel=dev",
            "experimental.hooks=true",
            "experimental.remove_env_secrets=false",
            "sandbox_team=acme",
            "sandbox_project=web",
            "permission_mode=full-access",
            "provider_strict=true",
            "theme=fx",
            "notifications.max=true",
            "workspaces./tmp.permission_mode=full-access",
            "experimental.=true",
            ".auto_upgrade=false",
            "Auto_Upgrade=false",
        }) ++ @import("fuzz_corpus").cli_config_authority.*),
    });
}

test "every saved input of the cli_config_authority fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").cli_config_authority, cli_config_authority_buffer_bytes);
}

test "fixed-seed fuzz of change and parseOverride keeps authority keys locked for fx's own agent" {
    const bases = [_][]const u8{
        "auto_upgrade",                    "update_channel",                   "permission_mode",            "permission",
        "hooks",                           "experimental",                     "providers",                  "provider",
        "review_model",                    "additional_directories",           "skill_symlink_authorities",  "env_allow",
        "yolo_acknowledged",               "gateway_endpoint",                 "credential_source",          "sandbox_team",
        "sandbox_project",                 "enableAllProjectMcpServers",       "enabledMcpjsonServers",      "disabledMcpjsonServers",
        "experimental.hooks",              "experimental.monitor",             "experimental.intercom",      "experimental.sandbox_execution",
        "experimental.remove_env_secrets", "experimental.child_cooperation",   "experimental.live_steering", "experimental.provider_usage",
        "experimental.inline_tool_images", "experimental.respond_style_short", "provider_strict",            "theme",
        "fast_mode",                       "effort",                           "workspaces",                 "notifications.max",
        "statusLine.context",              "shortcuts.ctrl+1",                 "tool_placement.shell",       "",
        "Auto_Upgrade",                    "auto_upgrade ",
    };
    const suffixes = [_][]const u8{ "", ".", ".x", ".a.b", "_x", "-x", " ", ".." };
    const values = [_][]const u8{ "true", "false", "on", "off", "dev", "stable", "acme", "maybe", "", "{}", "full-access", "\x1b[2J" };
    var prng: std.Random.DefaultPrng = .init(0xC0FF_EE01);
    const rng = prng.random();
    var buf: [256]u8 = undefined;
    for (0..10_000) |i| {
        if (i % 4 == 0) {
            const len = rng.uintLessThan(usize, 64);
            for (buf[0..len]) |*byte| byte.* = rng.int(u8);
            try checkAuthorityAgentInput(buf[0..len]);
        } else {
            const base = bases[rng.uintLessThan(usize, bases.len)];
            const suffix = suffixes[rng.uintLessThan(usize, suffixes.len)];
            const value = values[rng.uintLessThan(usize, values.len)];
            const text = try std.mem.print(&buf, "{s}{s}={s}", .{ base, suffix, value });
            try checkAuthorityAgentInput(text);
        }
    }
    const hooks_trust = @import("../hooks_host/hooks_host.zig").trust;
    for (0..1_000) |_| {
        const len = rng.uintLessThan(usize, 8);
        for (buf[0..len]) |*byte| byte.* = rng.int(u8);
        const s = buf[0..len];
        try std.testing.expectEqual(std.mem.eql(u8, s, "fx"), hooks_trust.refusedForAgent(s));
    }
    try std.testing.expect(!hooks_trust.refusedForAgent(null));
    try std.testing.expect(hooks_trust.refusedForAgent("fx"));
}
