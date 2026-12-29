//! The MCP verbs. `fx mcp` and `/mcp`
//! parse, run, and print through here, so both say the same things. They
//! differ only in their surface, which decides `--json`, how `login` waits,
//! and the name hints use, and in the `Hosts` they hand in.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_reader = @import("../shared/url_reader.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const json_depth = @import("../shared/json_depth.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const config_runtime = @import("../config/config_runtime.zig");
const project_config = @import("../mcp/project_config.zig");
const workspace_config = @import("../mcp/workspace_config.zig");
pub const formatChangedServer = project_config.formatChangedServer;
const config_mod = @import("config.zig");
pub const commandLine = config_mod.commandLine;
const config_file = @import("config_file.zig");
const credentials = @import("credentials.zig");
const kept_sign_outs = @import("kept_sign_outs.zig");
const secret = @import("../auth/secret.zig");
const auth_oauth = @import("../auth/oauth.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const pending_revocation = @import("../auth/pending_revocation.zig");
const slack = @import("slack.zig");
const login_words = @import("login_words.zig");
const status_words = @import("status_words.zig");
const menu = @import("menu.zig");
const runtime_mod = @import("runtime.zig");
const owner_client = @import("owner_client.zig");
const mcp_call_client = @import("mcp_call_client.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const login_flow = @import("../auth/login_flow.zig");
const output_contracts = @import("../output/output_contracts.zig");
const Host = @import("host.zig").Host;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const cli_flags = @import("../cli/cli_flags.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const settings_messages = @import("../cli/settings_messages.zig");
const Status = runtime_mod.Status;
pub const Notify = runtime_mod.Notify;

pub const Surface = enum {
    cli,
    shell,

    fn prog(s: Surface) []const u8 {
        return switch (s) {
            .cli => "fx mcp",
            .shell => "/mcp",
        };
    }

    /// `prog` after its article, as said aloud: "an fx mcp", "a /mcp".
    fn progWithArticle(s: Surface) []const u8 {
        return switch (s) {
            .cli => "an fx mcp",
            .shell => "a /mcp",
        };
    }
};

pub const Verb = enum { list, show, add, remove, login, logout, approve, reject, call };
const verb_names = names: {
    var names: [@typeInfo(Verb).@"enum".field_names.len][]const u8 = undefined;
    for (@typeInfo(Verb).@"enum".field_names, &names) |name, *slot| slot.* = name;
    const final = names;
    break :names final;
};

pub const Command = union(enum) {
    help: ?Verb,
    list: struct { json: bool = false },
    show: struct { name: []const u8, json: bool = false },
    /// `login`: sign in to a new HTTP server that needs a login.
    add: struct { name: []const u8, file: config_file.File, entry: config_file.Entry, login: bool = true },
    remove: struct { name: []const u8, file: ?config_file.File },
    login: struct { name: []const u8, browser: bool },
    logout: []const u8,
    /// Null approves every project server.
    approve: struct { name: ?[]const u8, expected: u64 = 0 },
    reject: []const u8,
    call: mcp_call_client.Command,
};

pub const Parsed = union(enum) {
    command: Command,
    /// A usage mistake: `message`, then the verb's usage; exit 2.
    usage: struct { verb: ?Verb, message: []const u8 },
    /// A verb v1 had: where it went; exit 2.
    moved: []const u8,
};

/// Reads the arguments after `fx mcp` or `/mcp`. Slices point into `args`
/// or `arena`.
pub fn parse(arena: Allocator, surface: Surface, args: []const []const u8) Allocator.Error!Parsed {
    const p = surface.prog();
    if (args.len == 0 or isHelp(args[0]) or std.mem.eql(u8, args[0], "help")) return .{ .command = .{ .help = null } };
    const verb = std.meta.stringToEnum(Verb, args[0]) orelse {
        const old = args[0];
        if (std.mem.eql(u8, old, "auth")) return moved(arena, "{s} auth is now {s} login NAME.", .{ p, p });
        if (std.mem.eql(u8, old, "trust")) return moved(arena, "{s} trust is now {s} approve NAME and {s} reject NAME.", .{ p, p, p });
        if (std.mem.eql(u8, old, "path")) return moved(arena, "{s} path is gone: {s} list shows each server's file.", .{ p, p });
        if (std.mem.eql(u8, old, "reload")) return moved(arena, "{s} reload is gone: fx loads MCP config changes at your next prompt or /mcp command.", .{p});
        if (std.mem.eql(u8, old, "resource") or std.mem.eql(u8, old, "prompt"))
            return moved(arena, "{s} {s} is gone: fx doesn't support MCP resources and prompts yet.", .{ p, old });
        const command = surface.progWithArticle();
        const shown_old = (try text_utils.encodeTerminalSafe(arena, old, std.math.maxInt(usize))).bytes;
        if (settings_messages.closest(old, &verb_names)) |near|
            return usage(arena, null, "'{s}' isn't {s} command; did you mean {s}?", .{ shown_old, command, near });
        return usage(arena, null, "'{s}' isn't {s} command.", .{ shown_old, command });
    };

    // Flags come before `--`; everything after it is a stdio server's command.
    const rest = args[1..];
    const dash = for (rest, 0..) |a, k| {
        if (std.mem.eql(u8, a, "--")) break k;
    } else rest.len;
    for (rest[0..dash]) |a| if (isHelp(a)) return .{ .command = .{ .help = verb } };

    // The shared parser reads arguments as the CLI receives them.
    const words = try arena.alloc([:0]const u8, dash);
    for (rest[0..dash], words) |a, *word| word.* = try arena.dupeSentinel(u8, a, 0);
    const flags = verbFlags(verb, surface);
    var parser: cli_flags.Parser = .init(flags.docs, words);
    var names: std.ArrayList([]const u8) = .empty;
    var pairs: std.ArrayList(config_file.Pair) = .empty;
    var pair_flag: ?Flag = null;
    var json = false;
    var project = false;
    var profile = false;
    var all = false;
    var no_browser = false;
    var no_login = false;
    while (true) {
        const item = parser.next() catch {
            var text: Writer.Allocating = .init(arena);
            parser.failure.?.write(&text.writer) catch return error.OutOfMemory;
            return usage(arena, verb, "{s} {s}: {s}", .{ p, @tagName(verb), text.written() });
        } orelse break;
        const match = switch (item) {
            .positional => |word| {
                try names.append(arena, word);
                continue;
            },
            .option => |match| match,
        };
        switch (flags.ids[match.index]) {
            .connect => return moved(arena, "{s} list --connect is now {s} show NAME.", .{ p, p }),
            .json => json = true,
            .project => project = true,
            .global => profile = true,
            .profile => unreachable,
            .all => all = true,
            .no_browser => no_browser = true,
            .no_login => no_login = true,
            .env, .header => |id| {
                if (pair_flag) |f| if (f != id) return usage(arena, verb, "--env is for stdio servers and --header for HTTP ones.", .{});
                pair_flag = id;
                const kv = match.value.?;
                const eq = std.mem.findScalar(u8, kv, '=') orelse 0;
                if (eq == 0) return usage(arena, verb, "--{s} needs KEY=VALUE.", .{@tagName(id)});
                try pairs.append(arena, .{ .key = kv[0..eq], .value = kv[eq + 1 ..] });
            },
        }
    }
    if (dash < rest.len and verb != .add) return usage(arena, verb, "{s} {s} takes no command after --.", .{ p, @tagName(verb) });
    const n = names.items;

    switch (verb) {
        .list => {
            if (n.len > 0) return usage(arena, verb, "{s} list takes no server name.", .{p});
            return .{ .command = .{ .list = .{ .json = json } } };
        },
        .add => {
            if (n.len == 0) return usage(arena, verb, "{s} add needs a NAME.", .{p});
            const name = n[0];
            if (!isValidServerName(name)) {
                if (project_config.serverNameReadsAsOption(name))
                    return usage(arena, verb, "'{s}' can't be a server name: it can't start with '-'.", .{name});
                return usage(arena, verb, "'{s}' can't be a server name: use letters, digits, '-' and '_'.", .{name});
            }
            if (project and profile) return usage(arena, verb, "Use --project or --global, not both.", .{});
            const file: config_file.File = if (project) .project else .profile;
            if (dash < rest.len) {
                if (n.len > 1) return usage(arena, verb, "{s} add takes a URL or a command after --, not both.", .{p});
                const command = rest[dash + 1 ..];
                if (command.len == 0) return usage(arena, verb, "{s} add needs a command after --.", .{p});
                if (pair_flag == .header) return usage(arena, verb, "--header is for HTTP servers; use --env for a command.", .{});
                return .{ .command = .{ .add = .{ .name = name, .file = file, .entry = .{ .stdio = .{ .command = command[0], .args = command[1..], .env = pairs.items } } } } };
            }
            // fx knows Slack's address, as `add slack` did before.
            const url = if (n.len == 1 and std.mem.eql(u8, name, "slack")) slack.server_url else url: {
                if (n.len != 2) return usage(arena, verb, "{s} add needs a URL, or -- and a command.", .{p});
                break :url n[1];
            };
            if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://"))
                return usage(arena, verb, "'{s}' isn't a URL. A stdio server's command goes after --.", .{try maskTarget(arena, false, url)});
            if (pair_flag == .env) return usage(arena, verb, "--env is for stdio servers; use --header for HTTP.", .{});
            return .{ .command = .{ .add = .{ .name = name, .file = file, .entry = .{ .http = .{ .url = url, .headers = pairs.items } }, .login = !no_login } } };
        },
        .call => {
            if (surface == .shell) return usage(arena, verb, "/mcp call runs only in a command that fx's shell tool runs: fx mcp call TOOL [JSON].", .{});
            if (n.len == 0) return usage(arena, verb, "{s} call needs a TOOL, or list, search, or help.", .{p});
            const first = n[0];
            const rest_names = n[1..];
            if (std.mem.eql(u8, first, "list") or std.mem.eql(u8, first, "help")) {
                if (rest_names.len != 1 or rest_names[0].len == 0) {
                    return usage(arena, verb, "{s} call {s} needs one {s}.", .{ p, first, if (first[0] == 'l') "server NAME" else "TOOL" });
                }
                return .{ .command = .{ .call = if (first[0] == 'l') .{ .list = rest_names[0] } else .{ .help = rest_names[0] } } };
            }
            if (std.mem.eql(u8, first, "search")) {
                const query = std.mem.trim(u8, try std.mem.join(arena, " ", rest_names), " ");
                if (query.len == 0) return usage(arena, verb, "{s} call search needs a QUERY.", .{p});
                return .{ .command = .{ .call = .{ .search = query } } };
            }
            if (n.len > 2) return usage(arena, verb, "{s} call needs a TOOL and at most one JSON argument.", .{p});
            return .{ .command = .{ .call = .{ .call = .{ .tool = first, .arguments = if (n.len == 2) n[1] else null } } } };
        },
        .approve => {
            if (all and n.len > 0) return usage(arena, verb, "{s} approve takes a NAME or --all, not both.", .{p});
            if (all) return .{ .command = .{ .approve = .{ .name = null } } };
        },
        else => {},
    }
    if (n.len != 1) return usage(arena, verb, "{s} {s} needs one server NAME.", .{ p, @tagName(verb) });
    const name = n[0];
    return .{ .command = switch (verb) {
        .show => .{ .show = .{ .name = name, .json = json } },
        .remove => blk: {
            if (project and profile) return usage(arena, verb, "Use --project or --global, not both.", .{});
            break :blk .{ .remove = .{ .name = name, .file = if (project) .project else if (profile) .profile else null } };
        },
        .login => .{ .login = .{ .name = name, .browser = !no_browser } },
        .logout => .{ .logout = name },
        .approve => .{ .approve = .{ .name = name } },
        .reject => .{ .reject = name },
        .list, .add, .call => unreachable,
    } };
}

fn isHelp(a: []const u8) bool {
    return std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help");
}

const Flag = enum { json, connect, global, profile, project, env, header, no_browser, no_login, all };

// Each verb's flags, from the lists `fx mcp --help` and shell completion
// show. `--global` picks ~/.fx/mcp.json.
const scope_options = builtin_commands.mcp_scope_options;
const list_cli_options = builtin_commands.mcp_list_options;
const list_shell_options = builtin_commands.mcp_list_shell_options;
const show_cli_options = builtin_commands.mcp_show_options;
const add_options = builtin_commands.mcp_add_options;
const login_options = builtin_commands.mcp_login_options;
const approve_options = builtin_commands.mcp_approve_options;

const VerbFlags = struct { docs: command_specs.PackedOptionList, ids: []const Flag };

fn verbFlagsFor(comptime docs: command_specs.PackedOptionList) VerbFlags {
    const ids = comptime ids: {
        var ids: [docs.items.len]Flag = undefined;
        for (0..docs.items.len) |i| {
            // `--no-browser` is `.no_browser`.
            const name = cli_flags.flagName(docs.flag(i))[2..];
            var field: [name.len]u8 = undefined;
            for (name, &field) |c, *f| f.* = if (c == '-') '_' else c;
            const final = field;
            ids[i] = @field(Flag, &final);
        }
        break :ids ids;
    };
    return .{ .docs = docs, .ids = &ids };
}

/// The flags `verb` takes on `surface`: `--json` only on the CLI.
fn verbFlags(verb: Verb, surface: Surface) VerbFlags {
    return switch (verb) {
        .list => if (surface == .cli) verbFlagsFor(list_cli_options) else verbFlagsFor(list_shell_options),
        .show => if (surface == .cli) verbFlagsFor(show_cli_options) else verbFlagsFor(.empty),
        .add => verbFlagsFor(add_options),
        .remove => verbFlagsFor(scope_options),
        .login => verbFlagsFor(login_options),
        .approve => verbFlagsFor(approve_options),
        .logout, .reject, .call => verbFlagsFor(.empty),
    };
}

inline fn moved(arena: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!Parsed {
    return .{ .moved = try fmt_rt.allocPrint(arena, fmt, args) };
}

inline fn usage(arena: Allocator, verb: ?Verb, comptime fmt: []const u8, args: anytype) Allocator.Error!Parsed {
    return .{ .usage = .{ .verb = verb, .message = try fmt_rt.allocPrint(arena, fmt, args) } };
}

const JsonOut = struct {
    w: *Writer,
    first: bool = true,

    noinline fn beginObj(self: *JsonOut) !void {
        try self.w.writeByte('{');
        self.first = true;
    }

    noinline fn endObj(self: *JsonOut) !void {
        try self.w.writeByte('}');
        self.first = false;
    }

    noinline fn key(self: *JsonOut, name: []const u8) !void {
        if (!self.first) try self.w.writeByte(',');
        self.first = false;
        try self.w.writeByte('"');
        try self.w.writeAll(name);
        try self.w.writeAll("\":");
    }

    noinline fn writeJsonString(w: *Writer, value: []const u8) !void {
        var jw: std.json.Stringify = .{ .writer = w };
        try jw.write(value);
    }

    noinline fn str(self: *JsonOut, name: []const u8, value: []const u8) !void {
        try self.key(name);
        try writeJsonString(self.w, value);
    }

    noinline fn optStr(self: *JsonOut, name: []const u8, value: ?[]const u8) !void {
        try self.key(name);
        if (value) |v| try writeJsonString(self.w, v) else try self.w.writeAll("null");
    }

    noinline fn optUint(self: *JsonOut, name: []const u8, value: ?u64) !void {
        try self.key(name);
        if (value) |v| try fmt_rt.print(self.w, "{d}", .{v}) else try self.w.writeAll("null");
    }
};

const overview = [_][2][]const u8{
    .{ "list", "Configured servers; starts none" },
    .{ "show NAME", "Connect to NAME: status, version, tools" },
    .{ "add NAME URL", "Add an HTTP server" },
    .{ "add NAME -- CMD [ARGS...]", "Add a stdio server" },
    .{ "add slack", "Add Slack's server" },
    .{ "remove NAME", "Remove a server and its login" },
    .{ "login NAME", "Sign in to an HTTP server" },
    .{ "logout NAME", "Sign out and delete the login" },
    .{ "approve NAME | --all", "Approve project servers from .mcp.json" },
    .{ "reject NAME", "Reject a project server" },
    .{ "call TOOL [JSON | -]", "Run an MCP tool from a command fx runs" },
    .{ "call list | search | help", "Find MCP tools and their arguments" },
};

/// The usage of one verb, or of every verb.
fn writeUsage(w: *Writer, surface: Surface, verb: ?Verb) Writer.Error!void {
    const p = surface.prog();
    const json = if (surface == .cli) " [--json]" else "";
    const v = verb orelse {
        try w.print("usage: {s} COMMAND\n\n", .{p});
        for (overview, 0..) |row, k| {
            var buffer: [48]u8 = undefined;
            const left = if (k < 2) std.mem.print(&buffer, "{s}{s}", .{ row[0], json }) catch row[0] else row[0];
            try w.print("  {s:<28}{s}\n", .{ left, row[1] });
        }
        return w.print("\nRun '{s} COMMAND -h' for a command's flags.\n", .{p});
    };
    switch (v) {
        .list => try fmt_rt.print(w, "usage: {s} list{s}\n", .{ p, json }),
        .show => try fmt_rt.print(w, "usage: {s} show NAME{s}\n", .{ p, json }),
        .add => try fmt_rt.print(w,
            \\usage: {s} add [--global | --project] [--no-login] [--header K=V]... NAME URL
            \\       {s} add [--global | --project] [--env K=V]... NAME -- COMMAND [ARGS...]
            \\       {s} add [--global | --project] [--no-login] slack
            \\  --global    Write mcp.json in the fx profile (~/.fx, or $FX_HOME), the default
            \\  --project   Write ./.mcp.json
            \\  --no-login  Don't sign in to an HTTP server that needs a login
            \\
        , .{ p, p, p }),
        .remove => try fmt_rt.print(w, "usage: {s} remove [--global | --project] NAME\n", .{p}),
        .login => try fmt_rt.print(w, "usage: {s} login [--no-browser] NAME\n  --no-browser  Print the address instead of opening it\n", .{p}),
        .logout => try fmt_rt.print(w, "usage: {s} logout NAME\n", .{p}),
        .approve => try fmt_rt.print(w, "usage: {s} approve NAME | --all\n", .{p}),
        .reject => try fmt_rt.print(w, "usage: {s} reject NAME\n", .{p}),
        .call => try fmt_rt.print(w,
            \\usage: {s} call TOOL [JSON | -]
            \\       {s} call list SERVER
            \\       {s} call search QUERY...
            \\       {s} call help TOOL
            \\  Runs the MCP tool TOOL, such as mcp_linear_list_issues, with the JSON
            \\  object of arguments, or with the object on stdin for -. Prints just
            \\  the tool's data, so a command can save it to a file or filter it.
            \\  The data comes whole, up to 16 MiB; past that none of it comes.
            \\  When stdout is not a terminal, one line on stderr gives the data's
            \\  size and shape, with the values of short fields that repeat.
            \\  list prints every tool of SERVER and search the tools that best
            \\  match QUERY, one per line: the name, a tab, and the description.
            \\  help prints the arguments TOOL takes and what it does.
            \\  Works only in a command that fx's shell tool runs, until that command
            \\  ends, also after its shell call returns. Asks permission as a
            \\  direct call of TOOL would at that moment; in an editor that asks
            \\  only during a prompt, a call that needs an answer waits up to 2
            \\  minutes for the next one. list, search, and help need no permission
            \\  and show only the tools that agent may use.
            \\  Exits 0 on success, 1 when the call fails, 2 for a usage mistake,
            \\  3 outside a command fx's shell tool runs, after that command or its
            \\  agent ends, after 2 minutes with no prompt to ask in, or against
            \\  another fx version, 4 when too many calls are running, 5 when
            \\  permission is not granted, 6 when the tool returns an error, and 7
            \\  when the tool ran and returned more than 16 MiB.
            \\
        , .{ p, p, p, p }),
    }
}

/// What the verbs need from the surface that runs them.
pub const Hosts = struct {
    context: *anyopaque,
    /// This workspace's host, or null when no server is configured. `notify`
    /// gets sign-in notices; the shell's live host already has its own.
    get: *const fn (context: *anyopaque, notify: ?runtime_mod.Notify) anyerror!?*Host,
    /// Done with a host from `get`.
    release: *const fn (context: *anyopaque, host: *Host) void,
    /// Config or trust changed, so a live host should reload.
    changed: *const fn (context: *anyopaque) void,
    /// `add` wrote an HTTP server that may need a login, for a surface whose
    /// live host loads it after `changed` and signs in once it asks for one.
    /// Null: `add` connects and signs in itself.
    sign_in_when_loaded: ?*const fn (context: *anyopaque, name: []const u8) void = null,
};

pub const Context = struct {
    /// Thread-safe.
    gpa: Allocator,
    out: *Writer,
    err: *Writer,
    surface: Surface,
    home: []const u8,
    workspace_root: []const u8,
    hosts: Hosts,
    /// Whether fx's own agent runs the verb (`AI_AGENT=fx`, read by the caller). It may not approve a project server:
    /// trust comes only from the person.
    agent_is_fx: bool,
    /// Ends a verb's wait on its server, such as when fx quits or the CLI's
    /// terminal hangs up: a `show` or an `add` still connecting, and a
    /// `logout` that waits for its revocation, which then stays kept.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// How a `login` or an `add` sends the sign-outs that earlier logouts
    /// kept (`kept_sign_outs.zig`) before it signs in, as `fx login` does,
    /// and again once it signed in, and how every `logout` sends them. Null:
    /// they wait for the next TUI start, or for an `fx mcp` command that has
    /// this.
    kept_sign_outs: ?KeptSignOutRetry = null,
};

/// Asks whether the CLI's terminal hung up. The check may look at the
/// terminal itself and record what it saw, so its context is mutable.
const HangUpProbe = struct {
    context: *anyopaque,
    check: *const fn (context: *anyopaque) bool,
};

const KeptSignOutRetry = struct {
    transport: oauth_transport.Provider,
    /// Runs before the first revocation goes out.
    notice: ?auth_oauth.BeforeRevocation = null,
    /// The CLI's terminal hang-up, which also cancels `transport`'s requests.
    /// Once it reports one, the verb ends quietly after the retry.
    hung_up: ?HangUpProbe = null,

    /// Sends those of the logins saved under `home`; one that fails stays
    /// kept for the next retry, and nothing is said, since the logout that
    /// kept it already did. Sign-outs fx dropped before it could revoke them
    /// get one line on `err`. A hang-up says nothing and ends the verb
    /// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
    fn run(retry: ?KeptSignOutRetry, alloc: Allocator, home: []const u8, err: *Writer) error{TerminalHungUp}!void {
        const r = retry orelse return;
        const outcome = kept_sign_outs.retry(alloc, home, r.transport, r.notice);
        if (outcome.revoked != 0 or outcome.failed or outcome.dropped != 0) {
            debug_trace.logf("mcp", "MCP kept sign-outs retried revoked={d} failed={} dropped={d}", .{ outcome.revoked, outcome.failed, outcome.dropped });
        }
        tellDropped(r.hung_up, outcome.dropped, err) catch {
            // Nobody heard of the dropped count, so it stays in the store for
            // the next retry to tell. With none, the store is not looked for.
            // Only a hang-up ends the verb; a line that failed on a live
            // terminal leaves it to go on.
            kept_sign_outs.endDropped(alloc, home, outcome, .not_told);
            if (hungUp(r.hung_up)) return error.TerminalHungUp;
            return;
        };
        kept_sign_outs.endDropped(alloc, home, outcome, .told);
    }

    fn hungUp(hung_up: ?HangUpProbe) bool {
        const probe = hung_up orelse return false;
        return probe.check(probe.context);
    }

    /// Tells `err` how many MCP sign-outs fx dropped before it could revoke
    /// them, and flushes it here, so a line that never reached the terminal
    /// is known before the count leaves the store. Fails when the terminal hung
    /// up, or when the line could not be written or flushed. The CLI's `err`
    /// empties its buffer before it writes, so a failed line is never written
    /// later, and the stream takes the verb's next line as before. It also
    /// drops a line without an error once the probe would see the hang-up,
    /// and the probe never forgets one, so the line reached the terminal only
    /// when the probe still sees none after the flush. A hang-up just after a
    /// line that did reach it counts as not told too: the next retry tells it
    /// again, which is better than never.
    fn tellDropped(hung_up: ?HangUpProbe, dropped: u32, err: *Writer) error{NotTold}!void {
        if (hungUp(hung_up)) return error.NotTold;
        if (dropped == 0) return;
        const notice: pending_revocation.DroppedNotice = .{ .count = dropped, .provider = "MCP" };
        err.print("fx: {f}\n", .{notice}) catch |write_err| return notTold(dropped, write_err);
        err.flush() catch |write_err| return notTold(dropped, write_err);
        if (hungUp(hung_up)) return notTold(dropped, error.TerminalHungUp);
    }

    fn notTold(dropped: u32, write_err: anyerror) error{NotTold} {
        debug_trace.logf("mcp", "dropped MCP kept sign-outs not reported, kept for the next retry count={d} err={t}", .{ dropped, write_err });
        return error.NotTold;
    }
};

const TestHangUp = struct {
    gone: bool,

    fn probe(self: *TestHangUp) HangUpProbe {
        return .{ .context = self, .check = check };
    }

    fn check(context: *anyopaque) bool {
        const self: *TestHangUp = @ptrCast(@alignCast(context));
        return self.gone;
    }
};

/// A stream that takes a line into its buffer and fails when it is flushed,
/// as the CLI's stderr does on a terminal that closed.
fn failAtFlush(_: *Writer, _: []const []const u8, _: usize) Writer.Error!usize {
    return error.WriteFailed;
}

test "the dropped MCP sign-outs are told and flushed on a working terminal, and kept back when they cannot be" {
    const line = "fx: 3 earlier MCP sign-outs were dropped before fx could revoke them; they may stay active until they expire.\n";
    var live: TestHangUp = .{ .gone = false };
    var buffer: [256]u8 = undefined;
    var told: Writer = .fixed(&buffer);
    try KeptSignOutRetry.tellDropped(live.probe(), 3, &told);
    try testing.expectEqualStrings(line, told.buffered());
    // Nothing dropped: nothing to tell, and no probe set: no hang-up to see.
    try KeptSignOutRetry.tellDropped(null, 0, &told);
    try testing.expectEqualStrings(line, told.buffered());

    // The line fits the buffer, but its flush fails.
    var held: [256]u8 = undefined;
    var closed: Writer = .{ .vtable = &.{ .drain = failAtFlush }, .buffer = &held };
    try testing.expectError(error.NotTold, KeptSignOutRetry.tellDropped(live.probe(), 3, &closed));

    // The terminal hung up: nothing is written, even with nothing dropped.
    var gone: TestHangUp = .{ .gone = true };
    var unused_buffer: [256]u8 = undefined;
    var unused: Writer = .fixed(&unused_buffer);
    try testing.expectError(error.NotTold, KeptSignOutRetry.tellDropped(gone.probe(), 3, &unused));
    try testing.expectError(error.NotTold, KeptSignOutRetry.tellDropped(gone.probe(), 0, &unused));
    try testing.expectEqual(@as(usize, 0), unused.buffered().len);
}

/// A stream whose terminal hangs up as the line is flushed, after the probe
/// looked, and that then drops the line without an error, as the CLI's stderr
/// does once its stdout watch sees the hang-up (`DepsWriter.quiet_after_watch`).
const HangUpAtFlush = struct {
    terminal: *TestHangUp,
    interface: Writer,

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *HangUpAtFlush = @alignCast(@fieldParentPtr("interface", w));
        self.terminal.gone = true;
        w.end = 0;
        var dropped: usize = 0;
        for (data[0 .. data.len - 1]) |d| dropped += d.len;
        return dropped + data[data.len - 1].len * splat;
    }
};

test "a dropped MCP sign-outs line that a hang-up drops at its flush is not told, so its count stays" {
    var terminal: TestHangUp = .{ .gone = false };
    var buffer: [256]u8 = undefined;
    var stream: HangUpAtFlush = .{ .terminal = &terminal, .interface = .{ .vtable = &.{ .drain = HangUpAtFlush.drain }, .buffer = &buffer } };
    try testing.expectError(error.NotTold, KeptSignOutRetry.tellDropped(terminal.probe(), 3, &stream.interface));
    try testing.expect(terminal.gone);
}

/// Converts a typed `/mcp` menu selection into a `Command` without re-parsing
/// the server name as command-line arguments.
pub fn menuCommand(item: menu.Run) Command {
    return switch (item.choice) {
        .login => .{ .login = .{ .name = item.server, .browser = true } },
        .logout => .{ .logout = item.server },
        .approve => .{ .approve = .{ .name = item.server, .expected = item.expected } },
        .reject => .{ .reject = item.server },
        .remove => .{ .remove = .{
            .name = item.server,
            .file = switch (item.source) {
                .profile => .profile,
                .workspace => .project,
                .acp => null,
            },
        } },
    };
}

/// Runs `fx mcp ARGS` or `/mcp ARGS` and returns the exit code: 0 for
/// success, 1 for a failure, 2 for a usage mistake. `call` has more; see
/// `mcp_call_client.exit`.
pub fn run(c: Context, args: []const []const u8) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    const code = runParsed(c, arena_state.allocator(), args) catch |err| code: {
        debug_trace.logf("mcp", "MCP verb failed args0={s} err={t}", .{ if (args.len > 0) args[0] else "", err });
        break :code reportFailure(c.err, c.surface, err);
    };
    flush(c);
    return code;
}

/// Runs a pre-typed `Command` without parsing argument words.
pub fn runCommand(c: Context, command: Command) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    const code = executeCommand(c, arena_state.allocator(), command) catch |err| code: {
        debug_trace.logf("mcp", "MCP verb failed cmd={s} err={t}", .{ @tagName(command), err });
        break :code reportFailure(c.err, c.surface, err);
    };
    flush(c);
    return code;
}

fn flush(c: Context) void {
    // Best-effort flush before returning exit code; callers inspect stream hang-up separately.
    c.out.flush() catch {};
    c.err.flush() catch {};
}

/// The exit code for a verb that failed, after saying why on `err_writer`. A
/// hang-up ends quietly, as the other CLI commands do.
fn reportFailure(err_writer: *Writer, surface: Surface, err: anyerror) u8 {
    if (err == error.TerminalHungUp) return output_contracts.terminal_hung_up_exit_code;
    // Final error-reporting path; return exit code 1 even if stderr cannot be written.
    fmt_rt.print(err_writer, "{s}: {s}\n", .{ surface.prog(), describe(err) }) catch {};
    return 1;
}

/// `fx mcp list --json` and `show --json` report a usage error as the JSON
/// other fx commands print for one, on stdout, so a script that asked for
/// JSON reads why it failed. Null when the line didn't ask for JSON.
fn jsonUsageKind(surface: Surface, verb: ?Verb, args: []const []const u8) ?[]const u8 {
    if (surface != .cli) return null;
    const kind: []const u8 = switch (verb orelse return null) {
        .list => "mcp_list",
        .show => "mcp_show",
        else => return null,
    };
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "--json")) return kind;
    }
    return null;
}

/// The CLI's JSON usage failure, with the message's `fx mcp list: ` prefix
/// dropped as the other commands drop it.
fn writeJsonUsage(w: *std.Io.Writer, kind: []const u8, prefix: []const u8, message: []const u8) !void {
    const text = if (std.mem.startsWith(u8, message, prefix)) message[prefix.len..] else message;
    var j: JsonOut = .{ .w = w };
    try j.beginObj();
    try j.str("kind", kind);
    try j.str("error", text);
    try j.str("code", "InvalidLocalSurfaceArgs");
    try j.endObj();
    try w.writeByte('\n');
}

fn runParsed(c: Context, arena: Allocator, args: []const []const u8) !u8 {
    const command = switch (try parse(arena, c.surface, args)) {
        .command => |command| command,
        .usage => |u| {
            if (jsonUsageKind(c.surface, u.verb, args)) |kind| {
                try writeJsonUsage(c.out, kind, try fmt_rt.allocPrint(arena, "{s} {s}: ", .{ c.surface.prog(), args[0] }), u.message);
                return 2;
            }
            try fmt_rt.print(c.err, "{s}\n", .{u.message});
            try writeUsage(c.err, c.surface, u.verb);
            return 2;
        },
        .moved => |message| {
            try fmt_rt.print(c.err, "{s}\n", .{message});
            return 2;
        },
    };
    return executeCommand(c, arena, command);
}

fn executeCommand(c: Context, arena: Allocator, command: Command) !u8 {
    @branchHint(.cold);
    // Trust comes only from the person, so fx's own agent cannot approve a project server, by name or with --all.
    // This is the one check for `fx mcp approve`, `/mcp approve`, and the /mcp menu's Approve, and it comes before any
    // file is read. Rejecting a server only takes trust away, so the agent may.
    if (c.agent_is_fx and command == .approve) {
        try fmt_rt.print(c.err, "{s} approve needs a person, so it does not run inside fx's own agent.\n", .{c.surface.prog()});
        return 1;
    }
    // Every verb but help and call reads or writes under `~/.fx`; call talks
    // to the running fx over its socket. The shell passes an empty home when
    // `io_mod.homeDir` has none, and a path built from it would land under
    // the current folder.
    switch (command) {
        .help, .call => {},
        else => if (!std.Io.Dir.path.isAbsolute(c.home)) return error.HomeNotSet,
    }
    return switch (command) {
        .help => |verb| {
            try writeUsage(c.out, c.surface, verb);
            return 0;
        },
        .list => |l| list(c, arena, l.json),
        .show => |s| show(c, arena, s.name, s.json),
        .add => |a| add(c, arena, a.name, a.file, a.entry, a.login),
        .remove => |r| remove(c, arena, r.name, r.file),
        .login => |l| login(c, arena, l.name, l.browser),
        .logout => |name| logout(c, arena, name),
        .approve => |a| trust(c, arena, a.name, false, a.expected),
        .reject => |name| trust(c, arena, name, true, 0),
        .call => |asked| mcp_call_client.run(arena, io_mod.getIo(), c.out, c.err, asked),
    };
}

// How fx says an MCP file is unusable, after a subject such as "it" or
// "~/.fx/mcp.json".
const not_plain_words = "isn't a plain file; replace it with one";
const link_loop_words = "is a link that loops or passes through too many links; replace it with a plain file";
const too_large_words = std.fmt.comptimePrint("is over {d} MB, the most fx reads; make it smaller", .{config_file.max_read_bytes / (1024 * 1024)});
const too_large_after_words = std.fmt.comptimePrint("written back, it would be over {d} MB, the most fx reads; make it smaller by hand first", .{config_file.max_read_bytes / (1024 * 1024)});
const too_deep_words = std.fmt.comptimePrint("is nested more than {d} levels deep; flatten it by hand first", .{json_depth.max_depth});

/// Why a write to `path` failed; a link says what it points to.
fn whyNot(arena: Allocator, err: anyerror, path: []const u8) ![]const u8 {
    switch (err) {
        error.SymLinkLoop => return "it " ++ link_loop_words,
        error.StreamTooLong => return "it " ++ too_large_words,
        else => {},
    }
    // The profile's replace refuses a link itself (DurablePathUnsafe).
    if (err != error.Linked and err != error.DurablePathUnsafe) return describe(err);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.readLinkAbsolute(io_mod.getIo(), path, &buffer) catch {
        // Not a link: a regular file with another hard link, or a special
        // file such as a fifo.
        const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch return describe(err);
        if (stat.kind != .file) return "it " ++ not_plain_words;
        return "it has another hard link, and fx edits only a plain file; edit it by hand";
    };
    const target = try safe(arena, buffer[0..n]);
    return try fmt_rt.allocPrint(arena, "it's a link to {s}, and fx edits only a plain file; edit {s} by hand", .{ target, target });
}

/// Why an edit isn't made, ending a sentence like "Couldn't add NAME to FILE: ...".
/// The reader's own words for an entry it would skip; for a misspelled key, the
/// words of the skip note, with the command to run again, so a person or an
/// agent can follow it.
fn refusalWords(arena: Allocator, refusal: config_file.Refusal) ![]const u8 {
    switch (refusal) {
        .entry => |problem| return project_config.entryProblemWords(problem),
        .misspelled => |misspelled| {
            const words = try project_config.misspelledWords(arena, misspelled);
            return fmt_rt.allocPrint(arena, "{s}, and run the command again", .{words});
        },
        .too_large => return too_large_after_words,
    }
}

/// A refusal for the trace log: a fixed word, never an entry's text.
fn refusalToken(refusal: config_file.Refusal) []const u8 {
    return switch (refusal) {
        .entry => |problem| @tagName(problem),
        .misspelled => "misspelled_key",
        .too_large => "too_large",
    };
}

/// fx's words for an error, never its name.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.Exists => "that name is already in the file; remove it first",
        error.BothKeys => "the file has both \"mcp\" and \"mcpServers\"; merge them into one",
        error.Unreadable => "the file isn't valid JSON, or repeats a key; fix it by hand first",
        error.NotAnObject => "the file's servers aren't a JSON object; fix it by hand first",
        error.TooDeep => "the file " ++ too_deep_words,
        error.HomeNotSet => io_mod.no_home_dir_reason,
        error.AccessDenied => "permission denied",
        error.DurablePathUnsafe => "an MCP config file " ++ not_plain_words,
        error.SymLinkLoop => "an MCP config file " ++ link_loop_words,
        error.StreamTooLong => "an MCP config file " ++ too_large_words,
        error.Timeout, error.LockTimeout => "another fx is changing the MCP config; try again",
        error.McpConfigInvalidJson => profile_paths.displayText("~/.fx/mcp.json isn't valid JSON"),
        error.McpConfigNotPlainFile => profile_paths.displayText("~/.fx/mcp.json " ++ not_plain_words),
        error.McpConfigLinkLoop => profile_paths.displayText("~/.fx/mcp.json " ++ link_loop_words),
        error.McpConfigTooLarge => profile_paths.displayText("~/.fx/mcp.json " ++ too_large_words),
        error.McpConfigInvalidHeaders, error.McpConfigAuthorizationHeader => profile_paths.displayText("a server in ~/.fx/mcp.json has headers fx won't send; put a token in bearer_token_env, or sign in with login"),
        else => if (isProfileConfigError(err)) profile_paths.displayText("~/.fx/mcp.json has a server entry fx can't read") else "something went wrong",
    };
}

/// fx's words for an error in ~/.fx/mcp.json itself, for a caller that would
/// otherwise print the error's name; null for any other error.
pub fn profileConfigNotice(err: anyerror) ?[]const u8 {
    return if (isProfileConfigError(err)) describe(err) else null;
}

fn isProfileConfigError(err: anyerror) bool {
    return std.mem.startsWith(u8, @errorName(err), "McpConfig");
}

const Paths = struct { profile: []const u8, project: []const u8 };

fn paths(c: Context, arena: Allocator) !Paths {
    return .{
        .profile = try profile_paths.mcpConfigPath(arena, c.home),
        .project = try std.Io.Dir.path.join(arena, &.{ c.workspace_root, ".mcp.json" }),
    };
}

fn fileLabel(file: config_file.File) []const u8 {
    return switch (file) {
        .profile => profile_paths.displayText("~/.fx/mcp.json"),
        .project => ".mcp.json",
    };
}

fn sourceFile(status: Status) config_file.File {
    return if (status.source == .workspace) .project else .profile;
}

fn list(c: Context, arena: Allocator, json: bool) !u8 {
    const host = try c.hosts.get(c.hosts.context, null);
    defer if (host) |h| c.hosts.release(c.hosts.context, h);
    // A command that names no program shows as the terminal's list shows it. The owner answers the login pick-up
    // after it, so the statuses read below hold its result.
    if (host) |h| h.runtime.checkCommands() catch |err| debug_trace.logf("mcp", "MCP commands not checked err={t}", .{err});
    // A login another fx saved since counts before statuses are read.
    if (host) |h| h.runtime.pickUpLogins() catch |err| debug_trace.logf("mcp", "MCP saved logins not checked err={t}", .{err});
    const statuses: []Status = if (host) |h| try h.runtime.statuses(arena) else try arena.alloc(Status, 0);
    if (host) |h| if (h.runtime.shareHome()) |share_home| peekOwner(arena, share_home, statuses, c.surface);
    if (host) |h| try writeNotes(c, arena, h);
    const p = try paths(c, arena);
    if (json) {
        try writeListJson(c.out, statuses, p);
        return 0;
    }
    if (statuses.len == 0) {
        try fmt_rt.print(c.out, "No MCP servers configured. Add one with: {s} add NAME URL\n", .{c.surface.prog()});
        return 0;
    }
    try writeList(c.out, arena, statuses);
    return 0;
}

/// How long `list` asks the shared owner what it runs before it shows what
/// the session knows.
const owner_peek_ms: u32 = 500;

/// Puts what the shared owner of this build runs over each shared row that
/// takes it (`takesPeek`), so `list` says what the owner knows. It starts and
/// registers nothing (`owner_client.peek`); with no owner, or no answer in
/// time, the rows stay.
fn peekOwner(arena: Allocator, share_home: []const u8, statuses: []Status, surface: Surface) void {
    var keys: std.ArrayList(@FieldType(owner_client.Peeked, "key")) = .empty;
    for (statuses) |s| if (s.share_key) |key| if (takesPeek(surface, s)) keys.append(arena, key) catch return;
    if (keys.items.len == 0) return;
    const answers = owner_client.peek(io_mod.getIo(), arena, share_home, keys.items, owner_peek_ms) catch |err| {
        debug_trace.logf("mcp", "MCP owner not asked what it runs reason={t}", .{err});
        return;
    };
    putPeeked(statuses, answers, surface);
}

/// Whether a shared row shows the owner's answer. `fx mcp list` runs in a
/// process that knows only what the owner says, so each row does. A
/// session's `/mcp list` keeps a row it knows: its tool count is the list fx
/// checked itself, which can leave out tools the owner's engine kept, as
/// `/mcp` shows it. Only a row the session knows nothing of yet takes the
/// owner's.
fn takesPeek(surface: Surface, s: Status) bool {
    return surface == .cli or (s.state == .idle and !s.tools_known);
}

/// Each row the owner holds that takes its answer (`takesPeek`) takes the
/// owner's phase and tool count.
fn putPeeked(statuses: []Status, answers: []const owner_client.Peeked, surface: Surface) void {
    for (answers) |answer| {
        if (!answer.held) continue;
        for (statuses) |*s| {
            if (!takesPeek(surface, s.*)) continue;
            const key = s.share_key orelse continue;
            if (!std.mem.eql(u8, &key, &answer.key)) continue;
            s.state = runtime_mod.State.ofPhase(answer.phase);
            s.tools = answer.tools;
            s.tools_known = answer.tools_known;
        }
    }
}

test "list shows the owner's phase and tools for each row it holds, and leaves the others" {
    const held: @FieldType(owner_client.Peeked, "key") = @splat('a');
    const free: @FieldType(owner_client.Peeked, "key") = @splat('b');
    var statuses = [_]Status{
        .{ .name = "ready-there", .source = .profile, .transport = .stdio, .state = .idle, .share_key = held },
        .{ .name = "not-held", .source = .profile, .transport = .stdio, .state = .idle, .share_key = free },
        .{ .name = "local", .source = .profile, .transport = .stdio, .state = .ready, .tools = 4, .tools_known = true },
    };
    putPeeked(&statuses, &.{
        .{ .id = 1, .key = held, .held = true, .phase = .ready, .tools = 3, .tools_known = true },
        .{ .id = 1, .key = free, .held = false },
    }, .cli);
    try std.testing.expectEqual(runtime_mod.State.ready, statuses[0].state);
    try std.testing.expectEqual(@as(usize, 3), statuses[0].tools);
    try std.testing.expect(statuses[0].tools_known);
    try std.testing.expectEqual(runtime_mod.State.idle, statuses[1].state);
    try std.testing.expect(!statuses[1].tools_known);
    try std.testing.expectEqual(runtime_mod.State.ready, statuses[2].state);
    try std.testing.expectEqual(@as(usize, 4), statuses[2].tools);
}

test "a session's /mcp list keeps the tool count it checked itself, and takes the owner's only for a row it knows nothing of" {
    const checked: @FieldType(owner_client.Peeked, "key") = @splat('a');
    const unknown: @FieldType(owner_client.Peeked, "key") = @splat('b');
    const answers = [_]owner_client.Peeked{
        .{ .id = 1, .key = checked, .held = true, .phase = .ready, .tools = 3, .tools_known = true },
        .{ .id = 1, .key = unknown, .held = true, .phase = .ready, .tools = 5, .tools_known = true },
    };
    // fx's own check left one of the owner's 3 tools out of this session's list.
    const rows = [_]Status{
        .{ .name = "checked", .source = .profile, .transport = .stdio, .state = .ready, .tools = 2, .tools_known = true, .share_key = checked },
        .{ .name = "unknown", .source = .profile, .transport = .stdio, .state = .idle, .share_key = unknown },
    };
    var in_session = rows;
    putPeeked(&in_session, &answers, .shell);
    try std.testing.expectEqual(@as(usize, 2), in_session[0].tools);
    try std.testing.expectEqual(runtime_mod.State.ready, in_session[1].state);
    try std.testing.expectEqual(@as(usize, 5), in_session[1].tools);
    try std.testing.expect(in_session[1].tools_known);

    var in_terminal = rows;
    putPeeked(&in_terminal, &answers, .cli);
    try std.testing.expectEqual(@as(usize, 3), in_terminal[0].tools);
    try std.testing.expectEqual(@as(usize, 5), in_terminal[1].tools);
}

/// Why fx left tools out of a server's list, in words: the one reason they share, or that there is more than one.
/// `show`, its JSON and the `/mcp` screen all say it this way.
fn droppedWhy(d: @FieldType(Status, "dropped")) []const u8 {
    return if (d.single()) |why| why.words() else "more than one reason";
}

/// How many tools fx left out of the server's list and why, as `show` and the `/mcp` screen say it after "left
/// out": `1 tool: a field is written twice`. Null when fx kept every tool.
pub fn droppedText(arena: Allocator, s: Status) Allocator.Error!?[]const u8 {
    const n = s.dropped.total();
    if (n == 0) return null;
    return try fmt_rt.allocPrint(arena, "{d} tool{s}: {s}", .{ n, if (n == 1) "" else "s", droppedWhy(s.dropped) });
}

/// The line `show` adds after the status when fx refused the server's tool list: the fixed reason, and, when
/// an older accepted list is still served, that it is. Nothing for a list fx accepted.
fn writeListRefusal(w: *Writer, s: Status) !void {
    const why = s.tools_error orelse return;
    const kind = if (s.tools_unavailable == 0) "refused" else "unavailable";
    if (s.tools == 0) return fmt_rt.print(w, "  tool list  {s}: {s}\n", .{ kind, why });
    try fmt_rt.print(w, "  tool list  newer list {s}: {s}. fx still uses the older list of {d} tool{s}.\n", .{ kind, why, s.tools, if (s.tools == 1) "" else "s" });
}

fn writeList(w: *Writer, arena: Allocator, statuses: []const Status) !void {
    const headers = [_][]const u8{ "NAME", "SOURCE", "TRANSPORT", "STATUS" };
    const rows = try arena.alloc([4][]const u8, statuses.len);
    var widths: [3]usize = .{ headers[0].len, headers[1].len, headers[2].len };
    for (statuses, rows) |s, *row| {
        row.* = .{ try safe(arena, s.name), fileLabel(sourceFile(s)), @tagName(s.transport), try status_words.row(arena, s) };
        for (0..3) |k| widths[k] = @max(widths[k], text_utils.terminalSafeVisibleWidth(row[k]));
    }
    try writeRow(w, headers, widths);
    for (rows) |row| try writeRow(w, row, widths);
}

fn writeRow(w: *Writer, row: [4][]const u8, widths: [3]usize) !void {
    for (0..3) |k| {
        try w.writeAll(row[k]);
        try w.splatByteAll(' ', widths[k] - text_utils.terminalSafeVisibleWidth(row[k]) + 2);
    }
    try fmt_rt.print(w, "{s}\n", .{row[3]});
}

fn writeListJson(w: *Writer, statuses: []const Status, p: Paths) !void {
    var j: JsonOut = .{ .w = w };
    try w.writeAll("{\"servers\":[");
    for (statuses, 0..) |s, i| {
        if (i > 0) try w.writeByte(',');
        try j.beginObj();
        try writeStatusFields(&j, s, p);
        try j.optUint("tools", status_words.toolCount(s));
        try j.endObj();
    }
    try w.writeAll("]}\n");
}

noinline fn writeStatusFields(j: *JsonOut, s: Status, p: Paths) !void {
    const file = sourceFile(s);
    try j.str("name", s.name);
    try j.str("source", @tagName(file));
    try j.str("file", if (file == .project) p.project else p.profile);
    try j.str("transport", @tagName(s.transport));
    try j.str("status", status_words.token(s));
    try j.optStr("login", status_words.login(s));
    try j.optStr("error", s.last_error);
    try j.optStr("tools_error", s.tools_error);
    // Null when fx kept every tool of the list; else how many it left out and the one reason they share, or that
    // there is more than one.
    try j.key("tools_left_out");
    if (s.dropped.total() == 0) {
        try j.w.writeAll("null");
    } else {
        try j.beginObj();
        try j.optUint("count", s.dropped.total());
        try j.str("reason", droppedWhy(s.dropped));
        try j.endObj();
    }
}

/// What loading the config skipped, so a server never vanishes without a reason.
fn writeNotes(c: Context, arena: Allocator, host: *Host) !void {
    for (try host.notesCopy(arena)) |note| try fmt_rt.print(c.err, "note: {s}\n", .{note});
}

fn safe(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    return (try text_utils.encodeTerminalSafeInline(arena, raw, 240)).bytes;
}

/// A refusal's reason carries the server's own error, which runs past `safe`'s bound.
fn safeLong(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    return (try text_utils.encodeTerminalSafeInline(arena, raw, login_words.max_failure_bytes)).bytes;
}

/// A sign-in address is only useful whole, so it is cut only past the limit
/// that every drawn sign-in address has.
fn safeUrl(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    return (try text_utils.encodeTerminalSafeInline(arena, raw, menu.max_sign_in_text_bytes)).bytes;
}

fn findStatus(statuses: []const Status, name: []const u8) ?Status {
    for (statuses) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

fn show(c: Context, arena: Allocator, name: []const u8, json: bool) !u8 {
    const host = (try c.hosts.get(c.hosts.context, null)) orelse return missing(c, arena, name);
    defer c.hosts.release(c.hosts.context, host);
    try writeNotes(c, arena, host);
    const server = findServer(host, name) orelse return missing(c, arena, name);
    const tools: []runtime_mod.Tool = switch (host.runtime.tools(arena, name, c.cancel) catch |err| switch (err) {
        error.Held => runtime_mod.ToolsResult{ .tools = &.{} },
        else => return err,
    }) {
        .tools => |t| t,
        .needs_login, .failed => &.{},
        .unknown_server => return missing(c, arena, name),
    };
    // A reload may have taken it out since: the host takes changes in place.
    const status = findStatus(try host.runtime.statuses(arena), name) orelse return missing(c, arena, name);
    const p = try paths(c, arena);
    const masked_url = if (server.url) |u| try maskTarget(arena, true, u) else null;
    if (json) {
        var j: JsonOut = .{ .w = c.out };
        try j.beginObj();
        try writeStatusFields(&j, status, p);
        try j.optStr("version", status.version);
        try j.optStr("url", masked_url);
        try j.optStr("command", server.command);
        try j.key("tools");
        try c.out.writeByte('[');
        for (tools, 0..) |t, i| {
            if (i > 0) try c.out.writeByte(',');
            try j.beginObj();
            try j.str("name", t.name);
            try j.optStr("description", try toolDescription(arena, t.raw));
            try j.endObj();
        }
        try c.out.writeAll("]}\n");
    } else {
        const w = c.out;
        try fmt_rt.print(w, "{s}\n", .{try safe(arena, name)});
        try fmt_rt.print(w, "  status     {s}\n", .{try status_words.row(arena, status)});
        try writeListRefusal(w, status);
        if (try droppedText(arena, status)) |left_out| try fmt_rt.print(w, "  left out   {s}\n", .{left_out});
        if (status.version) |v| try fmt_rt.print(w, "  version    {s}\n", .{try safe(arena, v)});
        try fmt_rt.print(w, "  transport  {s}\n", .{@tagName(status.transport)});
        if (masked_url) |u| try fmt_rt.print(w, "  url        {s}\n", .{try safe(arena, u)});
        if (server.command) |cmd| try fmt_rt.print(w, "  command    {s}\n", .{try safe(arena, cmd)});
        try fmt_rt.print(w, "  source     {s}\n", .{fileLabel(sourceFile(status))});
        if (status.last_error) |e| try fmt_rt.print(w, "  error      {s}\n", .{try safe(arena, e)});
        if (status.needs_login) try fmt_rt.print(w, "  next       {s} login {s}\n", .{ c.surface.prog(), try safe(arena, name) });
        if (status.state == .waiting_for_approval) try fmt_rt.print(w, "  next       {s} approve {s}\n", .{ c.surface.prog(), try safe(arena, name) });
        if (tools.len > 0) {
            try fmt_rt.print(w, "  tools      {d}\n", .{tools.len});
            var width: usize = 0;
            const names = try arena.alloc([]const u8, tools.len);
            for (tools, names) |t, *n| {
                n.* = try safe(arena, t.name);
                width = @max(width, text_utils.terminalSafeVisibleWidth(n.*));
            }
            for (tools, names) |t, n| {
                try fmt_rt.print(w, "    {s}", .{n});
                const d = try toolDescription(arena, t.raw) orelse "";
                if (d.len == 0) {
                    try w.writeByte('\n');
                    continue;
                }
                try w.splatByteAll(' ', width - text_utils.terminalSafeVisibleWidth(n) + 2);
                try fmt_rt.print(w, "{s}\n", .{try safe(arena, d)});
            }
        }
    }
    return if (status.state == .ready and !status.needs_login) 0 else 1;
}

fn missing(c: Context, arena: Allocator, name: []const u8) !u8 {
    try fmt_rt.print(c.err, "No MCP server named {s}. {s} list shows them.\n", .{ try safe(arena, name), c.surface.prog() });
    return 1;
}

fn findServer(host: *Host, name: []const u8) ?@import("config.zig").Server {
    for (host.runtime.servers()) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

/// A tool's description, first line only.
pub fn toolDescription(arena: Allocator, raw: []const u8) !?[]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    if (value != .object) return null;
    const d = value.object.get("description") orelse return null;
    if (d != .string) return null;
    const line = std.mem.trim(u8, d.string[0 .. std.mem.findScalar(u8, d.string, '\n') orelse d.string.len], &std.ascii.whitespace);
    return line;
}

fn add(c: Context, arena: Allocator, name: []const u8, file: config_file.File, entry: config_file.Entry, login_after: bool) !u8 {
    const p = try paths(c, arena);
    const path = if (file == .project) p.project else p.profile;
    const updated = config_file.update(c.gpa, p.profile, file, path, .{ .add = .{ .name = name, .entry = entry } }) catch |err| {
        try fmt_rt.print(c.err, "Couldn't add {s} to {s}: {s}.\n", .{ name, fileLabel(file), try whyNot(arena, err, path) });
        return 1;
    };
    switch (updated) {
        .refused => |refusal| {
            debug_trace.logf("mcp", "MCP add refused server={s} file={s} why={s}", .{ name, @tagName(file), refusalToken(refusal) });
            try fmt_rt.print(c.err, "Couldn't add {s} to {s}: {s}.\n", .{ name, fileLabel(file), try refusalWords(arena, refusal) });
            return 1;
        },
        .added, .removed, .missing => {},
    }
    c.hosts.changed(c.hosts.context);
    try fmt_rt.print(c.out, "Added {s} to {s}.\n", .{ name, fileLabel(file) });
    const other: config_file.File = if (file == .project) .profile else .project;
    if (try defines(arena, other, if (other == .project) p.project else p.profile, name)) {
        try fmt_rt.print(c.out, "{s} is also in {s}; the one in {s}/mcp.json is used.\n", .{ name, fileLabel(other), profile_paths.displayRoot() });
    }
    // A project server waits for approval before it can ask for a login.
    if (login_after and file == .profile and entry == .http) {
        if (c.hosts.sign_in_when_loaded) |later| {
            later(c.hosts.context, name);
            return 0;
        }
        signInAfterAdd(c, arena, name) catch |err| {
            debug_trace.logf("mcp", "MCP sign-in after add failed server={s} err={t}", .{ name, err });
            // A hung-up terminal ends the command quietly, as it does for `login`.
            if (err == error.TerminalHungUp) return err;
            try fmt_rt.print(c.err, "Couldn't check whether {s} needs a login: {s}. {s} login {s} signs in.\n", .{ name, describe(err), c.surface.prog(), name });
        };
    }
    return 0;
}

/// After `fx mcp add`: connects to the new server and, when it needs a
/// login, signs in the way `login` does, waiting for the browser. Without a
/// browser to open, it names the command instead, since taking a pasted
/// address back is `login`'s. The server stays added whatever happens here.
/// The host may not list the server by now, and then there is nothing to sign
/// in to: `add` saves only what the reader loads, but the reader holds a server
/// back while a ${VAR} in it isn't set, and another fx may have changed the file.
fn signInAfterAdd(c: Context, arena: Allocator, name: []const u8) !void {
    var waiter: Waiter = .{ .gpa = c.gpa, .name = name };
    defer waiter.deinit();
    const host = (try c.hosts.get(c.hosts.context, waiter.notify())) orelse return;
    defer c.hosts.release(c.hosts.context, host);
    const server = findServer(host, name) orelse return;
    const listed = host.runtime.tools(arena, name, c.cancel) catch |err| switch (err) {
        // Such as by a variable a header names that isn't set; `show` says why.
        error.Held => return,
        else => return err,
    };
    if (listed != .needs_login) return;
    if (!canOpenBrowser()) {
        try fmt_rt.print(c.out, "{s} needs a login. Sign in with: {s} login {s}\n", .{ name, c.surface.prog(), name });
        return;
    }
    // A hung-up terminal ends the add before the sign-in message, with no browser (`tests/tla/drivers/cli_hangup/cli_hangup.test.ts` "fx mcp add of a server that needs a login, with stdin on a hung-up pty, ends quietly, keeps the server, and opens no browser").
    if (c.surface == .cli) try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
    try KeptSignOutRetry.run(c.kept_sign_outs, c.gpa, c.home, c.err);
    try fmt_rt.print(c.out, "{s} needs a login.\n", .{name});
    try c.out.flush();
    const code = (try beginLogin(c, arena, host, server, name, true)) orelse try waitForLogin(c, arena, host, &waiter, true);
    if (code != 0) try fmt_rt.print(c.err, "{s} is added. Sign in later with: {s} login {s}\n", .{ name, c.surface.prog(), name });
}

fn defines(arena: Allocator, file: config_file.File, path: []const u8, name: []const u8) !bool {
    const text = (try config_file.read(arena, path)) orelse return false;
    return config_file.has(arena, file, text, name);
}

/// What follows "No MCP server named NAME": the profile `text` has a server by that name under a key that
/// looks like a misspelling of its servers key, so fx doesn't read it. The words of the key and the fix are
/// the refusal's, which `add` and an edit of that profile give. Null when no such key holds the name.
fn misspelledKeyHint(arena: Allocator, text: []const u8, name: []const u8) !?[]const u8 {
    const key = (try project_config.misspelledKeyHolding(arena, text, name)) orelse return null;
    return try fmt_rt.allocPrint(arena, "{s} is in {s}, but {s}.", .{ try safe(arena, name), fileLabel(.profile), try refusalWords(arena, .{ .misspelled = key }) });
}

fn remove(c: Context, arena: Allocator, name: []const u8, only: ?config_file.File) !u8 {
    const p = try paths(c, arena);
    const in_profile = (only == null or only == .profile) and try defines(arena, .profile, p.profile, name);
    const in_project = (only == null or only == .project) and try defines(arena, .project, p.project, name);
    if (in_profile and in_project) {
        try fmt_rt.print(c.err, "{s} is in both {s}/mcp.json and .mcp.json. Add --global or --project.\n", .{ try safe(arena, name), profile_paths.displayRoot() });
        return 2;
    }
    if (!in_profile and !in_project) {
        const where = if (only) |f| fileLabel(f) else profile_paths.displayText("~/.fx/mcp.json or .mcp.json");
        try fmt_rt.print(c.err, "No MCP server named {s} in {s}.\n", .{ try safe(arena, name), where });
        // The profile may list the name under a servers key that fx doesn't read: say so, and write nothing.
        if (only == null or only == .profile) {
            if (try config_file.read(arena, p.profile)) |text| {
                if (try misspelledKeyHint(arena, text, name)) |hint| try fmt_rt.print(c.err, "{s}\n", .{hint});
            }
        }
        return 1;
    }
    const file: config_file.File = if (in_profile) .profile else .project;
    const path = if (file == .project) p.project else p.profile;
    const updated = config_file.update(c.gpa, p.profile, file, path, .{ .remove = name }) catch |err| {
        try fmt_rt.print(c.err, "Couldn't remove {s} from {s}: {s}.\n", .{ try safe(arena, name), fileLabel(file), try whyNot(arena, err, path) });
        return 1;
    };
    const url = switch (updated) {
        .removed => |u| u,
        .refused => |refusal| {
            debug_trace.logf("mcp", "MCP remove refused server={s} file={s} why={s}", .{ try safe(arena, name), @tagName(file), refusalToken(refusal) });
            try fmt_rt.print(c.err, "Couldn't remove {s} from {s}: {s}.\n", .{ try safe(arena, name), fileLabel(file), try refusalWords(arena, refusal) });
            return 1;
        },
        .added, .missing => null,
    };
    defer if (url) |u| c.gpa.free(u);
    var forgot = false;
    var kept: ?struct { store: credentials.Store, err: anyerror } = null;
    // A `.mcp.json` server's login is its workspace's own. A server with no
    // URL has none, so the store isn't looked for.
    if (url) |u| {
        const store = credentials.Store.detect(arena, c.home);
        forgot = store.remove(arena, .{ .name = name, .url = u, .workspace = if (file == .project) c.workspace_root else null }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => no: {
                debug_trace.logf("mcp", "MCP credential not removed server={s} err={t}", .{ name, err });
                kept = .{ .store = store, .err = err };
                break :no false;
            },
        };
    }
    c.hosts.changed(c.hosts.context);
    // The server is gone from the config, but every fx that adds it back
    // would sign in with the login still saved.
    if (kept) |k| {
        var buffer: [credentials.refusal_text_bytes]u8 = undefined;
        const shown = try safe(arena, name);
        try fmt_rt.print(c.err, "Removed {s} from {s}, but couldn't delete its saved login: {s}. Once that's fixed, add it back and run {s} logout {s} to delete it.\n", .{
            shown, fileLabel(file), k.store.writeFailure(&buffer, k.err), c.surface.prog(), shown,
        });
        return 1;
    }
    try fmt_rt.print(c.out, "Removed {s} from {s}{s}.\n", .{ name, fileLabel(file), if (forgot) ", and deleted its login" else "" });
    return 0;
}

noinline fn trust(c: Context, arena: Allocator, only: ?[]const u8, reject: bool, expected: u64) !u8 {
    const host = try c.hosts.get(c.hosts.context, null);
    defer if (host) |h| c.hosts.release(c.hosts.context, h);
    const servers: []const @import("config.zig").Server = if (host) |h| h.runtime.servers() else &.{};
    // The project servers this choice is about, so the user sees what they trust.
    var targets: std.ArrayList(@import("config.zig").Server) = .empty;
    for (servers) |s| {
        if (s.source != .workspace) continue;
        if (only) |name| {
            if (std.mem.eql(u8, s.name, name)) try targets.append(arena, s);
        } else if (s.held != .rejected) try targets.append(arena, s);
    }
    if (targets.items.len == 0) {
        if (host) |h| try writeNotes(c, arena, h);
        if (only) |name| {
            try fmt_rt.print(c.err, "No project server named {s} in .mcp.json.\n", .{try safe(arena, name)});
        } else try fmt_rt.print(c.err, "No project servers are waiting for approval.\n", .{});
        return 1;
    }
    // `--all` approves each server shown here, so a server added later still
    // waits for approval.
    for (targets.items) |s| {
        if (!reject and expected != 0) {
            var live: u64 = 0;
            if (workspace_config.load(arena, c.workspace_root, .workspace, .{})) |ws| {
                for (ws.configs.items) |cfg| if (std.mem.eql(u8, cfg.name, s.name)) {
                    live = cfg.fingerprint;
                };
            } else |_| {}
            if (s.fingerprint != expected or live != expected) {
                try fmt_rt.print(c.err, "{s}\n", .{try project_config.formatChangedServer(arena, s.name)});
                return 1;
            }
        }
        const one: project_config.ProjectMcpAction = if (reject) .{ .reject = s.name } else blk: {
            if (s.fingerprint == 0) return 1;
            break :blk .{ .approve = try project_config.formatEntry(arena, s.name, s.fingerprint) };
        };
        var attempt = config_runtime.attemptProjectMcpMutation(arena, c.workspace_root, one);
        defer attempt.deinit(arena);
        switch (attempt) {
            .failure => |f| {
                try fmt_rt.print(c.err, "Couldn't save that choice: {s}.\n", .{describe(f.err)});
                return 1;
            },
            .outcome => {},
        }
    }
    c.hosts.changed(c.hosts.context);
    for (targets.items) |s| {
        if (reject) {
            try fmt_rt.print(c.out, "Rejected {s}. fx won't start it in this project.\n", .{try safe(arena, s.name)});
        } else {
            const target = s.command orelse s.url orelse "";
            const how = if (s.command != null) "runs" else "connects to";
            try fmt_rt.print(c.out, "Approved {s}, which {s}: {s}\n", .{ try safe(arena, s.name), how, try safe(arena, try maskTarget(arena, s.command == null, target)) });
            if (s.meta) |m| try fmt_rt.print(c.out, "  {s}\n", .{try safe(arena, m)});
        }
    }
    return 0;
}

pub noinline fn maskTarget(arena: Allocator, is_url: bool, raw: []const u8) Allocator.Error![]const u8 {
    return if (is_url and raw.len > 0) url_reader.displayAlloc(arena, raw) else config_mod.maskText(arena, raw);
}

/// A sign-in or sign-out that changed nothing, since the saved sign-ins can't
/// be read.
fn unreadableLogins(c: Context, arena: Allocator, doing: []const u8, name: []const u8) !u8 {
    var buffer: [credentials.refusal_text_bytes]u8 = undefined;
    if (credentials.Store.detect(arena, c.home).refusalText(&buffer)) |why| {
        try fmt_rt.print(c.err, "Can't {s} {s}: {s}\n", .{ doing, try safe(arena, name), why });
        return 1;
    }
    try fmt_rt.print(c.err, "Can't {s} {s}: fx can't read the saved MCP sign-ins in {s}. A newer fx saved them, or they're damaged; fix or delete them, then try again.\n", .{
        doing, try safe(arena, name), credentials.Store.detect(arena, c.home).place(&buffer),
    });
    return 1;
}

/// A sign-out that changed nothing, since the saved sign-ins couldn't be changed.
fn notSignedOut(c: Context, arena: Allocator, name: []const u8, store: credentials.Store, err: anyerror) !u8 {
    var buffer: [credentials.refusal_text_bytes]u8 = undefined;
    try fmt_rt.print(c.err, "Couldn't sign out of {s}: {s}. Try again once that's fixed.\n", .{ try safe(arena, name), store.writeFailure(&buffer, err) });
    return 1;
}

fn logout(c: Context, arena: Allocator, name: []const u8) !u8 {
    const host = (try c.hosts.get(c.hosts.context, null)) orelse return missing(c, arena, name);
    defer c.hosts.release(c.hosts.context, host);
    const server = findServer(host, name) orelse return missing(c, arena, name);
    if (server.transport == .stdio) {
        try fmt_rt.print(c.err, "{s} runs a command, so it has no login.\n", .{try safe(arena, name)});
        return 1;
    }
    const was = findStatus(try host.runtime.statuses(arena), name) orelse return missing(c, arena, name);
    const store = credentials.Store.detect(arena, c.home);
    // There's a login to sign out of when one is saved, by this fx or
    // another, or this session holds one. A running server needn't have one.
    const saved = store.get(arena, server.credentialKey()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return notSignedOut(c, arena, name, store, err),
    };
    defer if (saved) |v| secret.zeroAndFree(arena, v);
    // A logout with its own retry after it holds the lease on a sign-out its
    // server refused, so that retry leaves it. One without, as `/mcp logout`
    // in the shell, gives it back, so another fx's retry sends it while the
    // shell stays open.
    const failed_lease: kept_sign_outs.FailedLease = if (c.kept_sign_outs == null) .release else .hold;
    const done: runtime_mod.Logout = host.runtime.logout(name, failed_lease, c.cancel) catch |err| switch (err) {
        // A held server isn't in the engine; its saved login still goes, and
        // when it can't, nothing changed.
        error.UnknownServer => held: {
            _ = store.remove(arena, server.credentialKey()) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.CredentialStoreUnreadable => return unreadableLogins(c, arena, "sign out of", name),
                else => return notSignedOut(c, arena, name, store, e),
            };
            break :held .{};
        },
        error.CredentialStoreUnreadable => return unreadableLogins(c, arena, "sign out of", name),
        else => return err,
    };
    if (done.kept) |err| {
        if (saved == null and !was.signed_in) return notSignedOut(c, arena, name, store, err);
        var buffer: [credentials.refusal_text_bytes]u8 = undefined;
        try fmt_rt.print(c.err, "Signed out of {s} here, but couldn't remove its saved login: {s}. Sign out again once that's fixed.\n", .{
            try safe(arena, name), store.writeFailure(&buffer, err),
        });
        return 1;
    }
    if (saved != null or was.signed_in) {
        const shown = try safe(arena, name);
        switch (done.revocation) {
            .confirmed => try fmt_rt.print(c.out, "Signed out of {s}.\n", .{shown}),
            // The server never hears of a logout it wasn't sent: a copy of
            // the tokens keeps working there.
            .none => try fmt_rt.print(c.out, "Signed out of {s} here, but the login wasn't revoked at its server, so its tokens stay valid until they expire.\n", .{shown}),
            .unconfirmed => if (done.retry_later)
                try fmt_rt.print(c.out, "Signed out of {s} here, but its server didn't confirm the revocation, so its tokens may stay valid for now. " ++ pending_revocation.retry_later ++ ".\n", .{shown})
            else
                try fmt_rt.print(c.out, "Signed out of {s} here, but its server didn't confirm the revocation, so its tokens may stay valid until they expire.\n", .{shown}),
        }
    } else {
        try fmt_rt.print(c.out, "{s} wasn't signed in.\n", .{try safe(arena, name)});
    }
    // The sign-out just kept is leased to this fx, so this retry leaves it
    // and sends only older ones.
    try c.out.flush();
    try KeptSignOutRetry.run(c.kept_sign_outs, c.gpa, c.home, c.err);
    return 0;
}

/// What a login hears from the runtime, read by the thread that waits.
const Waiter = struct {
    mutex: std.Io.Mutex = .init,
    authorize: ?[]u8 = null,
    shown: bool = false,
    done: ?bool = null,
    /// The login is kept, but the server gave no answer to the request that checks it.
    unchecked: bool = false,
    reason: ?[]u8 = null,
    /// Why the new login wasn't saved, if it wasn't.
    not_saved: ?[]u8 = null,
    gpa: Allocator,
    name: []const u8,

    fn notify(w: *Waiter) runtime_mod.Notify {
        return .{ .context = w, .notice = onNotice };
    }

    fn onNotice(context: *anyopaque, notice: runtime_mod.Notice) void {
        const w: *Waiter = @ptrCast(@alignCast(context));
        const io = io_mod.getIo();
        w.mutex.lockUncancelable(io);
        defer w.mutex.unlock(io);
        switch (notice) {
            .authorize => |a| if (std.mem.eql(u8, a.server, w.name) and w.authorize == null) {
                w.authorize = w.gpa.dupe(u8, a.url) catch null;
            },
            .signed_in => |server| if (std.mem.eql(u8, server, w.name)) {
                w.done = true;
            },
            .signed_in_unchecked => |server| if (std.mem.eql(u8, server, w.name)) {
                w.unchecked = true;
                w.done = true;
            },
            .sign_in_failed => |f| if (std.mem.eql(u8, f.server, w.name)) {
                w.reason = w.gpa.dupe(u8, f.reason) catch null;
                w.done = false;
            },
            .needs_login, .login_dropped, .tool_left_out => {},
            .not_saved => |n| if (std.mem.eql(u8, n.server, w.name) and w.not_saved == null) {
                w.not_saved = w.gpa.dupe(u8, n.reason) catch null;
            },
        }
    }

    fn deinit(w: *Waiter) void {
        if (w.authorize) |a| w.gpa.free(a);
        if (w.reason) |r| w.gpa.free(r);
        if (w.not_saved) |r| w.gpa.free(r);
    }
};

/// Whether fx can open a browser here: not over SSH or with
/// FX_NO_OPEN_BROWSER set, and off macOS only with a display.
pub fn canOpenBrowser() bool {
    if (io_mod.getenv("FX_NO_OPEN_BROWSER") != null or io_mod.getenv("SSH_CONNECTION") != null) return false;
    return @import("builtin").target.os.tag == .macos or io_mod.getenv("DISPLAY") != null or io_mod.getenv("WAYLAND_DISPLAY") != null;
}

fn login(c: Context, arena: Allocator, name: []const u8, browser: bool) !u8 {
    const open = browser and canOpenBrowser();
    var waiter: Waiter = .{ .gpa = c.gpa, .name = name };
    defer waiter.deinit();
    const host = (try c.hosts.get(c.hosts.context, if (c.surface == .cli) waiter.notify() else null)) orelse return missing(c, arena, name);
    defer c.hosts.release(c.hosts.context, host);
    const server = findServer(host, name) orelse return missing(c, arena, name);
    if (server.transport == .stdio) {
        try fmt_rt.print(c.err, "{s} runs a command, so it has no login.\n", .{try safe(arena, name)});
        return 1;
    }
    // A hung-up terminal ends the login before `beginLogin` binds its port or writes an address, with or
    // without a browser (`tests/tla/drivers/cli_hangup/cli_hangup.test.ts` "fx mcp login --no-browser with
    // stdin on a hung-up pty prints no address and ends quietly", and "fx mcp login --no-browser with stdin
    // on a hung-up pty and its callback port in use ends quietly with 129", where a bind would have
    // reported `CallbackPortInUse`).
    if (c.surface == .cli) try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
    try KeptSignOutRetry.run(c.kept_sign_outs, c.gpa, c.home, c.err);
    if (try beginLogin(c, arena, host, server, name, open)) |code| return code;
    // The shell's host reports the address and the outcome in the transcript.
    if (c.surface == .shell) return 0;
    return waitForLogin(c, arena, host, &waiter, open);
}

/// Starts signing in to `server`. Null once it has started; else the exit
/// code, having said why it couldn't.
fn beginLogin(c: Context, arena: Allocator, host: *Host, server: @import("config.zig").Server, name: []const u8, open: bool) !?u8 {
    host.runtime.login(name, open, null) catch |err| switch (err) {
        error.Held => {
            const status = findStatus(try host.runtime.statuses(arena), name) orelse return try missing(c, arena, name);
            try fmt_rt.print(c.err, "{s} is {s}", .{ try safe(arena, name), try status_words.row(arena, status) });
            if (status.state == .waiting_for_approval) try fmt_rt.print(c.err, ": {s} approve {s}", .{ c.surface.prog(), try safe(arena, name) });
            try c.err.writeAll(".\n");
            return 1;
        },
        error.CredentialStoreUnreadable => return try unreadableLogins(c, arena, "sign in to", name),
        error.CallbackPortInUse => {
            try fmt_rt.print(c.err, "Couldn't sign in to {s}: port {d} is in use, maybe by another app signing in. Try again once it's free.\n", .{ try safe(arena, name), server.callback_port.? });
            return 1;
        },
        else => return err,
    };
    return null;
}

fn waitForLogin(c: Context, arena: Allocator, host: *Host, waiter: *Waiter, open: bool) !u8 {
    const io = io_mod.getIo();
    const name = waiter.name;
    var line: std.ArrayList(u8) = .empty;
    while (true) {
        if (c.surface == .cli) try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
        var done: ?bool = null;
        var unchecked = false;
        var url: ?[]const u8 = null;
        var not_saved: ?[]const u8 = null;
        {
            waiter.mutex.lockUncancelable(io);
            defer waiter.mutex.unlock(io);
            done = waiter.done;
            unchecked = waiter.unchecked;
            if (waiter.not_saved) |why| not_saved = try arena.dupe(u8, why);
            if (!waiter.shown and waiter.authorize != null) {
                waiter.shown = true;
                url = try arena.dupe(u8, waiter.authorize.?);
            }
        }
        if (url) |u| {
            const shown = try safeUrl(arena, u);
            if (open) {
                try fmt_rt.print(c.out, "Approve in your browser. If it didn't open, go to:\n  {s}\n", .{shown});
            } else {
                try fmt_rt.print(c.out, "Open this address in a browser and approve:\n  {s}\nThen paste the address the browser ends on here, or wait if it comes back on its own.\n", .{shown});
            }
            try c.out.flush();
        }
        if (done) |ok| {
            // The login was saved first, so a failed save is known by now.
            if (ok) if (not_saved) |why| {
                try fmt_rt.print(c.err, "Signed in to {s}, but couldn't save the login: {s}. Sign in again once that's fixed.\n", .{ try safe(arena, name), try safe(arena, why) });
                return 1;
            };
            if (ok) {
                if (unchecked) {
                    try fmt_rt.print(c.out, "Signed in to {s}, but fx couldn't check the login with it.\n", .{try safe(arena, name)});
                } else try fmt_rt.print(c.out, "Signed in to {s}.\n", .{try safe(arena, name)});
                try c.out.flush();
                try KeptSignOutRetry.run(c.kept_sign_outs, c.gpa, c.home, c.err);
                return 0;
            }
            try fmt_rt.print(c.err, "Couldn't sign in to {s}: {s}.\n", .{ try safe(arena, name), try safeLong(arena, waiter.reason orelse "the server refused") });
            return 1;
        }
        if (!open and waiter.shown) {
            if (try readPasted(arena, &line)) |pasted| {
                host.runtime.finishLogin(name, pasted) catch |err| switch (err) {
                    error.NotSigningIn => {},
                    else => return err,
                };
                continue;
            }
        } else io_mod.sleep(100 * std.time.ns_per_ms);
    }
}

/// A complete line from stdin, waiting at most 100 ms for one.
fn readPasted(arena: Allocator, line: *std.ArrayList(u8)) !?[]const u8 {
    var fds = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
    if (try std.posix.poll(&fds, 100) == 0) return null;
    return readPastedFrom(arena, line, std.posix.STDIN_FILENO, std.posix.read, pasteReadGone, sleepPasteSlice);
}

/// Whether a paste read that failed, or ended, means the terminal hung up. End of
/// file is no read error, so only the hang-up check decides it.
fn pasteReadGone(fd: std.posix.fd_t, err: anyerror) bool {
    if (err == error.EndOfStream) return terminal_hangup.terminalInputGone(fd);
    return terminal_hangup.terminalGone(fd, err);
}

/// Reads what waits on `fd` and takes a complete line from it. Test seam for the read, the hang-up check, and the wait.
fn readPastedFrom(arena: Allocator, line: *std.ArrayList(u8), fd: std.posix.fd_t, comptime readFn: anytype, comptime goneFn: anytype, comptime sleepFn: anytype) !?[]const u8 {
    var buffer: [1024]u8 = undefined;
    const n = readFn(fd, &buffer) catch |err| {
        if (goneFn(fd, err)) return error.TerminalHungUp;
        sleepFn();
        return null;
    };
    // stdin closed: wait for the browser instead, unless the terminal hung up.
    if (n == 0) {
        if (goneFn(fd, error.EndOfStream)) return error.TerminalHungUp;
        sleepFn();
        return null;
    }
    try line.appendSlice(arena, buffer[0..n]);
    const end = std.mem.findScalar(u8, line.items, '\n') orelse return null;
    const pasted = std.mem.trim(u8, line.items[0..end], " \t\r");
    const copy = try arena.dupe(u8, pasted);
    line.replaceRangeAssumeCapacity(0, end + 1, &.{});
    return if (copy.len == 0) null else copy;
}

/// Waits out one paste slice, so a stdin that keeps failing cannot spin the wait loop.
fn sleepPasteSlice() void {
    io_mod.sleep(100 * std.time.ns_per_ms);
}

const testing = std.testing;

fn readEio(_: std.posix.fd_t, _: []u8) std.posix.ReadError!usize {
    return error.InputOutput;
}

fn readNothing(_: std.posix.fd_t, _: []u8) std.posix.ReadError!usize {
    return 0;
}

fn readPastedLine(_: std.posix.fd_t, buffer: []u8) std.posix.ReadError!usize {
    const text = "abc\n";
    @memcpy(buffer[0..text.len], text);
    return text.len;
}

fn goneYes(_: std.posix.fd_t, _: anyerror) bool {
    return true;
}

fn goneNo(_: std.posix.fd_t, _: anyerror) bool {
    return false;
}

/// Counts the paste slices a read waited out. Each test resets it first.
const CountingSleep = struct {
    var calls: usize = 0;

    fn sleep() void {
        calls += 1;
    }
};

test "a failed paste read on a terminal that is gone ends the login as a hang-up, without sleeping" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var line: std.ArrayList(u8) = .empty;
    CountingSleep.calls = 0;
    try testing.expectError(error.TerminalHungUp, readPastedFrom(arena_state.allocator(), &line, std.posix.STDIN_FILENO, readEio, goneYes, CountingSleep.sleep));
    try testing.expectEqual(@as(usize, 0), CountingSleep.calls);
}

test "a failed paste read on a terminal that is still there waits one slice before it returns" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var line: std.ArrayList(u8) = .empty;
    CountingSleep.calls = 0;
    try testing.expectEqual(@as(?[]const u8, null), try readPastedFrom(arena_state.allocator(), &line, std.posix.STDIN_FILENO, readEio, goneNo, CountingSleep.sleep));
    try testing.expectEqual(@as(usize, 1), CountingSleep.calls);
}

test "a paste read of zero bytes waits one slice and keeps waiting for the browser" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var line: std.ArrayList(u8) = .empty;
    CountingSleep.calls = 0;
    try testing.expectEqual(@as(?[]const u8, null), try readPastedFrom(arena_state.allocator(), &line, std.posix.STDIN_FILENO, readNothing, goneNo, CountingSleep.sleep));
    try testing.expectEqual(@as(usize, 1), CountingSleep.calls);
}

test "a complete pasted line is returned without its line break, without sleeping" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var line: std.ArrayList(u8) = .empty;
    CountingSleep.calls = 0;
    const pasted = (try readPastedFrom(arena_state.allocator(), &line, std.posix.STDIN_FILENO, readPastedLine, goneNo, CountingSleep.sleep)).?;
    try testing.expectEqualStrings("abc", pasted);
    try testing.expectEqual(@as(usize, 0), CountingSleep.calls);
}

test "a paste read at end of file on a terminal that hung up ends the login as a hang-up, without sleeping" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var line: std.ArrayList(u8) = .empty;
    CountingSleep.calls = 0;
    try testing.expectError(error.TerminalHungUp, readPastedFrom(arena_state.allocator(), &line, std.posix.STDIN_FILENO, readNothing, goneYes, CountingSleep.sleep));
    try testing.expectEqual(@as(usize, 0), CountingSleep.calls);
}

fn parseCli(arena: Allocator, args: []const []const u8) !Parsed {
    return parse(arena, .cli, args);
}

/// A server name is letters, digits, `_`, and `-`, as `mcp_SERVER_TOOL`
/// names need, and cannot start with `-`.
pub fn isValidServerName(name: []const u8) bool {
    if (name.len == 0 or project_config.serverNameReadsAsOption(name)) return false;
    for (name) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-') continue;
        return false;
    }
    return true;
}

test "a verb that ends on a hang-up exits 129 and says nothing" {
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    try testing.expectEqual(@as(u8, 129), reportFailure(&err.writer, .cli, error.TerminalHungUp));
    try testing.expectEqualStrings("", err.written());
}

test "a verb that fails for another reason says it in fx's words and exits 1" {
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    try testing.expectEqual(@as(u8, 1), reportFailure(&err.writer, .cli, error.OutOfMemory));
    try testing.expectEqualStrings("fx mcp: out of memory\n", err.written());
}

test "toolDescription returns OutOfMemory when the tool JSON parse runs out of memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, toolDescription(failing.allocator(), "{\"description\":\"Reads a file.\"}"));
    try std.testing.expect(failing.has_induced_failure);

    const first_line = (try toolDescription(arena.allocator(), "{\"description\":\"Reads a file.\\nMore.\"}")).?;
    try std.testing.expectEqualStrings("Reads a file.", first_line);
    try std.testing.expectEqual(@as(?[]const u8, null), try toolDescription(arena.allocator(), "not json"));
}

test "a tool description's first line drops every ASCII whitespace byte around it, VT and FF too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", (try toolDescription(a, "{\"description\":\"\\u000b\"}")).?);
    try std.testing.expectEqualStrings("", (try toolDescription(a, "{\"description\":\"\\u000c\\nMore.\"}")).?);
    try std.testing.expectEqualStrings("Reads a file.", (try toolDescription(a, "{\"description\":\" \\u000bReads a file.\\u000c\\r\\nMore.\"}")).?);
}

test "a server name is letters, digits, underscores, and hyphens" {
    try testing.expect(isValidServerName("my-server_2"));
    for ([_][]const u8{ "", "bad/name", "bad name", "bad.name" }) |name| try testing.expect(!isValidServerName(name));
}

test "isValidServerName and parse add reject empty and leading-dash server names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    for ([_][]const u8{ "", "-", "--all", "-h", "-x", "--no-browser" }) |name| {
        try testing.expect(!isValidServerName(name));
    }
    try testing.expect(isValidServerName("a-b_1"));

    const dash_cases = [_][]const []const u8{
        &.{ "add", "-", "https://example.com/mcp" },
        &.{ "add", "-", "--", "true" },
        &.{ "add", "--project", "-", "https://example.com/mcp" },
    };
    for (dash_cases) |args| {
        const parsed = try parseCli(a, args);
        try testing.expectEqualStrings("'-' can't be a server name: it can't start with '-'.", parsed.usage.message);
    }
    const other_cases = [_][]const []const u8{
        &.{ "add", "", "https://example.com/mcp" },
        &.{ "add", "--all", "https://example.com/mcp" },
        &.{ "add", "-x", "https://example.com/mcp" },
        &.{ "add", "--", "--all" },
    };
    for (other_cases) |args| {
        try testing.expect((try parseCli(a, args)) == .usage);
    }
}

test "menuCommand and runCommand dispatch leading-dash names without re-parsing" {
    const NoHosts = struct {
        fn get(_: *anyopaque, _: ?runtime_mod.Notify) anyerror!?*Host {
            return null;
        }
        fn release(_: *anyopaque, _: *Host) void {}
        fn changed(_: *anyopaque) void {}
    };
    const names = [_][]const u8{ "--all", "-h", "--help", "--no-browser", "--global", "--project", "--json" };
    for (names) |name| {
        const login_cmd = menuCommand(.{ .choice = .login, .server = name, .source = .profile });
        try testing.expectEqualStrings(name, login_cmd.login.name);
        try testing.expect(login_cmd.login.browser);

        const logout_cmd = menuCommand(.{ .choice = .logout, .server = name, .source = .profile });
        try testing.expectEqualStrings(name, logout_cmd.logout);

        const approve_cmd = menuCommand(.{ .choice = .approve, .server = name, .source = .workspace });
        try testing.expectEqualStrings(name, approve_cmd.approve.name.?);

        const reject_cmd = menuCommand(.{ .choice = .reject, .server = name, .source = .workspace });
        try testing.expectEqualStrings(name, reject_cmd.reject);

        const rm_profile = menuCommand(.{ .choice = .remove, .server = name, .source = .profile });
        try testing.expectEqualStrings(name, rm_profile.remove.name);
        try testing.expectEqual(@as(?config_file.File, .profile), rm_profile.remove.file);

        const rm_project = menuCommand(.{ .choice = .remove, .server = name, .source = .workspace });
        try testing.expectEqualStrings(name, rm_project.remove.name);
        try testing.expectEqual(@as(?config_file.File, .project), rm_project.remove.file);

        const rm_acp = menuCommand(.{ .choice = .remove, .server = name, .source = .acp });
        try testing.expectEqualStrings(name, rm_acp.remove.name);
        try testing.expectEqual(@as(?config_file.File, null), rm_acp.remove.file);
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const root = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    const home = try std.Io.Dir.path.join(testing.allocator, &.{ root, "home" });
    defer testing.allocator.free(home);
    const workspace = try std.Io.Dir.path.join(testing.allocator, &.{ root, "workspace" });
    defer testing.allocator.free(workspace);

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var unused: u8 = 0;
    const hosts: Hosts = .{ .context = &unused, .get = NoHosts.get, .release = NoHosts.release, .changed = NoHosts.changed };

    for (names) |name| {
        const checks = [_]struct { item: menu.Run, prefix: []const u8, suffix: []const u8 }{
            .{ .item = .{ .choice = .login, .server = name, .source = .profile }, .prefix = "No MCP server named ", .suffix = ". /mcp list shows them.\n" },
            .{ .item = .{ .choice = .logout, .server = name, .source = .profile }, .prefix = "No MCP server named ", .suffix = ". /mcp list shows them.\n" },
            .{ .item = .{ .choice = .approve, .server = name, .source = .workspace }, .prefix = "No project server named ", .suffix = " in .mcp.json.\n" },
            .{ .item = .{ .choice = .reject, .server = name, .source = .workspace }, .prefix = "No project server named ", .suffix = " in .mcp.json.\n" },
            .{ .item = .{ .choice = .remove, .server = name, .source = .workspace }, .prefix = "No MCP server named ", .suffix = " in .mcp.json.\n" },
        };
        for (checks) |check| {
            const want_err = try testing.allocator.print("{s}{s}{s}", .{ check.prefix, name, check.suffix });
            defer testing.allocator.free(want_err);
            var out: Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            var err: Writer.Allocating = .init(testing.allocator);
            defer err.deinit();
            const code = runCommand(.{
                .gpa = testing.allocator,
                .out = &out.writer,
                .err = &err.writer,
                .surface = .shell,
                .home = home,
                .workspace_root = workspace,
                .hosts = hosts,
                .agent_is_fx = false,
            }, menuCommand(check.item));
            try testing.expectEqual(@as(u8, 1), code);
            try testing.expectEqualStrings("", out.written());
            try testing.expectEqualStrings(want_err, err.written());
        }
    }

    // Remove deletes only the named entry even when it starts with `-`.
    try tmp.dir.writeFile(io, .{
        .sub_path = "workspace/.mcp.json",
        .data = "{\"mcpServers\":{\"-h\":{\"command\":\"true\"},\"keep\":{\"command\":\"true\"}}}\n",
    });
    {
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err: Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        const code = runCommand(.{
            .gpa = testing.allocator,
            .out = &out.writer,
            .err = &err.writer,
            .surface = .shell,
            .home = home,
            .workspace_root = workspace,
            .hosts = hosts,
            .agent_is_fx = false,
        }, menuCommand(.{ .choice = .remove, .server = "-h", .source = .workspace }));
        try testing.expectEqual(@as(u8, 0), code);
        try testing.expectEqualStrings("Removed -h from .mcp.json.\n", out.written());
        try testing.expectEqualStrings("", err.written());
        const remaining = try tmp.dir.readFileAlloc(io, "workspace/.mcp.json", testing.allocator, .limited(4096));
        defer testing.allocator.free(remaining);
        try testing.expect(std.mem.find(u8, remaining, "\"-h\"") == null);
        try testing.expect(std.mem.find(u8, remaining, "\"keep\"") != null);
    }

    // Typed dispatch keeps the agent_is_fx and absolute-home guards.
    {
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err: Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        try testing.expectEqual(@as(u8, 1), runCommand(.{
            .gpa = testing.allocator,
            .out = &out.writer,
            .err = &err.writer,
            .surface = .shell,
            .home = home,
            .workspace_root = workspace,
            .hosts = hosts,
            .agent_is_fx = true,
        }, menuCommand(.{ .choice = .approve, .server = "--all", .source = .workspace })));
        try testing.expectEqualStrings("", out.written());
        try testing.expectEqualStrings("/mcp approve needs a person, so it does not run inside fx's own agent.\n", err.written());
    }
    {
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err: Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        try testing.expectEqual(@as(u8, 1), runCommand(.{
            .gpa = testing.allocator,
            .out = &out.writer,
            .err = &err.writer,
            .surface = .shell,
            .home = "",
            .workspace_root = workspace,
            .hosts = hosts,
            .agent_is_fx = false,
        }, menuCommand(.{ .choice = .approve, .server = "--all", .source = .workspace })));
        try testing.expectEqualStrings("", out.written());
        try testing.expectEqualStrings("/mcp: HOME is not set to an absolute path\n", err.written());
    }
}

test "parse reads every verb, with flags before --" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try testing.expect((try parseCli(a, &.{"list"})).command.list.json == false);
    try testing.expect((try parseCli(a, &.{ "list", "--json" })).command.list.json);
    const s = (try parseCli(a, &.{ "show", "--json", "ctx" })).command.show;
    try testing.expectEqualStrings("ctx", s.name);
    try testing.expect(s.json);

    const http = (try parseCli(a, &.{ "add", "web", "https://w/mcp", "--header", "X-Key=${K}", "--project" })).command.add;
    try testing.expectEqualStrings("web", http.name);
    try testing.expectEqual(config_file.File.project, http.file);
    try testing.expectEqualStrings("https://w/mcp", http.entry.http.url);
    try testing.expectEqualStrings("X-Key", http.entry.http.headers[0].key);
    try testing.expectEqualStrings("${K}", http.entry.http.headers[0].value);
    // An HTTP server is signed in to when it needs a login, unless --no-login.
    try testing.expect(http.login);
    try testing.expect(!(try parseCli(a, &.{ "add", "--no-login", "web", "https://w/mcp" })).command.add.login);
    try testing.expect(!(try parse(a, .shell, &.{ "add", "slack", "--no-login" })).command.add.login);

    // Slack needs no URL; any other server does.
    try testing.expectEqualStrings("https://mcp.slack.com/mcp", (try parseCli(a, &.{ "add", "slack" })).command.add.entry.http.url);
    try testing.expectEqualStrings("https://slack.example/mcp", (try parseCli(a, &.{ "add", "slack", "https://slack.example/mcp" })).command.add.entry.http.url);

    const stdio = (try parseCli(a, &.{ "add", "--env", "A=1=2", "local", "--", "node", "server.js", "--help", "-h" })).command.add;
    try testing.expectEqual(config_file.File.profile, stdio.file);
    try testing.expectEqualStrings("node", stdio.entry.stdio.command);
    try testing.expectEqual(@as(usize, 3), stdio.entry.stdio.args.len);
    try testing.expectEqualStrings("-h", stdio.entry.stdio.args[2]);
    try testing.expectEqualStrings("1=2", stdio.entry.stdio.env[0].value);

    try testing.expectEqual(@as(?config_file.File, .project), (try parseCli(a, &.{ "remove", "--project", "x" })).command.remove.file);
    // `--global` names the profile file. `--profile` is a removed spelling.
    try testing.expectEqual(@as(?config_file.File, .profile), (try parseCli(a, &.{ "remove", "--global", "x" })).command.remove.file);
    switch (try parseCli(a, &.{ "remove", "--profile", "x" })) {
        .usage => |u| try testing.expect(std.mem.find(u8, u.message, "--profile was removed; use --global") != null),
        else => return error.TestExpectedUsage,
    }
    try testing.expectEqual(config_file.File.profile, (try parseCli(a, &.{ "add", "--global", "web", "https://w/mcp" })).command.add.file);
    try testing.expectEqual(@as(?config_file.File, null), (try parseCli(a, &.{ "remove", "x" })).command.remove.file);
    try testing.expect(!(try parseCli(a, &.{ "login", "--no-browser", "x" })).command.login.browser);
    try testing.expectEqualStrings("x", (try parseCli(a, &.{ "logout", "x" })).command.logout);
    try testing.expect((try parseCli(a, &.{ "approve", "--all" })).command.approve.name == null);
    try testing.expectEqualStrings("x", (try parseCli(a, &.{ "reject", "x" })).command.reject);
    try testing.expectEqual(@as(?Verb, .add), (try parseCli(a, &.{ "add", "-h" })).command.help);
    try testing.expectEqual(@as(?Verb, null), (try parseCli(a, &.{})).command.help);

    const call = (try parseCli(a, &.{ "call", "mcp_linear_list_issues", "-" })).command.call.call;
    try testing.expectEqualStrings("mcp_linear_list_issues", call.tool);
    try testing.expectEqualStrings("-", call.arguments.?);
    try testing.expect((try parseCli(a, &.{ "call", "mcp_linear_list_issues" })).command.call.call.arguments == null);
    try testing.expectEqualStrings("linear", (try parseCli(a, &.{ "call", "list", "linear" })).command.call.list);
    try testing.expectEqualStrings("mcp_linear_list_issues", (try parseCli(a, &.{ "call", "help", "mcp_linear_list_issues" })).command.call.help);
    // A search's words join into one query.
    try testing.expectEqualStrings("open issues", (try parseCli(a, &.{ "call", "search", "open", "issues" })).command.call.search);
    try testing.expectEqual(@as(?Verb, .call), (try parseCli(a, &.{ "call", "-h" })).command.help);
}

test "parse turns fx mcp call mistakes into usage" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { args: []const []const u8, message: []const u8 }{
        .{ .args = &.{"call"}, .message = "fx mcp call needs a TOOL, or list, search, or help." },
        .{ .args = &.{ "call", "t", "{}", "{}" }, .message = "fx mcp call needs a TOOL and at most one JSON argument." },
        .{ .args = &.{ "call", "list" }, .message = "fx mcp call list needs one server NAME." },
        .{ .args = &.{ "call", "list", "a", "b" }, .message = "fx mcp call list needs one server NAME." },
        .{ .args = &.{ "call", "help" }, .message = "fx mcp call help needs one TOOL." },
        .{ .args = &.{ "call", "help", "" }, .message = "fx mcp call help needs one TOOL." },
        .{ .args = &.{ "call", "search", " " }, .message = "fx mcp call search needs a QUERY." },
    };
    for (cases) |case| try testing.expectEqualStrings(case.message, (try parseCli(a, case.args)).usage.message);
    try testing.expect((try parse(a, .shell, &.{ "call", "list", "linear" })).usage.message.len > 0);
}

test "list and show report a usage error as JSON only when the line asks for it" {
    try testing.expectEqualStrings("mcp_list", jsonUsageKind(.cli, .list, &.{ "list", "--bogus", "--json" }).?);
    try testing.expectEqualStrings("mcp_show", jsonUsageKind(.cli, .show, &.{ "show", "--json" }).?);
    try testing.expect(jsonUsageKind(.cli, .list, &.{ "list", "--bogus" }) == null);
    try testing.expect(jsonUsageKind(.shell, .list, &.{ "list", "--json" }) == null);
    try testing.expect(jsonUsageKind(.cli, .add, &.{ "add", "x", "--", "cmd", "--json" }) == null);
    try testing.expect(jsonUsageKind(.cli, null, &.{"lsit"}) == null);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeJsonUsage(&out.writer, "mcp_list", "fx mcp list: ", "fx mcp list: unknown flag --bogus");
    try testing.expectEqualStrings("{\"kind\":\"mcp_list\",\"error\":\"unknown flag --bogus\",\"code\":\"InvalidLocalSurfaceArgs\"}\n", out.written());
}

test "parse turns mistakes into usage, and old verbs into pointers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const cases = [_]struct { args: []const []const u8, message: []const u8 }{
        .{ .args = &.{"nope"}, .message = "'nope' isn't an fx mcp command." },
        .{ .args = &.{"lsit"}, .message = "'lsit' isn't an fx mcp command; did you mean list?" },
        .{ .args = &.{"show"}, .message = "fx mcp show needs one server NAME." },
        .{ .args = &.{ "show", "a", "b" }, .message = "fx mcp show needs one server NAME." },
        .{ .args = &.{ "add", "bad name", "https://w" }, .message = "'bad name' can't be a server name: use letters, digits, '-' and '_'." },
        .{ .args = &.{ "add", "web", "w.example" }, .message = "'w.example' isn't a URL. A stdio server's command goes after --." },
        .{ .args = &.{ "add", "web" }, .message = "fx mcp add needs a URL, or -- and a command." },
        .{ .args = &.{ "add", "web", "--" }, .message = "fx mcp add needs a command after --." },
        .{ .args = &.{ "add", "--env", "A=1", "web", "https://w" }, .message = "--env is for stdio servers; use --header for HTTP." },
        .{ .args = &.{ "add", "--header", "A=1", "web", "--", "node" }, .message = "--header is for HTTP servers; use --env for a command." },
        .{ .args = &.{ "add", "--env", "noequals", "web", "--", "node" }, .message = "--env needs KEY=VALUE." },
        .{ .args = &.{ "remove", "--project", "--global", "x" }, .message = "Use --project or --global, not both." },
        .{ .args = &.{ "add", "--global", "--project", "web", "https://w/mcp" }, .message = "Use --project or --global, not both." },
        .{ .args = &.{ "approve", "--all", "x" }, .message = "fx mcp approve takes a NAME or --all, not both." },
        .{ .args = &.{ "logout", "--json", "x" }, .message = "fx mcp logout: unknown flag --json" },
        .{ .args = &.{ "show", "x", "--", "y" }, .message = "fx mcp show takes no command after --." },
    };
    for (cases) |case| {
        const parsed = try parseCli(a, case.args);
        try testing.expectEqualStrings(case.message, parsed.usage.message);
    }
    try testing.expectEqualStrings("fx mcp auth is now fx mcp login NAME.", (try parseCli(a, &.{ "auth", "x" })).moved);
    try testing.expectEqualStrings("/mcp reload is gone: fx loads MCP config changes at your next prompt or /mcp command.", (try parse(a, .shell, &.{"reload"})).moved);
    try testing.expectEqualStrings("/mcp list: unknown flag --json", (try parse(a, .shell, &.{ "list", "--json" })).usage.message);
    try testing.expectEqualStrings("'nope' isn't a /mcp command.", (try parse(a, .shell, &.{"nope"})).usage.message);
}

test "fx mcp add help names the profile folder that FX_HOME can move" {
    const alloc = std.testing.allocator;
    var out: Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeUsage(&out.writer, .cli, .add);
    try std.testing.expect(std.mem.find(u8, out.written(), "  --global    Write mcp.json in the fx profile (~/.fx, or $FX_HOME), the default\n") != null);
}

test "every verb that uses ~/.fx needs an absolute home" {
    const NoHosts = struct {
        fn get(_: *anyopaque, _: ?runtime_mod.Notify) anyerror!?*Host {
            return null;
        }
        fn release(_: *anyopaque, _: *Host) void {}
        fn changed(_: *anyopaque) void {}
    };
    var unused: u8 = 0;
    for ([_][]const u8{ "", "relative/home" }) |home| {
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err: Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        const c: Context = .{
            .gpa = testing.allocator,
            .out = &out.writer,
            .err = &err.writer,
            .surface = .shell,
            .home = home,
            .workspace_root = "/Users/example/project",
            .hosts = .{ .context = &unused, .get = NoHosts.get, .release = NoHosts.release, .changed = NoHosts.changed },
            .agent_is_fx = false,
        };
        try testing.expectEqual(@as(u8, 1), run(c, &.{ "add", "probe", "http://127.0.0.1:9/mcp" }));
        try testing.expectEqualStrings("/mcp: HOME is not set to an absolute path\n", err.written());
        try testing.expectEqual(@as(u8, 0), run(c, &.{"help"}));
        try testing.expect(out.written().len > 0);
    }
}

test "fx's own agent cannot approve a project server on either surface, before any file is read" {
    const NoHosts = struct {
        fn get(_: *anyopaque, _: ?runtime_mod.Notify) anyerror!?*Host {
            return error.TestUnexpectedResult;
        }
        fn release(_: *anyopaque, _: *Host) void {}
        fn changed(_: *anyopaque) void {}
    };
    var unused: u8 = 0;
    for ([_]Surface{ .cli, .shell }) |surface| {
        for ([_][]const []const u8{ &.{ "approve", "docs" }, &.{ "approve", "--all" } }) |args| {
            var out: Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            var err: Writer.Allocating = .init(testing.allocator);
            defer err.deinit();
            // No home and hosts that fail the test if asked: the refusal must come before either is used.
            const c: Context = .{
                .gpa = testing.allocator,
                .out = &out.writer,
                .err = &err.writer,
                .surface = surface,
                .home = "",
                .workspace_root = "/Users/example/project",
                .hosts = .{ .context = &unused, .get = NoHosts.get, .release = NoHosts.release, .changed = NoHosts.changed },
                .agent_is_fx = true,
            };
            try testing.expectEqual(@as(u8, 1), run(c, args));
            const want = if (surface == .cli) "fx mcp" else "/mcp";
            const expected = try testing.allocator.print("{s} approve needs a person, so it does not run inside fx's own agent.\n", .{want});
            defer testing.allocator.free(expected);
            try testing.expectEqualStrings(expected, err.written());
            try testing.expectEqualStrings("", out.written());
        }
    }
}

test "list lines up its columns and keeps hostile names inert" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const statuses = [_]Status{
        .{ .name = "context7", .source = .profile, .transport = .http, .state = .ready, .tools = 2 },
        .{ .name = "x\x1b[2J", .source = .workspace, .transport = .stdio, .state = .waiting_for_approval },
    };
    var out: Writer.Allocating = .init(a);
    try writeList(&out.writer, a, &statuses);
    try testing.expectEqualStrings(
        \\NAME      SOURCE          TRANSPORT  STATUS
        \\context7  ~/.fx/mcp.json  http       ready · 2 tools
        \\x\x1b[2J  .mcp.json       stdio      waiting for approval
        \\
    , out.written());

    var json: Writer.Allocating = .init(a);
    try writeListJson(&json.writer, statuses[0..1], .{ .profile = "/h/.fx/mcp.json", .project = "/w/.mcp.json" });
    try testing.expectEqualStrings(
        \\{"servers":[{"name":"context7","source":"profile","file":"/h/.fx/mcp.json","transport":"http","status":"ready","login":null,"error":null,"tools_error":null,"tools_left_out":null,"tools":2}]}
        \\
    , json.written());
}

test "a refused tool list shows in the status, the JSON and a line of show, and an accepted one in none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const why = "\"tools\" is not a list";
    const statuses = [_]Status{
        .{ .name = "none", .source = .profile, .transport = .stdio, .state = .ready, .tools = 0, .tools_error = why },
        .{ .name = "older", .source = .profile, .transport = .stdio, .state = .ready, .tools = 3, .tools_error = why },
        .{ .name = "fine", .source = .profile, .transport = .stdio, .state = .ready, .tools = 3 },
    };
    var out: Writer.Allocating = .init(a);
    try writeList(&out.writer, a, &statuses);
    try testing.expectEqualStrings(
        \\NAME   SOURCE          TRANSPORT  STATUS
        \\none   ~/.fx/mcp.json  stdio      ready · tool list refused
        \\older  ~/.fx/mcp.json  stdio      ready · 3 tools · newer list refused
        \\fine   ~/.fx/mcp.json  stdio      ready · 3 tools
        \\
    , out.written());

    // `error` still says a server is down, and this one is not; `status` and `tools` keep their meaning.
    var json: Writer.Allocating = .init(a);
    try writeListJson(&json.writer, statuses[0..2], .{ .profile = "/h/.fx/mcp.json", .project = "/w/.mcp.json" });
    try testing.expectEqualStrings(
        \\{"servers":[{"name":"none","source":"profile","file":"/h/.fx/mcp.json","transport":"stdio","status":"ready","login":null,"error":null,"tools_error":"\"tools\" is not a list","tools_left_out":null,"tools":0},{"name":"older","source":"profile","file":"/h/.fx/mcp.json","transport":"stdio","status":"ready","login":null,"error":null,"tools_error":"\"tools\" is not a list","tools_left_out":null,"tools":3}]}
        \\
    , json.written());

    var lines: Writer.Allocating = .init(a);
    for (statuses) |s| try writeListRefusal(&lines.writer, s);
    try testing.expectEqualStrings(
        \\  tool list  refused: "tools" is not a list
        \\  tool list  newer list refused: "tools" is not a list. fx still uses the older list of 3 tools.
        \\
    , lines.written());
}

test "a tool list answered with a temporary status is unavailable in the show line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const words = "the server answered the list with HTTP 503, which is temporary";
    const none: Status = .{ .name = "web", .source = .profile, .transport = .http, .state = .ready, .tools_error = words, .tools_unavailable = 503 };
    var older = none;
    older.tools = 3;
    var refused = none;
    refused.tools_error = "the server answered the list with HTTP 403";
    refused.tools_unavailable = 0;

    var lines: Writer.Allocating = .init(a);
    for ([_]Status{ none, older, refused }) |s| try writeListRefusal(&lines.writer, s);
    try testing.expectEqualStrings(
        \\  tool list  unavailable: the server answered the list with HTTP 503, which is temporary
        \\  tool list  newer list unavailable: the server answered the list with HTTP 503, which is temporary. fx still uses the older list of 3 tools.
        \\  tool list  refused: the server answered the list with HTTP 403
        \\
    , lines.written());
}

test "a name that only a misspelled key holds gets a line with the key and the fix, and no other name does" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "{\"mcpServers\":{\"a\":{\"command\":\"x\"}},\"mcp_servers\":{\"b\":{\"command\":\"y\"}}}";
    try testing.expectEqualStrings(
        "b is in ~/.fx/mcp.json, but the key \"mcp_servers\" looks like a misspelling of \"mcpServers\", so fx doesn't read it. Move its servers into \"mcpServers\", then delete \"mcp_servers\", and run the command again.",
        (try misspelledKeyHint(arena, text, "b")) orelse return error.TestExpectedHint,
    );
    try testing.expect(try misspelledKeyHint(arena, text, "a") == null);
    try testing.expect(try misspelledKeyHint(arena, text, "c") == null);
    // The name is the person's text: made terminal-safe, as every other message does.
    const odd = "{\"mcp_servers\":{\"x\\u001b[2J\":{\"command\":\"y\"}}}";
    const hint = (try misspelledKeyHint(arena, odd, "x\x1b[2J")) orelse return error.TestExpectedHint;
    try testing.expect(std.mem.find(u8, hint, "\x1b") == null);
    // A key too long to show whole is named by how it starts, and the words end by saying to run the command again.
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(arena, "{\"mcp_servers");
    for (0..70) |_| try long.appendSlice(arena, "\u{e9}");
    try long.appendSlice(arena, "\":{\"b\":{\"command\":\"y\"}}}");
    const cut = (try misspelledKeyHint(arena, long.items, "b")) orelse return error.TestExpectedHint;
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
    try testing.expect(std.mem.startsWith(u8, cut, "b is in ~/.fx/mcp.json, but the key that starts with \"mcp_servers"));
    try testing.expect(std.mem.endsWith(u8, cut, "then delete that key, and run the command again."));
}

test "a refused add names a misspelled key by how it starts when it is too long to show whole, in words that end by saying to run the command again" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "{\"mcp_servers");
    for (0..70) |_| try text.appendSlice(arena, "\u{e9}");
    try text.appendSlice(arena, "\":{\"a\":{\"command\":\"x\"}}}");
    const key = (try project_config.misspelledKey(arena, text.items)).?;
    const words = try refusalWords(arena, .{ .misspelled = key });
    try std.testing.expect(std.unicode.utf8ValidateSlice(words));
    try std.testing.expect(std.mem.startsWith(u8, words, "the key that starts with \"mcp_servers"));
    try std.testing.expect(std.mem.endsWith(u8, words, "then delete that key, and run the command again"));
    try std.testing.expect(std.mem.find(u8, words, "the key \"mcp_servers") == null);
    // A key that fits is named whole, in the skip note's words.
    const small = (try project_config.misspelledKey(arena, "{\"mcp_servers\":{\"a\":{\"command\":\"x\"}}}")).?;
    try std.testing.expectEqualStrings(
        "the key \"mcp_servers\" looks like a misspelling of \"mcpServers\", so fx doesn't read it. Move its servers into \"mcpServers\", then delete \"mcp_servers\", and run the command again",
        try refusalWords(arena, .{ .misspelled = small }),
    );
}

test "an MCP file fx can't read gets fx's words, and only mcp.json's own errors name it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings(
        profile_paths.displayText("~/.fx/mcp.json is a link that loops or passes through too many links; replace it with a plain file"),
        profileConfigNotice(error.McpConfigLinkLoop).?,
    );
    try testing.expectEqualStrings(
        profile_paths.displayText("~/.fx/mcp.json is over 1 MB, the most fx reads; make it smaller"),
        profileConfigNotice(error.McpConfigTooLarge).?,
    );
    try testing.expectEqualStrings(
        profile_paths.displayText("~/.fx/mcp.json isn't a plain file; replace it with one"),
        profileConfigNotice(error.McpConfigNotPlainFile).?,
    );
    try testing.expectEqualStrings(profile_paths.displayText("~/.fx/mcp.json isn't valid JSON"), profileConfigNotice(error.McpConfigInvalidJson).?);
    // The same failures from a file this can't name, such as the project's
    // .mcp.json, keep their own words.
    try testing.expect(profileConfigNotice(error.SymLinkLoop) == null);
    try testing.expect(profileConfigNotice(error.AccessDenied) == null);
    try testing.expectEqualStrings("an MCP config file is a link that loops or passes through too many links; replace it with a plain file", describe(error.SymLinkLoop));
    try testing.expectEqualStrings("an MCP config file is over 1 MB, the most fx reads; make it smaller", describe(error.StreamTooLong));
    try testing.expectEqualStrings("it is a link that loops or passes through too many links; replace it with a plain file", try whyNot(a, error.SymLinkLoop, "/example/.mcp.json"));
    try testing.expectEqualStrings("it is over 1 MB, the most fx reads; make it smaller", try whyNot(a, error.StreamTooLong, "/example/.mcp.json"));
}

test "tools fx left out are said once, in the same words, by show's line and the JSON, and kept tools say nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const kept: Status = .{ .name = "kept", .source = .profile, .transport = .stdio, .state = .ready, .tools = 3 };
    try testing.expect((try droppedText(a, kept)) == null);

    var one = kept;
    one.dropped.add(.repeated_field, 1);
    try testing.expectEqualStrings("1 tool: a field is written twice", (try droppedText(a, one)).?);
    var two = kept;
    two.dropped.add(.over_limit, 2);
    try testing.expectEqualStrings("2 tools: a limit on size or nesting is passed", (try droppedText(a, two)).?);
    var escaped = kept;
    escaped.dropped.add(.escaped_name, 1);
    try testing.expectEqualStrings("1 tool: a name is written with an escape", (try droppedText(a, escaped)).?);
    var no_name = kept;
    no_name.dropped.add(.unnamed, 2);
    try testing.expectEqualStrings("2 tools: a name or schema is missing", (try droppedText(a, no_name)).?);
    var mixed = kept;
    mixed.dropped.add(.unnamed, 1);
    mixed.dropped.add(.unusable, 2);
    try testing.expectEqualStrings("3 tools: more than one reason", (try droppedText(a, mixed)).?);
    var escaped_and_missing = kept;
    escaped_and_missing.dropped.add(.unnamed, 1);
    escaped_and_missing.dropped.add(.escaped_name, 1);
    try testing.expectEqualStrings("2 tools: more than one reason", (try droppedText(a, escaped_and_missing)).?);

    // The JSON names the same count and reason, and is null for a list that kept every tool.
    one.name = "one";
    mixed.name = "mixed";
    escaped.name = "escaped";
    const statuses = [_]Status{ kept, one, mixed, escaped };
    var json: Writer.Allocating = .init(a);
    try writeListJson(&json.writer, &statuses, .{ .profile = "/h/.fx/mcp.json", .project = "/w/.mcp.json" });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json.written(), .{});
    const servers = parsed.object.get("servers").?.array.items;
    try testing.expect(servers[0].object.get("tools_left_out").? == .null);
    const left_one = servers[1].object.get("tools_left_out").?.object;
    try testing.expectEqual(@as(i64, 1), left_one.get("count").?.integer);
    try testing.expectEqualStrings("a field is written twice", left_one.get("reason").?.string);
    const left_mixed = servers[2].object.get("tools_left_out").?.object;
    try testing.expectEqual(@as(i64, 3), left_mixed.get("count").?.integer);
    try testing.expectEqualStrings("more than one reason", left_mixed.get("reason").?.string);
    const left_escaped = servers[3].object.get("tools_left_out").?.object;
    try testing.expectEqual(@as(i64, 1), left_escaped.get("count").?.integer);
    try testing.expectEqualStrings("a name is written with an escape", left_escaped.get("reason").?.string);
}

test "golden byte-exact mcp_host verbs usage, JSON, and status formatting" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // 1. writeJsonUsage
    var ju: Writer.Allocating = .init(a);
    try writeJsonUsage(&ju.writer, "mcp_list", "fx mcp list: ", "fx mcp list: unknown flag");
    try testing.expectEqualStrings("{\"kind\":\"mcp_list\",\"error\":\"unknown flag\",\"code\":\"InvalidLocalSurfaceArgs\"}\n", ju.written());

    // 2. writeListJson (profile + project + dropped)
    var dropped: @FieldType(Status, "dropped") = .{};
    dropped.add(.unnamed, 1);
    const statuses = [_]Status{
        .{ .name = "srv", .source = .profile, .transport = .http, .state = .ready, .tools = 2, .last_error = "warn" },
        .{ .name = "m1", .source = .workspace, .transport = .stdio, .state = .idle, .dropped = dropped },
        .{ .name = "web", .source = .profile, .transport = .http, .state = .idle, .signed_in = true, .tools = 4, .tools_known = true },
    };
    var lj: Writer.Allocating = .init(a);
    try writeListJson(&lj.writer, &statuses, .{ .profile = "/h/.fx/mcp.json", .project = "/w/.mcp.json" });
    try testing.expectEqualStrings(
        "{\"servers\":[{\"name\":\"srv\",\"source\":\"profile\",\"file\":\"/h/.fx/mcp.json\",\"transport\":\"http\",\"status\":\"ready\",\"login\":null,\"error\":\"warn\",\"tools_error\":null,\"tools_left_out\":null,\"tools\":2},{\"name\":\"m1\",\"source\":\"project\",\"file\":\"/w/.mcp.json\",\"transport\":\"stdio\",\"status\":\"idle\",\"login\":null,\"error\":null,\"tools_error\":null,\"tools_left_out\":{\"count\":1,\"reason\":\"a name or schema is missing\"},\"tools\":null},{\"name\":\"web\",\"source\":\"profile\",\"file\":\"/h/.fx/mcp.json\",\"transport\":\"http\",\"status\":\"idle\",\"login\":\"saved\",\"error\":null,\"tools_error\":null,\"tools_left_out\":null,\"tools\":4}]}\n",
        lj.written(),
    );

    // 3. droppedText, writeListRefusal
    try testing.expectEqualStrings("1 tool: a name or schema is missing", (try droppedText(a, statuses[1])).?);
    var lr: Writer.Allocating = .init(a);
    try writeListRefusal(&lr.writer, .{ .name = "x", .source = .profile, .transport = .http, .state = .ready, .tools = 1, .tools_error = "bad schema" });
    try testing.expectEqualStrings("  tool list  newer list refused: bad schema. fx still uses the older list of 1 tool.\n", lr.written());

    // 4. parse moved/usage messages
    try testing.expectEqualStrings("fx mcp auth is now fx mcp login NAME.", (try parse(a, .cli, &.{"auth"})).moved);
    try testing.expectEqualStrings("fx mcp list --connect is now fx mcp show NAME.", (try parse(a, .cli, &.{ "list", "--connect" })).moved);
    try testing.expectEqualStrings("fx mcp add needs a NAME.", (try parse(a, .cli, &.{"add"})).usage.message);
    try testing.expectEqualStrings("--env needs KEY=VALUE.", (try parse(a, .cli, &.{ "add", "--env", "NOEQ", "a", "--", "x" })).usage.message);
    try testing.expectEqualStrings("'  bad\\x09cmd  ' isn't an fx mcp command.", (try parse(a, .cli, &.{"  bad\tcmd  "})).usage.message);

    // 5. writeUsage across both surfaces + all verbs
    var u_out: Writer.Allocating = .init(a);
    for ([_]Surface{ .cli, .shell }) |surf| {
        try writeUsage(&u_out.writer, surf, null);
        for (std.enums.values(Verb)) |v| try writeUsage(&u_out.writer, surf, v);
    }
    var h: u64 = 0xcbf29ce484222325;
    for (u_out.written()) |b| h = (h ^ b) *% 0x100000001b3;
    try testing.expectEqual(@as(u64, 11108683426486067517), h);

    var bad_utf8: Writer.Allocating = .init(a);
    try writeJsonUsage(&bad_utf8.writer, "usage", "fx mcp", "bad\xff");
    try testing.expectEqualStrings("{\"kind\":\"usage\",\"error\":[98,97,100,255],\"code\":\"InvalidLocalSurfaceArgs\"}\n", bad_utf8.written());
}

test "safeUrl draws a sign-in address whole up to the sign-in limit, then cuts it with ..." {
    // `fx mcp login` prints the address through
    // `safeUrl`, which must keep the limit every drawn sign-in address has.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const max = menu.max_sign_in_text_bytes;
    try std.testing.expectEqualStrings("", try safeUrl(a, ""));

    const whole = try a.alloc(u8, max);
    @memset(whole, 'a');
    try std.testing.expectEqualStrings(whole, try safeUrl(a, whole));

    const longer = try a.alloc(u8, max + 1);
    @memset(longer, 'a');
    const cut = try safeUrl(a, longer);
    try std.testing.expectEqual(max, cut.len);
    try std.testing.expectEqualStrings(longer[0 .. max - 3], cut[0 .. max - 3]);
    try std.testing.expect(std.mem.endsWith(u8, cut, "..."));

    // A bidi override and a control byte show as escapes, and the terminal
    // acts on neither.
    const hostile = try safeUrl(a, "https://example.com/\u{202e}x\x1b[2J");
    try std.testing.expect(std.mem.find(u8, hostile, "\u{202e}") == null);
    try std.testing.expect(std.mem.findScalar(u8, hostile, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, hostile, "\\u{202e}") != null);
}

const mcp_server_name_and_menu_dispatch_buffer_bytes = 512;

fn fuzzMcpServerNameAndMenuDispatch(_: void, smith: *std.testing.Smith) !void {
    var buffer: [mcp_server_name_and_menu_dispatch_buffer_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    const selector: u8 = if (raw.len > 0) raw[0] else 0;
    const body = if (raw.len > 1) raw[1..] else &[_]u8{};
    const split = if (body.len > 0) @as(usize, selector) % (body.len + 1) else 0;
    const name = body[0..split];
    const arg_query = body[split..];

    const is_empty = name.len == 0;
    const starts_dash = name.len > 0 and name[0] == '-';
    try testing.expectEqual(starts_dash, project_config.serverNameReadsAsOption(name));
    if (is_empty or starts_dash) {
        try testing.expect(!isValidServerName(name));
    }

    const Source = @FieldType(Status, "source");
    for (std.enums.values(menu.Choice)) |choice| {
        for (std.enums.values(Source)) |source| {
            const cmd = menuCommand(.{ .choice = choice, .server = name, .source = source });
            try testing.expect(cmd != .help);
            switch (choice) {
                .login => {
                    try testing.expectEqualStrings(name, cmd.login.name);
                    try testing.expect(cmd.login.browser);
                },
                .logout => try testing.expectEqualStrings(name, cmd.logout),
                .approve => {
                    const target = cmd.approve.name orelse return error.TestExpectedEqual;
                    try testing.expectEqualStrings(name, target);
                },
                .reject => try testing.expectEqualStrings(name, cmd.reject),
                .remove => {
                    try testing.expectEqualStrings(name, cmd.remove.name);
                    const want_file: ?config_file.File = switch (source) {
                        .profile => .profile,
                        .workspace => .project,
                        .acp => null,
                    };
                    try testing.expectEqual(want_file, cmd.remove.file);
                },
            }
        }
    }

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `parse` must never turn an empty or leading-dash name into `.add`.
    if (is_empty or starts_dash) {
        const parsed = try parse(arena, .cli, &.{ "add", "--no-login", name, "https://example.com/mcp" });
        switch (parsed) {
            .command => |c| try testing.expect(c != .add),
            .usage, .moved => {},
        }
        if (std.mem.eql(u8, name, "-")) try testing.expect(parsed == .usage);
    }

    // Config parsers skip empty and leading-dash entries with a diagnostic while keeping a sibling.
    const sibling = if (std.mem.eql(u8, name, "helper")) "sibling" else "helper";
    var ws_json: std.ArrayList(u8) = .empty;
    try ws_json.appendSlice(arena, "{\"mcpServers\":{");
    try text_utils.appendJsonAsciiEscapedForTest(arena, &ws_json, name);
    try ws_json.appendSlice(arena, ":{\"command\":\"/usr/bin/true\"},\"");
    try ws_json.appendSlice(arena, sibling);
    try ws_json.appendSlice(arena, "\":{\"command\":\"/usr/bin/true\"}}}");

    const ws = try project_config.parseWorkspaceJson(arena, ws_json.items, .workspace, .{});
    var ws_has_sibling = false;
    for (ws.configs.items) |cfg| {
        try testing.expect(cfg.name.len > 0 and cfg.name[0] != '-');
        if (std.mem.eql(u8, cfg.name, sibling)) ws_has_sibling = true;
    }
    try testing.expect(ws_has_sibling);
    if (is_empty or starts_dash) {
        const want_problem: project_config.EntryProblem = if (is_empty) .name_empty else .name_leading_dash;
        const want_phrase = if (is_empty) "was skipped: its name is empty." else "was skipped: its name starts with \"-\".";
        try testing.expectEqual(@as(usize, 1), ws.configs.items.len);
        try testing.expectEqual(@as(usize, 1), ws.diagnostics.items.len);
        const diag = ws.diagnostics.items[0];
        try testing.expectEqual(want_problem, diag.problem.?);
        const rendered = try project_config.renderWorkspaceDiagnostic(arena, diag);
        try testing.expect(std.mem.find(u8, rendered, want_phrase) != null);
        const decoded_key = diag.server_name orelse return error.TestExpectedEqual;
        if (is_empty) try testing.expectEqual(@as(usize, 0), decoded_key.len);
        try testing.expectEqual(want_problem, (try project_config.entryProblemIn(arena, false, ws_json.items, decoded_key)).?);
    }

    var prof_json: std.ArrayList(u8) = .empty;
    try prof_json.appendSlice(arena, "{\"mcp\":{");
    try text_utils.appendJsonAsciiEscapedForTest(arena, &prof_json, name);
    try prof_json.appendSlice(arena, ":{\"command\":[\"/usr/bin/true\"]},\"");
    try prof_json.appendSlice(arena, sibling);
    try prof_json.appendSlice(arena, "\":{\"command\":[\"/usr/bin/true\"]}}}");

    var notes: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
    const prof_configs = try project_config.parseProfileServers(arena, prof_json.items, &notes);
    var prof_has_sibling = false;
    for (prof_configs.items) |cfg| {
        try testing.expect(cfg.name.len > 0 and cfg.name[0] != '-');
        if (std.mem.eql(u8, cfg.name, sibling)) prof_has_sibling = true;
    }
    try testing.expect(prof_has_sibling);
    if (is_empty) {
        try testing.expectEqual(@as(usize, 1), prof_configs.items.len);
        try testing.expectEqual(@as(usize, 1), notes.items.len);
        try testing.expectEqual(project_config.EntryProblem.name_empty, notes.items[0].problem.?);
        try testing.expectError(error.McpConfigEmptyName, project_config.parseProfileServers(arena, prof_json.items, null));
    } else if (starts_dash) {
        try testing.expectEqual(@as(usize, 1), prof_configs.items.len);
        try testing.expectEqual(@as(usize, 1), notes.items.len);
        try testing.expectEqual(project_config.EntryProblem.name_leading_dash, notes.items[0].problem.?);
        try testing.expectError(error.McpConfigLeadingDashName, project_config.parseProfileServers(arena, prof_json.items, null));
    }

    // `/mcp` runtime argument completion returns 0 matches whenever any token starts with `-`.
    const group = [_]command_specs.ArgumentCompletion{
        .{ .full = "/mcp approve --all" },
        .{ .full = "/mcp approve all" },
        .{ .full = "/mcp approve ops--all" },
        .{ .full = "/mcp approve helper" },
        .{ .full = "/mcp remove global" },
        .{ .full = "/mcp reject all" },
        .{ .full = "/mcp login browser" },
        .{ .full = "/mcp logout all" },
        .{ .full = "/mcp show helper" },
    };
    var registry: command_specs.SlashRegistry = .{};
    registry.argument_groups = .{ &group, &.{}, &.{} };
    const verbs = [_][]const u8{ "approve", "reject", "remove", "login", "logout", "show" };
    const verb = verbs[selector % verbs.len];
    var qbuf: [mcp_server_name_and_menu_dispatch_buffer_bytes + 32]u8 = undefined;
    const input = try std.mem.print(&qbuf, "/mcp {s} {s}", .{ verb, arg_query });
    var has_option = false;
    var tokens = std.mem.tokenizeAny(u8, arg_query, " \t\r\n");
    while (tokens.next()) |token| {
        const first = std.mem.trimStart(u8, token, "'\"\\");
        if (first.len > 0 and first[0] == '-') {
            has_option = true;
            break;
        }
    }
    const count = command_specs.slashCompletionCount(registry, input);
    try testing.expect(count <= group.len);
    if (has_option) {
        try testing.expectEqual(@as(usize, 0), count);
        try testing.expectEqualStrings(input, command_specs.resolveSlashSubmission(registry, input, 0));
    }
}

test "MCP server names and menu dispatch reject empty or leading-dash names and never re-parse menu targets on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzMcpServerNameAndMenuDispatch, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00-- --all",
            "\x01--all\x00-h",
            "\x02-h--global",
            "\x05--all-- --all",
            "\x06helperal",
            "\x07my--srv'--' --all",
        }) ++ @import("fuzz_corpus").mcp_server_name_and_menu_dispatch.*),
    });
}

test "every saved input of the mcp_server_name_and_menu_dispatch fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_server_name_and_menu_dispatch, mcp_server_name_and_menu_dispatch_buffer_bytes);
}

test "maskTarget masks URL credentials and secret command args without altering plain targets" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { is_url: bool, raw: []const u8, want: []const u8 }{
        .{ .is_url = true, .raw = "https://api.example/mcp?token=tok_test_URL_SECRET&q=1", .want = "https://api.example/mcp?token=[redacted]&q=1" },
        .{ .is_url = true, .raw = "https://api.example/mcp?api_key=tok_test_URL_SECRET", .want = "https://api.example/mcp?api_key=[redacted]" },
        .{ .is_url = true, .raw = "https://api.example/mcp?api-key=tok_test_URL_SECRET", .want = "https://api.example/mcp?api-key=[redacted]" },
        .{ .is_url = true, .raw = "https://api.example/mcp?key=tok_test_URL_SECRET", .want = "https://api.example/mcp?key=[redacted]" },
        .{ .is_url = true, .raw = "https://user:pw_test_SECRET@api.example/mcp", .want = "https://[redacted]@api.example/mcp" },
        .{ .is_url = false, .raw = "./docs.py --token=tok_test_ARG_SECRET", .want = "./docs.py --token=[redacted]" },
        .{ .is_url = false, .raw = "./docs.py --api_key=tok_test_ARG_SECRET", .want = "./docs.py --api_key=[redacted]" },
        .{ .is_url = false, .raw = "./docs.py " ++ "ghp_" ++ "1234567890abcdef1234567890abcdef1234", .want = "./docs.py [redacted]" },
        .{ .is_url = false, .raw = "./docs-v2.py", .want = "./docs-v2.py" },
        .{ .is_url = true, .raw = "https://web.example/mcp", .want = "https://web.example/mcp" },
        .{ .is_url = false, .raw = "'${WORKSPACE_MCP_COMMAND}' '${WORKSPACE_MCP_FIXTURE}'", .want = "'${WORKSPACE_MCP_COMMAND}' '${WORKSPACE_MCP_FIXTURE}'" },
        .{ .is_url = true, .raw = "", .want = "" },
        .{ .is_url = false, .raw = "", .want = "" },
    };
    for (cases) |c| {
        try testing.expectEqualStrings(c.want, try maskTarget(a, c.is_url, c.raw));
    }
    const masked_cmd = try config_mod.maskedCommandLine(a, "./docs.py", &.{ "--token", "tok_test_TWOARG", "-H", "Authorization: Bearer tok_test_HDR" });
    try testing.expectEqualStrings("./docs.py --token [redacted] -H 'Authorization: [redacted]'", try maskTarget(a, false, masked_cmd));
    const bad_add = (try parseCli(a, &.{ "add", "web", "w.example?token=tok_test_BADURL" })).usage.message;
    try testing.expectEqualStrings("'w.example?token=[redacted]' isn't a URL. A stdio server's command goes after --.", bad_add);
    const bad_pg = (try parseCli(a, &.{ "add", "bad", "postgres://u:tok_test_ADDPG@db/x" })).usage.message;
    try testing.expectEqualStrings("'postgres://[redacted]@db/x' isn't a URL. A stdio server's command goes after --.", bad_pg);
}
