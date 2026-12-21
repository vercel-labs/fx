const std = @import("std");
const command_lex = @import("../shell_command/command_lex.zig");
const command_specs = @import("command_specs.zig");

const SlashKind = command_specs.SlashKind;
const SlashRegistry = command_specs.SlashRegistry;

pub const ParsedCommand = union(enum) {
    quit,
    clear_screen,
    new_session,
    launch_instance: []const u8,
    close_instance,
    show_agents,
    reset_session,
    resume_session,
    rename_session: []const u8,
    fork_session,
    btw: []const u8,
    help,
    login,
    logout: []const u8,
    provider,
    status,
    image: []const u8,
    images: []const u8,
    model: []const u8,
    effort: []const u8,
    permissions: []const u8,
    allowlist: []const u8,
    stats,
    usage,
    undo,
    mcp: []const u8,
    hook: []const u8,
    trust: []const u8,
    mods: []const u8,
    skills: []const u8,
    copy: []const u8,
    feedback,
    trace,
    compact,
    settings: []const u8,
    credits,
    paste,
    fast: []const u8,
    ultrafast: []const u8,
    statusline: []const u8,
    notifications: []const u8,
    theme: []const u8,
    workspace: []const u8,
    shell: []const u8,
    sandbox: []const u8,
    monitor: []const u8,
    version,
    unknown,
};

/// How a chord's slash command is carried out. `run_now` runs the real
/// command at once; it only reads state or flips a reversible setting, and
/// never touches the draft. `open_catalog` reuses the native Ctrl+P flow,
/// which lends the composer and restores the draft. `preview` writes the
/// exact command into an empty composer, and it runs only on Enter.
pub const ChordCommandRoute = enum { run_now, open_catalog, preview, refuse };

pub fn chordCommandRoute(parsed: ParsedCommand) ChordCommandRoute {
    return switch (parsed) {
        .fast, .version, .status, .stats, .usage, .help => .run_now,
        .effort => |level| if (blankArgs(level)) .preview else .run_now,
        .ultrafast => |rest| if (ultrafastReadOrToggle(rest)) .run_now else .preview,
        .model => |query| if (blankArgs(query)) .open_catalog else .preview,
        .credits, .statusline, .notifications => .preview,
        // A profile can be written by an agent. Enter on a prepared draft
        // is not authorization to run a privileged or unclassified command.
        else => .refuse,
    };
}

fn blankArgs(rest: []const u8) bool {
    return std.mem.trim(u8, rest, " \t").len == 0;
}

/// `/ultrafast` with no argument or `status` reads state; `on` and `off` flip a
/// reversible mode, as `/fast` does.
fn ultrafastReadOrToggle(rest: []const u8) bool {
    const arg = std.mem.trim(u8, rest, " \t");
    return std.ascii.eqlIgnoreCase(arg, "") or std.ascii.eqlIgnoreCase(arg, "status") or
        std.ascii.eqlIgnoreCase(arg, "on") or std.ascii.eqlIgnoreCase(arg, "off");
}

test "chord commands: read-only and reversible run now, the rest waits" {
    try std.testing.expectEqual(ChordCommandRoute.run_now, chordCommandRoute(.status));
    try std.testing.expectEqual(ChordCommandRoute.run_now, chordCommandRoute(.stats));
    try std.testing.expectEqual(ChordCommandRoute.run_now, chordCommandRoute(.usage));
    try std.testing.expectEqual(ChordCommandRoute.run_now, chordCommandRoute(.help));
    try std.testing.expectEqual(ChordCommandRoute.run_now, chordCommandRoute(.version));
    try std.testing.expectEqual(ChordCommandRoute.run_now, chordCommandRoute(.{ .fast = "" }));
    try std.testing.expectEqual(ChordCommandRoute.run_now, chordCommandRoute(.{ .effort = "low" }));
    try std.testing.expectEqual(ChordCommandRoute.run_now, chordCommandRoute(.{ .ultrafast = "status" }));
    try std.testing.expectEqual(ChordCommandRoute.preview, chordCommandRoute(.{ .effort = "  " }));
    try std.testing.expectEqual(ChordCommandRoute.preview, chordCommandRoute(.{ .ultrafast = "always" }));
}

test "chord /model with no argument reuses the native catalog, not a typed command" {
    try std.testing.expectEqual(ChordCommandRoute.open_catalog, chordCommandRoute(.{ .model = "" }));
    try std.testing.expectEqual(ChordCommandRoute.preview, chordCommandRoute(.{ .model = "gpt-5" }));
}

test "sensitive and unknown commands cannot run or become a draft from a shortcut" {
    const refused = [_]ParsedCommand{
        .{ .permissions = "ask" }, .{ .allowlist = "view" },   .{ .settings = "" },
        .{ .shell = "" },          .{ .launch_instance = "" }, .{ .workspace = "" },
        .{ .mcp = "" },            .{ .skills = "" },          .login,
        .provider,                 .quit,                      .reset_session,
        .unknown,
    };
    for (refused) |parsed| try std.testing.expectEqual(ChordCommandRoute.refuse, chordCommandRoute(parsed));
    try std.testing.expectEqual(ChordCommandRoute.preview, chordCommandRoute(.credits));
}

pub const CommandHandlers = struct {
    ctx: *anyopaque,
    quit: *const fn (ctx: *anyopaque) anyerror!void,
    clear_screen: *const fn (ctx: *anyopaque) anyerror!void,
    new_session: *const fn (ctx: *anyopaque) anyerror!void,
    launch_instance: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    close_instance: *const fn (ctx: *anyopaque) anyerror!void,
    show_agents: *const fn (ctx: *anyopaque) anyerror!void,
    reset_session: *const fn (ctx: *anyopaque) anyerror!void,
    resume_session: *const fn (ctx: *anyopaque) anyerror!void,
    fork_session: *const fn (ctx: *anyopaque) anyerror!void,
    ask_aside: *const fn (ctx: *anyopaque, question: []const u8) anyerror!void,
    show_help: *const fn (ctx: *anyopaque) anyerror!void,
    login: *const fn (ctx: *anyopaque) anyerror!void,
    logout: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    provider: *const fn (ctx: *anyopaque) anyerror!void,
    show_status: *const fn (ctx: *anyopaque) anyerror!void,
    attach_image: *const fn (ctx: *anyopaque, path: []const u8) anyerror!void,
    manage_images: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_model: *const fn (ctx: *anyopaque, query: []const u8) anyerror!void,
    handle_effort: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_permissions: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_allowlist: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    show_stats: *const fn (ctx: *anyopaque) anyerror!void,
    show_usage: *const fn (ctx: *anyopaque) anyerror!void,
    undo_last: *const fn (ctx: *anyopaque) anyerror!void,
    handle_mcp: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_hook: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    trust: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_mods: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_skills: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    copy_last: *const fn (ctx: *anyopaque, target: []const u8) anyerror!void,
    submit_feedback: *const fn (ctx: *anyopaque) anyerror!void,
    create_trace: *const fn (ctx: *anyopaque) anyerror!void,
    compact_history: *const fn (ctx: *anyopaque) anyerror!void,
    handle_settings: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    show_credits: *const fn (ctx: *anyopaque) anyerror!void,
    paste_clipboard: *const fn (ctx: *anyopaque) anyerror!void,
    handle_fast: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_ultrafast: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_statusline: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    rename_session: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_notifications: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_theme: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_workspace: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_shell: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_sandbox: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_monitor: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    show_version: *const fn (ctx: *anyopaque) anyerror!void,
    unknown: *const fn (ctx: *anyopaque, cmd: []const u8) anyerror!void,
};

/// The text after the command's name, without the blanks at its ends. `/mcp`,
/// `/hook`, and `/mods` read it as shell words, so there a blank after a `\`
/// is part of the last word and stays: `/mcp add x -- echo a\ ` gives echo
/// the argument `a `.
fn command_payload(kind: SlashKind, cmd: []const u8, prefix: []const u8) []const u8 {
    const text = cmd[prefix.len..];
    return switch (kind) {
        .mcp, .hook, .mods => command_lex.trimCommand(text),
        else => std.mem.trim(u8, text, " \t"),
    };
}

fn parsedCommand(kind: SlashKind, payload: []const u8) ParsedCommand {
    return switch (kind) {
        .quit => .quit,
        .clear_screen => .clear_screen,
        .new_session => .new_session,
        .launch_instance => .{ .launch_instance = payload },
        .close_instance => .close_instance,
        .show_agents => .show_agents,
        .reset_session => .reset_session,
        .resume_session => .resume_session,
        .rename_session => .{ .rename_session = payload },
        .fork_session => .fork_session,
        .btw => .{ .btw = payload },
        .help => .help,
        .login => .login,
        .logout => .{ .logout = payload },
        .provider => .provider,
        .status => .status,
        .images => .{ .images = payload },
        .image => .{ .image = payload },
        .model => .{ .model = payload },
        .effort => .{ .effort = payload },
        .permissions => .{ .permissions = payload },
        .allowlist => .{ .allowlist = payload },
        .stats => .stats,
        .usage => .usage,
        .undo => .undo,
        .mcp => .{ .mcp = payload },
        .hook => .{ .hook = payload },
        .trust => .{ .trust = payload },
        .mods => .{ .mods = payload },
        .skills => .{ .skills = payload },
        .copy => .{ .copy = payload },
        .feedback => .feedback,
        .trace => .trace,
        .compact => .compact,
        .settings => .{ .settings = payload },
        .credits => .credits,
        .paste => .paste,
        .fast => .{ .fast = payload },
        .ultrafast => .{ .ultrafast = payload },
        .statusline => .{ .statusline = payload },
        .notifications => .{ .notifications = payload },
        .theme => .{ .theme = payload },
        .workspace => .{ .workspace = payload },
        .shell => .{ .shell = payload },
        .sandbox => .{ .sandbox = payload },
        .monitor => .{ .monitor = payload },
        .version => .version,
    };
}

pub fn parse(registry: SlashRegistry, cmd: []const u8) ParsedCommand {
    for (registry.commands) |spec| {
        if (spec.accepts_payload) {
            if (command_specs.matchedSlashPrefix(registry, cmd, spec.kind)) |prefix| {
                return parsedCommand(spec.kind, command_payload(spec.kind, cmd, prefix));
            }
        } else if (command_specs.matchesSlashExact(registry, cmd, spec.kind)) {
            return parsedCommand(spec.kind, "");
        }
    }
    return .unknown;
}

/// The notice for a removed slash command, which names its replacement, or
/// null for any other command. `cmd` is the whole composer text.
pub fn removedSlashNotice(cmd: []const u8) ?[]const u8 {
    const end = std.mem.findScalar(u8, cmd, ' ') orelse cmd.len;
    if (std.mem.eql(u8, cmd[0..end], "/setup")) return "/setup was removed; use /provider";
    return null;
}

pub fn route(registry: SlashRegistry, handlers: *const CommandHandlers, cmd: []const u8) !void {
    switch (parse(registry, cmd)) {
        .quit => try handlers.quit(handlers.ctx),
        .clear_screen => try handlers.clear_screen(handlers.ctx),
        .new_session => try handlers.new_session(handlers.ctx),
        .launch_instance => |rest| try handlers.launch_instance(handlers.ctx, rest),
        .close_instance => try handlers.close_instance(handlers.ctx),
        .show_agents => try handlers.show_agents(handlers.ctx),
        .reset_session => try handlers.reset_session(handlers.ctx),
        .resume_session => try handlers.resume_session(handlers.ctx),
        .rename_session => |rest| try handlers.rename_session(handlers.ctx, rest),
        .fork_session => try handlers.fork_session(handlers.ctx),
        .btw => |question| try handlers.ask_aside(handlers.ctx, question),
        .help => try handlers.show_help(handlers.ctx),
        .login => try handlers.login(handlers.ctx),
        .logout => |rest| try handlers.logout(handlers.ctx, rest),
        .provider => try handlers.provider(handlers.ctx),
        .status => try handlers.show_status(handlers.ctx),
        .image => |path| try handlers.attach_image(handlers.ctx, path),
        .images => |rest| try handlers.manage_images(handlers.ctx, rest),
        .model => |query| try handlers.handle_model(handlers.ctx, query),
        .effort => |rest| try handlers.handle_effort(handlers.ctx, rest),
        .permissions => |rest| try handlers.handle_permissions(handlers.ctx, rest),
        .allowlist => |rest| try handlers.handle_allowlist(handlers.ctx, rest),
        .stats => try handlers.show_stats(handlers.ctx),
        .usage => try handlers.show_usage(handlers.ctx),
        .undo => try handlers.undo_last(handlers.ctx),
        .mcp => |rest| try handlers.handle_mcp(handlers.ctx, rest),
        .hook => |rest| try handlers.handle_hook(handlers.ctx, rest),
        .trust => |rest| try handlers.trust(handlers.ctx, rest),
        .mods => |rest| try handlers.handle_mods(handlers.ctx, rest),
        .skills => |rest| try handlers.handle_skills(handlers.ctx, rest),
        .copy => |target| try handlers.copy_last(handlers.ctx, target),
        .feedback => try handlers.submit_feedback(handlers.ctx),
        .trace => try handlers.create_trace(handlers.ctx),
        .compact => try handlers.compact_history(handlers.ctx),
        .settings => |rest| try handlers.handle_settings(handlers.ctx, rest),
        .credits => try handlers.show_credits(handlers.ctx),
        .paste => try handlers.paste_clipboard(handlers.ctx),
        .fast => |rest| try handlers.handle_fast(handlers.ctx, rest),
        .ultrafast => |rest| try handlers.handle_ultrafast(handlers.ctx, rest),
        .statusline => |rest| try handlers.handle_statusline(handlers.ctx, rest),
        .notifications => |rest| try handlers.handle_notifications(handlers.ctx, rest),
        .theme => |rest| try handlers.handle_theme(handlers.ctx, rest),
        .workspace => |rest| try handlers.handle_workspace(handlers.ctx, rest),
        .shell => |rest| try handlers.handle_shell(handlers.ctx, rest),
        .sandbox => |rest| try handlers.handle_sandbox(handlers.ctx, rest),
        .monitor => |rest| try handlers.handle_monitor(handlers.ctx, rest),
        .version => try handlers.show_version(handlers.ctx),
        .unknown => try handlers.unknown(handlers.ctx, cmd),
    }
}

fn testSlashRegistry() SlashRegistry {
    const builtin_commands = @import("../../builtins/commands.zig");
    return builtin_commands.slash_registry;
}

test "parse extracts model command payload" {
    const parsed = parse(testSlashRegistry(), "/model claude-opus");
    switch (parsed) {
        .model => |query| try std.testing.expectEqualStrings("claude-opus", query),
        else => return error.TestExpectedEqual,
    }
}

test "parse extracts an optional logout provider" {
    switch (parse(testSlashRegistry(), "/logout chatgpt")) {
        .logout => |provider| try std.testing.expectEqualStrings("chatgpt", provider),
        else => return error.TestExpectedLogoutCommand,
    }
}

test "parse rejects removed plural model command" {
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/models"));
}

test "provider arguments belong to the inline picker, not the router" {
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/provider codex"));
}

test "parse extracts allowlist command payload" {
    switch (parse(testSlashRegistry(), "/allowlist add command \"git *\"")) {
        .allowlist => |rest| try std.testing.expectEqualStrings("add command \"git *\"", rest),
        else => return error.TestExpectedEqual,
    }
}

test "parse extracts sound command payload" {
    switch (parse(testSlashRegistry(), "/sound off")) {
        .notifications => |rest| try std.testing.expectEqualStrings("off", rest),
        else => return error.TestExpectedEqual,
    }
    switch (parse(testSlashRegistry(), "/sound")) {
        .notifications => |rest| try std.testing.expectEqualStrings("", rest),
        else => return error.TestExpectedEqual,
    }
}

test "parse distinguishes new and reset lifecycle commands" {
    try std.testing.expectEqual(ParsedCommand.new_session, parse(testSlashRegistry(), "/new"));
    try std.testing.expectEqual(ParsedCommand.reset_session, parse(testSlashRegistry(), "/reset"));
}

test "parse recognizes interactive resume" {
    try std.testing.expectEqual(ParsedCommand.resume_session, parse(testSlashRegistry(), "/resume"));
}

test "parse extracts the /btw question" {
    switch (parse(testSlashRegistry(), "/btw   what does this function return? ")) {
        .btw => |question| try std.testing.expectEqualStrings("what does this function return?", question),
        else => return error.TestExpectedBtwCommand,
    }
    switch (parse(testSlashRegistry(), "/btw")) {
        .btw => |question| try std.testing.expectEqualStrings("", question),
        else => return error.TestExpectedBtwCommand,
    }
}

test "a /btw question never runs from a shortcut" {
    try std.testing.expectEqual(ChordCommandRoute.refuse, chordCommandRoute(.{ .btw = "what is this?" }));
}

test "parse recognizes fork without a payload" {
    try std.testing.expectEqual(ParsedCommand.fork_session, parse(testSlashRegistry(), "/fork"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/fork 2"));
}

test "parse recognizes logout" {
    switch (parse(testSlashRegistry(), "/logout")) {
        .unknown => return error.TestExpectedLogoutCommand,
        else => {},
    }
}

test "parse rejects removed slash commands" {
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/pr ready for review"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/issue flaky test"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/changes"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/review"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/history"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/rules"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/background"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/alias build zig build"));
}

test "parse extracts image commands" {
    switch (parse(testSlashRegistry(), "/image screenshot.png")) {
        .image => |path| try std.testing.expectEqualStrings("screenshot.png", path),
        else => return error.TestExpectedEqual,
    }
    switch (parse(testSlashRegistry(), "/img screenshot.png")) {
        .image => |path| try std.testing.expectEqualStrings("screenshot.png", path),
        else => return error.TestExpectedEqual,
    }
    switch (parse(testSlashRegistry(), "/images clear")) {
        .images => |rest| try std.testing.expectEqualStrings("clear", rest),
        else => return error.TestExpectedEqual,
    }
}

test "parse routes hook and its alias to the hook command" {
    switch (parse(testSlashRegistry(), "/hook")) {
        .hook => |rest| try std.testing.expectEqualStrings("", rest),
        else => return error.TestExpectedEqual,
    }
    switch (parse(testSlashRegistry(), "/hooks trust lint")) {
        .hook => |rest| try std.testing.expectEqualStrings("trust lint", rest),
        else => return error.TestExpectedEqual,
    }
}

test "parse extracts mcp command payload" {
    switch (parse(testSlashRegistry(), "/mcp add everything npx -y @modelcontextprotocol/server-everything")) {
        .mcp => |rest| try std.testing.expectEqualStrings("add everything npx -y @modelcontextprotocol/server-everything", rest),
        else => return error.TestExpectedEqual,
    }
}

test "parse keeps a blank after a backslash at the end of a payload that is read as shell words" {
    const Case = struct { text: []const u8, payload: []const u8 };
    for ([_]Case{
        // `/mcp`, `/hook`, and `/mods` read their payload as shell words, so `a\ ` is the word `a `.
        .{ .text = "/mcp add x -- echo a\\ ", .payload = "add x -- echo a\\ " },
        .{ .text = "/hook show guard\\ ", .payload = "show guard\\ " },
        .{ .text = "/mods show m\\\t", .payload = "show m\\\t" },
        // A blank that no `\` escapes still goes, and so does one after an escaped `\`.
        .{ .text = "/mcp list  \t", .payload = "list" },
        .{ .text = "/hooks   trust lint ", .payload = "trust lint" },
        .{ .text = "/mods show m\\\\ ", .payload = "show m\\\\" },
    }) |case| {
        const payload = switch (parse(testSlashRegistry(), case.text)) {
            .mcp, .hook, .mods => |rest| rest,
            else => return error.TestExpectedEqual,
        };
        std.testing.expectEqualStrings(case.payload, payload) catch |err| {
            std.debug.print("command: {s}\n", .{case.text});
            return err;
        };
    }
    // Other payloads are text, not shell words, and keep their old trim.
    switch (parse(testSlashRegistry(), "/images clear\\ ")) {
        .images => |rest| try std.testing.expectEqualStrings("clear\\", rest),
        else => return error.TestExpectedEqual,
    }
}

test "parse recognizes exact no-payload commands" {
    try std.testing.expectEqual(ParsedCommand.feedback, parse(testSlashRegistry(), "/feedback"));
    try std.testing.expectEqual(ParsedCommand.trace, parse(testSlashRegistry(), "/trace"));
    try std.testing.expectEqual(ParsedCommand.compact, parse(testSlashRegistry(), "/compact"));
    try std.testing.expectEqual(ParsedCommand.credits, parse(testSlashRegistry(), "/credits"));
    try std.testing.expectEqual(ParsedCommand.credits, parse(testSlashRegistry(), "/balance"));
    try std.testing.expectEqual(ParsedCommand.paste, parse(testSlashRegistry(), "/paste"));
    try std.testing.expectEqual(ParsedCommand.version, parse(testSlashRegistry(), "/version"));
}

test "parse extracts fast command payload" {
    switch (parse(testSlashRegistry(), "/fast")) {
        .fast => |rest| try std.testing.expectEqualStrings("", rest),
        else => return error.TestExpectedEqual,
    }
    switch (parse(testSlashRegistry(), "/fast off")) {
        .fast => |rest| try std.testing.expectEqualStrings("off", rest),
        else => return error.TestExpectedEqual,
    }
}

test "parse extracts ultrafast command payload" {
    switch (parse(testSlashRegistry(), "/ultrafast")) {
        .ultrafast => |rest| try std.testing.expectEqualStrings("", rest),
        else => return error.TestExpectedEqual,
    }
    switch (parse(testSlashRegistry(), "/ultrafast status")) {
        .ultrafast => |rest| try std.testing.expectEqualStrings("status", rest),
        else => return error.TestExpectedEqual,
    }
}

test "parse extracts settings command payload" {
    switch (parse(testSlashRegistry(), "/settings")) {
        .settings => |rest| try std.testing.expectEqualStrings("", rest),
        else => return error.TestExpectedEqual,
    }
    switch (parse(testSlashRegistry(), "/settings foo")) {
        .settings => |rest| try std.testing.expectEqualStrings("foo", rest),
        else => return error.TestExpectedEqual,
    }
    switch (parse(testSlashRegistry(), "/settings foo bar")) {
        .settings => |rest| try std.testing.expectEqualStrings("foo bar", rest),
        else => return error.TestExpectedEqual,
    }
}

test "parse treats unknown and malformed command inputs as unknown" {
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/wat"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/output"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/output quiet"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/task"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/tasks"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/subagents"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "hello"));
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), " /model claude-opus"));
}

test "parse tolerates trailing whitespace on exact-match commands" {
    try std.testing.expectEqual(ParsedCommand.quit, parse(testSlashRegistry(), "/exit "));
    try std.testing.expectEqual(ParsedCommand.quit, parse(testSlashRegistry(), "/quit  "));
    try std.testing.expectEqual(ParsedCommand.quit, parse(testSlashRegistry(), "/exit \t"));
    try std.testing.expectEqual(ParsedCommand.help, parse(testSlashRegistry(), "/help "));
    try std.testing.expectEqual(ParsedCommand.clear_screen, parse(testSlashRegistry(), "/clear\t"));
}

test "parse returns empty payload for bare prefix commands" {
    switch (parse(testSlashRegistry(), "/model")) {
        .model => |query| try std.testing.expectEqualStrings("", query),
        else => return error.TestExpectedEqual,
    }
    switch (parse(testSlashRegistry(), "/mcp")) {
        .mcp => |rest| try std.testing.expectEqualStrings("", rest),
        else => return error.TestExpectedEqual,
    }
    switch (parse(testSlashRegistry(), "/allowlist")) {
        .allowlist => |rest| try std.testing.expectEqualStrings("", rest),
        else => return error.TestExpectedEqual,
    }
    switch (parse(testSlashRegistry(), "/skills")) {
        .skills => |rest| try std.testing.expectEqualStrings("", rest),
        else => return error.TestExpectedEqual,
    }
}

test "parse trims only spaces and tabs around payload" {
    switch (parse(testSlashRegistry(), "/model \t claude-opus \t")) {
        .model => |query| try std.testing.expectEqualStrings("claude-opus", query),
        else => return error.TestExpectedEqual,
    }
}

fn parsedIsUnknown(parsed: ParsedCommand) bool {
    return switch (parsed) {
        .unknown => true,
        else => false,
    };
}

test "parse covers every registered slash command token and alias" {
    const registry = testSlashRegistry();
    for (registry.commands) |spec| {
        try std.testing.expect(!parsedIsUnknown(parse(registry, registry.commandText(spec))));
        var aliases: command_specs.PackedWordIter = .{ .bytes = registry.aliasesBytes(spec) };
        while (aliases.next()) |alias| {
            try std.testing.expect(!parsedIsUnknown(parse(registry, alias)));
        }
    }
}

test "parse payload acceptance follows slash spec metadata" {
    const registry = testSlashRegistry();
    var buf: [128]u8 = undefined;
    for (registry.commands) |spec| {
        const command_with_payload = try std.mem.print(&buf, "{s} sample", .{registry.commandText(spec)});
        const parsed = parse(registry, command_with_payload);
        if (spec.accepts_payload) {
            try std.testing.expect(!parsedIsUnknown(parsed));
        } else {
            try std.testing.expect(parsedIsUnknown(parsed));
        }
    }
}

const TestContext = struct {
    called: []const u8 = "",
    payload: []const u8 = "",
};

fn testContext(ctx: *anyopaque) *TestContext {
    return @ptrCast(@alignCast(ctx));
}

fn unexpectedNoPayload(ctx: *anyopaque) anyerror!void {
    _ = ctx;
    return error.UnexpectedCallback;
}

fn unexpectedPayload(ctx: *anyopaque, value: []const u8) anyerror!void {
    _ = ctx;
    _ = value;
    return error.UnexpectedCallback;
}

fn recordShell(ctx: *anyopaque, value: []const u8) anyerror!void {
    testContext(ctx).called = "shell";
    testContext(ctx).payload = value;
}

fn recordCopy(ctx: *anyopaque, value: []const u8) anyerror!void {
    testContext(ctx).called = "copy";
    testContext(ctx).payload = value;
}

fn recordResumeSession(ctx: *anyopaque) anyerror!void {
    testContext(ctx).called = "resume";
}

fn recordForkSession(ctx: *anyopaque) anyerror!void {
    testContext(ctx).called = "fork";
}

fn recordAskAside(ctx: *anyopaque, value: []const u8) anyerror!void {
    testContext(ctx).called = "btw";
    testContext(ctx).payload = value;
}

fn recordModel(ctx: *anyopaque, value: []const u8) anyerror!void {
    const test_context = testContext(ctx);
    test_context.called = "model";
    test_context.payload = value;
}

fn recordAllowlist(ctx: *anyopaque, value: []const u8) anyerror!void {
    const test_context = testContext(ctx);
    test_context.called = "allowlist";
    test_context.payload = value;
}

fn recordSettings(ctx: *anyopaque, value: []const u8) anyerror!void {
    const test_context = testContext(ctx);
    test_context.called = "settings";
    test_context.payload = value;
}

fn recordNotifications(ctx: *anyopaque, value: []const u8) anyerror!void {
    const test_context = testContext(ctx);
    test_context.called = "notifications";
    test_context.payload = value;
}

fn recordTheme(ctx: *anyopaque, value: []const u8) anyerror!void {
    const test_context = testContext(ctx);
    test_context.called = "theme";
    test_context.payload = value;
}

fn recordUnknown(ctx: *anyopaque, value: []const u8) anyerror!void {
    const test_context = testContext(ctx);
    test_context.called = "unknown";
    test_context.payload = value;
}

fn failStatus(ctx: *anyopaque) anyerror!void {
    _ = ctx;
    return error.TestRouteFailure;
}

fn testHandlers(ctx: *TestContext) CommandHandlers {
    return .{
        .ctx = ctx,
        .quit = unexpectedNoPayload,
        .clear_screen = unexpectedNoPayload,
        .new_session = unexpectedNoPayload,
        .launch_instance = unexpectedPayload,
        .close_instance = unexpectedNoPayload,
        .show_agents = unexpectedNoPayload,
        .reset_session = unexpectedNoPayload,
        .resume_session = unexpectedNoPayload,
        .fork_session = unexpectedNoPayload,
        .ask_aside = unexpectedPayload,
        .show_help = unexpectedNoPayload,
        .login = unexpectedNoPayload,
        .logout = unexpectedPayload,
        .provider = unexpectedNoPayload,
        .show_status = unexpectedNoPayload,
        .attach_image = unexpectedPayload,
        .manage_images = unexpectedPayload,
        .handle_model = unexpectedPayload,
        .handle_effort = unexpectedPayload,
        .handle_permissions = unexpectedPayload,
        .handle_allowlist = unexpectedPayload,
        .show_stats = unexpectedNoPayload,
        .show_usage = unexpectedNoPayload,
        .undo_last = unexpectedNoPayload,
        .handle_mcp = unexpectedPayload,
        .handle_hook = unexpectedPayload,
        .trust = unexpectedPayload,
        .handle_mods = unexpectedPayload,
        .handle_skills = unexpectedPayload,
        .copy_last = unexpectedPayload,
        .submit_feedback = unexpectedNoPayload,
        .create_trace = unexpectedNoPayload,
        .compact_history = unexpectedNoPayload,
        .handle_settings = unexpectedPayload,
        .show_credits = unexpectedNoPayload,
        .paste_clipboard = unexpectedNoPayload,
        .handle_fast = unexpectedPayload,
        .handle_ultrafast = unexpectedPayload,
        .handle_statusline = unexpectedPayload,
        .rename_session = unexpectedPayload,
        .handle_notifications = unexpectedPayload,
        .handle_theme = unexpectedPayload,
        .handle_workspace = unexpectedPayload,
        .handle_shell = unexpectedPayload,
        .handle_sandbox = unexpectedPayload,
        .handle_monitor = unexpectedPayload,
        .show_version = unexpectedNoPayload,
        .unknown = unexpectedPayload,
    };
}

test "route passes shell payload" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.handle_shell = recordShell;

    try route(testSlashRegistry(), &handlers, "/shell reload");

    try std.testing.expectEqualStrings("shell", ctx.called);
    try std.testing.expectEqualStrings("reload", ctx.payload);
}

fn recordSandbox(ctx: *anyopaque, value: []const u8) anyerror!void {
    const test_context = testContext(ctx);
    test_context.called = "sandbox";
    test_context.payload = value;
}

test "route passes sandbox setup payload" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.handle_sandbox = recordSandbox;

    try route(testSlashRegistry(), &handlers, "/sandbox setup");

    try std.testing.expectEqualStrings("sandbox", ctx.called);
    try std.testing.expectEqualStrings("setup", ctx.payload);
}

test "route passes an empty sandbox payload when no word follows" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.handle_sandbox = recordSandbox;

    try route(testSlashRegistry(), &handlers, "/sandbox");

    try std.testing.expectEqualStrings("sandbox", ctx.called);
    try std.testing.expectEqualStrings("", ctx.payload);
}

test "route passes an unknown sandbox word to the handler for its usage notice" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.handle_sandbox = recordSandbox;

    try route(testSlashRegistry(), &handlers, "/sandbox other");

    try std.testing.expectEqualStrings("sandbox", ctx.called);
    try std.testing.expectEqualStrings("other", ctx.payload);
}

test "removed /setup names /provider, and other commands get no removed notice" {
    try std.testing.expectEqualStrings("/setup was removed; use /provider", removedSlashNotice("/setup").?);
    try std.testing.expectEqualStrings("/setup was removed; use /provider", removedSlashNotice("/setup extra").?);
    try std.testing.expect(removedSlashNotice("/provider") == null);
    try std.testing.expect(removedSlashNotice("/setupx") == null);
}

test "copy parses and routes its target" {
    for ([_]struct { cmd: []const u8, target: []const u8 }{
        .{ .cmd = "/copy", .target = "" },
        .{ .cmd = "/copy \t", .target = "" },
        .{ .cmd = "/copy all", .target = "all" },
        .{ .cmd = "/copy  code_example \t", .target = "code_example" },
    }) |case| {
        switch (parse(testSlashRegistry(), case.cmd)) {
            .copy => |target| try std.testing.expectEqualStrings(case.target, target),
            else => return error.TestExpectedEqual,
        }
        var ctx: TestContext = .{};
        var handlers = testHandlers(&ctx);
        handlers.copy_last = recordCopy;
        try route(testSlashRegistry(), &handlers, case.cmd);
        try std.testing.expectEqualStrings("copy", ctx.called);
        try std.testing.expectEqualStrings(case.target, ctx.payload);
    }
    try std.testing.expectEqual(ParsedCommand.unknown, parse(testSlashRegistry(), "/copycat"));
}

test "route calls interactive resume handler" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.resume_session = recordResumeSession;

    try route(testSlashRegistry(), &handlers, "/resume");

    try std.testing.expectEqualStrings("resume", ctx.called);
}

test "route calls fork handler" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.fork_session = recordForkSession;

    try route(testSlashRegistry(), &handlers, "/fork");

    try std.testing.expectEqualStrings("fork", ctx.called);
}

test "route calls the /btw handler with the question" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.ask_aside = recordAskAside;

    try route(testSlashRegistry(), &handlers, "/btw is this cached?");

    try std.testing.expectEqualStrings("btw", ctx.called);
    try std.testing.expectEqualStrings("is this cached?", ctx.payload);
}

test "route forwards borrowed payload slice" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.handle_model = recordModel;
    const cmd = "/model claude-opus";

    try route(testSlashRegistry(), &handlers, cmd);

    try std.testing.expectEqualStrings("model", ctx.called);
    try std.testing.expectEqualStrings("claude-opus", ctx.payload);
    try std.testing.expect(ctx.payload.ptr == cmd["/model ".len..].ptr);
}

test "route forwards allowlist payload" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.handle_allowlist = recordAllowlist;
    const cmd = "/allowlist add tool read_file";

    try route(testSlashRegistry(), &handlers, cmd);

    try std.testing.expectEqualStrings("allowlist", ctx.called);
    try std.testing.expectEqualStrings("add tool read_file", ctx.payload);
}

test "route forwards settings payload" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.handle_settings = recordSettings;
    const cmd = "/settings foo bar";

    try route(testSlashRegistry(), &handlers, cmd);

    try std.testing.expectEqualStrings("settings", ctx.called);
    try std.testing.expectEqualStrings("foo bar", ctx.payload);
}

test "route forwards notifications payload" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.handle_notifications = recordNotifications;
    const cmd = "/sound off";

    try route(testSlashRegistry(), &handlers, cmd);

    try std.testing.expectEqualStrings("notifications", ctx.called);
    try std.testing.expectEqualStrings("off", ctx.payload);
}

test "route forwards theme payload" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.handle_theme = recordTheme;

    try route(testSlashRegistry(), &handlers, "/theme dotmatrix");

    try std.testing.expectEqualStrings("theme", ctx.called);
    try std.testing.expectEqualStrings("dotmatrix", ctx.payload);
}

test "route sends original command string to unknown handler" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.unknown = recordUnknown;
    const cmd = " /wat untouched";

    try route(testSlashRegistry(), &handlers, cmd);

    try std.testing.expectEqualStrings("unknown", ctx.called);
    try std.testing.expectEqualStrings(cmd, ctx.payload);
    try std.testing.expect(ctx.payload.ptr == cmd.ptr);
}

test "route propagates callback errors" {
    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.show_status = failStatus;

    try std.testing.expectError(error.TestRouteFailure, route(testSlashRegistry(), &handlers, "/status"));
}

test "parse gives /trust its trimmed words, and route hands them to the trust handler" {
    for ([_][2][]const u8{ .{ "/trust", "" }, .{ "/trust ", "" }, .{ "/trust  yes ", "yes" } }) |case| {
        switch (parse(testSlashRegistry(), case[0])) {
            .trust => |rest| try std.testing.expectEqualStrings(case[1], rest),
            else => return error.TestUnexpectedResult,
        }
    }

    var ctx: TestContext = .{};
    var handlers = testHandlers(&ctx);
    handlers.trust = struct {
        fn record(raw: *anyopaque, rest: []const u8) anyerror!void {
            testContext(raw).called = "trust";
            testContext(raw).payload = rest;
        }
    }.record;

    try route(testSlashRegistry(), &handlers, "/trust yes");
    try std.testing.expectEqualStrings("trust", ctx.called);
    try std.testing.expectEqualStrings("yes", ctx.payload);
}
