//! The `fx hook` verbs: how their arguments are read, what each does, and the
//! text or JSON each prints. `fx hook` and the TUI's `/hook` both call `run`.

const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const error_words = @import("../shared/error_words.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const cli_flags = @import("cli_flags.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const output_contracts = @import("../output/output_contracts.zig");
const folder_trust = @import("../folder_trust/folder_trust.zig");
const host_hooks = @import("../../host/hooks/hooks.zig");
const commands = host_hooks.commands;

const Allocator = std.mem.Allocator;

pub const Context = struct {
    gpa: Allocator,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    home: ?[]const u8,
    workspace_root: []const u8,
    hooks_enabled: bool,
    agent_is_fx: bool,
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

fn writeJsonLine(ctx: Context, text: []const u8) !void {
    try writeStdout(ctx, text);
    try writeStdout(ctx, "\n");
}

fn writeJsonValue(arena: Allocator, ctx: Context, value: anytype) !void {
    const text = std.json.Stringify.valueAlloc(arena, value, .{}) catch return error.OutOfMemory;
    try writeJsonLine(ctx, text);
}

fn writeJsonCommandFailureCode(alloc: Allocator, ctx: Context, kind: []const u8, code: []const u8, message: []const u8) !void {
    const json = try (output_contracts.CommandFailureSnapshot{
        .kind = kind,
        .code = code,
        .message = message,
    }).renderJson(alloc);
    defer alloc.free(json);
    try writeJsonLine(ctx, json);
}

fn writeUsage(ctx: Context) !void {
    try writeStderr(ctx, "usage: fx ");
    try writeStderr(ctx, command_specs.topLevelUsage(builtin_commands.top_level_registry, .hook));
    try writeStderr(ctx, "\n");
}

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

fn writeFlagProblem(alloc: Allocator, ctx: Context, args: []const [:0]const u8) !void {
    const problem = try flagProblem(alloc, args) orelse return;
    defer alloc.free(problem);
    try writeStderr(ctx, "fx hook: ");
    try writeStderr(ctx, problem);
    try writeStderr(ctx, "\n");
}

fn requestsJson(args: []const [:0]const u8) bool {
    for (args) |arg| {
        var parser: cli_flags.Parser = .init(builtin_commands.hook_parse_options, &.{arg});
        const item = (parser.next() catch null) orelse continue;
        switch (item) {
            .option => |found| if (hook_flag_ids[found.index].? == .json) return true,
            .positional => {},
        }
    }
    return false;
}

const AddArgs = struct {
    id: []const u8,
    event_word: []const u8,
    tool: ?[]const u8 = null,
    project: bool = false,
    command_words: []const [:0]const u8 = &.{},
};

const TestArgs = struct { id: []const u8, input: ?[]const u8 = null };
const LogArgs = struct { limit: usize };

const JsonProblem = struct { file: []const u8, message: []const u8 };
const JsonHook = struct {
    id: []const u8,
    event: []const u8,
    tool: std.json.Value,
    command: []const u8,
    args: []const []const u8,
    timeout: u32,
    if_broken: []const u8,
    state: []const u8,
    file: []const u8,
};
const JsonList = struct {
    kind: []const u8 = "hook_list",
    enabled: bool,
    workspace: []const u8,
    trust_refused: bool,
    hooks: []const JsonHook,
    problems: []const JsonProblem,
};
const JsonShow = struct { kind: []const u8 = "hook_show", hook: JsonHook };
const JsonAdd = struct { kind: []const u8 = "hook_add", id: []const u8, file: []const u8, trusted: bool };
const JsonRemove = struct { kind: []const u8 = "hook_remove", id: []const u8, file: []const u8 };
const JsonTest = struct {
    kind: []const u8 = "hook_test",
    id: []const u8,
    decision: []const u8,
    reason: ?[]const u8,
    duration_ms: i64,
};

pub const verb_words = [_][]const u8{ "add", "remove", "list", "show", "trust", "untrust", "enable", "disable", "test", "log" };

const HookOptions = struct {
    command: union(enum) {
        add: AddArgs,
        remove: []const u8,
        list,
        show: []const u8,
        trust,
        untrust,
        enable: []const u8,
        disable: []const u8,
        @"test": TestArgs,
        log: LogArgs,
    },
    json: bool = false,
};

const HookFlag = enum { json, tool, project, input, limit };
const hook_flag_ids = cli_flags.idTable(HookFlag, builtin_commands.hook_parse_options);

pub fn parseHookArgs(args: []const [:0]const u8) error{
    InvalidHookFlag,
    HookNeedsCommand,
    UnknownHookCommand,
    HookNeedsId,
    HookTrustTakesNoId,
    HookTestNeedsId,
    InvalidHookLimit,
    TooManyHookArgs,
    HookAddNeedsIdEvent,
}!HookOptions {
    var positional: [256][]const u8 = undefined;
    var positional_len: usize = 0;
    var json = false;
    var tool_value: ?[]const u8 = null;
    var project = false;
    var input_value: ?[]const u8 = null;
    var limit_value: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.hook_parse_options, args);
    while (parser.next() catch return error.InvalidHookFlag) |item| switch (item) {
        .option => |found| switch (hook_flag_ids[found.index].?) {
            .json => json = true,
            .tool => tool_value = found.value,
            .project => project = true,
            .input => input_value = found.value,
            .limit => limit_value = found.value,
        },
        .positional => |arg| {
            if (positional_len >= positional.len) return error.TooManyHookArgs;
            positional[positional_len] = arg;
            positional_len += 1;
        },
    };
    if (positional_len == 0) return error.HookNeedsCommand;
    const word = positional[0];
    const is_add = std.mem.eql(u8, word, "add");
    const is_remove = std.mem.eql(u8, word, "remove");
    const is_test = std.mem.eql(u8, word, "test");
    const is_log = std.mem.eql(u8, word, "log");
    if (!is_add and (tool_value != null or project)) return error.InvalidHookFlag;
    if (!is_test and input_value != null) return error.InvalidHookFlag;
    if (!is_log and limit_value != null) return error.InvalidHookFlag;
    if (is_add) {
        if (positional_len < 3) return error.HookAddNeedsIdEvent;
        var dash_index: ?usize = null;
        for (args, 0..) |arg, index| {
            if (std.mem.eql(u8, arg, "--")) {
                dash_index = index;
                break;
            }
        }
        const command_words: []const [:0]const u8 = if (dash_index) |index| args[index + 1 ..] else &.{};
        return .{ .command = .{ .add = .{
            .id = positional[1],
            .event_word = positional[2],
            .tool = tool_value,
            .project = project,
            .command_words = command_words,
        } }, .json = json };
    }
    if (is_log) {
        if (positional_len != 1) return error.TooManyHookArgs;
        return .{ .command = .{ .log = .{ .limit = try parseHookLimit(limit_value) } }, .json = json };
    }
    if (is_test) {
        if (positional_len == 1) return error.HookTestNeedsId;
        if (positional_len != 2) return error.TooManyHookArgs;
        return .{ .command = .{ .@"test" = .{ .id = positional[1], .input = input_value } }, .json = json };
    }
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
    if (is_remove) {
        if (positional_len == 1) return error.HookNeedsId;
        if (positional_len != 2) return error.TooManyHookArgs;
        return .{ .command = .{ .remove = positional[1] }, .json = json };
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

fn parseHookLimit(text: ?[]const u8) error{InvalidHookLimit}!usize {
    const value = text orelse return builtin_commands.hook_log_default_limit;
    const limit = std.fmt.parseInt(usize, value, 10) catch return error.InvalidHookLimit;
    if (limit == 0) return error.InvalidHookLimit;
    return limit;
}

fn firstHookWord(args: []const [:0]const u8) ?[]const u8 {
    for (args) |arg| {
        if (!std.mem.startsWith(u8, arg, "-")) return arg;
    }
    return null;
}

pub fn hookWordSuggestion(word: []const u8) ?[]const u8 {
    if (word.len == 0) return null;
    for (verb_words) |candidate| {
        if (fuzzy_match.match(word, &.{.{ .text = candidate }}) != null) return candidate;
    }
    return null;
}

fn hookOutputKind(args: []const [:0]const u8) []const u8 {
    const word = firstHookWord(args) orelse return "hook";
    if (std.mem.eql(u8, word, "add")) return "hook_add";
    if (std.mem.eql(u8, word, "remove")) return "hook_remove";
    if (std.mem.eql(u8, word, "list") or std.mem.eql(u8, word, "ls")) return "hook_list";
    if (std.mem.eql(u8, word, "show")) return "hook_show";
    if (std.mem.eql(u8, word, "trust")) return "hook_trust";
    if (std.mem.eql(u8, word, "untrust")) return "hook_untrust";
    if (std.mem.eql(u8, word, "test")) return "hook_test";
    if (std.mem.eql(u8, word, "log")) return "hook_log";
    if (std.mem.eql(u8, word, "enable") or std.mem.eql(u8, word, "disable")) return "hook_state";
    return "hook";
}

fn encodeSafe(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    return (try text_utils.encodeTerminalSafe(alloc, raw, std.math.maxInt(usize))).bytes;
}

fn hookUsageMessage(alloc: Allocator, args: []const [:0]const u8, err: anyerror) ![]u8 {
    return switch (err) {
        error.HookNeedsCommand => alloc.dupe(u8, "needs a command: add, remove, list, show, trust, untrust, enable, disable, test, or log"),
        error.UnknownHookCommand => blk: {
            const word = firstHookWord(args) orelse "";
            const shown = try encodeSafe(alloc, word);
            defer alloc.free(shown);
            if (hookWordSuggestion(word)) |suggestion| {
                break :blk std.mem.concat(alloc, u8, &.{ "unknown command ", shown, " (did you mean ", suggestion, "?)" });
            }
            break :blk std.mem.concat(alloc, u8, &.{ "unknown command ", shown });
        },
        error.HookNeedsId => std.mem.concat(alloc, u8, &.{ firstHookWord(args) orelse "show", " needs the hook ID" }),
        error.HookAddNeedsIdEvent => alloc.dupe(u8, "add needs a hook ID and an event, such as PreToolUse"),
        error.HookTrustTakesNoId => alloc.dupe(u8, "trust takes no hook ID: it trusts every hook in this folder"),
        error.HookTestNeedsId => alloc.dupe(u8, "test needs the hook ID"),
        error.InvalidHookLimit => alloc.dupe(u8, "--limit must be a positive whole number"),
        error.TooManyHookArgs => alloc.dupe(u8, "got too many arguments"),
        else => alloc.dupe(u8, "unknown flag"),
    };
}

fn writeHookFailure(alloc: Allocator, ctx: Context, json: bool, kind: []const u8, code: []const u8, message: []const u8) !u8 {
    if (json) {
        try writeJsonCommandFailureCode(alloc, ctx, kind, code, message);
    } else {
        try ctx.err.print("{f}\n", .{text_utils.terminalSafe(message)});
    }
    return exit_failure;
}

fn writeUsageFailure(ctx: Context, alloc: Allocator, args: []const [:0]const u8, err: anyerror) !void {
    if (requestsJson(args)) {
        if (try flagProblem(alloc, args)) |problem| {
            defer alloc.free(problem);
            return writeJsonCommandFailureCode(alloc, ctx, hookOutputKind(args), @errorName(err), problem);
        }
        const message = try hookUsageMessage(alloc, args, err);
        defer alloc.free(message);
        return writeJsonCommandFailureCode(alloc, ctx, hookOutputKind(args), @errorName(err), message);
    }
    if (err == error.InvalidHookFlag) {
        try writeFlagProblem(alloc, ctx, args);
    } else {
        const message = try hookUsageMessage(alloc, args, err);
        defer alloc.free(message);
        try writeStderr(ctx, "fx hook: ");
        try writeStderr(ctx, message);
        try writeStderr(ctx, "\n");
    }
    try writeUsage(ctx);
}

fn writeCommandFailure(alloc: Allocator, ctx: Context, json: bool, kind: []const u8, failure: commands.Failure) !u8 {
    return writeHookFailure(alloc, ctx, json, kind, failure.code, failure.message);
}

pub fn needsSettings(args: []const [:0]const u8, agent_is_fx: bool) bool {
    const opts = parseHookArgs(args) catch return false;
    return !(agent_is_fx and agentRefusedWord(opts.command) != null);
}

fn agentRefusedWord(command: anytype) ?[]const u8 {
    return switch (command) {
        .add => "add",
        .remove => "remove",
        .trust => "trust",
        .untrust => "untrust",
        .enable => "enable",
        .disable => "disable",
        else => null,
    };
}

pub fn run(ctx: Context, args: []const [:0]const u8) u8 {
    return runChecked(ctx, args) catch |err| {
        ctx.err.print("fx hook: {f}\n", .{error_words.of(err)}) catch {};
        return exit_failure;
    };
}

fn runChecked(ctx: Context, args: []const [:0]const u8) !u8 {
    const alloc = ctx.gpa;
    const opts = parseHookArgs(args) catch |err| {
        try writeUsageFailure(ctx, alloc, args, err);
        return exit_usage;
    };
    if (ctx.agent_is_fx) {
        if (agentRefusedWord(opts.command)) |word| {
            const message = try alloc.print("fx hook {s} needs a person, so it does not run inside fx's own agent.", .{word});
            defer alloc.free(message);
            return writeHookFailure(alloc, ctx, opts.json, hookOutputKind(args), "TrustNeedsPerson", message);
        }
    }
    const home = ctx.home orelse {
        try writeStderr(ctx, "fx hook: " ++ io_mod.no_home_dir_reason ++ "\n");
        return exit_failure;
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const format: output_contracts.OutputFormat = if (opts.json) .json else .text;
    switch (opts.command) {
        .list => return runList(ctx, arena, opts.json),
        .show => |id| return runShow(alloc, ctx, arena, id, opts.json),
        .add => |add_args| {
            var words: std.ArrayList([]const u8) = .empty;
            for (add_args.command_words) |word| try words.append(arena, word);
            const command_word: ?[]const u8 = if (words.items.len > 0) words.items[0] else null;
            const cmd_args: []const []const u8 = if (words.items.len > 1) words.items[1..] else &.{};
            const outcome = try commands.add(arena, home, ctx.workspace_root, .{
                .id = add_args.id,
                .event_word = add_args.event_word,
                .tool = add_args.tool,
                .project = add_args.project,
                .command = command_word,
                .args = cmd_args,
            });
            switch (outcome) {
                .failed => |failure| return writeCommandFailure(alloc, ctx, opts.json, "hook_add", failure),
                .ok => |added| {
                    if (opts.json) {
                        try writeJsonValue(arena, ctx, JsonAdd{ .id = added.id, .file = added.file, .trusted = added.trusted });
                    } else {
                        try writeStdout(ctx, "Added hook \"");
                        try ctx.out.print("{f}", .{text_utils.terminalSafe(added.id)});
                        try writeStdout(ctx, "\" to ");
                        try ctx.out.print("{f}", .{text_utils.terminalSafe(added.file)});
                        try writeStdout(ctx, ".\n");
                    }
                    return exit_ok;
                },
            }
        },
        .remove => |id| {
            const outcome = try commands.remove(arena, home, ctx.workspace_root, id);
            switch (outcome) {
                .failed => |failure| return writeCommandFailure(alloc, ctx, opts.json, "hook_remove", failure),
                .ok => |removed| {
                    if (opts.json) {
                        try writeJsonValue(arena, ctx, JsonRemove{ .id = removed.id, .file = removed.file });
                    } else {
                        try writeStdout(ctx, "Removed hook \"");
                        try ctx.out.print("{f}", .{text_utils.terminalSafe(removed.id)});
                        try writeStdout(ctx, "\" from ");
                        try ctx.out.print("{f}", .{text_utils.terminalSafe(removed.file)});
                        try writeStdout(ctx, ".\n");
                    }
                    return exit_ok;
                },
            }
        },
        .trust => {
            const outcome = try commands.trustAll(arena, home, ctx.workspace_root);
            switch (outcome) {
                .failed => |failure| return writeCommandFailure(alloc, ctx, opts.json, "hook_trust", failure),
                .ok => |trusted| {
                    const files = try listedFiles(arena, trusted.rows);
                    const ids = try arena.alloc([]const u8, trusted.rows.len);
                    for (trusted.rows, 0..) |row, index| ids[index] = row.hook.id;
                    const snapshot: output_contracts.HookTrustSnapshot = .{
                        .trusted = ids,
                        .file = trusted.file,
                        .folder = trusted.folder,
                        .files = files,
                        .mcp = trusted.mcp,
                    };
                    return writeRendered(alloc, ctx, snapshot, format);
                },
            }
        },
        .untrust => {
            const outcome = try commands.untrust(arena, home, ctx.workspace_root);
            switch (outcome) {
                .failed => |failure| return writeCommandFailure(alloc, ctx, opts.json, "hook_untrust", failure),
                .ok => |untrusted| {
                    const snapshot: output_contracts.HookUntrustSnapshot = .{
                        .folder = untrusted.folder,
                        .removed = untrusted.removed,
                        .mcp = untrusted.mcp,
                        .file = untrusted.file,
                    };
                    return writeRendered(alloc, ctx, snapshot, format);
                },
            }
        },
        .enable => |id| return runState(alloc, ctx, arena, id, false, opts.json, format),
        .disable => |id| return runState(alloc, ctx, arena, id, true, opts.json, format),
        .@"test" => |test_args| return runTest(alloc, ctx, arena, test_args, opts.json),
        .log => |log_args| return runLog(alloc, ctx, arena, log_args.limit, opts.json, format),
    }
}

fn writeRendered(alloc: Allocator, ctx: Context, snapshot: anytype, format: output_contracts.OutputFormat) !u8 {
    const text = try snapshot.render(alloc, format);
    defer alloc.free(text);
    try writeStdout(ctx, text);
    if (format == .json) try writeStdout(ctx, "\n");
    return exit_ok;
}

fn runState(alloc: Allocator, ctx: Context, arena: Allocator, id: []const u8, disabled: bool, json: bool, format: output_contracts.OutputFormat) !u8 {
    const outcome = try commands.setDisabled(arena, ctx.home.?, ctx.workspace_root, id, disabled);
    switch (outcome) {
        .failed => |failure| return writeCommandFailure(alloc, ctx, json, "hook_state", failure),
        .ok => |state| {
            const snapshot: output_contracts.HookStateSnapshot = .{ .id = state.id, .disabled = state.disabled, .file = state.file };
            return writeRendered(alloc, ctx, snapshot, format);
        },
    }
}

fn runTest(alloc: Allocator, ctx: Context, arena: Allocator, args: TestArgs, json: bool) !u8 {
    const canceled = if (ctx.cancel) |flag| flag.load(.acquire) else false;
    if (canceled) return exit_failure;
    const outcome = try commands.testHook(arena, ctx.home.?, ctx.workspace_root, args.id, args.input, .{ .flag = ctx.cancel }, ctx.agent_is_fx);
    switch (outcome) {
        .failed => |failure| {
            if (ctx.cancel) |flag| if (flag.load(.acquire)) return exit_failure;
            return writeCommandFailure(alloc, ctx, json, "hook_test", failure);
        },
        .ok => |result| {
            if (ctx.cancel) |flag| if (flag.load(.acquire)) return exit_failure;
            if (json) {
                try writeJsonValue(arena, ctx, JsonTest{
                    .id = result.id,
                    .decision = verdictName(result.verdict),
                    .reason = result.text,
                    .duration_ms = result.duration_ms,
                });
            } else {
                try ctx.out.print("{f}: {s}", .{ text_utils.terminalSafeTextLine(result.id), verdictName(result.verdict) });
                if (result.text) |reason| {
                    try writeStdout(ctx, ", ");
                    try ctx.out.print("{f}", .{text_utils.terminalSafeTextLine(reason)});
                }
                try ctx.out.print(" ({d} ms)\n", .{result.duration_ms});
            }
            return exit_ok;
        },
    }
}

fn verdictName(verdict: commands.Verdict) []const u8 {
    return switch (verdict) {
        .none => "none",
        .allow => "allow",
        .deny => "deny",
        .context => "context",
        .continue_reply => "continue",
        .broken => "broken",
    };
}

fn runLog(alloc: Allocator, ctx: Context, arena: Allocator, limit: usize, json: bool, format: output_contracts.OutputFormat) !u8 {
    const outcome = try commands.log(arena, ctx.home.?, limit);
    switch (outcome) {
        .failed => |failure| return writeCommandFailure(alloc, ctx, json, "hook_log", failure),
        .ok => |log_result| {
            const entries = try arena.alloc(output_contracts.HookLogEntry, log_result.entries.len);
            for (log_result.entries, 0..) |entry, index| {
                entries[index] = .{
                    .time_ms = entry.time_ms,
                    .event = entry.event,
                    .match = null,
                    .surface = "",
                    .session_id = null,
                    .ran = 1,
                    .decision = entry.decision,
                    .decided_by = entry.hook,
                    .reason = null,
                    .notices = 0,
                };
            }
            const snapshot: output_contracts.HookLogSnapshot = .{
                .file = log_result.file,
                .entries = entries,
                .skipped_lines = log_result.skipped,
            };
            return writeRendered(alloc, ctx, snapshot, format);
        },
    }
}

fn hookStateText(state: commands.State) []const u8 {
    return switch (state) {
        .trusted => "runs",
        .new => "waits for trust",
        .changed => "changed",
        .disabled => "disabled",
    };
}

fn hookStateJson(state: commands.State) []const u8 {
    return switch (state) {
        .trusted => "trusted",
        .new => "waiting",
        .changed => "changed",
        .disabled => "disabled",
    };
}

fn toolPlainText(arena: Allocator, tool: ?[]const []const u8) ![]const u8 {
    const names = tool orelse return "-";
    if (names.len == 0) return "-";
    var out: std.Io.Writer.Allocating = .init(arena);
    for (names, 0..) |name, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.writeAll(name);
    }
    return out.written();
}

fn jsonTool(arena: Allocator, tool: ?[]const []const u8) Allocator.Error!std.json.Value {
    const names = tool orelse return .null;
    if (names.len == 1) return .{ .string = names[0] };
    var items = std.json.Array.init(arena);
    for (names) |name| try items.append(.{ .string = name });
    return .{ .array = items };
}

fn jsonHook(arena: Allocator, row: commands.Row) Allocator.Error!JsonHook {
    return .{
        .id = row.hook.id,
        .event = row.hook.event.fileName(),
        .tool = try jsonTool(arena, row.hook.tool),
        .command = row.hook.command,
        .args = row.hook.args,
        .timeout = row.hook.timeout,
        .if_broken = @tagName(row.hook.if_broken),
        .state = hookStateJson(row.state),
        .file = row.file,
    };
}

fn runList(ctx: Context, arena: Allocator, json: bool) !u8 {
    const all = try commands.list(arena, ctx.home.?, ctx.workspace_root);
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (json) {
        const hooks = try arena.alloc(JsonHook, all.rows.len);
        for (all.rows, 0..) |row, index| hooks[index] = try jsonHook(arena, row);
        const problems = try arena.alloc(JsonProblem, all.problems.len);
        for (all.problems, 0..) |problem, index| problems[index] = .{ .file = problem.file, .message = problem.message };
        try writeJsonValue(arena, ctx, JsonList{
            .enabled = ctx.hooks_enabled,
            .workspace = ctx.workspace_root,
            .trust_refused = all.trust_failed != null,
            .hooks = hooks,
            .problems = problems,
        });
        return exit_ok;
    }
    if (!ctx.hooks_enabled) try w.writeAll("Hooks are off (experimental.hooks is off: no hook runs).\n");
    if (all.rows.len == 0) {
        try w.writeAll("No hooks for this workspace.\n");
    } else {
        const cells = try arena.alloc([5][]const u8, all.rows.len + 1);
        cells[0] = .{ "ID", "EVENT", "TOOL", "STATE", "FILE" };
        for (all.rows, 1..) |row, index| {
            cells[index] = .{
                try arena.print("{f}", .{text_utils.terminalSafeTextLine(row.hook.id)}),
                row.hook.event.fileName(),
                try arena.print("{f}", .{text_utils.terminalSafeTextLine(try toolPlainText(arena, row.hook.tool))}),
                hookStateText(row.state),
                try arena.print("{f}", .{text_utils.terminalSafeTextLine(row.file)}),
            };
        }
        var width: [5]usize = @splat(0);
        for (cells) |row| for (row, 0..) |cell, column| {
            width[column] = @max(width[column], cell.len);
        };
        for (cells) |row| {
            for (row, 0..) |cell, column| {
                try w.writeAll(cell);
                if (column + 1 == row.len) break;
                for (0..width[column] - cell.len + 2) |_| try w.writeByte(' ');
            }
            try w.writeByte('\n');
        }
    }
    if (all.problems.len > 0) {
        try w.writeAll("\nProblems:\n");
        for (all.problems) |problem| {
            try w.writeAll("  ");
            try w.print("{f}\n", .{text_utils.terminalSafeTextLine(problem.message)});
        }
    }
    try writeStdout(ctx, out.written());
    return exit_ok;
}

fn runShow(alloc: Allocator, ctx: Context, arena: Allocator, id: []const u8, json: bool) !u8 {
    const outcome = try commands.show(arena, ctx.home.?, ctx.workspace_root, id);
    switch (outcome) {
        .failed => |failure| return writeCommandFailure(alloc, ctx, json, "hook_show", failure),
        .ok => |row| {
            if (json) {
                try writeJsonValue(arena, ctx, JsonShow{ .hook = try jsonHook(arena, row) });
                return exit_ok;
            }
            try writeStdout(ctx, "id: ");
            try ctx.out.print("{f}\n", .{text_utils.terminalSafeTextLine(row.hook.id)});
            if (row.hook.tool) |names| {
                try writeStdout(ctx, "tool: ");
                try ctx.out.print("{f}\n", .{text_utils.terminalSafeTextLine(try toolPlainText(arena, names))});
            }
            try writeStdout(ctx, "command: ");
            try ctx.out.print("{f}\n", .{text_utils.terminalSafeTextLine(row.hook.command)});
            if (row.hook.args.len > 0) {
                try writeStdout(ctx, "args: ");
                for (row.hook.args, 0..) |arg, index| {
                    if (index > 0) try writeStdout(ctx, " ");
                    try ctx.out.print("{f}", .{text_utils.terminalSafeTextLine(arg)});
                }
                try writeStdout(ctx, "\n");
            }
            try ctx.out.print("timeout: {d}\n", .{row.hook.timeout});
            try ctx.out.print("if_broken: {f}\n", .{text_utils.terminalSafeTextLine(@tagName(row.hook.if_broken))});
            try ctx.out.print("event: {s}\n", .{row.hook.event.fileName()});
            try ctx.out.print("state: {s}\n", .{hookStateText(row.state)});
            try writeStdout(ctx, "file: ");
            try ctx.out.print("{f}\n", .{text_utils.terminalSafeTextLine(row.file)});
            return exit_ok;
        },
    }
}

fn listedFiles(arena: Allocator, rows: []const commands.Row) ![]folder_trust.ListedFile {
    var files: std.ArrayList(folder_trust.ListedFile) = .empty;
    for (rows) |row| {
        var index: ?usize = null;
        for (files.items, 0..) |file, position| {
            if (std.mem.eql(u8, file.path, row.file_path)) {
                index = position;
                break;
            }
        }
        if (index == null) {
            try files.append(arena, .{ .path = row.file_path, .shown = row.file, .hooks = &.{} });
            index = files.items.len - 1;
        }
        const file = &files.items[index.?];
        var hooks: std.ArrayList(folder_trust.ListedHook) = .empty;
        try hooks.appendSlice(arena, file.hooks);
        try hooks.append(arena, .{
            .id = row.hook.id,
            .event = row.hook.event.fileName(),
            .matcher = if (row.hook.tool) |names| try toolPlainText(arena, names) else "",
            .command = row.hook.command,
        });
        file.hooks = try hooks.toOwnedSlice(arena);
    }
    return files.toOwnedSlice(arena);
}

pub fn loadSummary(arena: Allocator, enabled: bool, home: []const u8, workspace_root: []const u8) !output_contracts.HooksSummary {
    if (comptime !experiment_build.included) {
        return .{ .enabled = false, .count = 0, .trusted = 0, .waiting = 0, .disabled = 0, .trust_refused = false, .problems = &.{} };
    }
    const all = try commands.list(arena, home, workspace_root);
    var summary: output_contracts.HooksSummary = .{
        .enabled = enabled,
        .count = all.rows.len,
        .trusted = 0,
        .waiting = 0,
        .disabled = 0,
        .trust_refused = all.trust_failed != null,
        .problems = &.{},
    };
    for (all.rows) |row| switch (row.state) {
        .trusted => summary.trusted += 1,
        .new => summary.waiting += 1,
        .changed => summary.changed += 1,
        .disabled => summary.disabled += 1,
    };
    const problems = try arena.alloc(output_contracts.HookProblem, all.problems.len);
    for (all.problems, 0..) |problem, index| {
        problems[index] = .{ .file = problem.file, .where = "", .message = problem.message };
    }
    summary.problems = problems;
    return summary;
}

pub fn statusHooks(arena: Allocator, enabled: bool, home: ?[]const u8, workspace_root: []const u8) output_contracts.HooksStatus {
    if (comptime !experiment_build.included) return .not_checked;
    const home_path = home orelse {
        debug_trace.logf("hooks", "status did not read the hooks: no home folder", .{});
        return .unavailable;
    };
    const summary = loadSummary(arena, enabled, home_path, workspace_root) catch |err| {
        debug_trace.logf("hooks", "status did not read the hooks: {s}", .{@errorName(err)});
        return .unavailable;
    };
    return .{ .summary = summary };
}

/// Reads one old run-log line for the decoder fuzz target. Null when the line is not a JSON object
/// with every field the old log wrote.
pub fn parseHookLogLine(arena: Allocator, line: []const u8) !?output_contracts.HookLogEntry {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    return readHookLogEntry(parsed.object) catch null;
}

const LogFieldError = error{MalformedLogField};

fn readHookLogEntry(object: std.json.ObjectMap) LogFieldError!output_contracts.HookLogEntry {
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
    };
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

test "fx's own agent is refused changing verbs before the home or any file is read" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    const ctx: Context = .{
        .gpa = std.testing.allocator,
        .out = &out.writer,
        .err = &err.writer,
        .home = null,
        .workspace_root = "",
        .hooks_enabled = false,
        .agent_is_fx = true,
    };
    const test_words = [_][]const [:0]const u8{
        &.{ "add", "added", "PreToolUse", "--tool", "shell", "--", "/bin/true" },
        &.{ "remove", "guard" },
        &.{ "trust", "--json" },
        &.{ "untrust", "--json" },
        &.{ "enable", "guard", "--json" },
        &.{ "disable", "guard", "--json" },
    };
    for (test_words) |words| {
        out.clearRetainingCapacity();
        err.clearRetainingCapacity();
        try std.testing.expectEqual(exit_failure, run(ctx, words));
        if (std.mem.eql(u8, words[words.len - 1], "--json")) {
            try std.testing.expect(std.mem.find(u8, out.written(), "\"code\":\"TrustNeedsPerson\"") != null);
            try std.testing.expectEqual(@as(usize, 0), err.written().len);
        } else {
            try std.testing.expect(std.mem.find(u8, err.written(), "needs a person") != null);
        }
        try std.testing.expect(!needsSettings(words, true));
        try std.testing.expect(needsSettings(words, false));
    }
}
