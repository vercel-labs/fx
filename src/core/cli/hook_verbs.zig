//! The `fx hook` verbs: how their arguments are read, what each subcommand does, and the text or JSON
//! each prints. `fx hook` in the shell and `/hook` in the TUI both call `run`, so the two print the same
//! thing. Output goes to the writers the caller passes in; nothing here reads a terminal.

const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const error_words = @import("../shared/error_words.zig");
const json_depth = @import("../shared/json_depth.zig");
const types = @import("../shared/types.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const cli_flags = @import("cli_flags.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const output_contracts = @import("../output/output_contracts.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const folder_trust = hooks_host.folder_trust;
const testing_hook_signal = if (@import("builtin").is_test)
    @import("../shared/testing_hook_signal.zig")
else
    struct {};
const hook_engine = @import("../../hooks/hooks.zig");
const control_names = @import("../tooling/control_names.zig");

const Allocator = std.mem.Allocator;

/// What `run` reads and writes. The writers take the results and the messages; the rest says whose
/// hooks to look at.
pub const Context = struct {
    gpa: Allocator,
    /// Text or JSON results.
    out: *std.Io.Writer,
    /// Usage errors and other messages that are not results.
    err: *std.Io.Writer,
    /// The person's home folder, or null when fx has none.
    home: ?[]const u8,
    workspace_root: []const u8,
    /// Whether `experimental.hooks` is on. `fx hook list` says so; `test` runs hooks either way.
    hooks_enabled: bool,
    /// Whether this process is fx's own agent (`AI_AGENT=fx`), which may not trust, untrust, enable, or disable hooks.
    /// The CLI reads it from the environment when it starts; the TUI's `/hook` job reads it on the UI thread
    /// when the job is created.
    agent_is_fx: bool,
    /// Stops the hooks of `test` when set, as Esc does in the TUI. The CLI passes null: its signal handler ends the hook groups (R3.9).
    cancel: ?*const std.atomic.Value(bool) = null,
};

const exit_ok: u8 = 0;
const exit_failure: u8 = 1;
const exit_usage: u8 = output_contracts.usage_exit_code;

fn writeStdout(ctx: Context, text: []const u8) !void {
    try ctx.out.writeAll(text);
}

fn writeStderr(ctx: Context, text: []const u8) !void {
    try ctx.err.writeAll(text);
}

/// One line of JSON, with its newline.
fn writeJsonLine(ctx: Context, text: []const u8) !void {
    try writeStdout(ctx, text);
    try writeStdout(ctx, "\n");
}

fn writeFormattedOutput(ctx: Context, text: []const u8, format: output_contracts.OutputFormat) !void {
    switch (format) {
        .text => try writeStdout(ctx, text),
        .json => try writeJsonLine(ctx, text),
    }
}

fn writeJsonCommandFailureCode(alloc: Allocator, ctx: Context, kind: []const u8, code: []const u8, message: []const u8) !void {
    const json = try (output_contracts.CommandFailureSnapshot{
        .kind = kind,
        .message = message,
        .code = code,
    }).renderJson(alloc);
    defer alloc.free(json);
    try writeJsonLine(ctx, json);
}

/// The usage line for `fx hook`.
fn writeUsage(ctx: Context) !void {
    try writeStderr(ctx, "usage: fx ");
    try writeStderr(ctx, command_specs.topLevelUsage(builtin_commands.top_level_registry, .hook));
    try writeStderr(ctx, "\n");
}

/// What is wrong with the flags in `args`, or null when they are fine. The caller frees the result.
fn flagProblem(alloc: Allocator, args: []const [:0]const u8) !?[]u8 {
    const parser: cli_flags.Parser = .init(builtin_commands.hook_parse_options, args);
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    if (cli_flags.failureOf(parser)) |failure| {
        try failure.write(&writer.writer);
    } else if (!try cli_flags.writeRangeFailure(&writer.writer, parser)) {
        return null;
    }
    return try writer.toOwnedSlice();
}

/// Whether `args` carries `--json` as a real flag (skipping option values and operands after `--`).
fn requestsJson(args: []const [:0]const u8) bool {
    return cli_flags.hasJsonFlag(.init(builtin_commands.hook_parse_options, args));
}

/// What `fx hook test` runs: one event, and optionally a match value and a JSON object of fields.
const HookTest = struct {
    /// Null when the word is not an event name; the run reports it.
    event: ?hook_engine.EventName,
    event_word: []const u8,
    match: ?[]const u8 = null,
    input: ?[]const u8 = null,
};

/// What `fx hook log` shows: how many recent runs.
const HookLog = struct { limit: usize };

/// The eight verbs of `fx hook`, in the order the usage names them. The `/hook` job and the typo suggestion read it.
pub const verb_words = [_][]const u8{ "list", "show", "trust", "untrust", "enable", "disable", "test", "log" };

/// The words after `fx hook`: `list` (or `ls`), `show ID`, `trust`, `untrust`, `enable`, `disable`, `test`, or `log`,
/// each with `--json` when asked.
const HookOptions = struct {
    command: union(enum) {
        list,
        show: []const u8,
        trust,
        untrust,
        enable: []const u8,
        disable: []const u8,
        @"test": HookTest,
        log: HookLog,
    },
    json: bool = false,
};

const HookFlag = enum { json, match, input, limit };
const hook_flag_ids = cli_flags.idTable(HookFlag, builtin_commands.hook_parse_options);

const HookParseError = error{
    InvalidHookFlag,
    HookNeedsCommand,
    UnknownHookCommand,
    HookNeedsId,
    HookTrustTakesNoId,
    HookTestNeedsEvent,
    InvalidHookLimit,
    TooManyHookArgs,
};

const WrongFlag = struct {
    flag: []const u8,
    only_for: []const u8,
};

/// Reads the words after `fx hook`. `ls` names the list action, as `fx sessions ls` does.
pub fn parseHookArgs(args: []const [:0]const u8) HookParseError!HookOptions {
    var wrong_flag: ?WrongFlag = null;
    return parseHookArgsDetailed(args, &wrong_flag);
}

fn parseHookArgsDetailed(args: []const [:0]const u8, wrong_flag: *?WrongFlag) HookParseError!HookOptions {
    var positional: [2][]const u8 = undefined;
    var positional_len: usize = 0;
    var json = false;
    var match_value: ?[]const u8 = null;
    var input_value: ?[]const u8 = null;
    var limit_value: ?[]const u8 = null;
    var first_test_flag: ?[]const u8 = null;
    var limit_flag: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.hook_parse_options, args);
    while (parser.next() catch return error.InvalidHookFlag) |item| switch (item) {
        .option => |found| switch (hook_flag_ids[found.index].?) {
            .json => json = true,
            .match => {
                match_value = found.value;
                if (first_test_flag == null) first_test_flag = cli_flags.flagName(builtin_commands.hook_parse_options.flag(found.index));
            },
            .input => {
                input_value = found.value;
                if (first_test_flag == null) first_test_flag = cli_flags.flagName(builtin_commands.hook_parse_options.flag(found.index));
            },
            .limit => {
                limit_value = found.value;
                if (limit_flag == null) limit_flag = cli_flags.flagName(builtin_commands.hook_parse_options.flag(found.index));
            },
        },
        .positional => |arg| {
            if (positional_len >= positional.len) return error.TooManyHookArgs;
            positional[positional_len] = arg;
            positional_len += 1;
        },
    };
    if (positional_len == 0) return error.HookNeedsCommand;
    const word = positional[0];
    const is_test = std.mem.eql(u8, word, "test");
    const is_log = std.mem.eql(u8, word, "log");
    // Only `test` takes --match and --input, and only `log` takes --limit.
    if (!is_test) {
        if (first_test_flag) |flag| {
            wrong_flag.* = .{ .flag = flag, .only_for = "test" };
            return error.InvalidHookFlag;
        }
    }
    if (!is_log) {
        if (limit_flag) |flag| {
            wrong_flag.* = .{ .flag = flag, .only_for = "log" };
            return error.InvalidHookFlag;
        }
    }
    if (is_log) {
        if (positional_len != 1) return error.TooManyHookArgs;
        return .{ .command = .{ .log = .{ .limit = try parseHookLimit(limit_value) } }, .json = json };
    }
    if (is_test) {
        if (positional_len == 1) return error.HookTestNeedsEvent;
        if (positional_len != 2) return error.TooManyHookArgs;
        return .{ .command = .{ .@"test" = .{
            .event = hookEventNamed(positional[1]),
            .event_word = positional[1],
            .match = match_value,
            .input = input_value,
        } }, .json = json };
    }
    // One trust step covers every hook in the folder, so `trust` names no hook.
    if (std.mem.eql(u8, word, "trust")) {
        if (positional_len != 1) return error.HookTrustTakesNoId;
        return .{ .command = .trust, .json = json };
    }
    if (std.mem.eql(u8, word, "untrust")) {
        if (positional_len != 1) return error.TooManyHookArgs;
        return .{ .command = .untrust, .json = json };
    }
    if (std.mem.eql(u8, word, "list") or std.mem.eql(u8, word, "ls")) {
        if (positional_len != 1) return error.TooManyHookArgs;
        return .{ .command = .list, .json = json };
    }
    if (std.mem.eql(u8, word, "show")) {
        if (positional_len == 1) return error.HookNeedsId;
        if (positional_len != 2) return error.TooManyHookArgs;
        return .{ .command = .{ .show = positional[1] }, .json = json };
    }
    if (std.mem.eql(u8, word, "enable")) {
        if (positional_len == 1) return error.HookNeedsId;
        if (positional_len != 2) return error.TooManyHookArgs;
        return .{ .command = .{ .enable = positional[1] }, .json = json };
    }
    if (std.mem.eql(u8, word, "disable")) {
        if (positional_len == 1) return error.HookNeedsId;
        if (positional_len != 2) return error.TooManyHookArgs;
        return .{ .command = .{ .disable = positional[1] }, .json = json };
    }
    return error.UnknownHookCommand;
}

/// The first positional word after `fx hook`, skipping option values and respecting `--`.
fn firstHookWord(args: []const [:0]const u8) ?[]const u8 {
    var parser: cli_flags.Parser = .init(builtin_commands.hook_parse_options, args);
    while (true) {
        // An unknown flag is reported by the full parse; skip it here to still find the subcommand word.
        const item = (parser.next() catch continue) orelse return null;
        switch (item) {
            .positional => |word| return word,
            .option => {},
        }
    }
}

/// The closest hook word to `word`, for a typo; null when none is close.
pub fn hookWordSuggestion(word: []const u8) ?[]const u8 {
    if (word.len == 0) return null;
    for (verb_words) |candidate| {
        if (fuzzy_match.match(word, &.{.{ .text = candidate }}) != null) return candidate;
    }
    return null;
}

/// The JSON `kind` a failed `fx hook` call reports: the subcommand's kind when the words name one.
pub fn hookOutputKind(args: []const [:0]const u8) []const u8 {
    const word = firstHookWord(args) orelse return "hook";
    if (std.mem.eql(u8, word, "list") or std.mem.eql(u8, word, "ls")) return "hook_list";
    if (std.mem.eql(u8, word, "show")) return "hook_show";
    if (std.mem.eql(u8, word, "trust")) return "hook_trust";
    if (std.mem.eql(u8, word, "untrust")) return "hook_untrust";
    if (std.mem.eql(u8, word, "test")) return "hook_test";
    if (std.mem.eql(u8, word, "log")) return "hook_log";
    if (std.mem.eql(u8, word, "enable") or std.mem.eql(u8, word, "disable")) return "hook_state";
    return "hook";
}

noinline fn concatText(alloc: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    return std.mem.concat(alloc, u8, parts);
}

noinline fn encodeSafe(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    return (try text_utils.encodeTerminalSafe(alloc, raw, std.math.maxInt(usize))).bytes;
}

/// The text of a `fx hook` usage error. The caller adds the `fx hook: ` prefix in text.
fn hookUsageMessage(alloc: Allocator, args: []const [:0]const u8, err: anyerror) ![]u8 {
    return switch (err) {
        error.HookNeedsCommand => alloc.dupe(u8, "needs a command: list, show, trust, untrust, enable, disable, test, or log"),
        error.UnknownHookCommand => blk: {
            const word = firstHookWord(args) orelse "";
            const shown = try encodeSafe(alloc, word);
            defer alloc.free(shown);
            if (hookWordSuggestion(word)) |suggestion| {
                break :blk concatText(alloc, &.{ "unknown command ", shown, " (did you mean ", suggestion, "?)" });
            }
            break :blk concatText(alloc, &.{ "unknown command ", shown });
        },
        error.HookNeedsId => concatText(alloc, &.{ firstHookWord(args) orelse "show", " needs the hook ID" }),
        error.HookTrustTakesNoId => alloc.dupe(u8, "trust takes no hook ID: it trusts every hook in this folder"),
        error.HookTestNeedsEvent => alloc.dupe(u8, "test needs an event name, such as PreToolUse"),
        error.InvalidHookLimit => alloc.dupe(u8, "--limit must be a positive whole number"),
        error.TooManyHookArgs => alloc.dupe(u8, "got too many arguments"),
        else => alloc.dupe(u8, "unknown flag"),
    };
}

/// The status `fx hook list` shows for hook `index`. `fx status` and `fx doctor` count with it too.
fn hookStatus(loaded: *const hooks_host.loader.Snapshot, index: usize) output_contracts.HookStatus {
    if (loaded.disabled[index]) return .disabled;
    return switch (loaded.stateOf(index)) {
        .runs => .trusted,
        .waits_for_trust => .waiting,
        .changed => .changed,
    };
}

/// One loaded hook as the CLI reports it. Strings point into `loaded` or into `arena`.
fn hookRow(arena: Allocator, loaded: *const hooks_host.loader.Snapshot, index: usize) !output_contracts.HookRow {
    const hook = loaded.hooks[index];
    return .{
        .id = hook.id,
        .event = hook.event.fileName(),
        .matcher = if (hook.matcher_text.len == 0) null else @as([]const u8, hook.matcher_text),
        .command = try folder_trust.commandText(arena, hook.command),
        .layer = @tagName(hook.layer),
        .file = loaded.sources[index],
        .status = hookStatus(loaded, index),
    };
}

/// Appends a problem for each name a hook's matcher spells out that fx no
/// longer uses (`control_names.isRetired`): no tool event carries it, so the
/// hook never runs for it. `copy` copies the file path into `arena`, for a
/// result that outlives `loaded`.
fn appendMatcherProblems(arena: Allocator, loaded: *const hooks_host.loader.Snapshot, problems: *std.ArrayList(output_contracts.HookProblem), copy: bool) !void {
    for (loaded.hooks, 0..) |hook, index| {
        // Only a tool event's matcher tests tool names; another event's, such as
        // SessionStart's, tests a source or a reason, where these words mean nothing.
        if (hook.event.capabilities().match != .tool_name) continue;
        for (hook.matcher.spelledNames()) |name| {
            if (!control_names.isRetired(name)) continue;
            var message: std.Io.Writer.Allocating = .init(arena);
            control_names.writeHookMatcherWarning(&message.writer, hook.id, name) catch return error.OutOfMemory;
            try problems.append(arena, .{
                .file = if (copy) try arena.dupe(u8, loaded.sources[index]) else loaded.sources[index],
                .where = "",
                .message = message.written(),
            });
        }
    }
}

/// What `fx status` and `fx doctor` say about this workspace's hooks: the same load `fx hook list`
/// makes, counted by the same status. The problem strings are allocated with `arena`.
pub fn loadSummary(
    arena: Allocator,
    enabled: bool,
    home: []const u8,
    workspace_root: []const u8,
) !output_contracts.HooksSummary {
    if (comptime !experiment_build.native) {
        return .{
            .enabled = false,
            .count = 0,
            .trusted = 0,
            .waiting = 0,
            .disabled = 0,
            .trust_refused = false,
            .problems = &.{},
        };
    }
    var loaded = try hooks_host.loader.load(arena, .{ .home = home, .workspace_root = workspace_root });
    defer loaded.deinit(arena);
    var summary: output_contracts.HooksSummary = .{
        .enabled = enabled,
        .count = loaded.hooks.len,
        .trusted = 0,
        .waiting = 0,
        .disabled = 0,
        .trust_refused = loaded.trust_refused,
        .problems = &.{},
    };
    for (0..loaded.hooks.len) |index| switch (hookStatus(&loaded, index)) {
        .trusted => summary.trusted += 1,
        .waiting => summary.waiting += 1,
        .changed => summary.changed += 1,
        .disabled => summary.disabled += 1,
    };
    var problems: std.ArrayList(output_contracts.HookProblem) = .empty;
    for (loaded.problems) |source| {
        try problems.append(arena, .{
            .file = try arena.dupe(u8, source.path),
            .where = try arena.dupe(u8, source.where),
            .message = try arena.dupe(u8, source.message),
        });
    }
    try appendMatcherProblems(arena, &loaded, &problems, true);
    summary.problems = problems.items;
    return summary;
}

/// The hooks line of `fx status`. A read failure is traced and shown as unavailable: status never
/// fails because of a hook file.
pub fn statusHooks(arena: Allocator, enabled: bool, home: ?[]const u8, workspace_root: []const u8) output_contracts.HooksStatus {
    if (comptime !experiment_build.native) return .not_checked;
    const home_path = home orelse {
        debug_trace.logf("hooks", "status did not read the hooks: no home folder", .{});
        return .unavailable;
    };
    const summary = loadSummary(arena, enabled, home_path, workspace_root) catch |err| {
        debug_trace.logf("hooks", "status did not read the hooks: {t}", .{err});
        return .unavailable;
    };
    return .{ .summary = summary };
}

fn hookIndex(loaded: *const hooks_host.loader.Snapshot, id: []const u8) ?usize {
    for (loaded.hooks, 0..) |hook, index| {
        if (std.mem.eql(u8, hook.id, id)) return index;
    }
    return null;
}

fn hookListSnapshot(
    arena: Allocator,
    enabled: bool,
    workspace_root: []const u8,
    home: []const u8,
    loaded: *const hooks_host.loader.Snapshot,
) !output_contracts.HookListSnapshot {
    const rows = try arena.alloc(output_contracts.HookRow, loaded.hooks.len);
    for (rows, 0..) |*row, index| row.* = try hookRow(arena, loaded, index);
    var problems: std.ArrayList(output_contracts.HookProblem) = .empty;
    for (loaded.problems) |source| {
        try problems.append(arena, .{ .file = source.path, .where = source.where, .message = source.message });
    }
    try appendMatcherProblems(arena, loaded, &problems, false);
    const checked = try arena.alloc([]const u8, 2);
    checked[0] = try profile_paths.rootPath(arena, home, &.{"hooks.json"});
    checked[1] = try std.Io.Dir.path.join(arena, &.{ workspace_root, ".fx/hooks.json" });
    return .{
        .enabled = enabled,
        .workspace = workspace_root,
        .trust_refused = loaded.trust_refused,
        .hooks = rows,
        .problems = problems.items,
        .checked_files = checked,
    };
}

fn hookShowSnapshot(arena: Allocator, loaded: *const hooks_host.loader.Snapshot, index: usize) !output_contracts.HookShowSnapshot {
    const hook = loaded.hooks[index];
    return .{
        .hook = try hookRow(arena, loaded, index),
        .timeout_ms = hook.timeout_ms,
        .on_failure = @tagName(hook.on_failure),
    };
}

fn writeRendered(alloc: Allocator, ctx: Context, snapshot: anytype, format: output_contracts.OutputFormat) !u8 {
    const text = try snapshot.render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(ctx, text, format);
    return exit_ok;
}

/// The names of the events a hook file can use, in the order the engine declares them, joined for a message.
fn hookEventList(alloc: Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (hook_engine.event.user_events, 0..) |event, index| {
        if (index > 0) try out.appendSlice(alloc, ", ");
        try out.appendSlice(alloc, event.fileName());
    }
    return out.toOwnedSlice(alloc);
}

/// The user event whose file name is `name`, such as `PreToolUse`, or null when none is.
/// Only the 23 user-facing events in `hook_engine.event.user_events` are returned.
fn hookEventNamed(name: []const u8) ?hook_engine.EventName {
    for (hook_engine.event.user_events) |event| {
        if (std.mem.eql(u8, event.fileName(), name)) return event;
    }
    return null;
}

/// Reads `--input`: a JSON object whose keys become the event's fields. Each value keeps its raw JSON text.
/// Text nested past what Stringify takes is refused before it is parsed, since each value is stringified below.
fn parseHookInput(arena: Allocator, text: []const u8) ![]hook_engine.Field {
    if (json_depth.exceedsDepth(text, json_depth.stringify_max_depth)) return error.HookInputTooDeep;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidHookInput,
    };
    if (parsed != .object) return error.InvalidHookInput;
    const fields = try arena.alloc(hook_engine.Field, parsed.object.count());
    var index: usize = 0;
    var entries = parsed.object.iterator();
    while (entries.next()) |entry| : (index += 1) {
        var out: std.Io.Writer.Allocating = .init(arena);
        try text_utils.writeJsonCompact(entry.value_ptr.*, &out.writer);
        fields[index] = .{ .key = entry.key_ptr.*, .value = .{ .json = try out.toOwnedSlice() } };
    }
    return fields;
}

/// Test-only wrapper for fuzzing `fx hook test --input` parsing.
pub fn parseHookInputForTest(arena: Allocator, text: []const u8) ![]hook_engine.Field {
    if (comptime !@import("builtin").is_test) @compileError("test-only");
    return parseHookInput(arena, text);
}

const v1_migration_warning = "warning: your hooks trust file uses an older format (v1), so hooks wait for trust. Re-apply any `fx hook disable` rules before re-trusting, then run /trust or fx hook trust to re-approve.\n";
const newer_trust_version_warning = "warning: your hooks trust file was written by a newer version of fx and is opened read-only; no hooks will run until you upgrade fx.\n";

fn writeV1UpgradeWarning(ctx: Context, backed_up_v1: bool) !void {
    try writeStderr(ctx, folder_trust.v1UpgradeWarning(backed_up_v1));
    try writeStderr(ctx, "\n");
}

fn writeUntrustedRanWarning(ctx: Context, ids: []const []const u8) !void {
    if (ids.len == 0) return;
    try writeStderr(ctx, if (ids.len == 1)
        "warning: ran untrusted or changed hook: "
    else
        "warning: ran untrusted or changed hooks: ");
    for (ids, 0..) |hook_id, i| {
        if (i > 0) try writeStderr(ctx, ", ");
        try ctx.err.print("{f}", .{text_utils.terminalSafe(hook_id)});
    }
    try writeStderr(ctx, "\n");
}

/// `fx hook test EVENT`: runs every matching hook on the shared loaded snapshot (waiting and changed ones included for
/// a person, trusted only for `AI_AGENT=fx`) and shows the merged answer. Disabled hooks do not run, and a refused or
/// newer-version trust file runs nothing. Runs even when `experimental.hooks` is off.
fn runHookTest(
    alloc: Allocator,
    ctx: Context,
    arena: Allocator,
    json: bool,
    test_opts: HookTest,
    home: []const u8,
    workspace_root: []const u8,
    loaded: *const hooks_host.loader.Snapshot,
    format: output_contracts.OutputFormat,
) !u8 {
    const name = test_opts.event orelse {
        const events = try hookEventList(arena);
        const shown = try encodeSafe(arena, test_opts.event_word);
        const message = try concatText(arena, &.{ "fx hook test: unknown event \"", shown, "\". The events are: ", events });
        _ = try writeHookFailure(alloc, ctx, json, "hook_test", "UnknownHookEvent", message);
        return exit_usage;
    };
    const fields = parseHookInput(arena, test_opts.input orelse "{}") catch |err| switch (err) {
        error.InvalidHookInput => {
            _ = try writeHookFailure(alloc, ctx, json, "hook_test", "InvalidHookInput", "fx hook test: --input must be a JSON object");
            return exit_usage;
        },
        error.HookInputTooDeep => {
            _ = try writeHookFailure(alloc, ctx, json, "hook_test", "HookInputTooDeep", "fx hook test: --input nests too deeply");
            return exit_usage;
        },
        else => return err,
    };

    if (loaded.trust_refused or loaded.trust_newer_version) {
        const snapshot: output_contracts.HookTestSnapshot = .{
            .event = name.fileName(),
            .match = test_opts.match,
            .ran = 0,
            .trust_refused = loaded.trust_refused,
            .trust_newer_version = loaded.trust_newer_version,
            .decision = "proceed",
        };
        return writeRendered(alloc, ctx, snapshot, format);
    }

    if (loaded.trust_v1_migrating) try writeStderr(ctx, v1_migration_warning);

    var runtime = try hooks_host.Runtime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace_root });
    defer runtime.deinit();
    const event: hook_engine.Event = .{
        .name = name,
        .scope = .{ .surface = .ask, .cwd = workspace_root, .project_dir = workspace_root, .permission_mode = "" },
        .match_value = test_opts.match,
        .fields = fields,
    };
    // fx's own agent runs only trusted hooks, skipping both waiting and changed ones.
    const filter: hooks_host.loader.RunFilter = if (ctx.agent_is_fx) .trusted_only else .all;
    var skipped_waiting: usize = 0;
    var skipped_changed: usize = 0;
    if (ctx.agent_is_fx) {
        for (loaded.hooks, 0..) |hook, index| {
            if (loaded.disabled[index]) continue;
            const single = [_]*const hook_engine.config.Hook{hook};
            if (hook_engine.Engine.countMatching(&single, name, test_opts.match) == 0) continue;
            switch (loaded.stateOf(index)) {
                .waits_for_trust => skipped_waiting += 1,
                .changed => skipped_changed += 1,
                .runs => {},
            }
        }
    }
    var outcome = (try runtime.dispatchWithSnapshot(alloc, loaded, event, filter, ctx.cancel)) orelse hook_engine.Outcome{};
    defer outcome.deinit(alloc);
    // A cancelled run has no result: its hooks were stopped, and a hook set to block on failure would only report
    // that stop as a deny. The caller says the run was cancelled.
    if (outcome.cancelled) return exit_failure;
    if (ctx.cancel) |flag| {
        if (flag.load(.acquire)) return exit_failure;
    }

    var untrusted_or_changed_ran: std.ArrayList([]const u8) = .empty;
    if (!ctx.agent_is_fx and outcome.ran > 0) {
        for (loaded.hooks, 0..) |hook, index| {
            if (loaded.disabled[index]) continue;
            if (loaded.stateOf(index) == .runs) continue;
            const single = [_]*const hook_engine.config.Hook{hook};
            if (hook_engine.Engine.countMatching(&single, name, test_opts.match) == 0) continue;
            try untrusted_or_changed_ran.append(arena, hook.id);
        }
        try writeUntrustedRanWarning(ctx, untrusted_or_changed_ran.items);
    }

    const notices = try arena.alloc(output_contracts.HookNoticeRow, outcome.notices.len);
    for (notices, outcome.notices) |*row, notice| {
        row.* = .{ .kind = @tagName(notice.kind), .hook_id = notice.hook_id, .text = notice.text };
    }
    const snapshot: output_contracts.HookTestSnapshot = .{
        .event = name.fileName(),
        .match = test_opts.match,
        .ran = outcome.ran,
        .trust_refused = false,
        .trust_newer_version = false,
        .skipped_waiting = skipped_waiting,
        .skipped_changed = skipped_changed,
        .untrusted_or_changed_ran = untrusted_or_changed_ran.items,
        .decision = outcome.decisionName(),
        .reason = outcome.reason,
        .decided_by = outcome.decided_by,
        .updated_input = outcome.updated_input,
        .updated_input_is_json = name == .pre_tool_use,
        .additional_context = outcome.additional_context,
        .continue_reason = outcome.continue_reason,
        .stop_reason = outcome.stop_reason,
        .updated_output = outcome.updated_output,
        .retry = outcome.retry,
        .notices = notices,
    };
    return writeRendered(alloc, ctx, snapshot, format);
}

/// The `--limit` value: a whole number of at least 1, or the default.
fn parseHookLimit(text: ?[]const u8) error{InvalidHookLimit}!usize {
    const value = text orelse return builtin_commands.hook_log_default_limit;
    const limit = std.fmt.parseInt(usize, value, 10) catch return error.InvalidHookLimit;
    if (limit == 0) return error.InvalidHookLimit;
    return limit;
}

/// The largest run-log file `fx hook log` reads. The log keeps each file near 1 MiB, so this leaves room.
const hook_log_max_bytes: usize = 16 * 1024 * 1024;

/// Opens `<profile>/logs` for reading without following symlinks at `<profile>` or `logs`.
/// Returns null when any of those directories is missing.
fn openLogsDirForRead(home: []const u8) !?io_mod.VerifiedDir {
    const grandparent = profile_paths.rootParent(home);
    if (!std.Io.Dir.path.isAbsolute(grandparent)) return error.DurablePathUnsafe;
    const raw_parent = std.Io.Dir.openDirAbsolute(io_mod.getIo(), grandparent, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    var parent: io_mod.VerifiedDir = .{ .dir = raw_parent };
    defer parent.close();
    var profile = (try io_mod.openRealDirIfPresent(&parent, profile_paths.rootName())) orelse return null;
    defer profile.close();
    return try io_mod.openRealDirIfPresent(&profile, "logs");
}

fn readRunLogLinesInDir(arena: Allocator, dir: std.Io.Dir, leaf: []const u8, lines: *std.ArrayList([]const u8), cause: *?anyerror) !void {
    const io = io_mod.getIo();
    // Stat without following symlinks before opening so a FIFO never blocks, and preserve
    // the `ReadFailed` + `IsDir` contract for a directory at the log path.
    const stat = io_mod.statFile(dir, leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind == .directory) {
        cause.* = error.IsDir;
        return error.ReadFailed;
    }
    if (stat.kind != .file or stat.nlink > 1) return error.DurablePathUnsafe;
    var file = io_mod.openExistingRegularFile(dir, leaf, .read_only) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close(io);
    const text = try io_mod.readFileToEndWithReaderErr(arena, &file, hook_log_max_bytes + 1, cause);
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        try lines.append(arena, row);
    }
}

/// Appends the lines of one run-log file, in order, verifying its parent directory is a real
/// directory (never a symlink). A missing file or directory adds none; empty lines are skipped.
/// A failed read returns `ReadFailed` and keeps the file's own error, such as `IsDir`, in `cause`.
fn readRunLogLines(arena: Allocator, path: []const u8, lines: *std.ArrayList([]const u8), cause: *?anyerror) !void {
    if (!std.Io.Dir.path.isAbsolute(path) or std.mem.endsWith(u8, path, "/")) return error.DurablePathUnsafe;
    const dir_path = std.Io.Dir.path.dirname(path) orelse return error.DurablePathUnsafe;
    const leaf = std.Io.Dir.path.basename(path);
    const parent_path = std.Io.Dir.path.dirname(dir_path) orelse return error.DurablePathUnsafe;
    const dir_name = std.Io.Dir.path.basename(dir_path);
    if (leaf.len == 0 or dir_name.len == 0) return error.DurablePathUnsafe;
    const raw_parent = std.Io.Dir.openDirAbsolute(io_mod.getIo(), parent_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    var parent: io_mod.VerifiedDir = .{ .dir = raw_parent };
    defer parent.close();
    var log_dir = (try io_mod.openRealDirIfPresent(&parent, dir_name)) orelse return;
    defer log_dir.close();
    try readRunLogLinesInDir(arena, log_dir.dir, leaf, lines, cause);
}

/// Writes the failure for a run log that exists but cannot be read. The words say the file's own error, `cause`,
/// when the read kept one; the JSON code stays the read's error.
fn runLogReadFailure(alloc: Allocator, ctx: Context, json: bool, arena: Allocator, err: anyerror, cause: ?anyerror) !u8 {
    const message = try concatText(arena, &.{ "could not read the run log: ", try arena.print("{f}", .{error_words.of(cause orelse err)}) });
    return writeHookFailure(alloc, ctx, json, "hook_log", @errorName(err), message);
}

/// `fx hook log`: the most recent hook runs, oldest first. Reads the run log and the older file it moved aside.
fn runHookLog(
    alloc: Allocator,
    ctx: Context,
    arena: Allocator,
    json: bool,
    limit: usize,
    home: []const u8,
    format: output_contracts.OutputFormat,
) !u8 {
    const current_path = try hooks_host.logPath(arena, home);
    const older_path = try hooks_host.oldLogPath(arena, home);
    var lines: std.ArrayList([]const u8) = .empty;
    var cause: ?anyerror = null;
    if (openLogsDirForRead(home) catch |err| return runLogReadFailure(alloc, ctx, json, arena, err, null)) |opened| {
        var logs_dir = opened;
        defer logs_dir.close();
        for ([_][]const u8{ std.Io.Dir.path.basename(older_path), std.Io.Dir.path.basename(current_path) }) |name| {
            readRunLogLinesInDir(arena, logs_dir.dir, name, &lines, &cause) catch |err| {
                if (err == error.OutOfMemory) return err;
                return runLogReadFailure(alloc, ctx, json, arena, err, cause);
            };
        }
    }
    // The older file's lines come first, so walking backward collects the newest `limit` valid runs
    // and skips corrupt lines before counting toward the limit, then reverses to oldest-first.
    var entries: std.ArrayList(output_contracts.HookLogEntry) = .empty;
    var skipped: usize = 0;
    var index = lines.items.len;
    while (index > 0 and entries.items.len < limit) {
        index -= 1;
        if (try parseHookLogLine(arena, lines.items[index])) |entry| {
            try entries.append(arena, entry);
        } else {
            skipped += 1;
        }
    }
    std.mem.reverse(output_contracts.HookLogEntry, entries.items);
    const snapshot: output_contracts.HookLogSnapshot = .{
        .file = current_path,
        .entries = entries.items,
        .skipped_lines = skipped,
    };
    return writeRendered(alloc, ctx, snapshot, format);
}

/// Reads one run-log line. Null when the line is not a JSON object with every field the log writes.
pub fn parseHookLogLine(arena: Allocator, line: []const u8) !?output_contracts.HookLogEntry {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    // A line with a missing or wrongly typed field is not a run. The reader counts it as unreadable.
    return readHookLogEntry(arena, parsed.object) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedLogField => null,
    };
}

const LogFieldError = Allocator.Error || error{MalformedLogField};

fn readHookLogEntry(arena: Allocator, object: std.json.ObjectMap) LogFieldError!output_contracts.HookLogEntry {
    const changed = try logOptionalStringList(arena, object, "changed");
    return .{
        .time_ms = try logInteger(object, "time_ms"),
        .event = try logText(object, "event"),
        .match = try logOptionalText(object, "match"),
        .surface = try logText(object, "surface"),
        .session_id = try logOptionalText(object, "session_id"),
        .ran = try logCount(object, "ran"),
        .decision = try logText(object, "decision"),
        .decided_by = try logOptionalText(object, "decided_by"),
        .reason = try logOptionalText(object, "reason"),
        .notices = try logCount(object, "notices"),
        .changed = changed,
    };
}

fn logOptionalStringList(arena: Allocator, object: std.json.ObjectMap, key: []const u8) LogFieldError![]const []const u8 {
    const value = object.get(key) orelse return &.{};
    if (value != .array) return error.MalformedLogField;
    if (value.array.items.len == 0) return &.{};
    const items = try arena.alloc([]const u8, value.array.items.len);
    for (value.array.items, 0..) |item, i| {
        if (item != .string) return error.MalformedLogField;
        items[i] = item.string;
    }
    return items;
}

fn logValue(object: std.json.ObjectMap, key: []const u8) LogFieldError!std.json.Value {
    return object.get(key) orelse error.MalformedLogField;
}

fn logText(object: std.json.ObjectMap, key: []const u8) LogFieldError![]const u8 {
    const value = try logValue(object, key);
    if (value != .string) return error.MalformedLogField;
    return value.string;
}

fn logOptionalText(object: std.json.ObjectMap, key: []const u8) LogFieldError!?[]const u8 {
    const value = try logValue(object, key);
    return switch (value) {
        .null => null,
        .string => |text| text,
        else => error.MalformedLogField,
    };
}

fn logInteger(object: std.json.ObjectMap, key: []const u8) LogFieldError!i64 {
    const value = try logValue(object, key);
    if (value != .integer) return error.MalformedLogField;
    return value.integer;
}

fn logCount(object: std.json.ObjectMap, key: []const u8) LogFieldError!usize {
    const number = try logInteger(object, key);
    return std.math.cast(usize, number) orelse error.MalformedLogField;
}

/// Whether a `fx hook` subcommand writes the trust file.
fn writesTrustFile(command: anytype) bool {
    return switch (command) {
        .list, .show, .@"test", .log => false,
        .trust, .untrust, .enable, .disable => true,
    };
}

/// The subcommand word fx's own agent may not run, or null when the agent may run it. Trust comes only from the
/// person, and taking it back or disabling a hook could switch off a guard the person relies on. Enabling is refused
/// too: a disabled hook is the person's choice, and enabling it makes more code run.
fn agentRefusedWord(command: anytype) ?[]const u8 {
    return switch (command) {
        .trust => "trust",
        .untrust => "untrust",
        .enable => "enable",
        .disable => "disable",
        else => null,
    };
}

/// Writes a `fx hook` failure: a JSON failure with `kind`, `error`, and `code`, or the message on stderr.
fn writeHookFailure(alloc: Allocator, ctx: Context, json: bool, kind: []const u8, code: []const u8, message: []const u8) !u8 {
    if (json) {
        try writeJsonCommandFailureCode(alloc, ctx, kind, code, message);
    } else {
        try writeStderr(ctx, message);
        try writeStderr(ctx, "\n");
    }
    return exit_failure;
}

/// Writes the unknown-hook failure. The text names the id; the JSON code is `UnknownHook`.
fn writeUnknownHook(alloc: Allocator, ctx: Context, json: bool, kind: []const u8, id: []const u8) !u8 {
    const shown = try encodeSafe(alloc, id);
    defer alloc.free(shown);
    const message = try concatText(alloc, &.{ "No hook with id \"", shown, "\" for this workspace." });
    defer alloc.free(message);
    return writeHookFailure(alloc, ctx, json, kind, "UnknownHook", message);
}

/// The refusal text for a trust change: the trust file's own problem, worded as `fx hook list` shows it.
fn trustRefusedMessage(alloc: Allocator, loaded: *const hooks_host.loader.Snapshot, trust_file: []const u8) ![]u8 {
    for (loaded.problems) |problem| {
        if (std.mem.eql(u8, problem.path, trust_file)) {
            const shown = try encodeSafe(alloc, problem.message);
            defer alloc.free(shown);
            return concatText(alloc, &.{ "The trust file was refused: ", shown });
        }
    }
    return alloc.dupe(u8, "The trust file was refused.");
}

/// The outcome of taking the trust file's write lock for a command.
const TrustLock = union(enum) {
    locked: hooks_host.trust.WriteLock,
    failed: u8,
};

/// Takes the trust file's write lock. When it cannot, writes the failure for `command` and
/// returns its exit code.
fn lockTrustFile(
    alloc: Allocator,
    ctx: Context,
    arena: Allocator,
    json: bool,
    command: []const u8,
    trust_file: []const u8,
) !TrustLock {
    const lock = hooks_host.trust.lockWriters(alloc, trust_file, folder_trust.trust_lock_wait_ms) catch |err| {
        if (err == error.OutOfMemory) return err;
        if (err == error.TrustFileBusy) {
            return .{ .failed = try writeHookFailure(alloc, ctx, json, command, "TrustFileBusy", "the trust file is busy; try again") };
        }
        // The lock is its own file beside the trust file, which may not exist yet, so the words name the lock.
        const lock_path = try encodeSafe(arena, try hooks_host.trust.lockPath(arena, trust_file));
        const message = try concatText(arena, &.{ "could not lock the trust file with ", lock_path, ": ", try arena.print("{f}", .{error_words.of(err)}) });
        return .{ .failed = try writeHookFailure(alloc, ctx, json, command, @errorName(err), message) };
    };
    return .{ .locked = lock };
}

/// The message `fx hook trust` and `fx hook enable` show when the trust file cannot be saved.
fn trustSaveMessage(arena: Allocator, trust_file: []const u8, err: anyerror) ![]const u8 {
    if (err == error.NoFreeTempName) {
        const folder = std.Io.Dir.path.dirname(trust_file) orelse trust_file;
        const shown = try encodeSafe(arena, folder);
        return concatText(arena, &.{ "could not save the trust file: no free temporary name in ", shown });
    }
    var words: [128]u8 = undefined;
    return concatText(arena, &.{ "could not save the trust file: ", types.plainErrorText(@errorName(err), &words) });
}

/// `fx hook trust`: one-step, hooks-only approval of every hook of this folder that does not run yet and the
/// person's own new or changed hook files. `.mcp.json` server approval is left untouched (use `fx mcp approve` or
/// TUI `/trust`). Saves the trust file only when it changes (or when upgrading a version 1 trust file).
fn runHookTrust(
    alloc: Allocator,
    ctx: Context,
    arena: Allocator,
    json: bool,
    loaded: *const hooks_host.loader.Snapshot,
    home: []const u8,
    trust_file: []const u8,
    format: output_contracts.OutputFormat,
) !u8 {
    var listed = try folder_trust.review(alloc, .{ .home = home, .workspace_root = ctx.workspace_root });
    defer listed.deinit();
    if (listed.refusal) |refusal| {
        return writeHookFailure(alloc, ctx, json, "hook_trust", "FolderRefused", folder_trust.refusalText(refusal));
    }
    // The trust file can turn unreadable after the command's first read; then the step trusts nothing.
    if (listed.trust_refused) return writeTrustStepFailure(alloc, ctx, json, "hook_trust", error.TrustRefused);
    const newer_version = loaded.trust_newer_version or listed.trust_newer_version;
    const needs_apply = !listed.isEmpty() or newer_version or loaded.trust_v1_migrating or listed.trust_v1_migrating;
    var printed_listing = false;
    if (!json and listed.files.len > 0 and !newer_version) {
        try writeStdout(ctx, "Trusting these hooks:\n");
        try folder_trust.writeListing(ctx.out, listed.files);
        printed_listing = true;
    }
    const res: folder_trust.ApplyResult = if (needs_apply)
        folder_trust.apply(alloc, home, &listed) catch |err| return writeTrustStepFailure(alloc, ctx, json, "hook_trust", err)
    else
        .{};
    const saved = res.saved;
    if (res.upgraded_v1) try writeV1UpgradeWarning(ctx, res.backup_written);
    var trusted: std.ArrayList([]const u8) = .empty;
    for (listed.files) |file| for (file.hooks) |listed_hook| try trusted.append(arena, listed_hook.id);
    const snapshot: output_contracts.HookTrustSnapshot = .{
        .trusted = trusted.items,
        .file = trust_file,
        .folder = ctx.workspace_root,
        .files = listed.files,
        .mcp = false,
        .saved = saved,
        .include_listing = !printed_listing,
    };
    return writeRendered(alloc, ctx, snapshot, format);
}

/// `fx hook untrust`: takes back this folder's hook trust and the approvals of its own hook files.
/// Hooks-only; `.mcp.json` server approval is left untouched.
fn runHookUntrust(
    alloc: Allocator,
    ctx: Context,
    json: bool,
    home: []const u8,
    trust_file: []const u8,
    format: output_contracts.OutputFormat,
) !u8 {
    const res = folder_trust.untrust(alloc, home, ctx.workspace_root) catch |err| return writeTrustStepFailure(alloc, ctx, json, "hook_untrust", err);
    const removed = res.saved;
    if (res.upgraded_v1) try writeV1UpgradeWarning(ctx, res.backup_written);
    const snapshot: output_contracts.HookUntrustSnapshot = .{ .folder = ctx.workspace_root, .removed = removed, .mcp = false, .file = trust_file };
    return writeRendered(alloc, ctx, snapshot, format);
}

/// Writes the failure of a trust step, with its JSON code.
fn writeTrustStepFailure(alloc: Allocator, ctx: Context, json: bool, kind: []const u8, err: folder_trust.ApplyError) !u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TrustRefused => writeHookFailure(alloc, ctx, json, kind, "TrustFileRefused", "The trust file was refused: fx could not read it"),
        error.TrustFileBusy => writeHookFailure(alloc, ctx, json, kind, "TrustFileBusy", "the trust file is busy; try again"),
        error.HooksChanged => writeHookFailure(alloc, ctx, json, kind, "HooksChanged", "a hook file changed while fx read it; run the command again"),
        error.TrustFileNewerVersion => writeHookFailure(alloc, ctx, json, kind, "TrustFileNewerVersion", "the trust file was written by a newer version of fx; upgrade fx before changing trust"),
        error.TrustFileTooManyEntries => writeHookFailure(alloc, ctx, json, kind, "TrustFileTooManyEntries", "the trust file reached its 4096-entry limit; run fx hook untrust in old folders first"),
        error.TrustFileTooLarge => writeHookFailure(alloc, ctx, json, kind, "TrustFileTooLarge", "the trust file exceeds the 1 MiB limit; run fx hook untrust in old folders first"),
        error.TrustFileNotSaved => writeHookFailure(alloc, ctx, json, kind, "TrustFileNotSaved", "could not save the trust file"),
    };
}

/// `fx hook enable ID` and `fx hook disable ID`. Saves the trust file when the state changes or when upgrading a v1 trust file.
fn runHookState(
    alloc: Allocator,
    ctx: Context,
    arena: Allocator,
    id: []const u8,
    disabled: bool,
    json: bool,
    loaded: *const hooks_host.loader.Snapshot,
    workspace_root: []const u8,
    trust_file: []const u8,
    format: output_contracts.OutputFormat,
) !u8 {
    const lock = switch (try lockTrustFile(alloc, ctx, arena, json, "hook_state", trust_file)) {
        .locked => |held| held,
        .failed => |code| return code,
    };
    defer lock.release();
    var store = hooks_host.trust.load(alloc, trust_file) catch |err| {
        if (err == error.OutOfMemory) return err;
        return writeHookFailure(alloc, ctx, json, "hook_state", "TrustFileRefused", "The trust file was refused: fx could not read it");
    };
    defer store.deinit(alloc);
    if (store.version > hooks_host.trust.current_version) {
        return writeTrustStepFailure(alloc, ctx, json, "hook_state", error.TrustFileNewerVersion);
    }
    // A disabled record can outlive its hook file. Enable clears such a stranded record; disable needs a loaded hook.
    const stranded = !disabled and store.isDisabled(workspace_root, id);
    if (hookIndex(loaded, id) == null and !stranded) return writeUnknownHook(alloc, ctx, json, "hook_state", id);
    const changed = store.isDisabled(workspace_root, id) != disabled;
    const upgraded_v1 = store.version == 1;
    if (changed) try store.setDisabled(alloc, workspace_root, id, disabled);
    if (changed or upgraded_v1) {
        const save_res = hooks_host.trust.save(alloc, trust_file, &store) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TrustFileNewerVersion, error.TrustFileTooManyEntries, error.TrustFileTooLarge => |step_err| return writeTrustStepFailure(alloc, ctx, json, "hook_state", step_err),
            else => {
                const message = try trustSaveMessage(arena, trust_file, err);
                return writeHookFailure(alloc, ctx, json, "hook_state", @errorName(err), message);
            },
        };
        if (upgraded_v1) try writeV1UpgradeWarning(ctx, save_res.backed_up_v1);
    }
    const snapshot: output_contracts.HookStateSnapshot = .{ .id = id, .disabled = disabled, .file = trust_file };
    return writeRendered(alloc, ctx, snapshot, format);
}

test "fx hook log reads --limit and --json, and refuses a limit below one" {
    const logged = try parseHookArgs(&.{ "log", "--limit", "5", "--json" });
    try std.testing.expect(logged.json);
    switch (logged.command) {
        .log => |opts| try std.testing.expectEqual(@as(usize, 5), opts.limit),
        else => return error.TestExpectedEqual,
    }
    switch ((try parseHookArgs(&.{"log"})).command) {
        .log => |opts| try std.testing.expectEqual(@as(usize, 20), opts.limit),
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectError(error.InvalidHookLimit, parseHookArgs(&.{ "log", "--limit", "0" }));
    try std.testing.expectError(error.InvalidHookLimit, parseHookArgs(&.{ "log", "--limit", "many" }));
    try std.testing.expectError(error.InvalidHookFlag, parseHookArgs(&.{ "list", "--limit", "5" }));
}

test "a failed trust save says why in plain words, and names the folder when no temp name is free" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "could not save the trust file: no free temporary name in /Users/example/.fx",
        try trustSaveMessage(arena, "/Users/example/.fx/hooks-trust.json", error.NoFreeTempName),
    );
    try std.testing.expectEqualStrings(
        "could not save the trust file: permission denied",
        try trustSaveMessage(arena, "/Users/example/.fx/hooks-trust.json", error.AccessDenied),
    );
    try std.testing.expectEqualStrings(
        "could not save the trust file: path already exists",
        try trustSaveMessage(arena, "/Users/example/.fx/hooks-trust.json", error.PathAlreadyExists),
    );
}

test "fx hook test accepts only user events" {
    try std.testing.expect(hookEventNamed("PreToolUse") != null);
    try std.testing.expect(hookEventNamed("TurnEnd") == null);
    switch ((try parseHookArgs(&.{ "test", "TurnEnd" })).command) {
        .@"test" => |opts| try std.testing.expect(opts.event == null),
        else => return error.TestExpectedEqual,
    }
    const names = try hookEventList(std.testing.allocator);
    defer std.testing.allocator.free(names);
    try std.testing.expect(std.mem.find(u8, names, "TurnEnd") == null);
    try std.testing.expect(std.mem.find(u8, names, "PreToolUse") != null);
}

test "fx hook log reads a run-log file of exactly hook_log_max_bytes, and refuses one byte more" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try arena.alloc(u8, hook_log_max_bytes + 1);
    @memset(text, '\n');
    @memcpy(text[0..5], "{}\n{}");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "full.jsonl", .data = text[0..hook_log_max_bytes] });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "over.jsonl", .data = text });
    const dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    var lines: std.ArrayList([]const u8) = .empty;
    var cause: ?anyerror = null;
    try readRunLogLines(arena, try std.Io.Dir.path.join(arena, &.{ dir, "full.jsonl" }), &lines, &cause);
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    try std.testing.expectError(error.StreamTooLong, readRunLogLines(arena, try std.Io.Dir.path.join(arena, &.{ dir, "over.jsonl" }), &lines, &cause));
}

test "fx hook log skips a line that is not a run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entry = try parseHookLogLine(arena, "{\"time_ms\":1,\"event\":\"Stop\",\"match\":null,\"surface\":\"ask\",\"session_id\":null,\"ran\":1,\"decision\":\"proceed\",\"decided_by\":null,\"reason\":null,\"notices\":0}");
    try std.testing.expectEqualStrings("Stop", entry.?.event);
    try std.testing.expect((try parseHookLogLine(arena, "not json")) == null);
    try std.testing.expect((try parseHookLogLine(arena, "{\"time_ms\":1}")) == null);
}

test "fx hook test parses its event, match, and input" {
    const tested = try parseHookArgs(&.{ "test", "PreToolUse", "--match", "shell", "--input", "{\"tool_name\":\"shell\"}", "--json" });
    try std.testing.expect(tested.json);
    switch (tested.command) {
        .@"test" => |opts| {
            try std.testing.expectEqual(hook_engine.EventName.pre_tool_use, opts.event.?);
            try std.testing.expectEqualStrings("shell", opts.match.?);
            try std.testing.expectEqualStrings("{\"tool_name\":\"shell\"}", opts.input.?);
        },
        else => return error.TestExpectedEqual,
    }
    // An unknown event parses; the run answers it with exit 2 and the list of events.
    const unknown = try parseHookArgs(&.{ "test", "Nope" });
    switch (unknown.command) {
        .@"test" => |opts| {
            try std.testing.expect(opts.event == null);
            try std.testing.expectEqualStrings("Nope", opts.event_word);
        },
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectError(error.HookTestNeedsEvent, parseHookArgs(&.{"test"}));
    try std.testing.expectError(error.InvalidHookFlag, parseHookArgs(&.{ "list", "--match", "shell" }));
    try std.testing.expectError(error.InvalidHookFlag, parseHookArgs(&.{ "trust", "--input", "{}" }));
}

test "fx hook test reads --input as a JSON object of raw fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fields = try parseHookInput(arena, "{\"tool_name\":\"shell\",\"tool_input\":{\"command\":\"rm -rf x\"}}");
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expectEqualStrings("tool_name", fields[0].key);
    try std.testing.expectEqualStrings("\"shell\"", fields[0].value.json);
    try std.testing.expectEqualStrings("tool_input", fields[1].key);
    try std.testing.expectEqualStrings("{\"command\":\"rm -rf x\"}", fields[1].value.json);
    try std.testing.expectError(error.InvalidHookInput, parseHookInput(arena, "[1]"));
    try std.testing.expectError(error.InvalidHookInput, parseHookInput(arena, "not json"));
}

test "fx hook test refuses an --input nested past the stringify limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The object is one level, so 255 arrays in it make the 256 levels Stringify takes, and 256 arrays make 257.
    const at_limit = try arena.print("{{\"a\":{s}}}", .{try nestedHookInputArrays(arena, 255)});
    const fields = try parseHookInput(arena, at_limit);
    try std.testing.expectEqual(@as(usize, 1), fields.len);

    const past_limit = try arena.print("{{\"a\":{s}}}", .{try nestedHookInputArrays(arena, 256)});
    try std.testing.expectError(error.HookInputTooDeep, parseHookInput(arena, past_limit));
}

fn nestedHookInputArrays(arena: Allocator, count: usize) ![]u8 {
    const text = try arena.alloc(u8, 2 * count);
    @memset(text[0..count], '[');
    @memset(text[count..], ']');
    return text;
}

test "fx hook parses trust, untrust, enable, and disable" {
    const trusted = try parseHookArgs(&.{ "trust", "--json" });
    try std.testing.expect(trusted.json);
    try std.testing.expect(trusted.command == .trust);
    try std.testing.expect((try parseHookArgs(&.{"untrust"})).command == .untrust);
    try std.testing.expectError(error.HookTrustTakesNoId, parseHookArgs(&.{ "trust", "lint" }));
    try std.testing.expectError(error.InvalidHookFlag, parseHookArgs(&.{ "trust", "--all" }));
    try std.testing.expectError(error.TooManyHookArgs, parseHookArgs(&.{ "untrust", "lint" }));
    switch ((try parseHookArgs(&.{ "disable", "lint" })).command) {
        .disable => |id| try std.testing.expectEqualStrings("lint", id),
        else => return error.TestExpectedEqual,
    }
    switch ((try parseHookArgs(&.{ "enable", "lint" })).command) {
        .enable => |id| try std.testing.expectEqualStrings("lint", id),
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectError(error.InvalidHookFlag, parseHookArgs(&.{ "list", "--all" }));
    try std.testing.expectError(error.HookNeedsId, parseHookArgs(&.{"enable"}));
}

fn hookFlagMessage(alloc: Allocator, args: []const [:0]const u8, err: anyerror, wrong_flag: ?WrongFlag) ![]u8 {
    if (wrong_flag) |wrong| return concatText(alloc, &.{ wrong.flag, " goes only with fx hook ", wrong.only_for });
    if (err == error.InvalidHookFlag) {
        if (try flagProblem(alloc, args)) |problem| return problem;
    }
    return hookUsageMessage(alloc, args, err);
}

/// Writes a usage error: a JSON failure when `--json` is passed as a flag, else the message and the usage line.
fn writeHookUsageError(ctx: Context, alloc: Allocator, args: []const [:0]const u8, err: anyerror, wrong_flag: ?WrongFlag) !void {
    const message = try hookFlagMessage(alloc, args, err, wrong_flag);
    defer alloc.free(message);
    if (requestsJson(args)) {
        return writeJsonCommandFailureCode(alloc, ctx, hookOutputKind(args), @errorName(err), message);
    }
    try writeStderr(ctx, "fx hook: ");
    try writeStderr(ctx, message);
    try writeStderr(ctx, "\n");
    try writeUsage(ctx);
}

/// Whether `run` reads the settings and the workspace for these arguments. A usage error reads nothing,
/// and neither does fx's own agent asking for `disable`, which `run` refuses first.
pub fn needsSettings(args: []const [:0]const u8, agent_is_fx: bool) bool {
    const opts = parseHookArgs(args) catch return false;
    return !(agent_is_fx and agentRefusedWord(opts.command) != null);
}

/// Runs the `fx hook` words in `args` and returns the exit code: 0 for a result, 1 for a failure,
/// 2 for a usage error. Output goes to `ctx.out`, messages to `ctx.err`.
pub fn run(ctx: Context, args: []const [:0]const u8) u8 {
    return runChecked(ctx, args) catch |err| {
        if (err != error.WriteFailed and requestsJson(args)) {
            if (ctx.gpa.print("fx hook: {f}", .{error_words.of(err)})) |message| {
                defer ctx.gpa.free(message);
                if (writeJsonCommandFailureCode(ctx.gpa, ctx, hookOutputKind(args), @errorName(err), message)) {
                    return exit_failure;
                } else |_| {
                    // Fall through to stderr when writing the JSON envelope fails (for example WriteFailed or OOM).
                }
            } else |_| if (err == error.OutOfMemory) {
                // Avoid allocating a JSON buffer on OOM; both kind and code are static ASCII identifiers.
                if (ctx.out.print("{{\"kind\":\"{s}\",\"error\":\"fx hook: out of memory\",\"code\":\"OutOfMemory\"}}\n", .{hookOutputKind(args)})) {
                    return exit_failure;
                } else |_| {
                    // Fall through to stderr when stdout also fails.
                }
            }
        }
        // The exit code below still says the command failed, so a message that cannot be written is dropped.
        ctx.err.print("fx hook: {f}\n", .{error_words.of(err)}) catch {};
        return exit_failure;
    };
}

fn runChecked(ctx: Context, args: []const [:0]const u8) !u8 {
    const alloc = ctx.gpa;
    var wrong_flag: ?WrongFlag = null;
    const opts = parseHookArgsDetailed(args, &wrong_flag) catch |err| {
        try writeHookUsageError(ctx, alloc, args, err, wrong_flag);
        return exit_usage;
    };
    // fx's own agent may not trust, untrust, enable, or disable. This runs before the home, the settings,
    // or any file is read, so the answer does not depend on them.
    if (ctx.agent_is_fx) {
        if (agentRefusedWord(opts.command)) |word| {
            const message = try alloc.print("fx hook {s} needs a person, so it does not run inside fx's own agent.", .{word});
            defer alloc.free(message);
            return writeHookFailure(alloc, ctx, opts.json, hookOutputKind(args), "TrustNeedsPerson", message);
        }
    }
    const home = ctx.home orelse {
        return writeHookFailure(alloc, ctx, opts.json, hookOutputKind(args), "NoHomeDir", "fx hook: " ++ io_mod.no_home_dir_reason);
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const format: output_contracts.OutputFormat = if (opts.json) .json else .text;
    // `log` reads only the run-log files, so it skips loading hooks.json and hooks-trust.json.
    if (opts.command == .log) return runHookLog(alloc, ctx, arena, opts.json, opts.command.log.limit, home, format);
    var loaded = try hooks_host.loader.load(alloc, .{ .home = home, .workspace_root = ctx.workspace_root });
    defer loaded.deinit(alloc);
    const trust_file = try hooks_host.trust.path(alloc, home);
    defer alloc.free(trust_file);
    if (writesTrustFile(opts.command) and loaded.trust_refused) {
        const message = try trustRefusedMessage(alloc, &loaded, trust_file);
        defer alloc.free(message);
        return writeHookFailure(alloc, ctx, opts.json, hookOutputKind(args), "TrustFileRefused", message);
    }
    switch (opts.command) {
        .list => {
            if (loaded.trust_v1_migrating) try writeStderr(ctx, v1_migration_warning);
            if (loaded.trust_newer_version) try writeStderr(ctx, newer_trust_version_warning);
            const snapshot = try hookListSnapshot(arena, ctx.hooks_enabled, ctx.workspace_root, home, &loaded);
            return writeRendered(alloc, ctx, snapshot, format);
        },
        .show => |id| {
            const index = hookIndex(&loaded, id) orelse return writeUnknownHook(alloc, ctx, opts.json, "hook_show", id);
            const snapshot = try hookShowSnapshot(arena, &loaded, index);
            return writeRendered(alloc, ctx, snapshot, format);
        },
        .trust => return runHookTrust(alloc, ctx, arena, opts.json, &loaded, home, trust_file, format),
        .untrust => return runHookUntrust(alloc, ctx, opts.json, home, trust_file, format),
        .enable => |id| return runHookState(alloc, ctx, arena, id, false, opts.json, &loaded, ctx.workspace_root, trust_file, format),
        .disable => |id| return runHookState(alloc, ctx, arena, id, true, opts.json, &loaded, ctx.workspace_root, trust_file, format),
        .@"test" => |test_opts| return runHookTest(alloc, ctx, arena, opts.json, test_opts, home, ctx.workspace_root, &loaded, format),
        .log => unreachable,
    }
}

/// Runs `hook_verbs.run` on its own thread, as the TUI's `/hook` job does, so a test can read the process's signal
/// dispositions while the run is in progress.
const TuiLikeRun = struct {
    home: []const u8,
    words: []const [:0]const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,

    fn go(self: *TuiLikeRun) void {
        _ = run(.{
            .gpa = std.testing.allocator,
            .out = &self.out.writer,
            .err = &self.err.writer,
            .home = self.home,
            .workspace_root = self.home,
            .hooks_enabled = false,
            .agent_is_fx = false,
            .cancel = &self.cancel,
        }, self.words);
    }
};

/// Waits until the hook writes its line to `signal`, which it does before it sleeps, so the run is in progress.
fn waitForHookStart(signal: *testing_hook_signal.Signal) !void {
    var buf: [64]u8 = undefined;
    _ = signal.waitLine(&buf, 5000) catch |err| switch (err) {
        error.Timeout => return error.HookDidNotStart,
        else => return err,
    };
}

test "a /hook test run the way the TUI job runs it leaves the SIGTERM handler alone" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var pid_signal = try testing_hook_signal.Signal.create(alloc, home, "hook.pid");
    defer pid_signal.deinit(alloc);
    const command = try std.mem.concat(alloc, u8, &.{ "echo $$ > '", pid_signal.path, "'; exec sleep 30" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"sleepy\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try tmp.dir.createDirPath(io, ".fx");
    const hooks_file = try profile_paths.rootPath(alloc, home, &.{"hooks.json"});
    defer alloc.free(hooks_file);
    try io_mod.writeFileAtomic(alloc, hooks_file, text);
    try std.Io.Dir.cwd().setFilePermissions(io, hooks_file, std.Io.File.Permissions.fromMode(0o600), .{});

    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, null, &before);
    const words = [_][:0]const u8{ "test", "PreToolUse", "--match", "shell" };
    var job: TuiLikeRun = .{ .home = home, .words = &words, .out = .init(alloc), .err = .init(alloc) };
    defer job.out.deinit();
    defer job.err.deinit();
    var thread = try std.Thread.spawn(.{}, TuiLikeRun.go, .{&job});
    const started = waitForHookStart(&pid_signal);
    // Read the disposition while the hook runs, then stop the run and join it on every path.
    var during: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, null, &during);
    job.cancel.store(true, .seq_cst);
    thread.join();
    try started;
    var after: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, null, &after);
    // `handler` is an untagged C union, so compare the handler pointer, the field an install sets.
    try std.testing.expect(during.handler.handler == before.handler.handler);
    try std.testing.expect(after.handler.handler == before.handler.handler);
}

test "fx's own agent is refused trust, untrust, enable, and disable before the home or any file is read" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    // No home and no workspace: the refusal must come first, so neither is reached.
    const ctx: Context = .{
        .gpa = std.testing.allocator,
        .out = &out.writer,
        .err = &err.writer,
        .home = null,
        .workspace_root = "",
        .hooks_enabled = false,
        .agent_is_fx = true,
    };
    try std.testing.expectEqual(exit_failure, run(ctx, &.{ "disable", "lint", "--json" }));
    try std.testing.expectEqual(exit_failure, run(ctx, &.{ "trust", "--json" }));
    try std.testing.expectEqual(exit_failure, run(ctx, &.{ "untrust", "--json" }));
    try std.testing.expectEqual(exit_failure, run(ctx, &.{ "enable", "lint", "--json" }));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, out.written(), "\"code\":\"TrustNeedsPerson\""));
    try std.testing.expect(std.mem.find(u8, out.written(), "fx hook enable needs a person, so it does not run inside fx's own agent.") != null);
    try std.testing.expectEqual(@as(usize, 0), err.written().len);
    try std.testing.expect(!needsSettings(&.{ "disable", "lint" }, true));
    try std.testing.expect(!needsSettings(&.{"trust"}, true));
    try std.testing.expect(!needsSettings(&.{"untrust"}, true));
    try std.testing.expect(!needsSettings(&.{ "enable", "lint" }, true));
    // A person's trust and enable read the home and the workspace, so they need the settings.
    try std.testing.expect(needsSettings(&.{"trust"}, false));
    try std.testing.expect(needsSettings(&.{ "enable", "lint" }, false));
}

test "the trust step refuses a trust file it cannot read before it trusts any .mcp.json server" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}" });
    // The trust file turns unreadable after the command's first read: the step itself must still refuse it.
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/hooks-trust.json", .data = "not json" });
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(alloc);
    defer err.deinit();
    const ctx: Context = .{
        .gpa = alloc,
        .out = &out.writer,
        .err = &err.writer,
        .home = home,
        .workspace_root = workspace,
        .hooks_enabled = true,
        .agent_is_fx = false,
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const trust_file = try hooks_host.trust.path(alloc, home);
    defer alloc.free(trust_file);
    const empty_loaded: hooks_host.loader.Snapshot = .{};
    try std.testing.expectEqual(exit_failure, try runHookTrust(alloc, ctx, arena_state.allocator(), true, &empty_loaded, home, trust_file, .json));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"code\":\"TrustFileRefused\"") != null);
    // Nothing was trusted: no settings file, so no .mcp.json flag.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io_mod.getIo(), "home/.fx/settings.json", .{}));
}

test "golden byte-exact hook_verbs usage and error formatting" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const m1 = try hookUsageMessage(alloc, &.{"lst"}, error.UnknownHookCommand);
    defer alloc.free(m1);
    try std.testing.expectEqualStrings("unknown command lst (did you mean list?)", m1);

    const m2 = try hookUsageMessage(alloc, &.{"  bad\tcmd  "}, error.UnknownHookCommand);
    defer alloc.free(m2);
    try std.testing.expectEqualStrings("unknown command   bad\\x09cmd  ", m2);

    const m3 = try hookUsageMessage(alloc, &.{"show"}, error.HookNeedsId);
    defer alloc.free(m3);
    try std.testing.expectEqualStrings("show needs the hook ID", m3);

    const m4 = try trustSaveMessage(arena, "/tmp/dir\x1b[31m/trust.json", error.NoFreeTempName);
    try std.testing.expectEqualStrings("could not save the trust file: no free temporary name in /tmp/dir\\x1b[31m", m4);

    const m5 = try trustSaveMessage(arena, "/tmp/trust.json", error.AccessDenied);
    try std.testing.expectEqualStrings("could not save the trust file: permission denied", m5);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(alloc);
    defer err_out.deinit();
    const ctx: Context = .{
        .gpa = alloc,
        .out = &out.writer,
        .err = &err_out.writer,
        .home = "/tmp/h",
        .workspace_root = "/tmp/w",
        .hooks_enabled = true,
        .agent_is_fx = false,
    };
    try std.testing.expectEqual(exit_failure, try writeUnknownHook(alloc, ctx, false, "hook_show", "bad\x1bid"));
    try std.testing.expectEqualStrings("No hook with id \"bad\\x1bid\" for this workspace.\n", err_out.written());
}

test "a failure fx hook can't recover from says what happened in words, not by its error's name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var closed: [0]u8 = undefined;
    var out = std.Io.Writer.fixed(&closed);
    var err: std.Io.Writer.Allocating = .init(alloc);
    defer err.deinit();
    const ctx: Context = .{
        .gpa = alloc,
        .out = &out,
        .err = &err.writer,
        .home = home,
        .workspace_root = workspace,
        .hooks_enabled = false,
        .agent_is_fx = false,
    };
    // Output that can't be written, as to a closed pipe.
    try std.testing.expectEqual(exit_failure, run(ctx, &.{"list"}));
    try std.testing.expectEqualStrings("fx hook: write failed\n", err.written());
}

test "fx hook requestsJson, firstHookWord, wrong-subcommand flags, and missing home under --json" {
    const alloc = std.testing.allocator;
    try std.testing.expect(requestsJson(&.{ "list", "--json" }));
    try std.testing.expect(!requestsJson(&.{ "test", "PreToolUse", "--match", "--json" }));
    try std.testing.expect(!requestsJson(&.{ "list", "--limit", "--json" }));
    try std.testing.expect(!requestsJson(&.{ "list", "--", "--json" }));
    try std.testing.expectEqualStrings("log", firstHookWord(&.{ "--limit", "5", "log", "extra" }).?);
    try std.testing.expectEqualStrings("hook_log", hookOutputKind(&.{ "--limit", "5", "log", "extra" }));
    try std.testing.expect(firstHookWord(&.{ "--match", "shell" }) == null);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(alloc);
    defer err_out.deinit();
    const ctx: Context = .{
        .gpa = alloc,
        .out = &out.writer,
        .err = &err_out.writer,
        .home = null,
        .workspace_root = "/tmp/w",
        .hooks_enabled = false,
        .agent_is_fx = false,
    };

    // Valid flag on wrong subcommand (text).
    try std.testing.expectEqual(exit_usage, run(ctx, &.{ "list", "--limit", "5" }));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try std.testing.expect(std.mem.find(u8, err_out.written(), "--limit") != null);
    try std.testing.expect(std.mem.find(u8, err_out.written(), "unknown flag") == null);

    // Valid flag on wrong subcommand (JSON).
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_usage, run(ctx, &.{ "list", "--limit", "5", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"kind\":\"hook_list\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "--limit") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "unknown flag") == null);
    try std.testing.expectEqual(@as(usize, 0), err_out.written().len);

    // --limit 5 log extra reports hook_log and exit 2.
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_usage, run(ctx, &.{ "--limit", "5", "log", "extra", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"kind\":\"hook_log\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"code\":\"TooManyHookArgs\"") != null);

    // --json after --match or -- is not treated as the JSON flag.
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_usage, run(ctx, &.{ "list", "--", "--json" }));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try std.testing.expect(std.mem.find(u8, err_out.written(), "too many arguments") != null);

    // Missing HOME/FX_HOME emits NoHomeDir JSON envelope under --json.
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_failure, run(ctx, &.{ "list", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"kind\":\"hook_list\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"code\":\"NoHomeDir\"") != null);
    try std.testing.expectEqual(@as(usize, 0), err_out.written().len);
}

fn expectV1UpgradeWarning(actual: []const u8, backed_up_v1: bool) !void {
    const expected = folder_trust.v1UpgradeWarning(backed_up_v1);
    try std.testing.expect(actual.len > 0 and actual[actual.len - 1] == '\n');
    try std.testing.expectEqualStrings(expected, actual[0 .. actual.len - 1]);
}

test "fx hook trust and untrust are hooks-only, print pending text once, and handle clean, v1, and v3 trust files" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace/.fx");
    try tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o700), .{});
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}" });
    const trust_file = try hooks_host.trust.path(alloc, home);
    defer alloc.free(trust_file);
    const lock_file = try hooks_host.trust.lockPath(alloc, trust_file);
    defer alloc.free(lock_file);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(alloc);
    defer err_out.deinit();
    const ctx: Context = .{
        .gpa = alloc,
        .out = &out.writer,
        .err = &err_out.writer,
        .home = home,
        .workspace_root = workspace,
        .hooks_enabled = true,
        .agent_is_fx = false,
    };

    // Clean empty workspace creates no lockfile and does not write settings.json or hooks-trust.json.
    try std.testing.expectEqual(exit_ok, run(ctx, &.{"trust"}));
    try std.testing.expect(std.mem.find(u8, out.written(), "No hooks in this folder wait for trust") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "Saved to") == null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, lock_file, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "home/.fx/settings.json", .{}));

    // v3 trust file on empty workspace raises TrustFileNewerVersion.
    try io_mod.writeFileAtomic(alloc, trust_file, "{\"version\":3,\"folders\":[],\"approved\":[],\"disabled\":[]}");
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_failure, run(ctx, &.{ "trust", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"code\":\"TrustFileNewerVersion\"") != null);

    // v1 trust file on empty workspace upgrades to v2 and saves .v1.bak.
    const v1_raw = "{\"version\":1,\"folders\":[],\"approved\":[],\"disabled\":[]}";
    try io_mod.writeFileAtomic(alloc, trust_file, v1_raw);
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(ctx, &.{ "trust", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"saved\":true") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"mcp\":false") != null);
    try expectV1UpgradeWarning(err_out.written(), true);
    try std.testing.expect(std.mem.find(u8, out.written(), "upgraded hooks trust file") == null);
    const bak_path = try alloc.print("{s}.v1.bak", .{trust_file});
    defer alloc.free(bak_path);
    try std.Io.Dir.cwd().access(io, bak_path, .{});

    // v1 trust file on untrust also upgrades and reports that the existing .v1.bak was kept.
    try io_mod.writeFileAtomic(alloc, trust_file, v1_raw);
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(ctx, &.{ "untrust", "--json" }));
    try expectV1UpgradeWarning(err_out.written(), false);
    try std.testing.expect(std.mem.find(u8, out.written(), "upgraded hooks trust file") == null);

    // With a hook and .mcp.json: prints pending preview once before Trusted/Saved, ignores .mcp.json.
    const project_hooks = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx/hooks.json" });
    defer alloc.free(project_hooks);
    try io_mod.writeFileAtomic(alloc, project_hooks, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"lint\",\"command\":\"true\"}]}]}}");
    try std.Io.Dir.cwd().setFilePermissions(io, project_hooks, .fromMode(0o600), .{});
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(ctx, &.{"trust"}));
    const pending_pos = std.mem.find(u8, out.written(), "Trusting these hooks:\n") orelse return error.TestExpectedEqual;
    const trusted_pos = std.mem.find(u8, out.written(), "Trusted this folder: ") orelse return error.TestExpectedEqual;
    const saved_pos = std.mem.find(u8, out.written(), "Saved to ") orelse return error.TestExpectedEqual;
    try std.testing.expect(pending_pos < trusted_pos and trusted_pos < saved_pos);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "lint  PreToolUse shell: true"));
    try std.testing.expect(std.mem.find(u8, out.written(), ".mcp.json") == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "home/.fx/settings.json", .{}));

    // Untrust is also hooks-only and keeps mcp: false.
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(ctx, &.{ "untrust", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"removed\":true") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"mcp\":false") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "home/.fx/settings.json", .{}));
}

test "fx hook enable and disable refuse v3 before hook lookup and upgrade v1 even when unchanged" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace/.fx");
    try tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o700), .{});
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const trust_file = try hooks_host.trust.path(alloc, home);
    defer alloc.free(trust_file);
    const project_hooks = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx/hooks.json" });
    defer alloc.free(project_hooks);
    try io_mod.writeFileAtomic(alloc, project_hooks, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"lint\",\"command\":\"true\"}]}]}}");
    try std.Io.Dir.cwd().setFilePermissions(io, project_hooks, .fromMode(0o600), .{});

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(alloc);
    defer err_out.deinit();
    const ctx: Context = .{
        .gpa = alloc,
        .out = &out.writer,
        .err = &err_out.writer,
        .home = home,
        .workspace_root = workspace,
        .hooks_enabled = true,
        .agent_is_fx = false,
    };

    // v3 is rejected before hook lookup (even for an unknown id).
    try io_mod.writeFileAtomic(alloc, trust_file, "{\"version\":3,\"folders\":[],\"approved\":[],\"disabled\":[]}");
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    try std.testing.expectEqual(exit_failure, run(ctx, &.{ "disable", "missing", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"code\":\"TrustFileNewerVersion\"") != null);

    // v1 upgrades to v2 on enable even though disabled state is unchanged (false -> false).
    try io_mod.writeFileAtomic(alloc, trust_file, "{\"version\":1,\"folders\":[],\"approved\":[],\"disabled\":[]}");
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(ctx, &.{ "enable", "lint", "--json" }));
    try expectV1UpgradeWarning(err_out.written(), true);
    try std.testing.expect(std.mem.find(u8, out.written(), "upgraded hooks trust file") == null);
    var reloaded = try hooks_host.trust.load(alloc, trust_file);
    defer reloaded.deinit(alloc);
    try std.testing.expectEqual(hooks_host.trust.current_version, reloaded.version);
    const bak_path = try alloc.print("{s}.v1.bak", .{trust_file});
    defer alloc.free(bak_path);
    try std.Io.Dir.cwd().access(io, bak_path, .{});

    // A second v1 upgrade on enable keeps the existing .v1.bak and emits the kept-backup wording.
    try io_mod.writeFileAtomic(alloc, trust_file, "{\"version\":1,\"folders\":[],\"approved\":[],\"disabled\":[]}");
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(ctx, &.{ "enable", "lint", "--json" }));
    try expectV1UpgradeWarning(err_out.written(), false);
}

test "fx hook test handles refused, v3, v1 warning, agent skipped counts, and human untrusted warnings" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace/.fx");
    try tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o700), .{});
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const trust_file = try hooks_host.trust.path(alloc, home);
    defer alloc.free(trust_file);
    const project_hooks = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx/hooks.json" });
    defer alloc.free(project_hooks);
    const user_hooks = try profile_paths.rootPath(alloc, home, &.{"hooks.json"});
    defer alloc.free(user_hooks);

    try io_mod.writeFileAtomic(alloc, project_hooks, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"wait_hook\",\"command\":\"true\"}]}]}}");
    try std.Io.Dir.cwd().setFilePermissions(io, project_hooks, .fromMode(0o600), .{});

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(alloc);
    defer err_out.deinit();
    const human: Context = .{
        .gpa = alloc,
        .out = &out.writer,
        .err = &err_out.writer,
        .home = home,
        .workspace_root = workspace,
        .hooks_enabled = false,
        .agent_is_fx = false,
    };
    const agent: Context = .{
        .gpa = alloc,
        .out = &out.writer,
        .err = &err_out.writer,
        .home = home,
        .workspace_root = workspace,
        .hooks_enabled = false,
        .agent_is_fx = true,
    };

    // Control bytes in warning output are escaped with terminalSafe.
    try writeUntrustedRanWarning(human, &.{ "wait\x1b[31m", "second" });
    try std.testing.expect(std.mem.findScalar(u8, err_out.written(), 0x1b) == null);
    try std.testing.expectEqualStrings("warning: ran untrusted or changed hooks: wait\\x1b[31m, second\n", err_out.written());
    err_out.clearRetainingCapacity();

    // Human runs untrusted hook and receives a stderr warning plus JSON array.
    try std.testing.expectEqual(exit_ok, run(human, &.{ "test", "PreToolUse", "--match", "shell", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"ran\":1") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"untrusted_or_changed_ran\":[\"wait_hook\"]") != null);
    try std.testing.expectEqualStrings("warning: ran untrusted or changed hook: wait_hook\n", err_out.written());

    // Refused trust file skips all hooks and prints the refused message without "No hook matched".
    try io_mod.writeFileAtomic(alloc, trust_file, "not json");
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(human, &.{ "test", "PreToolUse", "--match", "shell" }));
    try std.testing.expectEqualStrings("The trust file was refused, so no hook runs.\n", out.written());

    // v3 trust file skips all hooks and prints the read-only message without "No hook matched".
    try io_mod.writeFileAtomic(alloc, trust_file, "{\"version\":3,\"folders\":[],\"approved\":[],\"disabled\":[]}");
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(human, &.{ "test", "PreToolUse", "--match", "shell" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "newer version of fx") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "No hook matched") == null);

    // v1 trust file emits a stderr migration warning on list and test without polluting JSON stdout.
    try io_mod.writeFileAtomic(alloc, trust_file, "{\"version\":1,\"folders\":[],\"approved\":[],\"disabled\":[]}");
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(human, &.{ "list", "--json" }));
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "{\"kind\":\"hook_list\""));
    try std.testing.expect(std.mem.find(u8, err_out.written(), "older format (v1)") != null);

    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(agent, &.{ "test", "PreToolUse", "--match", "shell", "--json" }));
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "{\"kind\":\"hook_test\""));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"ran\":0") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"skipped_waiting\":1") != null);
    try std.testing.expect(std.mem.find(u8, err_out.written(), "older format (v1)") != null);

    // Agent runs trusted user hook while skipping changed project hook.
    try io_mod.writeFileAtomic(alloc, user_hooks, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"kept\",\"command\":\"true\"}]}]}}");
    try std.Io.Dir.cwd().setFilePermissions(io, user_hooks, .fromMode(0o600), .{});
    try io_mod.writeFileAtomic(alloc, project_hooks, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"edited\",\"command\":\"true\"}]}]}}");
    try std.Io.Dir.cwd().setFilePermissions(io, project_hooks, .fromMode(0o600), .{});
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(human, &.{"trust"}));
    try io_mod.writeFileAtomic(alloc, project_hooks, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"edited\",\"command\":\"true # modified\"}]}]}}");
    try std.Io.Dir.cwd().setFilePermissions(io, project_hooks, .fromMode(0o600), .{});
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(agent, &.{ "test", "PreToolUse", "--match", "shell", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"ran\":1") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"skipped_waiting\":0") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"skipped_changed\":1") != null);
}

test "fx hook log skips corrupt lines newest-to-oldest before applying limit and parses changed" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx/logs");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o700), .{});
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const log_file = try hooks_host.logPath(alloc, home);
    defer alloc.free(log_file);

    const log_data =
        "{\"time_ms\":1,\"event\":\"Stop\",\"match\":null,\"surface\":\"ask\",\"session_id\":null,\"ran\":1,\"decision\":\"proceed\",\"decided_by\":null,\"reason\":null,\"notices\":0}\n" ++
        "corrupt-1\n" ++
        "{\"time_ms\":2,\"event\":\"Stop\",\"match\":null,\"surface\":\"ask\",\"session_id\":null,\"ran\":1,\"decision\":\"proceed\",\"decided_by\":null,\"reason\":null,\"changed\":[\"guard\"],\"notices\":1}\n" ++
        "{\"time_ms\":3,\"event\":\"Stop\",\"match\":null,\"surface\":\"ask\",\"session_id\":null,\"ran\":1,\"decision\":\"proceed\",\"decided_by\":null,\"reason\":null,\"changed\":[1],\"notices\":0}\n" ++
        "{\"time_ms\":4,\"event\":\"Stop\",\"match\":null,\"surface\":\"ask\",\"session_id\":null,\"ran\":1,\"decision\":\"proceed\",\"decided_by\":null,\"reason\":null,\"changed\":\"bad\",\"notices\":0}\n" ++
        "{\"time_ms\":5,\"event\":\"Stop\",\"match\":null,\"surface\":\"ask\",\"session_id\":null,\"ran\":1,\"decision\":\"proceed\",\"decided_by\":null,\"reason\":null,\"notices\":0}\n" ++
        "corrupt-tail\n";
    try io_mod.writeFileAtomic(alloc, log_file, log_data);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(alloc);
    defer err_out.deinit();
    const ctx: Context = .{
        .gpa = alloc,
        .out = &out.writer,
        .err = &err_out.writer,
        .home = home,
        .workspace_root = workspace,
        .hooks_enabled = true,
        .agent_is_fx = false,
    };
    try std.testing.expectEqual(exit_ok, run(ctx, &.{ "log", "--limit", "2", "--json" }));
    const pos_2 = std.mem.find(u8, out.written(), "\"time_ms\":2") orelse return error.TestExpectedEqual;
    const pos_5 = std.mem.find(u8, out.written(), "\"time_ms\":5") orelse return error.TestExpectedEqual;
    try std.testing.expect(pos_2 < pos_5);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"time_ms\":1") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"changed\":[\"guard\"]") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"skipped_lines\":3") != null);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect((try parseHookLogLine(arena, "{\"time_ms\":1,\"event\":\"Stop\",\"match\":null,\"surface\":\"ask\",\"session_id\":null,\"ran\":0,\"decision\":\"proceed\",\"decided_by\":null,\"reason\":null,\"changed\":null,\"notices\":0}")) == null);
    try std.testing.expect((try parseHookLogLine(arena, "{\"time_ms\":1,\"event\":\"Stop\",\"match\":null,\"surface\":\"ask\",\"session_id\":null,\"ran\":0,\"decision\":\"proceed\",\"decided_by\":null,\"reason\":null,\"changed\":[1],\"notices\":0}")) == null);
    const parsed = (try parseHookLogLine(arena, "{\"time_ms\":1,\"event\":\"Stop\",\"match\":null,\"surface\":\"ask\",\"session_id\":null,\"ran\":0,\"decision\":\"proceed\",\"decided_by\":null,\"reason\":null,\"changed\":[\"a\",\"b\"],\"notices\":0}")) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 2), parsed.changed.len);
    try std.testing.expectEqualStrings("a", parsed.changed[0]);
    try std.testing.expectEqualStrings("b", parsed.changed[1]);
}

test "fx hook log refuses a FIFO without blocking and keeps directory error contract" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or !builtin.link_libc) return error.SkipZigTest;
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx/logs");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const log_file = try hooks_host.logPath(alloc, home);
    defer alloc.free(log_file);
    const fifo_z = try alloc.dupeSentinel(u8, log_file, 0);
    defer alloc.free(fifo_z);
    if (fifo_c.mkfifo(fifo_z.ptr, 0o600) != 0) return error.SkipZigTest;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(alloc);
    defer err_out.deinit();
    const ctx: Context = .{ .gpa = alloc, .out = &out.writer, .err = &err_out.writer, .home = home, .workspace_root = home, .hooks_enabled = true, .agent_is_fx = false };
    try std.testing.expectEqual(exit_failure, run(ctx, &.{ "log", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"kind\":\"hook_log\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"code\":\"DurablePathUnsafe\"") != null);
    try std.testing.expectEqual(@as(usize, 0), err_out.written().len);

    try std.Io.Dir.cwd().deleteFile(io, log_file);
    try tmp.dir.createDirPath(io, "home/.fx/logs/hooks.jsonl");
    out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_failure, run(ctx, &.{ "log", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"code\":\"ReadFailed\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "the path names a folder, not a file") != null);
}

test "fx hook log refuses a symlinked logs directory and skips loading hooks files" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{
        .sub_path = "outside/hooks.jsonl",
        .data = "{\"time_ms\":1,\"event\":\"Stop\",\"match\":null,\"surface\":\"ask\",\"session_id\":null,\"ran\":1,\"decision\":\"proceed\",\"decided_by\":null,\"reason\":\"from-outside\",\"notices\":0}\n",
    });
    const outside = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "outside");
    defer alloc.free(outside);
    try tmp.dir.symLink(io, outside, "home/.fx/logs", .{ .is_directory = true });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const log_file = try hooks_host.logPath(alloc, home);
    defer alloc.free(log_file);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var lines: std.ArrayList([]const u8) = .empty;
    var cause: ?anyerror = null;
    try std.testing.expectError(error.DurablePathUnsafe, readRunLogLines(arena_state.allocator(), log_file, &lines, &cause));

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(alloc);
    defer err_out.deinit();
    const ctx: Context = .{
        .gpa = alloc,
        .out = &out.writer,
        .err = &err_out.writer,
        .home = home,
        .workspace_root = "/nonexistent/workspace",
        .hooks_enabled = true,
        .agent_is_fx = false,
    };
    try std.testing.expectEqual(exit_failure, run(ctx, &.{ "log", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"code\":\"DurablePathUnsafe\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "from-outside") == null);

    // Replacing the symlink with a missing logs dir yields an empty log even with a corrupt trust file.
    try tmp.dir.deleteFile(io, "home/.fx/logs");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = "not json" });
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_ok, run(ctx, &.{ "log", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"entries\":[]") != null);
    try std.testing.expectEqual(@as(usize, 0), err_out.written().len);

    // A symlinked profile directory is also refused with DurablePathUnsafe.
    try tmp.dir.createDirPath(io, "linked-home");
    try tmp.dir.symLink(io, outside, "linked-home/.fx", .{ .is_directory = true });
    const linked_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "linked-home");
    defer alloc.free(linked_home);
    var linked_ctx = ctx;
    linked_ctx.home = linked_home;
    out.clearRetainingCapacity();
    try std.testing.expectEqual(exit_failure, run(linked_ctx, &.{ "log", "--json" }));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"code\":\"DurablePathUnsafe\"") != null);
}
