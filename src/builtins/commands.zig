const std = @import("std");
const command_router = @import("../core/slash_commands/command_router.zig");
const command_specs = @import("../core/slash_commands/command_specs.zig");
const tool_bridge = @import("../core/tool_bridge/tool_bridge.zig");
const provider_catalog = @import("../core/auth/provider_catalog.zig");
const experiments = @import("../core/config/experiments.zig");
const doctor_areas = @import("../core/cli/doctor_areas.zig");

const Allocator = std.mem.Allocator;

pub const TopLevelKind = command_specs.TopLevelKind;
pub const TopLevelSpec = command_specs.TopLevelSpec;
pub const TopLevelHelpGroup = command_specs.TopLevelHelpGroup;
pub const TopLevelFlag = command_specs.TopLevelFlag;
pub const TopLevelExample = command_specs.TopLevelExample;
pub const TopLevelResource = command_specs.TopLevelResource;
pub const TopLevelRegistry = command_specs.TopLevelRegistry;
pub const HelpStyle = command_specs.HelpStyle;
pub const SlashKind = command_specs.SlashKind;
pub const SlashPresentationCategory = command_specs.SlashPresentationCategory;
pub const SlashSpec = command_specs.SlashSpec;
pub const SlashRegistry = command_specs.SlashRegistry;

const json_option = command_specs.OptionDoc{ .flag = "--json", .description = "Emit machine-readable JSON instead of text" };

/// Options for local commands that only take `--json`.
const json_only_option_docs = [_]command_specs.OptionDoc{json_option};

/// Puts one doc for each catalog provider, keyed by its slug, in catalog order.
fn inCatalogOrder(comptime docs: []const command_specs.SubcommandDoc) [provider_catalog.entries.len]command_specs.SubcommandDoc {
    if (docs.len != provider_catalog.entries.len) @compileError("each catalog provider needs exactly one doc");
    var ordered: [provider_catalog.entries.len]command_specs.SubcommandDoc = undefined;
    for (&ordered, provider_catalog.entries) |*slot, entry| {
        slot.* = for (docs) |doc| {
            if (std.mem.eql(u8, doc.usage, entry.slug)) break doc;
        } else @compileError("no doc for provider " ++ entry.slug);
    }
    return ordered;
}

pub const login_usage = "login [" ++ provider_catalog.slug_choices ++ "] [--api-key]";
pub const logout_usage = "logout [" ++ provider_catalog.slug_choices ++ "] [--disconnect]";

const login_providers = inCatalogOrder(&.{
    .{ .usage = "vercel", .description = "Vercel AI Gateway (the default when fx can't ask in a terminal)", .options = &login_option_docs },
    .{ .usage = "google", .description = "Sign in with Google (AI Ultra), or paste a Gemini API key with --api-key", .options = &google_login_options },
    .{ .usage = "codex", .description = "ChatGPT subscription" },
    .{ .usage = "grok", .description = "Grok subscription" },
});

const login_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--api-key", .description = "Paste an AI Gateway or Gemini API key instead of signing in through the browser" },
};

const google_login_options = [_]command_specs.OptionDoc{
    .{ .flag = "--api-key", .description = "Paste a Gemini API key" },
};

const google_logout_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--disconnect", .description = "Also disconnect your Google Account from fx" },
};

const logout_providers = inCatalogOrder(&.{
    .{ .usage = "vercel", .description = "Vercel AI Gateway (the default)" },
    .{ .usage = "google", .description = "Google AI Ultra plan or Gemini API key", .options = &google_logout_option_docs },
    .{ .usage = "codex", .description = "ChatGPT subscription" },
    .{ .usage = "grok", .description = "Grok subscription" },
});

/// The most sessions one page of `fx sessions` returns. Its help, its parser,
/// and the session store's page check read it from here.
pub const sessions_limit_max = 100;
const sessions_limit_flag = std.fmt.comptimePrint("--limit <1-{d}>", .{sessions_limit_max});

const sessions_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--live", .description = "List only the sessions an fx process has open now, with their subagents" },
    .{ .flag = "--all", .description = "List saved sessions across every workspace in this profile" },
    .{ .flag = sessions_limit_flag, .description = "Set the maximum sessions returned per page" },
    .{ .flag = "--cursor <cursor>", .description = "Continue from a prior sessions result" },
    json_option,
};

const sessions_convert_option_docs = [_]command_specs.OptionDoc{json_option};

const sessions_subcommands = [_]command_specs.SubcommandDoc{
    .{ .usage = "ls", .description = "List saved sessions (default)", .options = &sessions_option_docs },
    .{ .usage = "convert", .description = "Convert every session saved in the previous format", .options = &sessions_convert_option_docs },
};

const models_subcommands = [_]command_specs.SubcommandDoc{
    .{ .usage = "ls", .description = "List available models (default)", .options = &.{json_option} },
};

const usage_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--period <today|7d|month>", .description = "Select the period, in UTC days (default: month)" },
    json_option,
};

/// Options for `fx doctor`. Its parser in `src/core/cli/cli_surface.zig`
/// reads this list, so help and parsing can't disagree.
const doctor_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--all", .description = "Check every area" },
    json_option,
    .{ .flag = "--fix", .description = "Check sessions, and remove old terminal and side folders whose session is gone" },
    .{ .flag = "--deep", .description = "Check sessions, reading every saved file of each one, with no time limit; slower" },
};

/// The areas `fx doctor` checks, from the table its parser reads.
const doctor_area_docs = blk: {
    const areas = std.enums.values(doctor_areas.Area);
    var docs: [areas.len]command_specs.SubcommandDoc = undefined;
    for (areas, &docs) |area, *doc| doc.* = .{ .usage = @tagName(area), .description = capitalized(area.summary()), .options = &doctor_option_docs };
    const final = docs;
    break :blk final;
};

/// `text` with its first letter in capitals, as help writes each description.
fn capitalized(comptime text: []const u8) []const u8 {
    comptime {
        var out: [text.len]u8 = text[0..text.len].*;
        out[0] = std.ascii.toUpper(out[0]);
        const final = out;
        return &final;
    }
}

const upgrade_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--channel <stable|dev>", .description = "Select and remember the release channel" },
    json_option,
};

const workspace_option_docs = [_]command_specs.OptionDoc{json_option};

const workspace_subcommands = [_]command_specs.SubcommandDoc{
    .{ .usage = "list", .description = "List the primary and additional directories (default)" },
    .{ .usage = "add PATH", .description = "Persist an existing additional directory" },
    .{ .usage = "remove PATH", .description = "Remove an additional directory" },
    .{ .usage = "clear", .description = "Remove all additional directories" },
};

pub const theme_subcommands = [_]command_specs.SubcommandDoc{
    .{ .usage = "list", .description = "List the themes /theme offers, with why one does not load (default)", .options = &.{json_option}, .aliases = &.{"ls"} },
    .{ .usage = "show", .description = "Show the theme in use, where it comes from, and its light or dark mode", .options = &.{json_option} },
    .{ .usage = "check <name|path>", .description = "Check a theme's files: every value fx can't use, and every key it ignores", .options = &.{json_option} },
    .{ .usage = "set <name>", .description = "Save a theme in ~/.fx/settings.json, as fx config set theme does", .options = &.{json_option} },
    .{ .usage = "schema", .description = "Print the JSON Schema for a theme file, with every slot" },
};

const config_subcommands = [_]command_specs.SubcommandDoc{
    .{ .usage = "list", .description = "List the values set in each settings file (default)", .options = &config_options },
    .{ .usage = "get <key>", .description = "Print the value fx uses for a setting", .options = &config_options },
    .{ .usage = "set <key> <value>", .description = "Save a preference in ~/.fx/settings.json", .settable_key = true },
    .{ .usage = "unset <key>", .description = "Remove a preference from ~/.fx/settings.json", .settable_key = true },
    .{ .usage = "schema", .description = "Print the JSON Schema for ~/.fx/settings.json", .options = &config_schema_options },
};

const config_schema_options = [_]command_specs.OptionDoc{
    .{ .flag = "--project", .description = "Print the schema for a project .fx.json instead" },
};

/// Every flag `fx config` parses: its own and `schema --project`.
const config_parse_option_docs = config_options ++ config_schema_options;

const config_options = [_]command_specs.OptionDoc{
    .{ .flag = "--global", .description = "Only the profile's own settings" },
    .{ .flag = "--workspace", .description = "Only this workspace's override in the profile (list and get)" },
    .{ .flag = "--show-origin", .description = "Start each line with where the value is set" },
    json_option,
};

/// `current` and `info` stay last, and only their rows name them: while the
/// `child_cooperation` experiment is off, the registry leaves them out
/// (`TopLevelRegistry.withoutChildCooperation`), so help shows no trace of them.
const session_subcommands = [_]command_specs.SubcommandDoc{
    .{ .usage = "last", .description = "Inspect the current workspace session" },
    .{ .usage = "resume [last|<id>|<folder>]", .description = "Resume the latest workspace session or a session by id" },
    .{ .usage = "fork <last|id>", .description = "Copy a saved or live session into a new session", .options = &session_fork_option_docs },
    .{ .usage = "recover <id>", .description = "Copy a recoverable corrupt session into a new session" },
    .{ .usage = "current", .description = "Inspect the session of the fx agent that runs this command, from FX_SESSION_ID and FX_AGENT" },
    .{ .usage = "info [--json]", .description = "Ask the live fx session what this command runs in and what it may ask", .options = &session_info_option_docs },
};

/// The most turns `fx session --tail` shows. Its help, its parser, and the
/// auto-mode check of `fx session current` read it from here.
pub const session_tail_max_turns = 1_000;
const session_tail_flag = std.fmt.comptimePrint("--tail <1-{d}>", .{session_tail_max_turns});

const session_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--id <id>", .description = "Inspect a saved session by exact id" },
    .{ .flag = session_tail_flag, .description = "Show only the last turns, each under its own number" },
    json_option,
};

const session_fork_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--id <id>", .description = "Fork a saved session by exact id" },
    json_option,
};

const session_info_option_docs = [_]command_specs.OptionDoc{json_option};

const acp_option_docs = agentRunOptions("sessions this server starts", "", .without_provider_order) ++ [_]command_specs.OptionDoc{
    .{ .flag = "--log-file <path>", .description = "Write ACP logs to a file" },
};

pub const acp_usage = "acp " ++ agent_run_usage_base ++ " [--log-file <path>] [login]";

const pr_option_docs = agentRunOptions("this request", saved_choice, .with_provider_order) ++ [_]command_specs.OptionDoc{
    .{ .flag = "--create", .description = "Publish the drafted pull request via the GitHub CLI" },
};

const issue_options = agentRunOptions("this request", saved_choice, .with_provider_order) ++ [_]command_specs.OptionDoc{
    .{ .flag = "--create", .description = "Publish the drafted issue via the GitHub CLI" },
};

const replay_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--frames", .description = "Render each captured frame" },
    .{ .flag = "--golden <path>", .description = "Write the final rendered grid to a file" },
    .{ .flag = "--frames-dir <path>", .description = "Write rendered frames to a directory" },
    json_option,
};

const tool_agent_message_options = [_]command_specs.OptionDoc{
    .{ .flag = "--instructions <text>", .description = "System instructions when starting a new subagent" },
    .{ .flag = "--model <id>", .description = "Override the subagent's model" },
    .{ .flag = "--effort <level>", .description = "Override the subagent's reasoning effort" },
    .{ .flag = "--profile <name>", .description = "Start the subagent in an agent profile" },
    .{ .flag = "--report <final|every_turn|never>", .description = "When the subagent reports back" },
};

const tool_skill_subcommands = [_]command_specs.SubcommandDoc{
    .{ .usage = "list", .description = "List visible skills as NAME<TAB>DESCRIPTION" },
    .{ .usage = "open NAME [FILE]", .description = "Print a skill or one of its files" },
};

const tool_ask_options = [_]command_specs.OptionDoc{
    .{ .flag = "--option <label>", .description = "One answer to offer; give 2 to 6" },
};
const tool_search_options = [_]command_specs.OptionDoc{
    .{ .flag = "--allow-domain <domain>", .description = "Only results from this domain; repeat for more" },
    .{ .flag = "--block-domain <domain>", .description = "Skip results from this domain; repeat for more" },
};

const tool_agent_subcommands = [_]command_specs.SubcommandDoc{
    .{ .usage = "message NAME TEXT", .description = "Message or start a subagent; options take a value after a space or as --flag=value", .options = &tool_agent_message_options },
    .{ .usage = "wait", .description = "Wait for a subagent report or until none work" },
    .{ .usage = "status [NAME]", .description = "Show subagent state" },
    .{ .usage = "stop NAME", .description = "Stop a subagent's running turn" },
    .{ .usage = "close NAME", .description = "Close a subagent for good" },
};

/// The `tool` command's one-line summary. A build without the bash tool bridge
/// still names the command, so its help never shows an empty summary.
fn toolSummary(comptime bridge_supported: bool) []const u8 {
    return if (bridge_supported) "Run bash-tool file, web, skill, and subagent commands" else "Bash tool commands (not available in this host)";
}

/// The `tool` command's usage, shared by its help entry and the top-level list.
fn toolUsage(comptime bridge_supported: bool) []const u8 {
    return if (bridge_supported) "tool <command> ..." else "tool";
}

/// `fx hook` options for list, show, enable, and disable: `--json` only.
const hook_option_docs = [_]command_specs.OptionDoc{json_option};

/// `--match <value>` for `fx hook test`: the tool name, trigger, or other value hooks match on.
const hook_match_option = command_specs.OptionDoc{ .flag = "--match <value>", .description = "Tool name, trigger, or other value the hooks match on" };

/// `--input <json>` for `fx hook test`: a JSON object whose keys become the event's fields.
const hook_input_option = command_specs.OptionDoc{ .flag = "--input <json>", .description = "JSON object whose keys become the event's fields" };

/// `fx hook test` options.
const hook_test_options = [_]command_specs.OptionDoc{ hook_match_option, hook_input_option, json_option };

/// How many recent runs `fx hook log` shows when `--limit` is not given. Its
/// help and its parser read it from here.
pub const hook_log_default_limit = 20;

/// Longest text `fx ask --json` shows of one tool call argument string or
/// result, in bytes.
pub const ask_tool_call_text_max_bytes = 4096;
const ask_tool_call_detail = std.fmt.comptimePrint(
    "Each JSON tool_calls entry has its call_id, its arguments with secret-named keys masked and each string cut after {d} bytes, started_at and ended_at in UTC, and duration_ms. result holds the first {d} bytes of what the model read, masked, with its full size in bytes and whether it was truncated. Free text, such as result.text, a string argument, command_result.command, and a tool_start target, stops before its first line that names a secret, such as a line with api_key or token, and ends with a cut marker. --stream-events tool_start lines add arguments and started_at, and tool_end lines add ended_at and duration_ms.",
    .{ ask_tool_call_text_max_bytes, ask_tool_call_text_max_bytes },
);
/// `--limit <n>` for `fx hook log`: how many recent runs to show.
const hook_limit_option = command_specs.OptionDoc{ .flag = "--limit <n>", .description = std.fmt.comptimePrint("Most recent runs to show, at least 1 (default {d})", .{hook_log_default_limit}) };

/// `fx hook log` options.
const hook_log_options = [_]command_specs.OptionDoc{ hook_limit_option, json_option };

/// Every flag the `fx hook` parser reads. Each subcommand offers only its own.
const hook_parse_option_docs = [_]command_specs.OptionDoc{ json_option, hook_match_option, hook_input_option, hook_limit_option };

/// `fx hook` subcommands. `ls` names the list action and is not listed.
const hook_subcommands = [_]command_specs.SubcommandDoc{
    .{ .usage = "list", .description = "List the hooks for this workspace and whether each runs", .options = &hook_option_docs },
    .{ .usage = "show ID", .description = "Show one hook: its event, matcher, command, file, and trust", .options = &hook_option_docs },
    .{ .usage = "trust", .description = "Trust this folder's hooks and your own new or changed hook files, after a list of each hook", .options = &hook_option_docs },
    .{ .usage = "untrust", .description = "Remove this folder's trust, so its hooks and the servers in .mcp.json wait for trust again", .options = &hook_option_docs },
    .{ .usage = "enable ID", .description = "Let a disabled hook run again in this workspace", .options = &hook_option_docs },
    .{ .usage = "disable ID", .description = "Stop a hook from running in this workspace", .options = &hook_option_docs },
    .{ .usage = "test EVENT", .description = "Run the matching hooks for an event on a sample input, trusted or not, and show what they answered; the hook commands really run", .options = &hook_test_options },
    .{ .usage = "log", .description = "Show the most recent hook runs: the event, how many hooks ran, and what they decided", .options = &hook_log_options },
};

const tool_subcommands: []const command_specs.SubcommandDoc = if (tool_bridge.supported) &.{
    .{ .usage = "edit PATH", .description = "Change a file with SEARCH/REPLACE blocks on stdin" },
    .{ .usage = "write PATH", .description = "Write a whole file from stdin" },
    .{ .usage = "skill <list|open>", .description = "List or read visible skills", .subcommands = &tool_skill_subcommands },
    .{ .usage = "agent <message|wait|status|stop|close>", .description = "Message, wait for, check, stop, or close subagents", .subcommands = &tool_agent_subcommands },
    .{ .usage = "view PATH", .description = "Attach an image file for the model to see" },
    .{ .usage = "tty start CMD", .description = "Start a program in a terminal session, and print its ID and screen" },
    .{ .usage = "tty send ID KEYS", .description = "Send keys to a terminal session, and print its screen; $'ls\\n' types ls and presses Enter" },
    .{ .usage = "tty stop ID", .description = "Stop a terminal session" },
    .{ .usage = "ask QUESTION --option LABEL...", .description = "Ask the person a question and print the answer", .options = &tool_ask_options },
    .{ .usage = "web URL", .description = "Fetch a web page as text" },
    .{ .usage = "search QUERY [--allow-domain D]... [--block-domain D]...", .description = "Search the web and print the results; give one kind of domain filter, not both", .options = &tool_search_options },
} else &.{};

/// The `fx mcp` subcommands.
const mcp_subcommands = [_]command_specs.SubcommandDoc{
    .{ .usage = "list", .description = "List configured servers; starts none", .options = &mcp_list_option_docs },
    .{ .usage = "show NAME", .description = "Connect to a server: status, version, and tools", .options = &mcp_show_option_docs },
    .{
        .usage = "add NAME URL",
        .description = "Add an HTTP server, or a command after --",
        .subcommands = &.{.{ .usage = "slack", .description = "Add Slack's server" }},
        .options = &mcp_add_option_docs,
    },
    .{ .usage = "remove NAME", .description = "Remove a server and its login", .options = &mcp_scope_option_docs },
    .{ .usage = "login NAME", .description = "Sign in to an HTTP server", .options = &mcp_login_option_docs },
    .{ .usage = "logout NAME", .description = "Sign out and delete the login" },
    .{ .usage = "approve NAME", .description = "Approve a project server from .mcp.json", .options = &mcp_approve_option_docs },
    .{ .usage = "reject NAME", .description = "Reject a project server" },
    .{
        .usage = "call TOOL [JSON | -]",
        .description = "Run an MCP tool from a command fx's shell tool runs",
        .subcommands = &.{
            .{ .usage = "list SERVER", .description = "List a server's tools" },
            .{ .usage = "search QUERY...", .description = "Find the tools that match QUERY" },
            .{ .usage = "help TOOL", .description = "Show a tool's arguments" },
        },
    },
};

// The flags of the `fx mcp` and `/mcp` verbs, which `src/core/mcp_host/verbs.zig`
// parses and completion offers.

/// `--global` names ~/.fx/mcp.json, the default, and `--project` the
/// project's .mcp.json.
const mcp_scope_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--global", .description = "Use mcp.json in the fx profile (~/.fx, or $FX_HOME), the default" },
    .{ .flag = "--profile", .description = "", .replacement = "use --global" },
    .{ .flag = "--project", .description = "Use the project's .mcp.json" },
};
const mcp_add_option_docs = mcp_scope_option_docs ++ [_]command_specs.OptionDoc{
    .{ .flag = "--env <KEY=VALUE>", .description = "Set an environment variable for a command server" },
    .{ .flag = "--header <KEY=VALUE>", .description = "Send a header to an HTTP server" },
    .{ .flag = "--no-login", .description = "Don't sign in to an HTTP server that needs a login" },
};
/// `list --connect` moved to `show NAME`; it is read to say so.
const mcp_connect_option: command_specs.OptionDoc = .{ .flag = "--connect", .description = "Moved to show NAME", .hidden = true };
/// `fx mcp list` options; `fx mcp --help` shows them in its usage line.
const mcp_list_option_docs = [_]command_specs.OptionDoc{ json_option, mcp_connect_option };
/// `/mcp list` in a session prints no JSON.
const mcp_list_shell_option_docs = [_]command_specs.OptionDoc{mcp_connect_option};
const mcp_show_option_docs = [_]command_specs.OptionDoc{json_option};
const mcp_login_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--no-browser", .description = "Print the sign-in address instead of opening it" },
};
const mcp_approve_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--all", .description = "Approve every project server" },
};

const mod_add_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--yes", .description = "Skip the install or update confirmation prompt" },
};
const mod_list_option_docs = [_]command_specs.OptionDoc{json_option};
const mod_show_option_docs = [_]command_specs.OptionDoc{json_option};
const mod_option_docs = mod_add_option_docs ++ [_]command_specs.OptionDoc{
    .{ .flag = "--json", .description = "Print JSON output for list or show" },
};

const mod_subcommands = [_]command_specs.SubcommandDoc{
    .{ .usage = "list", .description = "List installed mods", .options = &mod_list_option_docs },
    .{ .usage = "show NAME", .description = "Show details for an installed mod", .options = &mod_show_option_docs },
    .{ .usage = "add SOURCE", .description = "Install a mod from a folder or git URL[@ref]", .options = &mod_add_option_docs },
    .{ .usage = "update [NAME]", .description = "Update one mod, or every installed mod", .options = &mod_add_option_docs },
    .{ .usage = "enable NAME", .description = "Enable an installed mod (alias: on)" },
    .{ .usage = "disable NAME", .description = "Disable an installed mod (alias: off)" },
    .{ .usage = "remove NAME", .description = "Remove an installed mod" },
};

const permission_modes = [_][]const u8{ "ask", "auto", "full-access" };
/// The built-in providers. A configured connection's name is also accepted.
const builtin_providers = provider_catalog.provider_names;

/// Whether a command takes the gateway provider-order flags.
const ProviderOrder = enum { with_provider_order, without_provider_order };

/// What a run's choice flags add for a command that saves them as its
/// session's choices (`session_codec.RunChoices`); routing flags stay per run.
const saved_choice = ", and keep it for the session's later runs";

/// The flags that shape an agent run, the same on every command that runs the
/// agent: `fx ask`, `fx pr`, `fx issue`, and `fx acp`. `scope` names what they
/// shape, such as "this request". `src/core/cli/agent_run_flags.zig` parses
/// them. `fx acp` leaves out the provider-order flags, because ACP sessions
/// don't apply gateway provider routing.
fn agentRunOptions(comptime scope: []const u8, comptime kept: []const u8, comptime provider_order: ProviderOrder) [if (provider_order == .with_provider_order) 15 else 12]command_specs.OptionDoc {
    const all = [_]command_specs.OptionDoc{
        .{ .flag = "--permission-mode <mode>", .description = "Set the permission mode for " ++ scope ++ ": ask, auto, or full-access", .values = &permission_modes },
        .{ .flag = "--ask", .description = "Ask before each action that needs permission" },
        .{ .flag = "--auto", .description = "Automatically review unresolved permission requests" },
        .{ .flag = "--full-access", .description = "Disable fx permission checks" },
        .{ .flag = "--yolo", .description = "Alias for --full-access" },
        .{ .flag = "--provider <name>", .description = "Override the model provider for " ++ scope ++ " (" ++ provider_catalog.provider_name_list ++ ", or a configured name)" ++ kept, .values = &builtin_providers },
        .{ .flag = "--model <id>", .description = "Override the model for " ++ scope ++ kept },
        .{ .flag = "--effort <level>", .description = "Override the reasoning effort for " ++ scope ++ kept },
        .{ .flag = "--fast", .description = "Enable Fast mode for " ++ scope ++ " when the model supports it" ++ kept },
        .{ .flag = "--no-fast", .description = "Disable Fast mode for " ++ scope ++ kept },
        .{ .flag = "--ultrafast", .description = "Request Ultrafast mode for " ++ scope ++ " when the model supports it" ++ kept },
        .{ .flag = "--no-ultrafast", .description = "Disable Ultrafast mode for " ++ scope ++ kept },
        .{ .flag = "--provider-order <a,b,...>", .description = "Prefer these gateway providers in order for " ++ scope },
        .{ .flag = "--provider-strict", .description = "Restrict " ++ scope ++ " to only the providers in --provider-order" },
        .{ .flag = "--no-provider-strict", .description = "Clear the provider restriction for " ++ scope },
    };
    return if (provider_order == .with_provider_order) all else all[0..12].*;
}

/// The usage-line form of `agentRunOptions`.
const agent_run_usage_base = "[--permission-mode <mode>|--ask|--auto|--full-access] [--provider <name>] [--model <id>] [--effort <level>] [--fast|--no-fast] [--ultrafast|--no-ultrafast]";
const agent_run_usage = agent_run_usage_base ++ " [--provider-order <a,b,...>] [--provider-strict|--no-provider-strict]";

/// Options for `fx ask`. `cli_ask` parses against this list and its help is
/// rendered from it, so the two can't disagree.
const ask_option_docs = agentRunOptions("this request", saved_choice, .with_provider_order) ++ [_]command_specs.OptionDoc{
    .{ .flag = "--image PATH", .description = "Attach an image file; repeat for multiple images" },
    .{ .flag = "--system TEXT", .description = "Replace the built-in system prompt for this request" },
    json_option,
    .{ .flag = "--stream-events", .description = "Stream JSON Lines lifecycle events on stdout as they happen" },
    .{ .flag = "--quiet", .description = "Suppress assistant output" },
    .{ .flag = "--prompt-permissions", .description = "Prompt for Y/N permission approval when stdin is a TTY" },
    .{ .flag = "--timeout <seconds>", .description = "Time limit for each shell command the agent runs" },
    .{ .flag = "--config <key=value>", .description = "Override a setting for this request, with the keys fx config set takes; repeatable" },
    .{ .flag = "--no-save", .description = "Do not save the session; incompatible with --resume" },
    .{ .flag = "--no-color", .description = "Render TTY output without colors or hyperlinks; NO_COLOR or TERM=dumb also turns color off" },
    .{ .flag = "--resume <last|<id>|<folder>>", .description = "Continue the last session, a session by id, or a session's folder, in the folder that session last worked in" },
    .{ .flag = "--resume-id <id>", .description = "Continue a session by exact id", .replacement = "use --resume <id>" },
    .{ .flag = "--", .description = "Treat every following argument as prompt text" },
};

const top_level_specs_src = [_]TopLevelSpec{
    .{
        .kind = .help,
        .token = "help",
        .aliases = &.{ "--help", "-h" },
        .usage = "help",
        .summary = "Show this help",
    },
    .{
        .kind = .ask,
        .token = "ask",
        .usage = "ask " ++ agent_run_usage ++ " [--image PATH] [--system TEXT] [--json] [--stream-events] [--quiet] [--prompt-permissions] [--timeout <seconds>] [--config <key=value>] [--no-save] [--no-color] [--resume <last|<id>|<folder>>] [--] <prompt>",
        .summary = "Run one noninteractive request",
        .options = &ask_option_docs,
        .details = &.{
            "The prompt may be passed as arguments or piped on stdin when no prompt args are given.",
            "TTY stdout uses the Minimal transcript presentation; redirected stdout emits raw assistant Markdown.",
            "Operational progress and diagnostics are written to stderr. JSON `output` keeps accumulated assistant Markdown; `final_output` contains only the completed final response, or an empty string when absent. When a failed run produced partial text with no completed final response, `partial` is `true`.",
            "JSON usage sums reported main-agent input_tokens and output_tokens, including with --no-save; unreported counts are null. cache_read_tokens and cache_write_tokens appear only when the provider reports them. Subagent usage and dollar spend are excluded.",
            "JSON subagents appears only when a subagent did work in this request. It lists each one in the order it first ran, with its name, id, and usage in the same shape, counted for this request alone. fx session <session_id>/<name> reads one and prints the same id.",
            ask_tool_call_detail,
            "--system replaces only the built-in base prompt for this request; tool, skill, project, and runtime context still apply.",
            "With --prompt-permissions, JSON and quiet requests may prompt on stderr only when stdin is a TTY.",
        },
    },
    .{
        .kind = .acp,
        .token = "acp",
        .usage = acp_usage,
        .summary = "Start an ACP server over stdio",
        .options = &acp_option_docs,
        .details = &.{
            "With login, fx runs the sign-in an ACP client's terminal auth method starts, then exits.",
            "With Google selected, clients that support terminal authentication can run fx login google or fx login google --api-key.",
        },
    },
    .{
        .kind = .pr,
        .token = "pr",
        .usage = "pr " ++ agent_run_usage ++ " [--create] [--] [context]",
        .summary = "Draft or publish a pull request",
        .options = &pr_option_docs,
        .details = &.{
            "Must run inside a git repository. Without --create, the drafted PR is printed only.",
        },
    },
    .{
        .kind = .issue,
        .token = "issue",
        .usage = "issue " ++ agent_run_usage ++ " [--create] [--] [context]",
        .summary = "Draft or publish a GitHub issue",
        .options = &issue_options,
    },
    .{
        .kind = .login,
        .token = "login",
        .usage = login_usage,
        .summary = "Sign in to Vercel or a selected provider",
        .subcommands = &login_providers,
        .options = &login_option_docs,
    },
    .{
        .kind = .logout,
        .token = "logout",
        .usage = logout_usage,
        .summary = "Sign out of Vercel or a selected provider session",
        .subcommands = &logout_providers,
        .options = &google_logout_option_docs,
        .details = &.{
            "With google, fx logout google signs out on this device only; pass --disconnect to also disconnect your Google Account from fx.",
            "Disconnecting a Google Account and deleting local fx data are separate.",
        },
    },
    .{
        .kind = .status,
        .token = "status",
        .usage = "status [--json]",
        .summary = "Show configuration and runtime information",
        .options = &.{json_option},
    },
    .{
        .kind = .permissions,
        .token = "permissions",
        .usage = "permissions [--json]",
        .summary = "Show the permission mode and rules",
        .options = &.{json_option},
        .details = &.{
            "Modes:",
            "  ask          Prompt before sensitive tool calls",
            "  auto         Apply rules, then review unresolved sensitive tool calls (default)",
            "  full-access  Disable fx permission checks",
            "",
            "Change the mode from the interactive shell with `/permissions [ask|auto|full-access|reset]`,",
            "and manage persistent allow rules with `/allowlist`.",
        },
    },
    .{
        .kind = .mcp,
        .token = "mcp",
        .usage = "mcp <command> ...",
        // `fx mcp -h` is the verbs' own help (`mcp_host/verbs.zig` writeUsage).
        .summary = "Manage MCP servers without opening the interactive shell",
        .subcommands = &mcp_subcommands,
    },
    .{
        .kind = .tool,
        .token = "tool",
        .usage = toolUsage(tool_bridge.supported),
        .summary = toolSummary(tool_bridge.supported),
        .subcommands = tool_subcommands,
        .details = if (tool_bridge.supported) &.{
            "Each command runs through fx's permission rules and review, as the agent's own call does. Only edit and write read stdin.",
            "Experimental: it works only inside a program that fx's bash tool started, with experimental.bash_tool on, before that bash call returns.",
            "Exit codes: 0 ok; 1 failed; 2 bad input or usage; 3 unavailable (no running bash call to reach); 4 busy; 5 denied; 6 tool error.",
        } else &.{},
    },
    .{
        .kind = .hook,
        .token = "hook",
        .aliases = &.{"hooks"},
        .usage = "hook <command> ...",
        .summary = "List, show, trust, enable, and disable hooks without opening the interactive shell",
        .subcommands = &hook_subcommands,
        .details = &.{
            "A folder's hooks run only after you trust the folder, and your own hook files only after you approve them.",
            "A change to a hook file stops its hooks until you trust them again.",
            "A folder's trust covers the scripts its hooks run: a changed script runs without asking again.",
        },
    },
    .{
        .kind = .mod,
        .token = "mod",
        .aliases = &.{"mods"},
        .usage = "mod <list|show|add|update|enable|disable|remove> ...",
        .summary = "Install and manage fx mods",
        .subcommands = &mod_subcommands,
        .options = &mod_option_docs,
    },
    .{
        .kind = .models,
        .token = "models",
        .usage = "models [ls] [--json]",
        .summary = "List available models",
        .subcommands = &models_subcommands,
        .options = &.{json_option},
    },
    .{
        .kind = .provider,
        .token = "provider",
        .usage = "provider <name>",
        .summary = "Choose the model provider used by fx",
    },
    .{
        .kind = .doctor,
        .token = "doctor",
        .usage = "doctor <area...|--all> [--json] [--fix] [--deep]",
        .summary = "Check that fx can work here, with a fix for each problem",
        .subcommands = &doctor_area_docs,
        .options = &doctor_option_docs,
        .details = &.{
            "Doctor checks only the areas you name, so it waits only on what you asked about:",
            "fx doctor mcp sessions. auth and git ask a server, and mcp starts each approved server.",
        },
    },
    .{
        .kind = .teams,
        .token = "teams",
        .usage = "teams",
        .summary = "Choose the Vercel team used by AI Gateway",
    },
    .{
        .kind = .session,
        .token = "session",
        .usage = "session <last|id|id/agent>|--id <id> [" ++ session_tail_flag ++ "] [--json] | session resume [last|<id>|<folder>] | session fork <last|id>|--id <id> [--json] | session recover <id>|--id <id> [--json]",
        .summary = "Inspect, resume, fork, or recover saved sessions",
        .subcommands = &session_subcommands,
        .options = &session_option_docs,
        .details = &.{
            "<id>/<agent> reads a subagent by the name its parent gave it, and <id>/<agent>/<agent> that subagent's own; fx sessions --live lists them.",
            "Reading takes no lock, so it works while another fx has the session open. --tail shows finished turns; the one in progress is not saved yet.",
        },
    },
    .{
        .kind = .sessions,
        .token = "sessions",
        .usage = "sessions [ls] [--all] [" ++ sessions_limit_flag ++ "] [--cursor <cursor>] [--json] | sessions [ls] --live [--all] [--json] | sessions convert [--json]",
        .summary = "List saved sessions for the current workspace",
        .subcommands = &sessions_subcommands,
        .options = &sessions_option_docs,
        .details = &.{
            "--live shows each session's state (working, idle, or unknown) and the model saved with it, with its subagents in a tree below it; fx session <id>/<agent> reads one.",
        },
    },
    .{
        .kind = .@"resume",
        .token = "resume",
        .aliases = &.{ "--resume", "--continue", "-c", "-r" },
        .help_title = "--resume",
        .hidden_from_top_level_help = true,
        .usage = "session resume [last|<id>|<folder>] | -r, --resume [last|<id>|<folder>] | --continue | -c",
        .summary = "Continue a saved interactive session",
        .options = &.{
            .{ .flag = "-r", .description = "Short for --resume; with no value, choose a session from a picker" },
            .{ .flag = "last", .description = "Resume the most recent session" },
            .{ .flag = "<id>", .description = "Resume a session by id" },
            .{ .flag = "<folder>", .description = "Resume a session by its folder" },
        },
    },
    .{
        .kind = .credits,
        .token = "credits",
        .aliases = &.{"balance"},
        .usage = "credits [--json]",
        .summary = "Show the AI Gateway credit balance",
        .options = &.{json_option},
    },
    .{
        .kind = .usage,
        .token = "usage",
        .usage = "usage [--period <today|7d|month>] [--json]",
        .summary = "Show your provider's usage and spend",
        .options = &usage_option_docs,
        .details = &.{
            "With AI Gateway, reads its usage reports: with fx login, your spend on the team and your budget; with an API key, that key's spend.",
            "With a Google AI Ultra plan, shows the shared monthly allowance and each model's share of usage.",
            "With Codex, reads your ChatGPT plan's limits and activity; with Grok, your plan's allowance and credits.",
            "Finished days are cached under ~/.fx and fetched at most once a day.",
        },
    },
    .{
        .kind = .upgrade,
        .token = "upgrade",
        .aliases = &.{"update"},
        .usage = "upgrade [--channel <stable|dev>] [--json]",
        .summary = "Upgrade 𝒇x on the selected release channel",
        .options = &upgrade_option_docs,
    },
    .{
        .kind = .replay,
        .token = "replay",
        .usage = "replay <tape> [--frames] [--json] [--golden <path>] [--frames-dir <path>]",
        .summary = "Replay a recorded terminal session",
        .hidden_from_top_level_help = true,
        .options = &replay_option_docs,
        .details = &.{
            "Developer tool for reproducing terminal rendering bugs from FX_RECORD and FX_DEBUG_RECORD tapes. It is not listed in `fx help`.",
        },
    },
    .{
        .kind = .workspace,
        .token = "workspace",
        .usage = "workspace [list|add PATH|remove PATH|clear] [--json]",
        .summary = "Manage additional workspace directories",
        .subcommands = &workspace_subcommands,
        .options = &workspace_option_docs,
        .details = &.{
            "Additional directories are stored for the current primary workspace.",
        },
    },
    .{
        .kind = .completion,
        .token = "completion",
        .usage = "completion bash|zsh|fish",
        .summary = "Print a shell completion script",
        .subcommands = &.{
            .{ .usage = "bash", .description = "Load it with: eval \"$(fx completion bash)\"" },
            .{ .usage = "zsh", .description = "Load it after compinit with: source <(fx completion zsh)" },
            .{ .usage = "fish", .description = "Load it with: fx completion fish | source" },
        },
        .details = &.{
            "Add the load line to ~/.bashrc, ~/.zshrc, or ~/.config/fish/config.fish to keep it in new shells.",
            "Tab completes commands, flags, setting keys after fx config get, set, and unset, and fixed flag values.",
        },
    },
    .{
        .kind = .config,
        .token = "config",
        .usage = "config [list|get <key>|set <key> <value>|unset <key>|schema [--project]] [--global|--workspace] [--show-origin] [--json]",
        .summary = "Show and change fx settings",
        .subcommands = &config_subcommands,
        .options = &config_options,
        .details = &.{
            "Values come from .fx.json, ~/.fx/settings.json, and this workspace's override in it. When a key repeats, the last line is the one fx uses.",
            "Keys are dotted, such as status_line.context. A flag or an FX_* variable can override a value for one run; fx status shows what a run uses.",
            "set and unset change plain preferences for every workspace, such as fast_mode, effort, theme, and status_line.context. Switches take true or false. Permission, model, provider, and account settings keep their own commands.",
            "schema prints a JSON Schema that editors use to complete and check ~/.fx/settings.json, and --project prints the one for .fx.json. A file whose \"$schema\" names https://fx.sh/schemas/settings.json or https://fx.sh/schemas/fx.json gets the same check.",
        },
    },
    .{
        .kind = .theme,
        .token = "theme",
        .usage = "theme [list|show|check <name|path>|set <name>|schema] [--json]",
        .summary = "List fx's color themes, show the one in use, and choose one",
        .subcommands = &theme_subcommands,
        .options = &json_only_option_docs,
        .details = &.{
            "Themes come from fx, from files in ~/.fx/themes, and from enabled mods. Choose one with /theme or fx theme set <name>.",
            "In the terminal, /theme opens the list on the theme in use. Each move shows the highlighted theme on the whole screen without saving it; Enter chooses and saves it, and Esc goes back to the theme in use.",
            "set checks the theme first, as fx config set theme does: it refuses a name no theme has or a theme that does not load, and changes nothing then. It saves the theme for every workspace and warns about keys fx ignores.",
            "show names the theme value, where it is set (FX_THEME, ~/.fx/settings.json, or the default), the theme whose colors show, and the light or dark mode with how fx knows it.",
            "check reads a theme by name, with its -dark or -light sibling, or a file by path, and names each problem by its key. It exits 1 when the theme does not load; keys fx ignores are warnings.",
            "schema prints a JSON Schema for a theme file, with a line for each slot. A theme whose \"$schema\" names https://fx.sh/schemas/theme.json gets the same check in an editor.",
        },
    },
    command_specs.slack_install_spec,
};

pub const top_level_help_default_width = command_specs.top_level_help_default_width;
pub const top_level_help_fast_buffer_bytes: usize = 32 * 1024;

const top_level_help_groups_src = [_]TopLevelHelpGroup{
    .{ .entries = &.{
        .{ .kind = .ask, .usage = "ask <prompt>" },
    } },
    .{ .entries = &.{
        .{ .kind = .pr, .usage = "pr [context]" },
        .{ .kind = .issue, .usage = "issue [context]" },
    } },
    .{ .entries = &.{
        .{ .kind = .sessions, .usage = "sessions" },
        .{ .kind = .session, .usage = "session <last|id>" },
        .{ .usage = "session resume [last|id|folder]", .summary = "Resume the latest workspace session or a session by id" },
        .{ .usage = "session fork <last|id>", .summary = "Copy a saved or live session into a new session" },
        .{ .usage = "session recover <id>", .summary = "Copy a recoverable corrupt session" },
    } },
    .{ .entries = &.{
        .{ .kind = .login, .usage = "login [provider] [--api-key]", .summary = "Sign in to a model provider" },
        .{ .kind = .logout, .usage = "logout [provider] [--disconnect]", .summary = "Sign out of a model provider" },
        .{ .kind = .provider, .usage = "provider <name>", .summary = "Choose the active model provider" },
        .{ .kind = .models, .usage = "models" },
    } },
    .{ .entries = &.{
        .{ .kind = .teams, .usage = "teams", .summary = "Choose a Vercel AI Gateway team" },
        .{ .kind = .credits, .usage = "credits|balance", .summary = "Show Vercel AI Gateway credits" },
    } },
    .{ .entries = &.{
        .{ .kind = .usage, .usage = "usage [--period <today|7d|month>]", .summary = "Show your provider's usage and spend" },
    } },
    .{ .entries = &.{
        .{ .kind = .status, .usage = "status" },
        .{ .kind = .doctor, .usage = "doctor <area...|--all>" },
        .{ .kind = .mcp, .usage = "mcp <command> ..." },
        .{ .kind = .tool, .usage = toolUsage(tool_bridge.supported) },
        .{ .kind = .hook, .usage = "hook <command> ..." },
        .{ .kind = .mod, .usage = "mod|mods <command> ..." },
        .{ .kind = .slack, .usage = "slack <install|status|refresh>" },
        .{ .kind = .permissions, .usage = "permissions" },
        .{ .kind = .workspace, .usage = "workspace" },
        .{ .kind = .config, .usage = "config" },
        .{ .kind = .theme, .usage = "theme" },
        .{ .kind = .upgrade, .usage = "upgrade|update", .summary = "Upgrade fx on the selected release channel" },
        .{ .kind = .acp, .usage = "acp" },
        .{ .kind = .completion, .usage = "completion <shell>" },
        .{ .kind = .help, .usage = "help" },
    } },
};

/// The launch-wide flags: they go before a command, which can't take them
/// itself, as `git -C dir log` does.
const launch_wide_option_docs = [_]command_specs.OptionDoc{
    .{ .flag = "--context-limit <spec>", .description = "" },
    .{ .flag = "--add-dir <path>", .description = "" },
    .{ .flag = "--no-additional-dirs", .description = "" },
    .{ .flag = "--tool-placement <spec>", .description = "" },
};

/// The flags `fx` reads before a command or an interactive launch, in the
/// form the shared flag parser reads. `top_level_flags_src` documents them in
/// `fx --help`, and a test checks that the two lists match. The usage line
/// after a launch-flag mistake is built from this list.
pub const launch_option_docs = launch_wide_option_docs ++ [_]command_specs.OptionDoc{
    .{ .flag = "--provider <name>", .description = "", .values = &builtin_providers },
    .{ .flag = "--provider-order <a,b,...>", .description = "" },
    .{ .flag = "--provider-strict", .description = "" },
    .{ .flag = "--no-provider-strict", .description = "" },
    .{ .flag = "--model <id>", .description = "" },
    .{ .flag = "--effort <level>", .description = "" },
    .{ .flag = "--fast", .description = "" },
    .{ .flag = "--no-fast", .description = "" },
    .{ .flag = "--ultrafast", .description = "" },
    .{ .flag = "--no-ultrafast", .description = "" },
    .{ .flag = "--permission-mode <mode>", .description = "", .values = &permission_modes },
    .{ .flag = "--ask", .description = "" },
    .{ .flag = "--auto", .description = "" },
    .{ .flag = "--full-access", .description = "" },
    .{ .flag = "--yolo", .description = "" },
    .{ .flag = "--profile <name>", .description = "" },
    .{ .flag = "--instances <n>", .description = "" },
    .{ .flag = "--control-dir <path>", .description = "" },
    .{ .flag = "--control-key-fd <n>", .description = "" },
};

/// `usage: fx [--context-limit <spec>] ... <command>`, from `launch_option_docs`,
/// with each `--x` and `--no-x` pair written as `[--x|--no-x]`.
pub const launch_usage: []const u8 = blk: {
    @setEvalBranchQuota(20_000);
    var out: []const u8 = "usage: fx";
    var i: usize = 0;
    while (i < launch_option_docs.len) : (i += 1) {
        const doc = launch_option_docs[i];
        if (doc.hidden or doc.replacement != null) continue;
        const name = doc.flag[0 .. std.mem.findScalar(u8, doc.flag, ' ') orelse doc.flag.len];
        if (i + 1 < launch_option_docs.len and std.mem.eql(u8, launch_option_docs[i + 1].flag, "--no-" ++ name[2..])) {
            out = out ++ " [" ++ doc.flag ++ "|" ++ launch_option_docs[i + 1].flag ++ "]";
            i += 1;
            continue;
        }
        out = out ++ " [" ++ doc.flag ++ "]";
    }
    break :blk out ++ " <command>\n";
};

const top_level_flags_src = [_]TopLevelFlag{
    .{
        .usage = "--context-limit <spec>",
        .description = "Set name=bytes|off; repeatable",
    },
    .{
        .usage = "--add-dir <path>",
        .description = "Add a workspace directory; repeatable",
    },
    .{
        .usage = "--no-additional-dirs",
        .description = "Ignore saved additional directories",
    },
    .{
        .usage = "--tool-placement <spec>",
        .description = "Offer a built-in tool always or on demand: tool=always or tool=on_demand; repeatable",
    },
    .{
        .usage = "--provider <name>",
        .description = "Override the model provider for an interactive session (" ++ provider_catalog.provider_name_list ++ ", or a configured name)" ++ saved_choice,
    },
    .{
        .usage = "--provider-order <a,b,...>",
        .description = "Prefer these gateway providers in order for an interactive session",
    },
    .{
        .usage = "--provider-strict, --no-provider-strict",
        .description = "Restrict an interactive session to the providers in --provider-order, or clear the restriction",
    },
    .{
        .usage = "--model <id>",
        .description = "Override the model for an interactive session" ++ saved_choice,
    },
    .{
        .usage = "--effort <level>",
        .description = "Override the reasoning effort for an interactive session" ++ saved_choice,
    },
    .{
        .usage = "--profile <name>",
        .description = "Run an interactive session in an agent profile from ~/.fx/agents or the repository's .fx/agents",
    },
    .{
        .usage = "--instances <n>",
        .description = "Start n fx instances in one interactive session, each with its own conversation; Down on an empty composer, Ctrl+X, or /agents lists them to switch",
    },
    .{
        .usage = "--control-dir <path>",
        .description = "Directory for opt-in external control files (wait.json, inbox/, acks/) in an interactive session; needs --control-key-fd",
    },
    .{
        .usage = "--control-key-fd <n>",
        .description = "Inherited Unix socket fd that fx reads the control dir's signing key from once at startup: 64 hex digits",
    },
    .{
        .usage = "--fast, --no-fast",
        .description = "Turn Fast mode on or off for an interactive session" ++ saved_choice,
    },
    .{
        .usage = "--ultrafast, --no-ultrafast",
        .description = "Request Ultrafast mode on or off for an interactive session" ++ saved_choice,
    },
    .{
        .usage = "--permission-mode <mode>",
        .description = "Set the permission mode for an interactive session: ask, auto, or full-access",
    },
    .{
        .usage = "--ask, --auto, --full-access",
        .description = "Shortcuts for each permission mode; --yolo means --full-access",
    },
    .{
        .usage = "-c, --continue",
        .description = "Resume the remembered workspace session",
    },
    .{
        .usage = "-r, --resume [last|<id>|<folder>]",
        .description = "Pick a saved session, or resume the latest or an exact ID. A session's folder works too.",
    },
    .{
        .usage = "-h, --help",
        .description = "Display this help and exit",
    },
    .{
        .usage = "-v, --version",
        .description = "Print the fx version and exit",
    },
};

const top_level_examples_src = [_]TopLevelExample{
    .{ .command = "fx", .description = "Start a fresh interactive session" },
    .{ .command = "fx \"Fix the failing login test\"", .description = "Start a session with a first prompt" },
    .{ .command = "fx ask \"Explain the changes in this repository\"", .description = "Run one request and exit" },
    .{ .command = "fx session resume last", .description = "Continue the latest session for this workspace" },
    .{ .command = "fx status --json", .description = "Inspect the current configuration as JSON" },
};

const top_level_notes_src = [_][]const u8{
    "Run `fx <command> --help` for command-specific usage and options.",
    "Run `/help` inside an interactive session for slash commands.",
};

const top_level_resources_src = [_]TopLevelResource{
    .{ .label = "Learn more about fx:", .value = "https://fx.sh/docs", .link = true },
    .{ .label = "Report a problem:", .value = "run `/feedback` inside fx" },
};

const top_level_packed = command_specs.packCatalog(.{
    .specs = top_level_specs_src[0..],
    .description = "Fast, native coding agent for the terminal.",
    .interactive_hint = "fx starts an interactive session by default. Use `fx ask` to run one noninteractive request.",
    .help_groups = top_level_help_groups_src[0..],
    .flags = top_level_flags_src[0..],
    .examples = top_level_examples_src[0..],
    .notes = top_level_notes_src[0..],
    .resources = top_level_resources_src[0..],
}, .{
    .json_only = &json_only_option_docs,
    .login = &login_option_docs,
    .google_logout = &google_logout_option_docs,
    .sessions = &sessions_option_docs,
    .sessions_convert = &sessions_convert_option_docs,
    .usage = &usage_option_docs,
    .doctor = &doctor_option_docs,
    .upgrade = &upgrade_option_docs,
    .workspace = &workspace_option_docs,
    .config_parse = &config_parse_option_docs,
    .session = &session_option_docs,
    .session_fork = &session_fork_option_docs,
    .acp = &acp_option_docs,
    .pr = &pr_option_docs,
    .replay = &replay_option_docs,
    .hook = &hook_option_docs,
    .hook_parse = &hook_parse_option_docs,
    .mcp_scope = &mcp_scope_option_docs,
    .mcp_add = &mcp_add_option_docs,
    .mcp_list = &mcp_list_option_docs,
    .mcp_list_shell = &mcp_list_shell_option_docs,
    .mcp_show = &mcp_show_option_docs,
    .mcp_login = &mcp_login_option_docs,
    .mcp_approve = &mcp_approve_option_docs,
    .mod_add = &mod_add_option_docs,
    .mod_list = &mod_list_option_docs,
    .mod_show = &mod_show_option_docs,
    .mod = &mod_option_docs,
    .ask = &ask_option_docs,
    .launch_wide = &launch_wide_option_docs,
    .launch = &launch_option_docs,
});

pub const top_level_registry = top_level_packed.registry;

pub const json_only_options = top_level_registry.optionRange(top_level_packed.extra.json_only);
pub const login_options = top_level_registry.optionRange(top_level_packed.extra.login);
pub const google_logout_options = top_level_registry.optionRange(top_level_packed.extra.google_logout);
pub const sessions_options = top_level_registry.optionRange(top_level_packed.extra.sessions);
pub const sessions_convert_options = top_level_registry.optionRange(top_level_packed.extra.sessions_convert);
pub const usage_options = top_level_registry.optionRange(top_level_packed.extra.usage);
pub const doctor_options = top_level_registry.optionRange(top_level_packed.extra.doctor);
pub const upgrade_options = top_level_registry.optionRange(top_level_packed.extra.upgrade);
pub const workspace_options = top_level_registry.optionRange(top_level_packed.extra.workspace);
pub const config_parse_options = top_level_registry.optionRange(top_level_packed.extra.config_parse);
pub const session_options = top_level_registry.optionRange(top_level_packed.extra.session);
pub const session_fork_options = top_level_registry.optionRange(top_level_packed.extra.session_fork);
pub const acp_options = top_level_registry.optionRange(top_level_packed.extra.acp);
pub const pr_options = top_level_registry.optionRange(top_level_packed.extra.pr);
pub const replay_options = top_level_registry.optionRange(top_level_packed.extra.replay);
pub const hook_options = top_level_registry.optionRange(top_level_packed.extra.hook);
pub const hook_parse_options = top_level_registry.optionRange(top_level_packed.extra.hook_parse);
pub const mcp_scope_options = top_level_registry.optionRange(top_level_packed.extra.mcp_scope);
pub const mcp_add_options = top_level_registry.optionRange(top_level_packed.extra.mcp_add);
pub const mcp_list_options = top_level_registry.optionRange(top_level_packed.extra.mcp_list);
pub const mcp_list_shell_options = top_level_registry.optionRange(top_level_packed.extra.mcp_list_shell);
pub const mcp_show_options = top_level_registry.optionRange(top_level_packed.extra.mcp_show);
pub const mcp_login_options = top_level_registry.optionRange(top_level_packed.extra.mcp_login);
pub const mcp_approve_options = top_level_registry.optionRange(top_level_packed.extra.mcp_approve);
pub const mod_add_options = top_level_registry.optionRange(top_level_packed.extra.mod_add);
pub const mod_list_options = top_level_registry.optionRange(top_level_packed.extra.mod_list);
pub const mod_show_options = top_level_registry.optionRange(top_level_packed.extra.mod_show);
pub const mod_options = top_level_registry.optionRange(top_level_packed.extra.mod);
pub const ask_options = top_level_registry.optionRange(top_level_packed.extra.ask);
pub const launch_wide_options = top_level_registry.optionRange(top_level_packed.extra.launch_wide);
pub const launch_options = top_level_registry.optionRange(top_level_packed.extra.launch);

/// The commands this process offers. While `experimental.mods` is off, `fx mod`
/// leaves the registry, so dispatch, typo suggestions, help, and completion all
/// treat it as an unknown word. While `experimental.child_cooperation` is off,
/// help and completion leave out `fx session current`, which `fx session` then
/// reads as a session id.
pub fn topLevelRegistry() TopLevelRegistry {
    var registry = if (experiments.on(.mods)) top_level_registry else top_level_registry.withoutMods();
    if (!experiments.on(.child_cooperation)) registry = registry.withoutChildCooperation();
    return registry;
}

pub fn matchesTopLevel(token: []const u8, kind: TopLevelKind) bool {
    return command_specs.matchesTopLevel(top_level_registry, token, kind);
}

pub fn renderTopLevelHelp(alloc: Allocator, columns: usize, version: []const u8) ![]u8 {
    return command_specs.renderTopLevelHelp(alloc, top_level_registry, columns, version);
}

pub fn renderTopLevelHelpWithStyle(alloc: Allocator, columns: usize, version: []const u8, style: HelpStyle) ![]u8 {
    return command_specs.renderTopLevelHelpWithStyle(alloc, top_level_registry, columns, version, style);
}

pub fn renderTopLevelCommandHelp(alloc: Allocator, kind: TopLevelKind) ![]u8 {
    return command_specs.renderTopLevelCommandHelp(alloc, top_level_registry, kind);
}

pub fn topLevelKindFromToken(token: []const u8) ?TopLevelKind {
    return command_specs.topLevelKindFromToken(top_level_registry, token);
}

pub fn topLevelUsage(kind: TopLevelKind) []const u8 {
    return command_specs.topLevelUsage(top_level_registry, kind);
}

const slash_specs_src = [_]SlashSpec{
    .{ .kind = .help, .command = "/help", .help_entry = "/help", .completion_description = "show available slash commands", .presentation_category = .general, .show_in_welcome = true },
    .{ .kind = .clear_screen, .command = "/clear", .help_entry = "/clear", .completion_description = "start a fresh conversation while keeping managed processes", .presentation_category = .general, .show_in_welcome = true },
    .{ .kind = .new_session, .command = "/new", .help_entry = "/new", .completion_description = "start a fresh session", .presentation_category = .session, .show_in_welcome = true },
    .{ .kind = .reset_session, .command = "/reset", .help_entry = "/reset", .completion_description = "reset the current session context", .presentation_category = .session },
    .{ .kind = .resume_session, .command = "/resume", .help_entry = "/resume", .completion_description = "resume a saved session", .presentation_category = .session },

    .{ .kind = .launch_instance, .command = "/launch", .help_entry = "/launch [profile]", .completion_description = "start another fx instance on this host", .presentation_category = .session, .has_args = true, .accepts_payload = true },
    .{ .kind = .close_instance, .command = "/close", .help_entry = "/close", .completion_description = "close the fx instance on screen", .presentation_category = .session },
    .{ .kind = .show_agents, .command = "/agents", .help_entry = "/agents", .completion_description = "list the open agents and switch to one", .presentation_category = .session },
    .{ .kind = .rename_session, .command = "/rename", .help_entry = "/rename [title]", .completion_description = command_specs.rename_description, .presentation_category = .session, .has_args = true, .accepts_payload = true },
    .{ .kind = .fork_session, .command = "/fork", .help_entry = "/fork", .completion_description = "fork the session as it is, or before a prompt", .presentation_category = .session },
    .{ .kind = .login, .command = "/login", .help_entry = "/login", .completion_description = "choose the model provider and how it signs in", .presentation_category = .account, .has_args = true },
    .{ .kind = .logout, .command = "/logout", .help_entry = "/" ++ logout_usage, .completion_description = "sign out of a provider session", .presentation_category = .account, .has_args = true, .accepts_payload = true },
    .{ .kind = .provider, .command = "/provider", .help_entry = "/provider", .completion_description = "choose the model provider and how it signs in", .presentation_category = .account, .has_args = true },
    .{ .kind = .stats, .command = "/stats", .help_entry = "/stats", .completion_description = "show terminal rendering counters", .presentation_category = .account },
    .{ .kind = .usage, .command = "/usage", .aliases = &.{}, .help_entry = "/usage", .completion_description = "show your provider's usage and spend", .presentation_category = .account },
    .{ .kind = .status, .command = "/status", .help_entry = "/status", .completion_description = "show runtime configuration and the session ID", .presentation_category = .general, .show_in_welcome = true },
    .{ .kind = .image, .command = "/image", .aliases = &.{"/img"}, .help_entry = "/image <path> (/img)", .completion_description = "attach an image by path", .presentation_category = .media, .has_args = true, .requires_args = true, .accepts_payload = true },
    .{ .kind = .images, .command = "/images", .help_entry = "/images [clear]", .completion_description = "manage pending image attachments", .presentation_category = .media, .has_args = true, .accepts_payload = true },
    .{ .kind = .model, .command = "/model", .help_entry = "/model <id-or-query>", .completion_description = "choose what model and reasoning effort to use", .presentation_category = .model, .has_args = true, .accepts_payload = true },
    .{ .kind = .effort, .command = "/effort", .help_entry = "/effort [level]", .completion_description = "choose the reasoning effort for the current model", .presentation_category = .model, .has_args = true, .accepts_payload = true },
    .{ .kind = .permissions, .command = "/permissions", .help_entry = "/permissions [ask|auto|full-access|reset]", .completion_description = "choose what fx is allowed to do", .presentation_category = .security, .show_in_welcome = true, .has_args = true, .accepts_payload = true },
    .{ .kind = .allowlist, .command = "/allowlist", .help_entry = "/allowlist [view [effective|workspace|global]|[workspace|global] add|remove|reset ...]", .completion_description = "manage trusted commands, tools, and URLs", .presentation_category = .security, .show_in_welcome = true, .has_args = true, .accepts_payload = true },
    .{ .kind = .undo, .command = "/undo", .help_entry = "/undo", .completion_description = "undo the latest tracked file operation", .presentation_category = .session },
    .{ .kind = .mcp, .command = "/mcp", .help_entry = "/mcp [list|show|add|remove|login|logout|approve|reject]", .completion_description = "manage MCP servers and their logins", .presentation_category = .extensions, .has_args = true, .accepts_payload = true },
    .{ .kind = .hook, .command = "/hook", .aliases = &.{"/hooks"}, .help_entry = "/hook [list|show|trust|untrust|enable|disable|test|log]", .completion_description = "list, trust, and test hooks", .presentation_category = .extensions, .has_args = true, .accepts_payload = true },
    .{ .kind = .mods, .command = "/mods", .help_entry = "/mods [list|show|add|update|enable|disable|remove]", .completion_description = "install and manage mods", .presentation_category = .extensions, .has_args = true, .accepts_payload = true },
    .{ .kind = .skills, .command = "/skills", .help_entry = "/skills [list|add|install|show|create|remove|path] [name|url|path] ($ opens skill search)", .completion_description = "browse and manage skills", .presentation_category = .extensions, .has_args = true, .accepts_payload = true },
    .{ .kind = .copy, .command = "/copy", .help_entry = "/copy [all|target]", .completion_description = "copy the latest reply or a named target from recent replies", .presentation_category = .session, .has_args = true, .accepts_payload = true },
    .{ .kind = .feedback, .command = "/feedback", .help_entry = "/feedback", .completion_description = "open the fx feedback form", .presentation_category = .product, .show_in_welcome = true },
    .{ .kind = .trace, .command = "/trace", .help_entry = "/trace", .completion_description = "copy a private diagnostic trace as JSONL", .presentation_category = .product },
    .{ .kind = .compact, .command = "/compact", .help_entry = "/compact", .completion_description = command_specs.compact_description, .presentation_category = .session },
    .{ .kind = .settings, .command = "/settings", .help_entry = "/settings", .completion_description = "browse and update settings", .presentation_category = .appearance, .has_args = true, .accepts_payload = true },
    .{ .kind = .credits, .command = "/credits", .aliases = &.{"/balance"}, .help_entry = "/credits (/balance)", .completion_description = "show gateway credits balance", .presentation_category = .account, .requires_prompt_credential = true },
    .{ .kind = .paste, .command = "/paste", .help_entry = "/paste", .completion_description = "attach an image from the clipboard when supported", .presentation_category = .media },
    .{ .kind = .fast, .command = "/fast", .help_entry = "/fast [on|off]", .completion_description = "toggle Fast mode when supported", .presentation_category = .model, .has_args = true, .accepts_payload = true },
    .{ .kind = .ultrafast, .command = "/ultrafast", .help_entry = "/ultrafast [on|off|status]", .completion_description = "request Ultrafast mode when supported", .presentation_category = .model, .has_args = true, .accepts_payload = true },
    .{ .kind = .statusline, .command = "/statusline", .help_entry = "/statusline [context|session|workspace]", .completion_description = "toggle status line segments", .presentation_category = .appearance, .has_args = true, .accepts_payload = true },
    .{ .kind = .notifications, .command = "/sound", .help_entry = "/sound [on|off|max]", .completion_description = "toggle sounds and terminal bells", .presentation_category = .appearance, .has_args = true, .accepts_payload = true },
    .{ .kind = .theme, .command = "/theme", .help_entry = "/theme [name]", .completion_description = "choose the color theme", .presentation_category = .appearance, .has_args = true, .accepts_payload = true },
    .{ .kind = .workspace, .command = "/workspace", .help_entry = "/workspace [list|add PATH|remove PATH|clear]", .completion_description = "manage additional workspace directories", .presentation_category = .workspace, .show_in_welcome = true, .has_args = true, .accepts_payload = true },
    .{ .kind = .shell, .command = "/shell", .help_entry = "/shell reload", .completion_description = "reload shell startup files for commands", .presentation_category = .workspace, .has_args = true, .requires_args = true, .accepts_payload = true },
    .{ .kind = .sandbox, .command = "/sandbox", .help_entry = "/sandbox setup", .completion_description = "choose the Vercel team and project for remote commands", .presentation_category = .workspace, .has_args = true, .accepts_payload = true },
    .{ .kind = .monitor, .command = "/monitor", .help_entry = "/monitor [list|stop <id>]", .completion_description = "list or stop running monitors", .presentation_category = .extensions, .has_args = true, .accepts_payload = true },
    .{ .kind = .trust, .command = "/trust", .help_entry = "/trust [yes]", .completion_description = "trust this folder's hooks and .mcp.json servers, after a list of each", .presentation_category = .extensions, .has_args = true, .accepts_payload = true },
    .{ .kind = .version, .command = "/version", .help_entry = "/version", .completion_description = "show the fx version", .presentation_category = .general },
    .{ .kind = .quit, .command = "/quit", .aliases = &.{"/exit"}, .help_entry = "/quit", .completion_description = "exit the interactive shell", .presentation_category = .general, .show_in_welcome = true },
};

pub const slash_registry = SlashRegistry.fromSpecs(&slash_specs_src);

/// The slash commands this process offers. While `experimental.mods` is off,
/// `/mods` leaves the registry, so the menu, `/help`, and routing treat it as
/// an unknown command.
pub fn slashRegistry() SlashRegistry {
    return if (experiments.on(.mods)) slash_registry else slash_registry.withoutMods();
}

/// Whether a personal shortcut may bind this fx command line: the same command-kind
/// rule the key press applies. A refused command is refused when the profile loads,
/// when `fx config` writes it, and again when its key is pressed.
pub fn shortcutMayBind(command: []const u8) bool {
    return command_router.chordCommandRoute(command_router.parse(slash_registry, command)) != .refuse;
}

pub fn matchesSlashExact(cmd: []const u8, kind: SlashKind) bool {
    return command_specs.matchesSlashExact(slash_registry, cmd, kind);
}

pub fn isExactSlashCommand(cmd: []const u8) bool {
    return slash_registry.matchExact(cmd) != null;
}

pub fn matchedSlashPrefix(cmd: []const u8, kind: SlashKind) ?[]const u8 {
    return command_specs.matchedSlashPrefix(slash_registry, cmd, kind);
}

pub fn renderSlashHelp(alloc: Allocator) ![]u8 {
    return command_specs.renderSlashHelp(alloc, slash_registry);
}

pub fn firstSlashCompletion(prefix: []const u8) ?[]const u8 {
    return command_specs.firstSlashCompletion(slash_registry, prefix);
}

pub fn slashCompletionCount(prefix: []const u8) usize {
    return command_specs.slashCompletionCount(slash_registry, prefix);
}

pub fn nthSlashCompletion(prefix: []const u8, n: usize) ?[]const u8 {
    return command_specs.nthSlashCompletion(slash_registry, prefix, n);
}

pub fn nthSlashCompletionLabel(prefix: []const u8, n: usize) ?[]const u8 {
    return command_specs.nthSlashCompletionLabel(slash_registry, prefix, n);
}

pub fn nthSlashCompletionDescription(prefix: []const u8, n: usize) ?[]const u8 {
    return command_specs.nthSlashCompletionDescription(slash_registry, prefix, n);
}

pub fn nthSlashCompletionCategory(prefix: []const u8, n: usize) ?SlashPresentationCategory {
    return command_specs.nthSlashCompletionCategory(slash_registry, prefix, n);
}

pub fn slashCompletionHasArgs(command: []const u8) bool {
    return command_specs.slashCompletionHasArgs(slash_registry, command);
}

pub const argCompletionAnchor = command_specs.argCompletionAnchor;

test "fx config help names settings by their current keys" {
    const settings_keys = @import("../core/config/settings_keys.zig");
    const spec = for (top_level_registry.specs) |spec| {
        if (spec.kind == .config) break spec;
    } else unreachable;
    var checked: usize = 0;
    var lines: command_specs.PackedLineIter = .{ .bytes = spec.details.slice(top_level_registry.blob) };
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " ,;:()");
        while (words.next()) |raw| {
            const word = std.mem.trimEnd(u8, raw, ".");
            const dot = std.mem.findScalar(u8, word, '.') orelse continue;
            const key = settings_keys.find(word[0..dot]) orelse continue;
            var known = false;
            for (key.children()) |child| known = known or std.mem.eql(u8, child, word[dot + 1 ..]);
            try std.testing.expect(known);
            checked += 1;
        }
    }
    try std.testing.expect(checked > 0);
}

test "built-in slash commands register exact active order" {
    const expected_commands = [_][]const u8{
        "/help",
        "/clear",
        "/new",
        "/reset",
        "/resume",
        "/launch",
        "/close",
        "/agents",
        "/rename",
        "/fork",
        "/login",
        "/logout",
        "/provider",
        "/stats",
        "/usage",
        "/status",
        "/image",
        "/images",
        "/model",
        "/effort",
        "/permissions",
        "/allowlist",
        "/undo",
        "/mcp",
        "/hook",
        "/mods",
        "/skills",
        "/copy",
        "/feedback",
        "/trace",
        "/compact",
        "/settings",
        "/credits",
        "/paste",
        "/fast",
        "/ultrafast",
        "/statusline",
        "/sound",
        "/theme",
        "/workspace",
        "/shell",
        "/sandbox",
        "/monitor",
        "/trust",
        "/version",
        "/quit",
    };

    try std.testing.expectEqual(expected_commands.len, slash_registry.commands.len);
    for (expected_commands, slash_registry.commands) |expected, spec| {
        try std.testing.expectEqualStrings(expected, slash_registry.commandText(spec));
    }
}

test "built-in slash registry resolves primary commands and aliases" {
    const image = slash_registry.lookup("/img") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(SlashKind.image, image.kind);

    const usage = slash_registry.lookup("/usage") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(SlashKind.usage, usage.kind);

    const trust = slash_registry.lookup("/trust") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(SlashKind.trust, trust.kind);

    const quit = slash_registry.matchExact("/exit\t") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(SlashKind.quit, quit.command.kind);
    try std.testing.expectEqualStrings("/exit", quit.token);

    const model = command_specs.matchedSlashPrefix(slash_registry, "/model\tmodel-id", .model) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("/model", model);

    const credits = slash_registry.lookup("/credits") orelse return error.TestExpectedEqual;
    try std.testing.expect(credits.requires_prompt_credential);

    const model_command = slash_registry.lookup("/model") orelse return error.TestExpectedEqual;
    try std.testing.expect(!model_command.requires_prompt_credential);
    try std.testing.expect(slash_registry.lookup("/models") == null);

    try std.testing.expect(command_specs.matchedSlashPrefix(slash_registry, "/model\nmodel-id", .model) == null);
}

test "with experimental.mods off, /mods is an unknown slash command and leaves /help" {
    try std.testing.expect(std.meta.activeTag(command_router.parse(slashRegistry(), "/mods list")) == .mods);
    const all = command_specs.helpCatalogCount(slashRegistry(), "");

    experiments.forceForTest(.mods, false);
    defer experiments.forceForTest(.mods, true);
    const dark = slashRegistry();
    try std.testing.expectEqual(command_router.ParsedCommand.unknown, command_router.parse(dark, "/mods"));
    try std.testing.expectEqual(command_router.ParsedCommand.unknown, command_router.parse(dark, "/mods list"));
    try std.testing.expectEqual(all - 1, command_specs.helpCatalogCount(dark, ""));
    try std.testing.expectEqual(@as(usize, 0), command_specs.helpCatalogCount(dark, "mods"));
    for (dark.commands) |spec| if (!dark.skips(spec)) try std.testing.expect(spec.kind != .mods);
    try std.testing.expect(dark.lookup("/mods") == null);
    try std.testing.expect(command_router.parse(dark, "/mcp list") == .mcp);
}

test "retired appearance slash commands are not registered" {
    try std.testing.expect(!isExactSlashCommand("/appearance"));
    try std.testing.expect(!isExactSlashCommand("/input"));
    try std.testing.expect(!isExactSlashCommand("/maxxing\t"));
    try std.testing.expect(!isExactSlashCommand("/input lines"));
    try std.testing.expect(!isExactSlashCommand("/unknown"));
}

test "built-in paste completion describes clipboard image attachment" {
    const completion = nthSlashCompletion("/pas", 0) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("/paste", completion);

    const description = nthSlashCompletionDescription("/pas", 0) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("attach an image from the clipboard when supported", description);
}

test "built-in statusline help and completion include workspace" {
    const help = try renderSlashHelp(std.testing.allocator);
    defer std.testing.allocator.free(help);
    try std.testing.expect(
        std.mem.find(u8, help, "/statusline [context|session|workspace]") != null,
    );

    try std.testing.expectEqualStrings(
        "/statusline workspace",
        nthSlashCompletion("/statusline w", 0).?,
    );
}

test "every launch flag appears in fx --help" {
    const cli_flags = @import("../core/cli/cli_flags.zig");
    outer: for (0..launch_options.len()) |i| {
        const name = cli_flags.flagName(launch_options.flag(i));
        if (std.mem.eql(u8, name, "--yolo")) continue;
        for (top_level_registry.flags) |flag| {
            var parts = std.mem.splitSequence(u8, flag.usage.slice(top_level_registry.blob), ", ");
            while (parts.next()) |part| {
                const end = std.mem.findScalar(u8, part, ' ') orelse part.len;
                if (std.mem.eql(u8, part[0..end], name)) continue :outer;
            }
        }
        std.debug.print("{s} is parsed but missing from top_level_flags\n", .{name});
        return error.TestExpectedEqual;
    }
    // And the other way: help shows no launch flag the parser doesn't read,
    // apart from the resume words, help, and version, which fx reads first.
    for (top_level_registry.flags) |flag| {
        var parts = std.mem.splitSequence(u8, flag.usage.slice(top_level_registry.blob), ", ");
        part: while (parts.next()) |part| {
            const name = part[0 .. std.mem.findScalar(u8, part, ' ') orelse part.len];
            for ([_][]const u8{ "-c", "--continue", "-r", "--resume", "-h", "--help", "-v", "--version" }) |early| {
                if (std.mem.eql(u8, name, early)) continue :part;
            }
            for (0..launch_options.len()) |i| {
                if (std.mem.eql(u8, cli_flags.flagName(launch_options.flag(i)), name)) continue :part;
            }
            std.debug.print("{s} is in top_level_flags but the launch parser doesn't read it\n", .{name});
            return error.TestExpectedEqual;
        }
    }
}

test "the launch usage line pairs each --no- spelling with its flag" {
    try std.testing.expect(std.mem.startsWith(u8, launch_usage, "usage: fx [--context-limit <spec>] [--add-dir <path>] [--no-additional-dirs] "));
    try std.testing.expect(std.mem.find(u8, launch_usage, " [--fast|--no-fast] ") != null);
    try std.testing.expect(std.mem.endsWith(u8, launch_usage, " <command>\n"));
}

fn expectPackedWordsEqual(expected: []const []const u8, packed_bytes: []const u8) !void {
    var iter: command_specs.PackedWordIter = .{ .bytes = packed_bytes };
    for (expected) |word| {
        const actual = iter.next() orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(word, actual);
    }
    try std.testing.expect(iter.next() == null);
}

fn expectPackedLinesEqual(expected: []const []const u8, packed_bytes: []const u8) !void {
    var iter: command_specs.PackedLineIter = .{ .bytes = packed_bytes };
    for (expected) |line| {
        const actual = iter.next() orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(line, actual);
    }
    try std.testing.expect(iter.next() == null);
}

fn expectPackedOptionsEqual(expected: []const command_specs.OptionDoc, actual: command_specs.PackedOptionList) !void {
    try std.testing.expectEqual(expected.len, actual.len());
    for (expected, 0..) |doc, i| {
        try std.testing.expectEqualStrings(doc.flag, actual.flag(i));
        try std.testing.expectEqualStrings(doc.description, actual.description(i));
        if (doc.replacement) |rep| {
            try std.testing.expectEqualStrings(rep, actual.replacement(i) orelse return error.TestExpectedEqual);
        } else {
            try std.testing.expect(actual.replacement(i) == null);
        }
        try expectPackedWordsEqual(doc.values, actual.valuesBytes(i));
        try std.testing.expectEqual(doc.hidden, actual.hidden(i));
    }
}

fn expectPackedSubcommandsEqual(
    registry: TopLevelRegistry,
    expected: []const command_specs.SubcommandDoc,
    actual: []const command_specs.PackedSubcommand,
) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |doc, packed_sub| {
        try std.testing.expectEqualStrings(doc.usage, packed_sub.usage.slice(registry.blob));
        try std.testing.expectEqualStrings(doc.description, packed_sub.description.slice(registry.blob));
        try std.testing.expectEqual(doc.settable_key, packed_sub.settable_key);
        try expectPackedOptionsEqual(doc.options, registry.subcommandOptions(packed_sub));
        try expectPackedSubcommandsEqual(registry, doc.subcommands, registry.subcommandChildren(packed_sub));
    }
}

test "packed command registries match source tables entry by entry" {
    try std.testing.expectEqual(top_level_specs_src.len, top_level_registry.specs.len);
    for (top_level_specs_src, top_level_registry.specs) |src, packed_spec| {
        try std.testing.expectEqual(src.kind, packed_spec.kind);
        try std.testing.expectEqualStrings(src.token, packed_spec.token.slice(top_level_registry.blob));
        try expectPackedWordsEqual(src.aliases, packed_spec.aliases.slice(top_level_registry.blob));
        try std.testing.expectEqualStrings(src.usage, packed_spec.usage.slice(top_level_registry.blob));
        try std.testing.expectEqualStrings(src.summary, packed_spec.summary.slice(top_level_registry.blob));
        if (src.help_title) |title| {
            try std.testing.expectEqualStrings(title, packed_spec.help_title.optional(top_level_registry.blob) orelse return error.TestExpectedEqual);
        } else {
            try std.testing.expect(packed_spec.help_title.optional(top_level_registry.blob) == null);
        }
        try std.testing.expectEqual(src.hidden_from_top_level_help, packed_spec.hidden_from_top_level_help);
        try expectPackedOptionsEqual(src.options, top_level_registry.specOptions(packed_spec));
        try expectPackedSubcommandsEqual(top_level_registry, src.subcommands, top_level_registry.specSubcommands(packed_spec));
        try expectPackedLinesEqual(src.details, packed_spec.details.slice(top_level_registry.blob));
        try std.testing.expectEqual(src.kind, topLevelKindFromToken(src.token).?);
        for (src.aliases) |alias| {
            try std.testing.expectEqual(src.kind, topLevelKindFromToken(alias).?);
        }
    }

    try std.testing.expectEqual(top_level_help_groups_src.len, top_level_registry.help_groups.len);
    for (top_level_help_groups_src, top_level_registry.help_groups) |src_group, packed_group| {
        const entries = top_level_registry.helpGroupEntries(packed_group);
        try std.testing.expectEqual(src_group.entries.len, entries.len);
        for (src_group.entries, entries) |src_entry, packed_entry| {
            try std.testing.expectEqual(src_entry.kind, packed_entry.kind);
            try std.testing.expectEqualStrings(src_entry.usage, packed_entry.usage.slice(top_level_registry.blob));
            if (src_entry.summary) |s| {
                try std.testing.expectEqualStrings(s, packed_entry.summary.optional(top_level_registry.blob) orelse return error.TestExpectedEqual);
            } else {
                try std.testing.expect(packed_entry.summary.optional(top_level_registry.blob) == null);
            }
        }
    }

    try std.testing.expectEqual(top_level_flags_src.len, top_level_registry.flags.len);
    for (top_level_flags_src, top_level_registry.flags) |src_flag, packed_flag| {
        try std.testing.expectEqualStrings(src_flag.usage, packed_flag.usage.slice(top_level_registry.blob));
        try std.testing.expectEqualStrings(src_flag.description, packed_flag.description.slice(top_level_registry.blob));
    }

    try std.testing.expectEqual(top_level_examples_src.len, top_level_registry.examples.len);
    for (top_level_examples_src, top_level_registry.examples) |src_ex, packed_ex| {
        try std.testing.expectEqualStrings(src_ex.command, packed_ex.command.slice(top_level_registry.blob));
        try std.testing.expectEqualStrings(src_ex.description, packed_ex.description.slice(top_level_registry.blob));
    }

    try expectPackedLinesEqual(&top_level_notes_src, top_level_registry.notes.slice(top_level_registry.blob));

    try std.testing.expectEqual(top_level_resources_src.len, top_level_registry.resources.len);
    for (top_level_resources_src, top_level_registry.resources) |src_res, packed_res| {
        try std.testing.expectEqualStrings(src_res.label, packed_res.label.slice(top_level_registry.blob));
        try std.testing.expectEqualStrings(src_res.value, packed_res.value.slice(top_level_registry.blob));
        try std.testing.expectEqual(src_res.link, packed_res.link);
    }

    try expectPackedOptionsEqual(&ask_option_docs, ask_options);
    try expectPackedOptionsEqual(&launch_option_docs, launch_options);
    try expectPackedOptionsEqual(&launch_wide_option_docs, launch_wide_options);
    try expectPackedOptionsEqual(&config_parse_option_docs, config_parse_options);
    try expectPackedOptionsEqual(&hook_parse_option_docs, hook_parse_options);
    try expectPackedOptionsEqual(&mcp_add_option_docs, mcp_add_options);
    try expectPackedOptionsEqual(&mod_option_docs, mod_options);

    try std.testing.expectEqual(slash_specs_src.len, slash_registry.commands.len);
    for (slash_specs_src, slash_registry.commands) |src, packed_spec| {
        try std.testing.expectEqual(src.kind, packed_spec.kind);
        try std.testing.expectEqualStrings(src.command, slash_registry.commandText(packed_spec));
        try expectPackedWordsEqual(src.aliases, slash_registry.aliasesBytes(packed_spec));
        if (src.help_entry) |h| {
            try std.testing.expectEqualStrings(h, slash_registry.helpEntry(packed_spec) orelse return error.TestExpectedEqual);
        } else {
            try std.testing.expect(slash_registry.helpEntry(packed_spec) == null);
        }
        if (src.completion_description) |d| {
            try std.testing.expectEqualStrings(d, slash_registry.completionDescription(packed_spec) orelse return error.TestExpectedEqual);
        } else {
            try std.testing.expect(slash_registry.completionDescription(packed_spec) == null);
        }
        try std.testing.expectEqual(src.presentation_category, packed_spec.presentation_category);
        try std.testing.expectEqual(src.show_aliases_in_completion, packed_spec.show_aliases_in_completion);
        try std.testing.expectEqual(src.show_in_welcome, packed_spec.show_in_welcome);
        try std.testing.expectEqual(src.has_args, packed_spec.has_args);
        try std.testing.expectEqual(src.requires_args, packed_spec.requires_args);
        try std.testing.expectEqual(src.accepts_payload, packed_spec.accepts_payload);
        try std.testing.expectEqual(src.requires_prompt_credential, packed_spec.requires_prompt_credential);
        try std.testing.expectEqual(src.kind, (slash_registry.lookup(src.command) orelse return error.TestExpectedEqual).kind);
        for (src.aliases) |alias| {
            try std.testing.expectEqual(src.kind, (slash_registry.lookup(alias) orelse return error.TestExpectedEqual).kind);
        }
    }
}

test "--tool-placement help says always and on_demand, not the older words" {
    for (top_level_flags_src) |flag| {
        if (!std.mem.eql(u8, flag.usage, "--tool-placement <spec>")) continue;
        try std.testing.expectEqualStrings("Offer a built-in tool always or on demand: tool=always or tool=on_demand; repeatable", flag.description);
        try std.testing.expect(std.mem.find(u8, flag.description, "toolbox") == null);
        return;
    }
    return error.TestExpectedEqual;
}

test "fx tool help matches tool_bridge.supported" {
    const spec = for (top_level_specs_src) |entry| {
        if (entry.kind == .tool) break entry;
    } else unreachable;
    if (tool_bridge.supported) {
        try std.testing.expectEqual(@as(usize, 11), spec.subcommands.len);
        try std.testing.expect(spec.details.len > 0);
    } else {
        try std.testing.expectEqual(@as(usize, 0), spec.subcommands.len);
        try std.testing.expectEqual(@as(usize, 0), spec.details.len);
    }
    try std.testing.expectEqualStrings(toolSummary(tool_bridge.supported), spec.summary);
    try std.testing.expect(toolSummary(false).len > 0);
}

test "fx tool help names web URL and search QUERY, and search lists its domain options" {
    if (!tool_bridge.supported) return error.SkipZigTest;
    const spec = for (top_level_specs_src) |entry| {
        if (entry.kind == .tool) break entry;
    } else unreachable;
    var has_web = false;
    var has_search = false;
    for (spec.subcommands) |sub| {
        if (std.mem.eql(u8, sub.usage, "web URL")) has_web = true;
        if (std.mem.startsWith(u8, sub.usage, "search QUERY")) {
            has_search = true;
            try std.testing.expectEqual(@as(usize, 2), sub.options.len);
        }
    }
    try std.testing.expect(has_web);
    try std.testing.expect(has_search);
}

test "fx tool help names view PATH" {
    if (!tool_bridge.supported) return error.SkipZigTest;
    const spec = for (top_level_specs_src) |entry| {
        if (entry.kind == .tool) break entry;
    } else unreachable;
    var has_view = false;
    for (spec.subcommands) |sub| {
        if (std.mem.eql(u8, sub.usage, "view PATH")) has_view = true;
    }
    try std.testing.expect(has_view);
}

test "fx tool help names tty start, send, and stop" {
    if (!tool_bridge.supported) return error.SkipZigTest;
    const spec = for (top_level_specs_src) |entry| {
        if (entry.kind == .tool) break entry;
    } else unreachable;
    var found: usize = 0;
    for (spec.subcommands) |sub| {
        if (std.mem.eql(u8, sub.usage, "tty start CMD") or
            std.mem.eql(u8, sub.usage, "tty send ID KEYS") or
            std.mem.eql(u8, sub.usage, "tty stop ID")) found += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), found);
}

test "fx tool help group line shows the same usage as the tool spec" {
    const spec = for (top_level_specs_src) |entry| {
        if (entry.kind == .tool) break entry;
    } else unreachable;
    var group_usage: ?[]const u8 = null;
    for (top_level_help_groups_src) |group| {
        for (group.entries) |entry| {
            if (entry.kind == .tool) group_usage = entry.usage;
        }
    }
    try std.testing.expectEqualStrings(spec.usage, group_usage orelse return error.TestUnexpectedResult);
}
