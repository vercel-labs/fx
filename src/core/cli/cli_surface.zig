const std = @import("std");
const builtin = @import("builtin");

/// Maximum interactive instances one fx process allows via `--instances`.
const max_instances: usize = @import("../agents/agents.zig").max_instances;
const experiment_build = @import("../config/experiment_build.zig");
const io_mod = @import("../shared/io.zig");
const mcp_call_client = @import("../mcp_host/mcp_call_client.zig");
const terminal_env = @import("../shared/terminal_env.zig");
const startup_state = @import("../config/startup_state.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const chatgpt_oauth = @import("../auth/chatgpt_oauth.zig");
const google_oauth = @import("../auth/google_oauth.zig");
const grok_oauth = @import("../auth/grok_oauth.zig");
const acp_runner = @import("acp_runner.zig");
const cli_ask = @import("cli_ask.zig");
const decision_line = @import("decision_line.zig");
const cli_replay = @import("cli_replay.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const cli_flags = @import("cli_flags.zig");
const completion = @import("completion.zig");
const experiments = @import("../config/experiments.zig");
const agent_run_flags = @import("agent_run_flags.zig");
const flag_placement = @import("flag_placement.zig");
const cli_config = @import("cli_config.zig");
const cli_theme = @import("cli_theme.zig");
const settings_messages = @import("settings_messages.zig");
const settings_entries = @import("../config/settings_entries.zig");
const settings_keys = @import("../config/settings_keys.zig");
const settings_schema = @import("../config/settings_schema.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const collections = @import("../shared/collections.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const provider_order = @import("../shared/provider_order.zig");
const config_runtime = @import("../config/config_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const gateway_endpoint = @import("../gateway_endpoint/gateway_endpoint.zig");
const model_provider = @import("../config/model_provider.zig");
const team_readiness = @import("../team_readiness/team_readiness.zig");
const configured_provider = @import("../config/configured_provider.zig");
const profiles = @import("../profiles/profiles.zig");
const app_profile_runtime = @import("../app/app_profile_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const doctor_runtime = @import("doctor_runtime.zig");
const error_words = @import("../shared/error_words.zig");
const doctor_areas = @import("doctor_areas.zig");
const doctor_intercom = @import("doctor_intercom.zig");
const doctor_probes = @import("doctor_probes.zig");
const doctor_test_controls = @import("doctor_test_controls.zig");
const mcp_runtime = @import("../mcp_host/runtime.zig");
const mcp_tool_names = @import("../mcp/tool_names.zig");
const self_exe = @import("../shared/self_exe.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const catalog_failure_text = @import("../gateway/catalog_failure_text.zig");
const model_catalog_metadata = @import("../gateway/model_catalog_metadata.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_memory = @import("../gateway/token_pass_memory.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const provider_set = @import("../gateway/provider_set.zig");
const execution_process_provider = @import("../execution/process_provider.zig");
const github_publish = @import("../github/github_publish.zig");
const github_workflows = @import("../github/github_workflows.zig");
const host = @import("../hosts/host.zig");
const intercom = @import("../intercom/intercom.zig");
const login_flow = @import("../auth/login_flow.zig");
const pending_revocation = @import("../auth/pending_revocation.zig");
const oauth = @import("../auth/oauth.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const provider_picker_catalog = @import("../auth/provider_picker_catalog.zig");
const store_file = @import("../auth/store.zig");
const gemini_api_key = @import("../auth/gemini_api_key.zig");
const google_gemini_models = @import("../../gateway/google_gemini_models.zig");
const secret = @import("../auth/secret.zig");
const output_contracts = @import("../output/output_contracts.zig");
const prompt_policy = @import("../config/prompt_policy.zig");
const session_codec = @import("../session/session_codec.zig");
const session_store = @import("../session/session_store.zig");
const session_adapter = @import("../session/session_adapter.zig");
const child_env = @import("../child_env/child_env.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const types = @import("../shared/types.zig");
const update_target = @import("../upgrade/update_target.zig");
const test_builtin_gateway = if (builtin.is_test)
    @import("../../builtins/gateway.zig")
else
    struct {};
const context_contract = @import("../workspace/context_contract.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_health = @import("../mcp/health.zig");
const mcp_host = @import("../mcp_host/host.zig");
const mcp_verbs = @import("../mcp_host/verbs.zig");
const text_utils = @import("../shared/text_utils.zig");
const display_width = @import("../shared/display_width.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const hook_verbs = @import("hook_verbs.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const workspace_commands = @import("../workspace/workspace_commands.zig");
const usage = @import("../../usage/usage.zig");
const usage_host = @import("../app/usage_host.zig");

const slack_install = @import("../slack/install.zig");
const Allocator = std.mem.Allocator;
const CommandCatalog = command_specs.TopLevelRegistry;
const TopLevelKind = command_specs.TopLevelKind;

pub const Command = union(enum) {
    interactive,
    help,
    ask: []const [:0]const u8,
    acp: []const [:0]const u8,
    pr: []const [:0]const u8,
    issue: []const [:0]const u8,
    login: []const [:0]const u8,
    logout: []const [:0]const u8,
    status: []const [:0]const u8,
    permissions: []const [:0]const u8,
    mcp: []const [:0]const u8,
    hook: []const [:0]const u8,
    slack: []const [:0]const u8,
    models: []const [:0]const u8,
    provider: []const [:0]const u8,
    doctor: []const [:0]const u8,
    teams: []const [:0]const u8,
    session: []const [:0]const u8,
    sessions: []const [:0]const u8,
    resume_session: ResumeInvocation,
    credits: []const [:0]const u8,
    usage: []const [:0]const u8,
    upgrade: []const [:0]const u8,
    replay: []const [:0]const u8,
    workspace: []const [:0]const u8,
    config: []const [:0]const u8,
    theme: []const [:0]const u8,
    completion: []const [:0]const u8,
    unknown: []const u8,
};

const ResumeInvocation = struct {
    args: []const [:0]const u8,
    top_level_alias: bool = false,
    /// Set for `fx resume`, which only the upgrade relaunch may still use: an
    /// older fx that installs this version restarts it with
    /// `fx resume <id> --upgrade-relaunch`.
    legacy_command: bool = false,
};

/// Prefix of the removed `--resume-<id>` alias, matched only to explain the
/// replacement.
const resume_id_alias_prefix = "--resume-";
pub const upgrade_relaunch_arg = "--upgrade-relaunch";

const UpgradeRelaunch = struct {
    previous_revision: ?[]u8 = null,

    pub fn deinit(self: *UpgradeRelaunch, alloc: Allocator) void {
        if (self.previous_revision) |revision| alloc.free(revision);
        self.* = undefined;
    }
};

// `-r` is the short form of `--resume`. Given no value, either one opens the
// session picker; given `last` or an ID, it resumes that session.
const resume_short_flag = "-r";
const resume_inline_prefix = "--resume=";

pub const ResumeTarget = union(enum) {
    remembered,
    pick,
    last,
    id: []u8,
    /// A session's folder, a value that starts with `/`. It becomes `id`
    /// before the launch runs (`resolveResumeFolder`).
    folder: []u8,

    pub fn deinit(self: *ResumeTarget, alloc: Allocator) void {
        switch (self.*) {
            .remembered, .pick, .last => {},
            .id, .folder => |value| alloc.free(value),
        }
        self.* = undefined;
    }
};

pub const LaunchModifiers = struct {
    context_limit_overrides: []config_runtime.context_limits.Override = &.{},
    /// `--tool-placement <tool>=<always|on_demand>`, in order; never saved.
    tool_placement_overrides: []config_runtime.tool_placement.Override = &.{},
    additional_directories: [][]u8 = &.{},
    saved_directories_suppressed: bool = false,
    provider_override: ?model_provider.ProviderId = null,
    model_override: ?[]u8 = null,
    effort_override: ?types.ReasoningEffort = null,
    fast_override: ?bool = null,
    ultrafast_override: ?bool = null,
    provider_order_override: ?[][]const u8 = null,
    provider_strict_override: ?bool = null,
    /// `--permission-mode` and its shortcuts; never saved.
    permission_override: ?types.PermissionMode = null,

    /// `--profile <name>`: the agent profile main runs in. Owned.
    profile_name: ?[]u8 = null,

    /// `--instances <n>`: how many fx instances the host opens at startup,
    /// each with its own session.
    instances: ?usize = null,
    /// `--control-dir <path>`: opt-in external control directory for an
    /// interactive session. Owned.
    control_dir: ?[]u8 = null,
    /// `--control-key-fd <n>`: the inherited file descriptor fx reads the
    /// control dir's signing key from, once, at startup.
    control_key_fd: ?i32 = null,
    /// What fx read from `control_key_fd`, read once before the app starts,
    /// since an app start can run twice and the fd is closed after the read.
    /// Owned; zeroed when freed.
    control_key_input: ?[]u8 = null,
    /// The launch flags again, as argv words (`--ask`, `--model=x`) in the
    /// order given, for the restart in a session's folder (D112), which must
    /// keep every choice of this launch. A relative `--add-dir` is made
    /// absolute against the launch folder. `--instances` is left out: the
    /// restart runs only when every other instance is closed. Owned.
    relaunch_args: [][]u8 = &.{},

    pub fn deinit(self: *LaunchModifiers, alloc: Allocator) void {
        freeArgs(alloc, self.relaunch_args);
        if (self.context_limit_overrides.len > 0) alloc.free(self.context_limit_overrides);
        if (self.tool_placement_overrides.len > 0) alloc.free(self.tool_placement_overrides);
        for (self.additional_directories) |path| alloc.free(path);
        if (self.additional_directories.len > 0) alloc.free(self.additional_directories);
        if (self.model_override) |model| alloc.free(model);
        if (self.provider_order_override) |order| provider_order.free(alloc, order);
        if (self.profile_name) |name| alloc.free(name);
        if (self.control_dir) |dir| alloc.free(dir);
        if (self.control_key_input) |input| {
            std.crypto.secureZero(u8, input);
            alloc.free(input);
        }
        self.* = .{};
    }

    pub fn hasWorkspaceModifiers(self: LaunchModifiers) bool {
        return self.additional_directories.len > 0 or self.saved_directories_suppressed;
    }

    pub fn hasModelOverrides(self: LaunchModifiers) bool {
        return self.provider_override != null or self.model_override != null or
            self.effort_override != null or self.fast_override != null or
            self.ultrafast_override != null or self.provider_order_override != null or
            self.provider_strict_override != null or self.permission_override != null;
    }

    pub fn hasOnlyUltrafastOverride(self: LaunchModifiers) bool {
        if (self.ultrafast_override == null) return false;
        var rest = self;
        rest.ultrafast_override = null;
        if (rest.fast_override == false) rest.fast_override = null;
        return !rest.hasModelOverrides();
    }
};

/// Parses one `--provider-order` value, replacing any earlier occurrence.
/// The returned slice is owned by `alloc`.
fn parseProviderOrderFlag(alloc: Allocator, raw: []const u8, previous: ?[][]const u8) ![][]const u8 {
    const parsed = switch (try provider_order.parse(alloc, raw)) {
        .list => |list| list,
        .unset, .invalid => return error.InvalidProviderOrderValue,
    };
    if (previous) |old| provider_order.free(alloc, old);
    return parsed;
}

/// Frees argv words that `LaunchModifiers.relaunch_args` owns.
pub fn freeArgs(alloc: Allocator, args: []const []u8) void {
    for (args) |arg| alloc.free(arg);
    if (args.len > 0) alloc.free(args);
}

/// A copy of `args` that `freeArgs` frees. Caller owns it.
pub fn dupeArgs(alloc: Allocator, args: []const []const u8) ![][]u8 {
    if (args.len == 0) return &.{};
    const copy = try alloc.alloc([]u8, args.len);
    var filled: usize = 0;
    errdefer {
        for (copy[0..filled]) |arg| alloc.free(arg);
        alloc.free(copy);
    }
    for (args) |arg| {
        copy[filled] = try alloc.dupe(u8, arg);
        filled += 1;
    }
    return copy;
}

/// One launch flag as one argv word: `--ask`, or `--model=x`, which keeps a
/// value that starts with `-` from reading as a flag. `--add-dir` resolves to
/// its canonical path when it exists so a later symlink retarget cannot redirect
/// a restart; otherwise a relative path joins `launch_folder`, when known.
/// Caller owns the word.
fn relaunchWord(alloc: Allocator, name: []const u8, value: ?[]const u8, add_dir: bool, launch_folder: ?[]const u8) ![]u8 {
    const text = value orelse return alloc.dupe(u8, name);
    if (add_dir) {
        if (io_mod.realpathAlloc(alloc, text)) |canonical| {
            defer alloc.free(canonical);
            return std.mem.concat(alloc, u8, &.{ name, "=", canonical });
        } else |err| if (err == error.OutOfMemory) return err;
        if (!std.Io.Dir.path.isAbsolute(text)) if (launch_folder) |folder| {
            const absolute = try std.Io.Dir.path.join(alloc, &.{ folder, text });
            defer alloc.free(absolute);
            return std.mem.concat(alloc, u8, &.{ name, "=", absolute });
        };
    }
    return std.mem.concat(alloc, u8, &.{ name, "=", text });
}

/// Returns the path of an `--add-dir=<path>` word from `relaunch_args`, using
/// `builtin_commands.launch_options` so no flag spelling is repeated by hand.
pub fn addDirFromRelaunchWord(word: []const u8) ?[]const u8 {
    for (launch_flag_ids, 0..) |maybe_id, idx| {
        if (maybe_id != .add_dir) continue;
        const name = cli_flags.flagName(builtin_commands.launch_options.flag(idx));
        if (!std.mem.startsWith(u8, word, name) or word.len <= name.len or word[name.len] != '=') return null;
        return word[name.len + 1 ..];
    }
    return null;
}

pub const InteractiveLaunch = struct {
    requested_resume: ?ResumeTarget = null,
    upgrade_relaunch: ?UpgradeRelaunch = null,
    modifiers: LaunchModifiers = .{},
    /// Why the session the launch resumes could not be converted from v1
    /// (D61), for the message the launch exits with. Owned.
    resume_refusal: ?[]u8 = null,
    /// `fx "<prompt>"`: sent once the session's first frame is on screen.
    /// Owned by the allocator that parsed the launch.
    initial_prompt: ?[]u8 = null,

    pub fn deinit(self: *InteractiveLaunch, alloc: Allocator) void {
        if (self.resume_refusal) |reason| alloc.free(reason);
        if (self.requested_resume) |*target| target.deinit(alloc);
        if (self.upgrade_relaunch) |*relaunch| relaunch.deinit(alloc);
        self.modifiers.deinit(alloc);
        if (self.initial_prompt) |prompt| alloc.free(prompt);
        self.* = undefined;
    }
};

pub const RunResult = union(enum) {
    interactive: InteractiveLaunch,
    handled_success,
    handled_failure,
    handled_exit: u8,
};

/// Result for a command line fx can't accept; see `output_contracts.usage_exit_code`.
const usage_failure: RunResult = .{ .handled_exit = output_contracts.usage_exit_code };

const version_usage = "usage: fx --version\n";

pub const Config = struct {
    version: []const u8 = "",
    revision: []const u8 = "",
    /// The build's number on main, or 0 when unknown
    /// (`update_target.CurrentBuild.build`).
    build_number: u32 = 0,
    build_channel: update_target.Channel = .stable,
    auth_mode: credentials.AuthMode = .local,
    command_catalog: CommandCatalog,
    default_model: []const u8,
    default_agent_step_limit: usize,
    models_path: []const u8,
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    gateway_provider: gateway_provider.Provider,
    provider_set: provider_set.Set,
    process_provider: execution_process_provider.Provider = execution_process_provider.unavailable_provider,
    url_opener: host.UrlOpener,
    secret_store: host.SecretStore,
    prompt_policy: prompt_policy.Policy,
    skill_root_policy: skill_contract.RootPolicy,
    ignored_list_entries: []const []const u8,
    max_list_entries: usize,
    max_read_file_lines: usize,
    max_read_file_line_len: usize,
    max_command_output_bytes: usize,
    max_tool_result_bytes: usize,
    max_history_turns: usize,
    context_registry: context_contract.Registry,
    mode_registry: mode_registry.Registry,
    tool_set: tool_set_contract.ToolSet,
    inspect_mcp_profile_config: mcp_contract.InspectProfileConfigFn,
    inspect_mcp_local_config: mcp_health.InspectLocalConfigFn =
        mcp_health.inspectLocalConfigUnavailable,
    load_mcp_host: ?mcp_host.LoadFn = null,
    /// For the warnings `fx permissions` gives about rules that name MCP tools.
    mcp_server_names: ?mcp_host.ServerNamesFn = null,
    acp_runner: acp_runner.Runner,
};

const LocalSurfaceOptions = struct {
    format: output_contracts.OutputFormat = .text,
};

const LoginArgs = struct {
    provider: ?model_provider.ProviderId = null,
    /// Paste an AI Gateway or Gemini API key instead of signing in through the browser.
    api_key: bool = false,
};

const LoginFlag = enum { api_key };
const login_flag_ids = cli_flags.idTable(LoginFlag, builtin_commands.login_options);

/// `fx login [<provider>] [--api-key]`, in either order.
fn parseLoginArgs(rest: []const [:0]const u8) error{ InvalidLoginProviderArgs, ApiKeyNeedsVercelOrGoogle }!LoginArgs {
    var parsed: LoginArgs = .{};
    var provider_arg: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.login_options, rest);
    while (parser.next() catch return error.InvalidLoginProviderArgs) |item| switch (item) {
        .positional => |arg| {
            if (provider_arg != null) return error.InvalidLoginProviderArgs;
            provider_arg = arg;
        },
        .option => |match| switch (login_flag_ids[match.index].?) {
            .api_key => parsed.api_key = true,
        },
    };
    if (provider_arg) |name| {
        parsed.provider = provider_catalog.parse(name) orelse return error.InvalidLoginProviderArgs;
    }
    const provider = parsed.provider orelse .gateway;
    if (parsed.api_key and provider != .gateway and provider != .google) return error.ApiKeyNeedsVercelOrGoogle;
    return parsed;
}

/// The provider `fx login` signs in to. With none named, fx asks in a terminal,
/// as `/login` does in the TUI. `--api-key`, pipes, and scripts keep Vercel,
/// so a run with no terminal never waits on the question (RULES H2). Null when
/// the person leaves the question without a choice.
fn loginProvider(alloc: Allocator, deps: RunDeps, args: LoginArgs) !?model_provider.ProviderId {
    if (args.provider) |provider| return provider;
    if (args.api_key) return .gateway;
    return switch (try deps.pick_login_provider(deps.setup_ctx, alloc)) {
        .no_terminal => .gateway,
        .cancelled => null,
        .chosen => |provider| provider,
    };
}

fn pickLoginProviderDefault(_: ?*anyopaque, alloc: Allocator) !LoginProviderChoice {
    if (builtin.is_test) return .no_terminal;
    var slugs: [provider_picker_catalog.max_provider_options][]const u8 = undefined;
    const count = provider_picker_catalog.providerOptions(&slugs);
    const picked = login_flow.pickRow(alloc, "Select a provider to sign in to:\n", slugs[0..count], 0) catch |err| switch (err) {
        error.NotATerminal => return .no_terminal,
        else => return err,
    };
    const index = picked orelse return .cancelled;
    return .{ .chosen = provider_catalog.parse(slugs[index]).? };
}

const LogoutArgs = struct {
    provider: ?model_provider.ProviderId = null,
    disconnect: bool = false,
};

const LogoutFlag = enum { disconnect };
const logout_flag_ids = cli_flags.idTable(LogoutFlag, builtin_commands.google_logout_options);

/// `fx logout [<provider>] [--disconnect]`, in either order.
fn parseLogoutArgs(rest: []const [:0]const u8) error{ InvalidLogoutArgs, DisconnectNeedsGoogle }!LogoutArgs {
    var parsed: LogoutArgs = .{};
    var provider_arg: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.google_logout_options, rest);
    while (parser.next() catch return error.InvalidLogoutArgs) |item| switch (item) {
        .positional => |arg| {
            if (provider_arg != null) return error.InvalidLogoutArgs;
            provider_arg = arg;
        },
        .option => |match| switch (logout_flag_ids[match.index].?) {
            .disconnect => parsed.disconnect = true,
        },
    };
    if (provider_arg) |name| {
        parsed.provider = provider_catalog.parse(name) orelse return error.InvalidLogoutArgs;
    }
    const provider = parsed.provider orelse .gateway;
    if (parsed.disconnect and provider != .google) return error.DisconnectNeedsGoogle;
    return parsed;
}

fn selectCatalogModel(
    entries: []const model_catalog.ModelCatalogEntry,
    saved: ?[]const u8,
) ?[]const u8 {
    if (saved) |candidate| {
        if (model_catalog.findEntry(entries, candidate) != null) return candidate;
    }
    return if (entries.len > 0) entries[0].id else null;
}

/// Whether an AI Gateway catalog marks `token_pass.default_model` as paid by
/// the team's Token Pass.
fn catalogPaysForTokenPassDefault(entries: []const model_catalog.ModelCatalogEntry) bool {
    const entry = model_catalog.findEntry(entries, token_pass.default_model) orelse return false;
    return entry.token_pass;
}

test "only a catalog that marks the Token Pass default pays for it" {
    const marked = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("anthropic/claude-first"), .model_type = @constCast("language") },
        .{ .id = @constCast(token_pass.default_model), .model_type = @constCast("language"), .token_pass = true },
    };
    const unmarked = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("anthropic/claude-first"), .model_type = @constCast("language") },
        .{ .id = @constCast(token_pass.default_model), .model_type = @constCast("language") },
    };
    const other_marked = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    try std.testing.expect(catalogPaysForTokenPassDefault(&marked));
    try std.testing.expect(!catalogPaysForTokenPassDefault(&unmarked));
    try std.testing.expect(!catalogPaysForTokenPassDefault(&other_marked));
    try std.testing.expect(!catalogPaysForTokenPassDefault(&.{}));
}

const UpgradeOptions = struct {
    format: output_contracts.OutputFormat = .text,
    channel: ?update_target.Channel = null,
};

const SessionListOptions = struct {
    format: output_contracts.OutputFormat = .text,
    scope: session_store.SessionListScope = .current_workspace,
    limit: usize = session_store.session_list_default_limit,
    continuation: ?session_store.ResumableSessionContinuation = null,
    /// `--live`: only the sessions an fx process has open now.
    live: bool = false,
    /// The first paging flag given, which `--live` refuses.
    paging_flag: ?[]const u8 = null,
};

const UsageOptions = struct {
    format: output_contracts.OutputFormat = .text,
    period: usage.Period = .month,
};

const WorkspaceOptions = struct {
    format: output_contracts.OutputFormat = .text,
    action: ?workspace_commands.Action = null,
};

const SessionDetailTarget = union(enum) {
    last,
    /// The session of the command that runs `fx session`: the one its
    /// environment names (`child_env.sessionTarget`).
    current,
    id: []u8,

    fn deinit(self: *SessionDetailTarget, alloc: Allocator) void {
        switch (self.*) {
            .last, .current => {},
            .id => |value| alloc.free(value),
        }
        self.* = undefined;
    }
};

const SessionDetailOptions = struct {
    format: output_contracts.OutputFormat = .text,
    target: ?SessionDetailTarget = null,
    /// `--tail`: only the last this many turns.
    tail: ?usize = null,

    fn deinit(self: *SessionDetailOptions, alloc: Allocator) void {
        if (self.target) |*target| target.deinit(alloc);
        self.* = undefined;
    }
};

const SessionRecoveryOptions = struct {
    format: output_contracts.OutputFormat = .text,
    session_id: []u8,

    fn deinit(self: *SessionRecoveryOptions, alloc: Allocator) void {
        alloc.free(self.session_id);
        self.* = undefined;
    }
};

/// What `fx session fork` copies: the newest session here, or an id.
const SessionForkTarget = union(enum) {
    last,
    id: []u8,

    fn deinit(self: *SessionForkTarget, alloc: Allocator) void {
        switch (self.*) {
            .last => {},
            .id => |value| alloc.free(value),
        }
        self.* = undefined;
    }
};

const SessionForkOptions = struct {
    format: output_contracts.OutputFormat = .text,
    target: SessionForkTarget,

    fn deinit(self: *SessionForkOptions, alloc: Allocator) void {
        self.target.deinit(alloc);
        self.* = undefined;
    }
};

const AcpOptions = struct {
    agent: agent_run_flags.Overrides = .{},
    log_file: ?[]const u8 = null,

    fn deinit(self: *AcpOptions, alloc: Allocator) void {
        self.agent.deinit(alloc);
    }
};

const WorkflowOptions = struct {
    agent: agent_run_flags.Overrides = .{},
    create: bool = false,
    context: []u8 = &.{},

    fn deinit(self: *WorkflowOptions, alloc: Allocator) void {
        self.agent.deinit(alloc);
        alloc.free(self.context);
    }
};

/// An agent-run flag given a value it can't take, such as `--effort lots`.
const BadAgentValue = struct {
    flag: []const u8,
    value: []const u8,
    /// `agent_run_flags.valueRule` of the flag.
    rule: ?[]const u8,
};

/// Applies one agent-run flag `match` from `docs`, noting a value the flag
/// can't take in `bad`.
fn applyAgentFlag(
    alloc: Allocator,
    agent: *agent_run_flags.Overrides,
    flag: agent_run_flags.Flag,
    docs: command_specs.PackedOptionList,
    match: cli_flags.Match,
    bad: *?BadAgentValue,
) !void {
    const value = match.value orelse "";
    agent.apply(alloc, flag, value) catch |err| switch (err) {
        error.InvalidAgentRunValue => {
            bad.* = .{ .flag = cli_flags.flagName(docs.flag(match.index)), .value = value, .rule = agent_run_flags.valueRule(flag) };
            return err;
        },
        else => |other| return other,
    };
}

fn writeBadAgentValue(alloc: Allocator, deps: RunDeps, command: []const u8, bad: BadAgentValue) !void {
    const message = if (bad.rule) |rule|
        try alloc.print("fx {s}: {s}\n", .{ command, rule })
    else
        try alloc.print("fx {s}: invalid value for {s}: {f}\n", .{ command, bad.flag, text_utils.terminalSafe(bad.value) });
    defer alloc.free(message);
    try writeStderr(deps, message);
}

const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;
const LoadStartupStateFn = *const fn (Allocator, oauth_transport.Provider, host.SecretStore, []const u8, usize) anyerror!startup_state.StartupState;
const LoadStartupStateWithoutCredentialsFn = *const fn (Allocator, []const u8, usize) anyerror!startup_state.StartupState;
const LoadStartupStatusFn = *const fn (Allocator, host.SecretStore, []const u8, usize) anyerror!startup_state.StartupStatus;
const LoadHookSettingsFn = *const fn (Allocator, []const u8) anyerror!config_runtime.DetailedSettings;
const StatusHooksFn = *const fn (Allocator, bool, ?[]const u8, []const u8) output_contracts.HooksStatus;
const LoadStartupStateWithAuthModeFn = *const fn (Allocator, oauth_transport.Provider, host.SecretStore, []const u8, usize, credentials.AuthMode) anyerror!startup_state.StartupState;
const LoadCatalogStartupStateWithAuthModeFn = *const fn (Allocator, host.SecretStore, []const u8, usize, credentials.AuthMode, ?model_provider.ProviderId, ?[]const u8) anyerror!startup_state.StartupState;
const LoadStartupStatusWithAuthModeFn = *const fn (Allocator, host.SecretStore, []const u8, usize, credentials.AuthMode) anyerror!startup_state.StartupStatus;
const EnvironMapFn = *const fn (?*anyopaque) ?*const std.process.Environ.Map;
const ReadMaskedKeyFn = *const fn (?*anyopaque, Allocator, WriteFn, ?*anyopaque) anyerror![]u8;
const SetupTerminalAvailableFn = *const fn (?*anyopaque) error{TerminalHungUp}!bool;
const LoginProviderChoice = union(enum) {
    no_terminal,
    cancelled,
    chosen: model_provider.ProviderId,
};
const PickLoginProviderFn = *const fn (?*anyopaque, Allocator) anyerror!LoginProviderChoice;
const StoreGeminiInteractiveFn = *const fn (?*anyopaque) host.SecretStoreWriteError!bool;
const StoreGeminiKeyFn = *const fn (?*anyopaque, Allocator, []const u8) host.SecretStoreWriteError!void;
const RunDeps = struct {
    stdout_ctx: ?*anyopaque = null,
    stderr_ctx: ?*anyopaque = null,
    setup_ctx: ?*anyopaque = null,
    write_stdout: WriteFn = writeRealStdout,
    write_stderr: WriteFn = writeRealStderr,
    load_startup_state: LoadStartupStateFn = startup_state.loadStartupState,
    load_startup_state_without_credentials: LoadStartupStateWithoutCredentialsFn = startup_state.loadStartupStateWithoutCredentials,
    load_startup_status: LoadStartupStatusFn = startup_state.loadStartupStatus,
    load_startup_state_with_auth_mode: LoadStartupStateWithAuthModeFn = startup_state.loadStartupStateWithAuthMode,
    load_catalog_startup_state_with_auth_mode: LoadCatalogStartupStateWithAuthModeFn = startup_state.loadCatalogStartupStateWithAuthMode,
    load_startup_status_with_auth_mode: LoadStartupStatusWithAuthModeFn = startup_state.loadStartupStatusWithAuthMode,
    load_hook_settings: LoadHookSettingsFn = config_runtime.loadMergedSettingsDetailed,
    /// The hooks `fx status` shows. Tests stand in for it, so no test reads a real profile.
    status_hooks: StatusHooksFn = hook_verbs.statusHooks,
    /// The hooks `fx doctor` checks. Tests stand in for it, so no test reads a real profile.
    summarize_hooks: doctor_runtime.HookSummaryFn = hook_verbs.loadSummary,
    environ_map: EnvironMapFn = environMapDefault,
    read_masked_key: ReadMaskedKeyFn = readMaskedKeyDefault,
    setup_terminal_available: SetupTerminalAvailableFn = setupTerminalAvailableDefault,
    pick_login_provider: PickLoginProviderFn = pickLoginProviderDefault,
    store_gemini_interactive: StoreGeminiInteractiveFn = storeGeminiInteractiveDefault,
    store_gemini_key: StoreGeminiKeyFn = storeGeminiKeyDefault,
    stdout_is_tty: ?bool = null,
};

fn stdoutIsTerminal(deps: RunDeps) bool {
    return deps.stdout_is_tty orelse (!builtin.is_test and terminal_env.stdoutIsTerminal());
}

const GlobalLaunchArgs = struct {
    remaining: []const [:0]const u8,
    modifiers: LaunchModifiers = .{},
    /// The one positional argument of `fx [flags] "<prompt>" [flags]`, borrowed
    /// from the arguments. Only set by `parseLaunchFlags(.around_prompt)`.
    prompt: ?[]const u8 = null,

    fn deinit(self: *GlobalLaunchArgs, alloc: Allocator) void {
        self.modifiers.deinit(alloc);
        self.* = undefined;
    }

    fn takeModifiers(self: *GlobalLaunchArgs) LaunchModifiers {
        const result = self.modifiers;
        self.modifiers = .{};
        return result;
    }
};

const LaunchFlag = enum {
    context_limit,
    add_dir,
    no_additional_dirs,
    tool_placement,
    provider,
    provider_order,
    provider_strict,
    no_provider_strict,
    model,
    effort,
    fast,
    no_fast,
    ultrafast,
    no_ultrafast,
    permission_mode,
    ask,
    auto,
    full_access,
    yolo,
    profile,
    instances,
    control_dir,
    control_key_fd,
};

const launch_flag_ids = cli_flags.idTable(LaunchFlag, builtin_commands.launch_options);

/// Reads the global flags before a command or an interactive launch. When a
/// flag repeats or conflicts, the last one wins. A malformed flag returns
/// `error.InvalidFlag`; `launchFlagFailure` describes it.
/// How `--model`, `--fast`, `--ultrafast`, and `--effort` reach the first turn
/// is modeled in `tests/tla/cli/LaunchSelection.tla`.
fn parseGlobalLaunchArgs(alloc: Allocator, args: []const [:0]const u8) !GlobalLaunchArgs {
    return parseLaunchFlags(alloc, args, .before_command);
}

const LaunchFlagMode = enum {
    /// `fx [flags] <command> ...`: stop at the first argument that isn't a
    /// launch flag, since it and everything after belong to the command.
    before_command,
    /// `fx [flags] "<prompt>" [flags]`: launch flags anywhere, and exactly one
    /// positional argument, the first prompt.
    around_prompt,
};

fn parseLaunchFlags(alloc: Allocator, args: []const [:0]const u8, mode: LaunchFlagMode) !GlobalLaunchArgs {
    var overrides: std.ArrayList(config_runtime.context_limits.Override) = .empty;
    errdefer overrides.deinit(alloc);
    var placements: std.ArrayList(config_runtime.tool_placement.Override) = .empty;
    errdefer placements.deinit(alloc);
    var directories: std.ArrayList([]u8) = .empty;
    errdefer {
        for (directories.items) |path| alloc.free(path);
        directories.deinit(alloc);
    }
    var modifiers: LaunchModifiers = .{};
    errdefer {
        if (modifiers.model_override) |model| alloc.free(model);
        if (modifiers.provider_order_override) |order| provider_order.free(alloc, order);
        if (modifiers.profile_name) |name| alloc.free(name);
        if (modifiers.control_dir) |dir| alloc.free(dir);
    }

    var relaunch_words: std.ArrayList([]u8) = .empty;
    errdefer {
        for (relaunch_words.items) |word| alloc.free(word);
        relaunch_words.deinit(alloc);
    }
    var launch_folder: ?[]u8 = null;
    defer if (launch_folder) |folder| alloc.free(folder);

    var prompt: ?[]const u8 = null;
    var parser: cli_flags.Parser = switch (mode) {
        .before_command => .initPrefix(builtin_commands.launch_options, args),
        .around_prompt => .init(builtin_commands.launch_options, args),
    };
    while (try parser.next()) |item| {
        // Prefix mode stops at positionals, so only the prompt mode sees one.
        const match = switch (item) {
            .option => |option| option,
            .positional => |positional| {
                if (prompt != null) return error.UnquotedPrompt;
                prompt = positional;
                continue;
            },
        };
        const value = match.value orelse "";
        const flag_id = launch_flag_ids[match.index].?;
        // The control flags are not kept for a restart in a session's folder:
        // its key fd is read and closed at startup. An upgrade relaunch hands
        // the control dir over itself (`app_control_runtime.prepareHandoff`).
        if (flag_id != .instances and flag_id != .control_dir and flag_id != .control_key_fd) {
            const path_flag = flag_id == .add_dir;
            if (path_flag and launch_folder == null and !std.Io.Dir.path.isAbsolute(value)) {
                launch_folder = io_mod.realpathAlloc(alloc, ".") catch null;
            }
            const name = cli_flags.flagName(builtin_commands.launch_options.flag(match.index));
            const word = try relaunchWord(alloc, name, match.value, path_flag, launch_folder);
            errdefer alloc.free(word);
            try relaunch_words.append(alloc, word);
        }
        switch (flag_id) {
            .context_limit => try overrides.append(alloc, try config_runtime.context_limits.parseOverride(value)),
            .tool_placement => try placements.append(alloc, try config_runtime.tool_placement.parseOverride(value)),
            .add_dir => {
                if (value.len == 0) return error.MissingAddDirectoryValue;
                try directories.append(alloc, try alloc.dupe(u8, value));
            },
            .no_additional_dirs => modifiers.saved_directories_suppressed = true,
            .provider => modifiers.provider_override = model_provider.parse(value) orelse
                return error.InvalidProviderValue,
            .model => {
                const model = std.mem.trim(u8, value, " \t\r\n");
                if (model.len == 0) return error.MissingModelValue;
                const owned_model = try alloc.dupe(u8, model);
                if (modifiers.model_override) |old| alloc.free(old);
                modifiers.model_override = owned_model;
            },
            .effort => modifiers.effort_override = types.ReasoningEffort.parse(value) orelse
                return error.InvalidEffortValue,
            .fast => {
                modifiers.fast_override = true;
                modifiers.ultrafast_override = false;
            },
            .no_fast => modifiers.fast_override = false,
            .ultrafast => {
                modifiers.ultrafast_override = true;
                modifiers.fast_override = false;
            },
            .no_ultrafast => modifiers.ultrafast_override = false,
            .provider_order => modifiers.provider_order_override = try parseProviderOrderFlag(alloc, value, modifiers.provider_order_override),
            .provider_strict => modifiers.provider_strict_override = true,
            .no_provider_strict => modifiers.provider_strict_override = false,
            .permission_mode => modifiers.permission_override = types.PermissionMode.parse(value) orelse
                return error.InvalidPermissionModeValue,
            .ask => modifiers.permission_override = .ask,
            .auto => modifiers.permission_override = .auto,
            .full_access, .yolo => modifiers.permission_override = .yolo,
            .profile => {
                if (value.len == 0) return error.MissingProfileValue;
                if (!profiles.validName(value)) return error.InvalidProfileName;
                const owned = try alloc.dupe(u8, value);
                if (modifiers.profile_name) |old| alloc.free(old);
                modifiers.profile_name = owned;
            },
            .instances => {
                if (std.mem.findScalar(u8, value, '_') != null) return error.InvalidInstancesValue;
                const count = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidInstancesValue;
                if (count == 0 or count > max_instances) return error.InvalidInstancesValue;
                modifiers.instances = count;
            },
            .control_dir => {
                const trimmed = std.mem.trim(u8, value, " \t\r\n");
                if (trimmed.len == 0) return error.MissingControlDirValue;
                const owned = try alloc.dupe(u8, trimmed);
                if (modifiers.control_dir) |old| alloc.free(old);
                modifiers.control_dir = owned;
            },
            .control_key_fd => {
                const fd = std.fmt.parseInt(i32, value, 10) catch return error.InvalidControlKeyFdValue;
                // 0, 1, and 2 are the terminal.
                if (fd < 3) return error.InvalidControlKeyFdValue;
                modifiers.control_key_fd = fd;
            },
        }
    }

    // The control dir accepts only commands signed with the key, so one never
    // goes without the other.
    if (modifiers.control_dir != null and modifiers.control_key_fd == null) return error.MissingControlKeyFd;
    if (modifiers.control_key_fd != null and modifiers.control_dir == null) return error.MissingControlDirForKey;

    const override_slice = try overrides.toOwnedSlice(alloc);
    errdefer if (override_slice.len > 0) alloc.free(override_slice);
    modifiers.context_limit_overrides = override_slice;
    const placement_slice = try placements.toOwnedSlice(alloc);
    errdefer if (placement_slice.len > 0) alloc.free(placement_slice);
    modifiers.tool_placement_overrides = placement_slice;
    const relaunch_slice = try relaunch_words.toOwnedSlice(alloc);
    errdefer freeArgs(alloc, relaunch_slice);
    modifiers.relaunch_args = relaunch_slice;
    modifiers.additional_directories = try directories.toOwnedSlice(alloc);
    return .{ .remaining = args[parser.index..], .modifiers = modifiers, .prompt = prompt };
}

/// Returns the command that follows the supported global launch modifiers.
/// Startup uses this same surface to select the full runtime configuration
/// before the allocating parser runs.
pub fn commandAfterGlobalLaunchArgs(args: []const [:0]const u8) ?[]const u8 {
    const remaining = argsAfterGlobalLaunchArgs(args);
    return if (remaining.len > 0) remaining[0] else null;
}

/// Why the global flags in `args` failed to parse, or null when they parse.
/// A flag after a first prompt, as in `fx "fix it" --jsno`, is past the
/// launch prefix, so the whole line is checked as well.
fn launchFlagFailure(args: []const [:0]const u8) ?cli_flags.Failure {
    var parser: cli_flags.Parser = .initPrefix(builtin_commands.launch_options, args);
    while (parser.next() catch return parser.failure) |_| {}
    // Flags may also follow a resume word and its target, as in `fx -c --model x`.
    const rest = args[parser.index..];
    if (rest.len > 0 and isResumeWord(rest[0])) {
        return cli_flags.firstFailure(builtin_commands.launch_options, rest[resumeHeadLen(rest, true)..]);
    }
    return cli_flags.firstFailure(builtin_commands.launch_options, args);
}

/// Every flag plain `fx` reads, so an unknown one can get a suggestion.
const launch_suggestion_options = command_specs.packOptions(&(builtin_commands.launch_option_docs ++ [_]command_specs.OptionDoc{
    .{ .flag = "--help", .description = "" },
    .{ .flag = "--version", .description = "" },
    .{ .flag = "--continue", .description = "" },
    .{ .flag = "--resume", .description = "" },
}));

/// The unknown flag that follows the launch flags in `args`, with the
/// nearest flag `fx` knows. Slices borrow from `args`.
fn unknownLaunchFlagFailure(args: []const [:0]const u8) ?cli_flags.Failure {
    const remaining = argsAfterGlobalLaunchArgs(args);
    if (remaining.len == 0) return null;
    return cli_flags.firstFailure(launch_suggestion_options, remaining[0..1]) orelse
        .{ .unknown = .{ .flag = remaining[0], .suggestion = null } };
}

/// Writes the line for a first argument that plain `fx` can't take as a
/// command, a flag, or a prompt.
fn writeLaunchWordProblem(
    writer: *std.Io.Writer,
    command_catalog: CommandCatalog,
    args: []const [:0]const u8,
    err: anyerror,
) std.Io.Writer.Error!void {
    const remaining = argsAfterGlobalLaunchArgs(args);
    const word: []const u8 = if (remaining.len > 0) remaining[0] else "";
    switch (err) {
        error.PrintFlagUseAsk => {
            const flag = if (std.mem.findScalar(u8, word, '=')) |at| word[0..at] else word;
            try writer.print("fx: {s} isn't an fx flag; to run one request and exit, use fx ask ", .{flag});
            if (printFlagPrompt(remaining)) |prompt| {
                try writer.print("\"{f}\"\n", .{text_utils.terminalSafe(prompt)});
            } else {
                try writer.writeAll("\"<prompt>\"\n");
            }
        },
        error.UnknownCommandTypo => {
            try writer.print("fx: unknown command {f}", .{text_utils.terminalSafe(word)});
            if (launchWordSuggestion(command_catalog, word)) |suggestion| {
                try writer.print(" (did you mean {s}?)", .{suggestion});
            }
            try writer.writeAll("\n");
        },
        error.EmptyLaunchPrompt => try writer.writeAll("fx: the prompt is empty\n"),
        error.UnquotedPrompt => {
            // The shell split the prompt into words; show them quoted.
            try writer.writeAll("fx: put the prompt in quotes: fx \"");
            var parser: cli_flags.Parser = .init(builtin_commands.launch_options, args);
            var first = true;
            while (parser.next() catch null) |item| switch (item) {
                .option => {},
                .positional => |positional| {
                    if (!first) try writer.writeByte(' ');
                    try writer.writeAll(positional);
                    first = false;
                },
            };
            try writer.writeAll("\"\n");
        },
        else => {},
    }
}

/// The prompt given with `-p` or `--print`, for the `fx ask` hint.
fn printFlagPrompt(remaining: []const [:0]const u8) ?[]const u8 {
    if (remaining.len == 0) return null;
    if (std.mem.startsWith(u8, remaining[0], "--print=")) {
        const value = remaining[0]["--print=".len..];
        return if (value.len > 0) value else null;
    }
    if (remaining.len < 2 or remaining[1].len == 0 or remaining[1][0] == '-') return null;
    return remaining[1];
}

pub fn argsAfterGlobalLaunchArgs(args: []const [:0]const u8) []const [:0]const u8 {
    var parser: cli_flags.Parser = .initPrefix(builtin_commands.launch_options, args);
    while (parser.next() catch return &.{}) |_| {}
    return args[parser.index..];
}

/// Whether `args` start the interactive app. This is the decision that
/// `parseInteractiveLaunch` makes: no words, or a launch command, but not a help
/// request. It allocates nothing, so it can run before the launch is parsed.
pub fn isInteractiveInvocation(command_catalog: CommandCatalog, args: []const [:0]const u8) bool {
    const effective_args = argsAfterGlobalLaunchArgs(args);
    if (effective_args.len == 0) return true;
    if (topLevelHelpRequest(command_catalog, effective_args) != null) return false;
    return switch (parse(command_catalog, effective_args)) {
        .interactive, .resume_session => true,
        else => false,
    };
}

pub fn parse(command_catalog: CommandCatalog, args: []const [:0]const u8) Command {
    @setRuntimeSafety(false);
    if (args.len == 0) return .interactive;

    const command = args[0];
    if (command.len == 0) return .{ .unknown = command };
    switch (command[0]) {
        '-', 'h' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .help)) return .help;
            if (comptime experiment_build.included) {
                if (command_specs.matchesTopLevel(command_catalog, command, .hook)) return .{ .hook = args[1..] };
            }
            if (command_specs.matchesTopLevel(command_catalog, command, .@"resume") or
                std.mem.startsWith(u8, command, resume_inline_prefix) or
                std.mem.startsWith(u8, command, resume_id_alias_prefix))
            {
                return .{ .resume_session = .{
                    .args = args,
                    .top_level_alias = true,
                } };
            }
        },
        'a' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .ask)) return .{ .ask = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .acp)) return .{ .acp = args[1..] };
        },
        'b' => if (command_specs.matchesTopLevel(command_catalog, command, .credits)) return .{ .credits = args[1..] },
        'c' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .credits)) return .{ .credits = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .config)) return .{ .config = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .completion)) return .{ .completion = args[1..] };
        },
        'd' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .doctor)) return .{ .doctor = args[1..] };
        },
        'i' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .issue)) return .{ .issue = args[1..] };
        },
        'l' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .login)) return .{ .login = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .logout)) return .{ .logout = args[1..] };
        },
        'm' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .mcp)) return .{ .mcp = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .models)) return .{ .models = args[1..] };
        },
        'p' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .pr)) return .{ .pr = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .permissions)) return .{ .permissions = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .provider)) return .{ .provider = args[1..] };
        },
        'r' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .@"resume")) return .{ .resume_session = .{ .args = args[1..], .legacy_command = true } };
            if (command_specs.matchesTopLevel(command_catalog, command, .replay)) return .{ .replay = args[1..] };
        },
        's' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .status)) return .{ .status = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .sessions)) return .{ .sessions = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .session)) {
                if (args.len > 1 and std.mem.eql(u8, args[1], "resume")) {
                    return .{ .resume_session = .{ .args = args[2..] } };
                }
                return .{ .session = args[1..] };
            }
            if (command_specs.matchesTopLevel(command_catalog, command, .slack)) return .{ .slack = args[1..] };
        },
        't' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .teams)) return .{ .teams = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .theme)) return .{ .theme = args[1..] };
        },
        'u' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .usage)) return .{ .usage = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .upgrade)) return .{ .upgrade = args[1..] };
        },
        'w' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .workspace)) return .{ .workspace = args[1..] };
        },
        else => {},
    }
    return .{ .unknown = command };
}

const NonInteractiveLaunch = struct {
    global_args: GlobalLaunchArgs,
    effective_args: []const [:0]const u8,
    command: Command,

    pub fn deinit(self: *NonInteractiveLaunch, alloc: Allocator) void {
        self.global_args.deinit(alloc);
        self.* = undefined;
    }
};

const InteractiveLaunchParseResult = union(enum) {
    interactive: InteractiveLaunch,
    noninteractive: NonInteractiveLaunch,
};

/// Parses the shared interactive launch language without dispatching commands.
/// Returned launch values own their allocations and must be deinitialized.
pub fn parseInteractiveLaunch(
    alloc: Allocator,
    args: []const [:0]const u8,
    command_catalog: CommandCatalog,
) !InteractiveLaunchParseResult {
    var global_args = try parseGlobalLaunchArgs(alloc, args);
    errdefer global_args.deinit(alloc);
    const effective_args = global_args.remaining;

    if (effective_args.len == 0) {
        return .{ .interactive = .{ .modifiers = global_args.takeModifiers() } };
    }

    const command = parse(command_catalog, effective_args);
    if (topLevelHelpRequest(command_catalog, effective_args) != null) {
        return .{ .noninteractive = .{
            .global_args = global_args,
            .effective_args = effective_args,
            .command = command,
        } };
    }
    switch (command) {
        .interactive => return .{ .interactive = .{
            .modifiers = global_args.takeModifiers(),
        } },
        .resume_session => |invocation| {
            const resume_args = invocation.args;
            const has_upgrade_relaunch = !invocation.top_level_alias and
                resume_args.len >= 2 and
                std.mem.eql(u8, resume_args[1], upgrade_relaunch_arg);
            if (has_upgrade_relaunch and resume_args.len > 3) return error.InvalidResumeArgs;
            if (invocation.legacy_command and !has_upgrade_relaunch) return error.RemovedResumeCommand;
            var upgrade_relaunch: ?UpgradeRelaunch = null;
            errdefer if (upgrade_relaunch) |*relaunch| relaunch.deinit(alloc);
            if (has_upgrade_relaunch) {
                const previous_revision = if (resume_args.len == 3) revision: {
                    if (!update_target.isValidRevision(resume_args[2])) return error.InvalidResumeArgs;
                    break :revision try alloc.dupe(u8, resume_args[2]);
                } else null;
                upgrade_relaunch = .{ .previous_revision = previous_revision };
            }
            const resume_line = if (has_upgrade_relaunch) resume_args[0..1] else resume_args;
            const head_len = if (has_upgrade_relaunch) resume_line.len else resumeHeadLen(resume_line, invocation.top_level_alias);
            var prompt: ?[]const u8 = null;
            if (resume_line.len > head_len) {
                // Launch flags may follow the resume word and its target, as in
                // `fx -c --model x` or `fx session resume last --fast`. They're
                // read together with the flags before the resume word, so the
                // last one still wins.
                const before = args[0 .. args.len - effective_args.len];
                const after = resume_line[head_len..];
                const line = try alloc.alloc([:0]const u8, before.len + after.len);
                defer alloc.free(line);
                @memcpy(line[0..before.len], before);
                @memcpy(line[before.len..], after);
                var launch = parseLaunchFlags(alloc, line, .around_prompt) catch |err| {
                    // A second word after the target is a malformed resume,
                    // not an unquoted prompt.
                    if (err == error.UnquotedPrompt) return error.InvalidResumeArgs;
                    // A removed resume spelling, such as `--id`, keeps its own
                    // hint instead of reading as an unknown launch flag.
                    if (err == error.InvalidFlag) {
                        if (parseResumeArgs(alloc, resume_line, invocation.top_level_alias)) |parsed_target| {
                            var unused = parsed_target;
                            unused.deinit(alloc);
                        } else |resume_err| if (removedSpellingHint(resume_err) != null) return resume_err;
                    }
                    return err;
                };
                // `fx -c` and `fx -r` take a first prompt; `fx session resume`
                // doesn't.
                if (launch.prompt != null and !invocation.top_level_alias) {
                    launch.deinit(alloc);
                    return error.InvalidResumeArgs;
                }
                prompt = launch.prompt;
                launch.remaining = &.{};
                global_args.deinit(alloc);
                global_args = launch;
            }
            if (prompt) |text| {
                if (std.mem.trim(u8, text, " \t\r\n").len == 0) return error.EmptyLaunchPrompt;
            }
            var target = try parseResumeArgs(
                alloc,
                resume_line[0..head_len],
                invocation.top_level_alias,
            );
            errdefer target.deinit(alloc);
            const initial_prompt: ?[]u8 = if (prompt) |text| try alloc.dupe(u8, text) else null;
            const relaunch = upgrade_relaunch;
            upgrade_relaunch = null;
            return .{ .interactive = .{
                .requested_resume = target,
                .upgrade_relaunch = relaunch,
                .modifiers = global_args.takeModifiers(),
                .initial_prompt = initial_prompt,
            } };
        },
        .unknown => |word| switch (classifyLaunchWord(command_catalog, word)) {
            .command_line => {},
            .print_flag => return error.PrintFlagUseAsk,
            .unknown_flag => return error.UnknownLaunchFlag,
            .command_typo => return error.UnknownCommandTypo,
            .removed_setup => return error.RemovedSetupCommand,
            .prompt => {
                // Read the whole line again so launch flags may also follow
                // the prompt, as in `fx "fix the bug" --model x`.
                var with_prompt = try parseLaunchFlags(alloc, args, .around_prompt);
                errdefer with_prompt.deinit(alloc);
                var initial_prompt: ?[]u8 = null;
                if (with_prompt.prompt) |prompt| {
                    if (std.mem.trim(u8, prompt, " \t\r\n").len == 0) return error.EmptyLaunchPrompt;
                    initial_prompt = try alloc.dupe(u8, prompt);
                }
                global_args.deinit(alloc);
                return .{ .interactive = .{
                    .modifiers = with_prompt.takeModifiers(),
                    .initial_prompt = initial_prompt,
                } };
            },
        },
        else => {},
    }
    return .{ .noninteractive = .{
        .global_args = global_args,
        .effective_args = effective_args,
        .command = command,
    } };
}

/// How many leading words of a resume line name what to resume: the resume
/// word, when `has_resume_word` (`-c`, `-r`, `--resume`), and its target.
/// `-c`, `--continue`, and `--resume=<id>` carry their target. `-r` and
/// `--resume` take the next word as theirs unless it's a long flag, because
/// a session ID can start with a single dash; `fx session resume` does the
/// same with its first word. Every word after these is a launch flag or, for
/// the resume flags, the first prompt.
fn resumeHeadLen(line: []const [:0]const u8, has_resume_word: bool) usize {
    var len: usize = 0;
    if (has_resume_word) {
        if (line.len == 0) return 0;
        const word = line[0];
        len = 1;
        if (!std.mem.eql(u8, word, "--resume") and !std.mem.eql(u8, word, resume_short_flag)) return len;
    }
    if (line.len > len and !std.mem.startsWith(u8, line[len], "--")) len += 1;
    return len;
}

fn isResumeWord(word: []const u8) bool {
    return std.mem.eql(u8, word, "-c") or std.mem.eql(u8, word, "--continue") or
        std.mem.eql(u8, word, "--resume") or std.mem.eql(u8, word, resume_short_flag) or
        std.mem.startsWith(u8, word, resume_inline_prefix);
}

const LaunchWord = enum {
    /// Handled by command dispatch, such as `--version`.
    command_line,
    /// `-p` or `--print`, the one-shot flag of other agents.
    print_flag,
    unknown_flag,
    /// A near miss for a command name, such as `stauts`, or a flag name
    /// typed without its dashes, such as `version`.
    command_typo,
    /// `fx setup`, a removed spelling that names its replacement.
    removed_setup,
    prompt,
};

/// Decides what plain `fx` does with a first argument that isn't a command.
const removed_setup_word = "setup";

fn classifyLaunchWord(command_catalog: CommandCatalog, word: []const u8) LaunchWord {
    // `fx -- "-x"` lets a prompt start with a dash.
    if (std.mem.eql(u8, word, "--")) return .prompt;
    if (std.mem.eql(u8, word, removed_setup_word)) return .removed_setup;
    if (word.len > 0 and word[0] == '-') {
        if (isVersionFlag(word)) return .command_line;
        if (isPrintFlag(word)) return .print_flag;
        return .unknown_flag;
    }
    if (launchWordSuggestion(command_catalog, word) != null) return .command_typo;
    return .prompt;
}

fn isPrintFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--print") or
        std.mem.startsWith(u8, arg, "--print=");
}

/// The command or flag a mistyped first word most likely meant, such as
/// `status` for `stauts` or `--version` for `version`. Words of four letters
/// or fewer allow one edit and longer words two, so a short prompt such as
/// `add` isn't taken for a typo of `acp`.
fn launchWordSuggestion(command_catalog: CommandCatalog, word: []const u8) ?[]const u8 {
    // Flag names people type without their dashes.
    const bare_flags = [_]struct { word: []const u8, flag: []const u8 }{
        .{ .word = "version", .flag = "--version" },
        .{ .word = "continue", .flag = "--continue" },
    };
    for (bare_flags) |entry| {
        if (std.mem.eql(u8, word, entry.word)) return entry.flag;
    }
    // Four letters or fewer get one edit, so a prompt word such as `add` isn't
    // taken for a mistyped command.
    var nearest: cli_flags.Nearest = .{ .word = word, .max_edits = if (word.len <= 4) 1 else 2 };
    for (command_catalog.specs) |spec| {
        // `fx resume` is removed; its typos shouldn't point back to it.
        if (spec.kind == .@"resume") continue;
        const token = spec.token.slice(command_catalog.blob);
        if (token.len > 0 and token[0] != '-') nearest.offer(token);
        var aliases: command_specs.PackedWordIter = .{ .bytes = spec.aliases.slice(command_catalog.blob) };
        while (aliases.next()) |name| {
            if (name.len == 0 or name[0] == '-') continue;
            nearest.offer(name);
        }
    }
    return nearest.best;
}

/// Detects `fx <subcommand> --help` / `-h` and returns the subcommand kind so the
/// caller can render command-specific help. Top-level `fx --help`/`fx help` are
/// handled separately and intentionally excluded here.
fn topLevelHelpRequest(command_catalog: CommandCatalog, args: []const [:0]const u8) ?TopLevelKind {
    if (args.len < 2) return null;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--")) return null;
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) break;
    } else return null;
    const kind = command_specs.topLevelKindFromToken(command_catalog, args[0]) orelse return null;
    if (kind == .help) return null;
    // `fx resume` was removed, so its help request gets the removal hint.
    if (kind == .@"resume" and std.mem.eql(u8, args[0], "resume")) return null;
    return kind;
}

/// Only a command and its help flag. Launch modifiers need validation first,
/// and MCP handles its own help and arguments after `--`.
pub fn plainCommandHelp(command_catalog: CommandCatalog, args: []const [:0]const u8) ?TopLevelKind {
    if (args.len != 2 or std.mem.startsWith(u8, args[0], "-")) return null;
    const kind = topLevelHelpRequest(command_catalog, args) orelse return null;
    return if (kind == .mcp) null else kind;
}

/// Runs the command `args` name. A command that ends because fx couldn't
/// write its own output, stdout or stderr, returns `error.OutputWriteFailed`
/// in place of the `error.WriteFailed` a failed write gives, which on its own
/// reads as a dropped connection, and one whose output reader went away, as
/// `head` does, returns `error.OutputReaderGone`.
pub fn runIfRequested(alloc: Allocator, args: []const [:0]const u8, cfg: Config) !RunResult {
    var output: OwnOutput = .{};
    return runIfRequestedWithDeps(alloc, args, cfg, .{ .stdout_ctx = &output, .stderr_ctx = &output }) catch |err| {
        return output.commandError(err);
    };
}

/// Whether a write to fx's own stdout or stderr failed during a command, or
/// found its reader gone.
const OwnOutput = struct {
    failed: std.atomic.Value(bool) = .init(false),
    reader_gone: std.atomic.Value(bool) = .init(false),

    fn noteFailure(ctx: ?*anyopaque, err: anyerror) void {
        const self: *OwnOutput = @ptrCast(@alignCast(ctx orelse return));
        if (err == error.BrokenPipe) {
            self.reader_gone.store(true, .release);
        } else {
            self.failed.store(true, .release);
        }
    }

    /// The error the command reports for `err`.
    fn commandError(self: *const OwnOutput, err: anyerror) anyerror {
        if (err != error.WriteFailed and err != error.BrokenPipe) return err;
        if (self.reader_gone.load(.acquire)) {
            debug_trace.logf("core", "command output reader went away err={t}", .{err});
            return error.OutputReaderGone;
        }
        if (err != error.WriteFailed or !self.failed.load(.acquire)) return err;
        debug_trace.logf("core", "command output write failed err={t}", .{err});
        return error.OutputWriteFailed;
    }
};

test "the stdout hang-up watch starts no task for a pipe, a file, or the null device" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    defer _ = std.c.close(pipe[1]);
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "usage.json", .{});
    defer file.close(io);
    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);
    for ([_]std.posix.fd_t{ pipe[1], file.handle, null_file.handle }) |fd| {
        var watch: StdoutHangupWatch = .{ .stdout = fd };
        watch.start();
        defer watch.stop();
        try std.testing.expect(watch.task == null);
        try std.testing.expect(!watch.hungUp());
        try std.testing.expect(!watch.cancel.load(.seq_cst));
    }
}

test "the stdout hang-up watch ends as soon as its request returns, and leaves a live request alone" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    var watch: StdoutHangupWatch = .{ .stdout = pty.slave };
    watch.start();
    defer watch.stop();
    try std.testing.expect(watch.task != null);
    watch.stop();
    try std.testing.expect(watch.task == null);
    try std.testing.expect(!watch.hung_up.load(.seq_cst));
    try std.testing.expect(!watch.cancel.load(.seq_cst));
    // A second stop, or a stop of a watch that never started, does nothing.
    watch.stop();
    var never_started: StdoutHangupWatch = .{};
    never_started.stop();
}

test "a command that ends because fx couldn't write its output reports that write" {
    var output: OwnOutput = .{};
    // A failed write elsewhere, such as to the network, keeps its name.
    try std.testing.expectEqual(@as(anyerror, error.WriteFailed), output.commandError(error.WriteFailed));
    OwnOutput.noteFailure(&output, error.WriteFailed);
    try std.testing.expectEqual(@as(anyerror, error.OutputWriteFailed), output.commandError(error.WriteFailed));
    try std.testing.expectEqual(@as(anyerror, error.NoSpaceLeft), output.commandError(error.NoSpaceLeft));
}

test "a command whose output reader went away reports that, however the write failed" {
    var output: OwnOutput = .{};
    OwnOutput.noteFailure(&output, error.BrokenPipe);
    // A writer that only reports `WriteFailed`, such as `DepsWriter`, too.
    try std.testing.expectEqual(@as(anyerror, error.OutputReaderGone), output.commandError(error.WriteFailed));
    try std.testing.expectEqual(@as(anyerror, error.OutputReaderGone), output.commandError(error.BrokenPipe));
    try std.testing.expectEqual(@as(anyerror, error.NoSpaceLeft), output.commandError(error.NoSpaceLeft));
}

test "writeFdAll reports WriteFailed rather than BrokenPipe on a non-tty unwritable fd" {
    const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(fds[0]);
    _ = std.c.close(fds[1]);
    var output: OwnOutput = .{};
    const err = writeFdAll(fds[0], "x");
    try std.testing.expectError(error.WriteFailed, err);
    OwnOutput.noteFailure(&output, error.WriteFailed);
    try std.testing.expectEqual(@as(anyerror, error.OutputWriteFailed), output.commandError(error.WriteFailed));
}

test "writeFdAll preserves InputOutput on a closed TestPty while open files keep OutputWriteFailed" {
    const test_pty = @import("../shared/test_pty.zig");
    var output: OwnOutput = .{};
    try std.testing.expectEqual(@as(anyerror, error.TerminalHungUp), output.commandError(error.TerminalHungUp));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "out.txt", .{ .read = true });
    defer file.close(io_mod.getIo());
    try std.testing.expect(!terminal_hangup.terminalGone(file.handle, error.InputOutput));
    OwnOutput.noteFailure(&output, error.InputOutput);
    try std.testing.expectEqual(@as(anyerror, error.OutputWriteFailed), output.commandError(error.WriteFailed));

    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |f| f.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expectError(error.InputOutput, writeFdAll(slave.handle, "x"));
    try std.testing.expect(terminal_hangup.terminalGone(slave.handle, error.InputOutput));
}

/// Reads `expected.len` bytes from the non-blocking `fd`, waiting for each chunk, and checks they are `expected` in order.
const PipeDrain = struct {
    fd: std.posix.fd_t,
    expected: []const u8,
    matched: bool = false,

    fn run(self: *PipeDrain) void {
        var buf: [4096]u8 = undefined;
        var got: usize = 0;
        while (got < self.expected.len) {
            const n = std.c.read(self.fd, &buf, buf.len);
            if (n < 0) {
                if (std.posix.errno(n) != .AGAIN) return;
                var ready = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = std.posix.poll(&ready, -1) catch return;
                continue;
            }
            if (n == 0) return;
            const len: usize = @intCast(n);
            if (len > self.expected.len - got) return;
            if (!std.mem.eql(u8, buf[0..len], self.expected[got..][0..len])) return;
            got += len;
        }
        self.matched = true;
    }
};

test "writeFdAll sends 1 MiB through a non-blocking pipe that a reader drains, every byte in order" {
    const alloc = std.testing.allocator;
    const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer _ = std.c.close(fds[0]);
    const payload = try alloc.alloc(u8, 1 << 20);
    defer alloc.free(payload);
    for (payload, 0..) |*byte, i| byte.* = @truncate(i);

    var drain: PipeDrain = .{ .fd = fds[0], .expected = payload };
    const reader = try std.Thread.spawn(.{}, PipeDrain.run, .{&drain});
    const wrote = writeFdAll(fds[1], payload);
    _ = std.c.close(fds[1]);
    reader.join();
    try wrote;
    try std.testing.expect(drain.matched);
}

fn runNoConfigIfRequestedWithDeps(
    alloc: Allocator,
    args: []const [:0]const u8,
    version: []const u8,
    command_catalog: CommandCatalog,
    deps: RunDeps,
) !bool {
    if (args.len == 1 and command_specs.matchesTopLevel(command_catalog, args[0], .help)) {
        try writeTopLevelHelp(alloc, command_catalog, deps, version, .stdout);
        return true;
    }
    const kind = plainCommandHelp(command_catalog, args) orelse return false;
    try writeCommandHelp(alloc, command_catalog, deps, kind);
    return true;
}

fn writeCommandHelp(alloc: Allocator, catalog: CommandCatalog, deps: RunDeps, kind: TopLevelKind) !void {
    const text = try command_specs.renderTopLevelCommandHelp(alloc, catalog, kind);
    defer alloc.free(text);
    try writeStdout(deps, text);
}

const ProviderActivationCaller = enum {
    provider_command,
    provider_login,
};

const CliTeamValidationContext = struct {
    alloc: Allocator,
    cfg: *const Config,
    /// AI Gateway is the provider and has a model, so a team it does not
    /// answer for can still be chosen: nothing needs its model list now.
    gateway_ready: bool = false,
    /// What AI Gateway answered when it did not serve the pick: the HTTP
    /// status, or 0 for no connection, and the team's slug. Owns `slug`.
    unanswered: ?struct { status: u16, slug: []u8 } = null,
    /// Watches stdout for all of `fx teams`'s waits. When the terminal hangs
    /// up while the pick's check waits, the check stops and the pick is
    /// refused with nothing saved.
    hangup_watch: *StdoutHangupWatch,

    fn deinit(self: *CliTeamValidationContext) void {
        if (self.unanswered) |value| self.alloc.free(value.slug);
        self.unanswered = null;
    }
};

/// Says why the gateway endpoint setting cannot be used, when the Gateway
/// credential failed to load for that reason; it has no stand-in, so the
/// command ends there. True when it wrote.
fn writeGatewayEndpointFailure(
    alloc: Allocator,
    deps: RunDeps,
    comptime command: []const u8,
    format: output_contracts.OutputFormat,
    startup: *const startup_state.StartupState,
) !bool {
    if (startup.provider != .gateway) return false;
    const failure = startup.credential_load_failure orelse return false;
    const text = gateway_endpoint.failureText(failure.err) orelse return false;
    if (format == .json) {
        try writeJsonCommandFailureCode(alloc, deps, command, @errorName(failure.err), text);
    } else {
        try writeStderr(deps, "fx " ++ command ++ ": ");
        try writeStderr(deps, text);
        try writeStderr(deps, "\n");
    }
    return true;
}

/// Writes `note` and a newline to stdout, when there is one.
fn writeNoteLine(deps: RunDeps, note: ?[]const u8) !void {
    const text = note orelse return;
    try writeStdout(deps, text);
    try writeStdout(deps, "\n");
}

/// Saves the fx login as the credential choice after `fx teams` changed the
/// team. False, after it says so, when the save failed.
fn saveTeamsLoginChoice(alloc: Allocator, deps: RunDeps) !bool {
    var attempt = config_runtime.attemptUserPreferences(alloc, .{ .credential_source = .fx_login });
    defer attempt.deinit(alloc);
    switch (attempt) {
        .failure => |failure| {
            debug_trace.logf("config", "teams credential source save failed err={t}", .{failure.err});
            try writeStderr(deps, "fx teams: changed the team, but failed to save the fx login as the credential\n");
            return false;
        },
        .outcome => return true,
    }
}

/// Whether AI Gateway is the saved provider with a model for it.
fn gatewayReadyForTeams(alloc: Allocator, cfg: Config) bool {
    const workspace_root = io_mod.realpathAlloc(alloc, ".") catch return false;
    defer alloc.free(workspace_root);
    var settings = config_runtime.loadMergedSettings(alloc, workspace_root) catch return false;
    defer settings.deinit(alloc);
    const provider: model_provider.ProviderId = settings.provider orelse .gateway;
    if (!provider.eql(.gateway)) return false;
    return if (config_runtime.selectProviderModel(cfg.default_model, &settings, .gateway, null)) |_| true else |_| false;
}

fn validateCliTeamCredential(
    raw: ?*anyopaque,
    candidate: credentials.Credential,
) std.mem.Allocator.Error!login_flow.TeamValidationResult {
    const context: *CliTeamValidationContext = @ptrCast(@alignCast(raw.?));
    // While the gateway endpoint is set, the login goes to no Gateway
    // address, so the team is kept unchecked for when the setting is removed.
    if (credentials.gatewayEndpointRefuses(candidate.source)) return .accepted;
    const access = credentials.catalogAccessAt(candidate, io_mod.milliTimestamp());
    if (access.authorizationCredential() == null) return .rejected;
    const provider = context.cfg.provider_set.gateway.model_catalog orelse return .rejected;
    const fetched = try provider.fetch(context.alloc, .{
        .access = access,
        .endpoint = context.cfg.models_path,
        .cancel_flag = &context.hangup_watch.cancel,
        .view = .picker,
    });
    return switch (fetched) {
        .failure => |failure| failed: {
            // The same line as the TUI team pick's check
            // (`app_auth_runtime.zig` `validateTeamCatalog`), so a trace shows
            // why `fx teams` kept or refused the picked team.
            debug_trace.logf("auth", "team catalog failed category={t} http_status={d}", .{ failure.category, if (failure.http_status) |code| @backingInt(code) else 0 });
            // The terminal hung up while the check waited: a refused pick
            // saves nothing, and `fx teams` then exits quietly.
            if (context.hangup_watch.hungUp()) break :failed .rejected;
            // The pick's request is the team's last try: only a lasting answer
            // refuses it (`tests/tla/team_readiness/TeamPick.tla` PassingNeverRefused).
            break :failed switch (team_readiness.afterAnswer(team_readiness.max_tries_per_team - 1, auth_runtime.answerOfCatalogFailure(failure))) {
                .settled => |state| switch (state) {
                    .busy => |busy| result: {
                        const slug = try context.alloc.dupe(u8, candidate.team_slug orelse candidate.team_id orelse "");
                        if (context.unanswered) |old| context.alloc.free(old.slug);
                        context.unanswered = .{ .status = busy.http_status, .slug = slug };
                        break :result if (context.gateway_ready) .accepted else .unanswered;
                    },
                    .usable, .unchecked, .refused, .needs_team_sign_in => .rejected,
                },
                .retry_after_ms => .rejected,
            };
        },
        .catalog => |catalog_value| result: {
            var catalog = catalog_value;
            defer model_catalog.freeModelCatalog(context.alloc, &catalog);
            // The terminal hung up while the check waited, even though it
            // answered: the pick is refused, so no team is saved.
            if (context.hangup_watch.hungUp()) break :result .rejected;
            break :result if (catalog.items.len > 0) .accepted else .rejected;
        },
    };
}

/// What `fx login` says after it signs in a custom connection.
fn configuredLoginNotice() []const u8 {
    return profile_paths.displayText("Custom connections configure auth in ~/.fx/settings.json.\n");
}

fn writeProviderActivationError(
    alloc: Allocator,
    deps: RunDeps,
    caller: ProviderActivationCaller,
    detail: []const u8,
) !void {
    const message = try alloc.print(
        "{s}: {s}\n",
        .{ if (caller == .provider_login) "fx login" else "fx provider", detail },
    );
    defer alloc.free(message);
    try writeStderr(deps, message);
}

fn writeHostManagedAuthResult(deps: RunDeps) !void {
    try writeStdout(deps, credentials.host_managed_auth_message);
    try writeStdout(deps, "\n");
}

const team_credits_poll_ms: u64 = 10;

const TokenPassLoginNotice = struct {
    active: bool = false,
    line: ?[]u8 = null,

    fn deinit(self: *TokenPassLoginNotice, alloc: Allocator) void {
        if (self.line) |line| alloc.free(line);
        self.* = .{};
    }
};

const ProviderSwitchLoginNotice = struct {
    line: ?[]u8 = null,

    fn deinit(self: *ProviderSwitchLoginNotice, alloc: Allocator) void {
        if (self.line) |line| alloc.free(line);
        self.* = .{};
    }

    fn write(self: ProviderSwitchLoginNotice, deps: RunDeps) !void {
        const line = self.line orelse return;
        try writeStdout(deps, line);
        try writeStdout(deps, "\n");
    }
};

fn formatLoginProviderSwitchNotice(
    alloc: Allocator,
    previous_provider: model_provider.ProviderId,
    target: model_provider.ProviderId,
    selected_model: []const u8,
) !?[]u8 {
    if (previous_provider.eql(target)) return null;
    const display_name = switch (target) {
        .gateway, .codex, .grok, .google => provider_catalog.find(target).name,
        .configured => target.label(),
    };
    // The model comes from a catalog, and a configured name from the profile.
    return try alloc.print(
        "New chats now use {f} with {f}. To go back, run fx provider {f}.",
        .{ text_utils.terminalSafe(display_name), text_utils.terminalSafe(selected_model), text_utils.terminalSafe(previous_provider.label()) },
    );
}

const CliTeamCreditsTask = struct {
    alloc: Allocator,
    provider: gateway_provider.CreditsProvider,
    credential: ?[]const u8,
    credential_source: credentials.Source,
    tenant: ?[]const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    snapshot: output_contracts.CreditsSnapshot = .{},

    fn run(self: *CliTeamCreditsTask) void {
        self.snapshot = self.provider.fetch(self.alloc, .{
            .credential = self.credential,
            .credential_source = self.credential_source,
            .tenant = self.tenant,
            .cancel_flag = &self.cancel,
        });
        self.done.store(true, .release);
    }
};

/// Waits until `task` is done, `wait_ms` passes (`RULES.md` D10), or the
/// terminal hangs up. The last two cancel the task's request.
fn waitForTeamCredits(task: *CliTeamCreditsTask, hung_up: *const std.atomic.Value(bool), wait_ms: i64) void {
    const deadline = io_mod.awakeMilliTimestamp() + wait_ms;
    while (!task.done.load(.acquire)) {
        if (hung_up.load(.seq_cst) or io_mod.awakeMilliTimestamp() >= deadline) {
            task.cancel.store(true, .seq_cst);
            return;
        }
        // The task and the hang-up watch only set flags, so the wait polls them.
        io_mod.sleep(team_credits_poll_ms * std.time.ns_per_ms);
    }
}

test "the wait for a team's credits ends at once when the terminal hung up" {
    var task: CliTeamCreditsTask = .{
        .alloc = std.testing.allocator,
        .provider = gateway_provider.unavailable_credits_provider,
        .credential = null,
        .credential_source = .fx_login,
        .tenant = null,
    };
    const long_wait_ms: i64 = 10_000;
    var hung_up = std.atomic.Value(bool).init(false);
    // A task that is done ends the wait without a cancel.
    task.done.store(true, .release);
    waitForTeamCredits(&task, &hung_up, long_wait_ms);
    try std.testing.expect(!task.cancel.load(.seq_cst));
    // A hang-up ends the wait for a task that never answers, long before its budget.
    task.done.store(false, .release);
    hung_up.store(true, .seq_cst);
    const started_ms = io_mod.awakeMilliTimestamp();
    waitForTeamCredits(&task, &hung_up, long_wait_ms);
    try std.testing.expect(io_mod.awakeMilliTimestamp() - started_ms < long_wait_ms);
    try std.testing.expect(task.cancel.load(.seq_cst));
}

fn catalogHasTokenPassMarks(entries: []const model_catalog.ModelCatalogEntry) bool {
    for (entries) |entry| {
        if (entry.token_pass) return true;
    }
    return false;
}

fn saveCliTokenPassAnswer(
    alloc: Allocator,
    credential: credentials.Credential,
    answer: token_pass.Answer,
) void {
    const home = io_mod.homeDir() orelse return;
    const named = token_pass_check.name(
        alloc,
        credential.source,
        credential.token,
        credential.accountId(),
        credential.gatewayTeam(),
    ) orelse return;
    const id = named.saved_as orelse return;
    token_pass_memory.save(alloc, home, &id, answer) catch |err| {
        debug_trace.logf("token_pass", "saved answer not written err={s}", .{@errorName(err)});
    };
}

fn activateProviderSelection(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
    target: model_provider.ProviderId,
    caller: ProviderActivationCaller,
    exact_source: ?credentials.Source,
    out_token_pass: ?*TokenPassLoginNotice,
    out_switch_notice: ?*ProviderSwitchLoginNotice,
) !bool {
    return activateProviderSelectionFallible(alloc, cfg, deps, target, caller, exact_source, out_token_pass, out_switch_notice) catch |err| {
        switch (err) {
            error.CredentialStorageUnavailable,
            error.CredentialTemporarilyUnavailable,
            error.FxLoginAccountCheckUnavailable,
            error.CredentialRefreshPersistenceUncertain,
            error.CredentialAuthorityChanged,
            error.GoogleSignInRequired,
            error.GoogleSessionDamaged,
            => {},
            else => return err,
        }
        const detail = try auth_runtime.preparationFailureText(alloc, target, err);
        defer alloc.free(detail);
        try writeProviderActivationError(alloc, deps, caller, detail);
        return false;
    };
}

/// `FX_TRACE` and `FX_TRACE_LOG` keep a trace for the auth commands, such as
/// why a sign-in starts on the first team, for `fx provider`, such as why the
/// target's model list did not load, and for `fx acp`, such as the frames it
/// refuses. Without a working directory the command goes on without one.
fn configureCommandTrace(alloc: Allocator) void {
    const workspace_root = io_mod.realpathAlloc(alloc, ".") catch return;
    defer alloc.free(workspace_root);
    debug_trace.configureFromEnv(alloc, workspace_root);
}

/// Its callers, `fx login` and `fx provider`, start the command trace first.
/// `hangup_watch` covers the sign-in's waits. The Vercel sign-in sends each
/// request, its device code, its polls, and its team list, through the
/// watch's transport, so a hang-up stops the one in flight at once. The
/// browser sign-ins run on a `login_flow.SignInRuntime`, which stops its own
/// callback wait and requests when its loop sees the hang-up; the watch's
/// transport would replace the runtime's cancel flag on each request
/// (`oauth_transport.Cancellable`), so they keep the plain one. A granted
/// login that the sign-in did not save stays kept to revoke.
/// A Vercel sign-in that keeps the saved login, because AI Gateway refuses
/// the new login's team, ends with `error.NewLoginKept` and sets `kept_text`
/// to why. The caller owns the text.
fn runProviderLogin(alloc: Allocator, cfg: Config, provider: model_provider.ProviderId, hangup_watch: *StdoutHangupWatch, kept_text: ?*?[]u8) !void {
    var sign_in_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
    // While the gateway endpoint is set, the login goes to no Gateway
    // address, so no team is checked: the new login is saved for when the
    // endpoint is removed, and `runLoginCommand` says the endpoint is in use.
    const team_check: ?auth_runtime.GatewayTeamCheck = if (credentials.gatewayEndpointRefuses(.fx_login))
        null
    else if (cfg.provider_set.gateway.model_catalog) |catalog|
        .{ .catalog_provider = catalog, .models_path = cfg.models_path }
    else
        null;
    const signed_in = switch (provider) {
        .gateway => login_flow.runLogin(alloc, sign_in_transport.provider(), cfg.url_opener, .{
            .checker = if (team_check) |*check| check.checker() else null,
            .cancel_flag = &hangup_watch.cancel,
            .kept_text = kept_text,
        }),
        .codex => chatgpt_oauth.runLogin(alloc, cfg.gateway_provider.oauth_transport, cfg.url_opener),
        .grok => grok_oauth.runLogin(alloc, cfg.gateway_provider.oauth_transport, cfg.url_opener),
        .google => return error.GoogleLoginUsesDedicatedRunner,
        .configured => return error.ConfiguredProviderUsesEnvironmentAuth,
    };
    signed_in catch |err| return signInFailure(hangup_watch, err);
}

/// `runProviderLogin` for `fx login`, which runs no watch of its own: stdout
/// is watched only while the sign-in waits.
fn runProviderLoginWatched(alloc: Allocator, cfg: Config, provider: model_provider.ProviderId, kept_text: *?[]u8) !void {
    var hangup_watch: StdoutHangupWatch = .{};
    hangup_watch.start();
    defer hangup_watch.stop();
    try runProviderLogin(alloc, cfg, provider, &hangup_watch, kept_text);
}

/// The error a sign-in that failed with `err` ends with. Once the terminal
/// hung up, any failure, such as a request the watch cancelled or one that
/// failed in the watch's poll interval, ends quietly
/// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
fn signInFailure(hangup_watch: *StdoutHangupWatch, err: anyerror) anyerror {
    if (!isTerminalOrOutputGone(err) and hangup_watch.hungUp()) return error.TerminalHungUp;
    return err;
}

fn writeProviderLoginFailure(alloc: Allocator, deps: RunDeps, provider: model_provider.ProviderId, caller: ProviderActivationCaller, err: anyerror) !void {
    debug_trace.logf("auth", "provider sign-in failed provider={t} err={s}", .{ provider, @errorName(err) });
    const failure = auth_runtime.classifyCredentialFailure(provider_catalog.find(provider).login_source, err);
    if (failure.reason == .invalid_storage or failure.reason == .persistence_uncertain) {
        const detail = try auth_runtime.preparationFailureText(alloc, provider, err);
        defer alloc.free(detail);
        try writeProviderActivationError(alloc, deps, caller, detail);
        return;
    }
    const known: ?[]const u8 = switch (err) {
        error.ClientIdMissing => "missing FX_OAUTH_CLIENT_ID; configure the fx Vercel App client id first",
        error.AccessDenied, error.ChatGptAuthorizationFailed, error.GrokAuthorizationFailed => "authorization denied",
        error.ExpiredToken, error.LoginTimedOut, error.ChatGptLoginTimedOut, error.GrokLoginTimedOut => "authorization expired; run fx login again",
        error.TeamRequestFailed => "Vercel teams could not be loaded; the current credential is unchanged",
        else => null,
    };
    if (known) |detail| return writeProviderActivationError(alloc, deps, caller, detail);
    const reason = auth_runtime.signInFailureReason(failure.source, err) orelse
        return writeProviderActivationError(alloc, deps, caller, "failed to sign in");
    const detail = try alloc.print("failed to sign in: {s}", .{reason});
    defer alloc.free(detail);
    try writeProviderActivationError(alloc, deps, caller, detail);
}

test "fx login names a DNS failure and keeps an error fx has no words for unnamed" {
    const alloc = std.testing.allocator;
    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    try writeProviderLoginFailure(alloc, capture.deps(), .gateway, .provider_login, error.NameServerFailure);
    try std.testing.expectEqualStrings("fx login: failed to sign in: DNS lookup failed\n", capture.stderr.written());

    capture.stderr.clearRetainingCapacity();
    try writeProviderLoginFailure(alloc, capture.deps(), .gateway, .provider_login, error.OAuthRequestFailed);
    try std.testing.expectEqualStrings("fx login: failed to sign in\n", capture.stderr.written());
}

/// Watches stdout while a CLI command waits on requests: the sign-in refresh,
/// the model list, and the team's credits of `fx login` and `fx provider`,
/// the sign-in refresh and the list or lookup of `fx models`, `fx credits`,
/// and `fx usage`, the team list and checks of `fx teams`, the checks of
/// `fx doctor`, the requests of `fx slack`, the revocations of `fx logout`,
/// the sign-ins of `fx login` and `fx provider`, the waits of `fx mcp` on
/// a server's sign-out, and the kept sign-outs that `fx login`,
/// `fx logout`, `fx provider`, and `fx mcp` send again. When the terminal
/// hangs up, it sets `cancel`,
/// which the requests watch, so the command exits 129 quietly instead of
/// waiting out a request that hangs (`tests/tla/cli_hangup/CliHangup.tla`
/// `GoneIsQuiet`). It checks stdout, as a sign-in wait does: a stdin that
/// hung up while the output still works keeps the command going, as before.
/// Its task holds a pointer to it, so it stays in place from `start` to
/// `stop`.
const StdoutHangupWatch = struct {
    cancel: std.atomic.Value(bool) = .init(false),
    hung_up: std.atomic.Value(bool) = .init(false),
    done: std.Io.Event = .unset,
    task: ?std.Io.Future(void) = null,
    /// The terminal it watches. Null: the process's stdout. A test gives it a
    /// pty of its own.
    stdout: ?std.posix.fd_t = null,

    const check_interval_ms = 50;

    const StdoutState = enum {
        watchable,
        not_watchable,
        hung_up,
    };

    /// Starts the watch on its own task. Without a thread to spare, such as in
    /// a single-threaded build, nothing watches and the request waits as it
    /// did before. A terminal that hung up before the start counts at once,
    /// so the caller sees it before its first request or change.
    fn start(self: *StdoutHangupWatch) void {
        if (comptime builtin.single_threaded) return;
        if (self.sawHangUp() != .watchable) return;
        self.task = io_mod.getIo().concurrent(watchStdout, .{self}) catch |err| {
            debug_trace.logf("core", "stdout hang-up watch not started err={s}", .{@errorName(err)});
            return;
        };
    }

    /// `inner` with `cancel` on each request, for one sign-in refresh or one
    /// wait's other requests. A hang-up stops a refresh, or another request
    /// that `outlives_cancel`, only until it starts to send: a sent refresh
    /// has already retired the stored token, so it runs to its end
    /// (`oauth_transport.Cancellable` `cancel_until_sent`). It stops any other
    /// request, such as a revocation, at once.
    fn signInTransport(self: *StdoutHangupWatch, inner: oauth_transport.Provider) oauth_transport.Cancellable {
        return .{ .inner = inner, .cancel_flag = &self.cancel, .cancel_until_sent = true };
    }

    /// Ends the watch once its request has returned. It does nothing when the
    /// watch never started.
    fn stop(self: *StdoutHangupWatch) void {
        if (self.task) |*task| {
            self.done.set(io_mod.getIo());
            task.await(io_mod.getIo());
            self.task = null;
        }
    }

    /// Whether the terminal hung up, as the watch saw it or as stdout shows
    /// now. The watch looks only every `check_interval_ms`, so each check that
    /// chooses between the quiet exit and the normal path asks this: a request
    /// that returns right after a hang-up must not take the normal path
    /// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
    fn hungUp(self: *StdoutHangupWatch) bool {
        return self.hung_up.load(.seq_cst) or self.sawHangUp() == .hung_up;
    }

    /// Looks at stdout once. A terminal that hung up is recorded and cancels
    /// the request; the caller then exits quietly. A pipe, regular file, or
    /// /dev/null reports `not_watchable` so `start` skips spawning a watcher.
    fn sawHangUp(self: *StdoutHangupWatch) StdoutState {
        const fd = self.stdout orelse std.posix.STDOUT_FILENO;
        if (!terminal_hangup.canHangUp(fd)) return .not_watchable;
        login_flow.failIfTerminalHungUp(null, fd) catch {
            self.hung_up.store(true, .seq_cst);
            self.cancel.store(true, .seq_cst);
            return .hung_up;
        };
        return .watchable;
    }

    fn watchStdout(self: *StdoutHangupWatch) void {
        const io = io_mod.getIo();
        while (true) {
            if (self.sawHangUp() != .watchable) return;
            self.done.waitTimeout(io, .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(check_interval_ms),
            } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return,
            };
            return;
        }
    }
};

/// `auth_runtime.prepareCredential` over `sign_in_transport`, which stops a
/// refresh that has not started to send when the terminal hangs up. Then fx
/// exits quietly before any other request (`tests/tla/cli_hangup/CliHangup.tla`
/// `GoneIsQuiet`), whatever the refresh returned.
fn prepareCredentialUnlessHungUp(
    alloc: Allocator,
    cfg: Config,
    sign_in_transport: *oauth_transport.Cancellable,
    hangup_watch: *StdoutHangupWatch,
    target: model_provider.ProviderId,
    preferred_source: ?credentials.Source,
) !?credentials.Credential {
    var prepared = auth_runtime.prepareCredential(alloc, sign_in_transport.provider(), cfg.secret_store, target, preferred_source) catch |err| {
        if (hangup_watch.hungUp()) return error.TerminalHungUp;
        return err;
    };
    if (hangup_watch.hungUp()) {
        if (prepared) |*credential| credential.deinit(alloc);
        return error.TerminalHungUp;
    }
    return prepared;
}

fn activateProviderSelectionFallible(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
    target: model_provider.ProviderId,
    caller: ProviderActivationCaller,
    exact_source: ?credentials.Source,
    out_token_pass: ?*TokenPassLoginNotice,
    out_switch_notice: ?*ProviderSwitchLoginNotice,
) !bool {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    var settings = config_runtime.loadMergedSettings(alloc, workspace_root) catch |err| {
        const message = try config_runtime.configuredProviderMessage(alloc, err);
        defer if (message) |text| alloc.free(text);
        try writeProviderActivationError(alloc, deps, caller, message orelse "could not load settings");
        debug_trace.logf("config", "provider selection settings load failed err={s}", .{@errorName(err)});
        return false;
    };
    defer settings.deinit(alloc);

    if (target == .configured) {
        const bound = target.bind(settings.providers orelse .{}) catch |err| switch (err) {
            error.UnknownConfiguredProvider => {
                const detail = try config_runtime.unknownProviderMessage(alloc, target.label());
                defer alloc.free(detail);
                try writeProviderActivationError(alloc, deps, caller, detail);
                // A name fx doesn't know is a bad argument, so the caller
                // exits as a usage error.
                return error.UnknownConfiguredProvider;
            },
            error.ConfiguredProviderChanged, error.ConfiguredProviderRemoved => return err,
        };
        const definition = if (settings.providers) |*registry| registry.get(bound.label()) else null;
        const selected_model = settings.models.get(bound) orelse
            (if (definition) |found| configured_provider.firstDeclaredModel(found) else null) orelse
            return error.ConfiguredModelNotSelected;
        var attempt = config_runtime.attemptUserPreferences(alloc, .{
            .provider = bound,
            .model_preference = .{ .provider = bound, .model = selected_model },
        });
        defer attempt.deinit(alloc);
        switch (attempt) {
            .failure => {
                try writeProviderActivationError(alloc, deps, caller, "failed to save provider selection");
                return false;
            },
            .outcome => {},
        }
        const message = try alloc.print("Provider set to {s}.\n", .{bound.label()});
        defer alloc.free(message);
        if (caller == .provider_command) try writeStdout(deps, message);
        return true;
    }
    // The watch covers every wait from here on: the sign-in refresh, the
    // model list, and the team's credits.
    var hangup_watch: StdoutHangupWatch = .{};
    hangup_watch.start();
    defer hangup_watch.stop();
    var sign_in_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
    const preferred_source = exact_source orelse settings.credential_source;
    var prepared_credential = if (cfg.auth_mode == .host_managed)
        null
    else
        try prepareCredentialUnlessHungUp(alloc, cfg, &sign_in_transport, &hangup_watch, target, preferred_source);
    defer if (prepared_credential) |*credential| credential.deinit(alloc);

    const previous_provider: model_provider.ProviderId = settings.provider orelse .gateway;
    const already_selected = previous_provider.eql(target);
    // A selected provider without a persisted model still needs one chosen
    // below; FX_MODEL only covers a single run, so it does not count here.
    const has_persisted_model = if (config_runtime.selectProviderModel(cfg.default_model, &settings, target, null)) |_| true else |_| false;
    if (caller == .provider_command and already_selected and has_persisted_model and
        (cfg.auth_mode == .host_managed or prepared_credential != null))
    {
        try writeStdout(deps, switch (target) {
            .gateway => "Gateway is already selected.\n",
            .codex => "Codex is already selected.\n",
            .grok => "Grok is already selected.\n",
            .google => "Google is already selected.\n",
            .configured => "Configured provider is already selected.\n",
        });
        return true;
    }

    var performed_login: ?model_provider.ProviderId = null;
    if (cfg.auth_mode == .local and prepared_credential == null and provider_catalog.find(target).subscription and caller == .provider_command) {
        // As in `fx login`, `failIfLoginTerminalHungUp` ends the sign-in on a
        // hung-up terminal before any request (for `fx login`,
        // `tests/e2e/cli.test.ts` "fx login vercel on a hung-up terminal exits
        // 129 before it sends the sign-outs earlier logins kept"), and the
        // sign-outs that earlier stopped logins kept are sent first.
        try failIfLoginTerminalHungUp();
        try retryKeptSignOuts(alloc, cfg, deps, &hangup_watch, target);
        runProviderLogin(alloc, cfg, target, &hangup_watch, null) catch |err| {
            if (isTerminalOrOutputGone(err)) return err;
            try writeProviderLoginFailure(alloc, deps, target, caller, err);
            return false;
        };
        performed_login = target;
        prepared_credential = try prepareCredentialUnlessHungUp(alloc, cfg, &sign_in_transport, &hangup_watch, target, preferred_source);
    }

    const credential = if (cfg.auth_mode == .host_managed)
        null
    else if (prepared_credential) |*value|
        value
    else {
        try writeProviderActivationError(
            alloc,
            deps,
            caller,
            switch (target) {
                .codex => "Codex credential is unavailable",
                .grok => "Grok credential is unavailable",
                .google => if (auth_runtime.googleSavedWithoutActive(alloc, .google))
                    "no Google account is active. Run fx login google to choose the Google account to use"
                else
                    "configure a Google credential first: run fx login google to use your Google AI Ultra plan, or, for a Gemini API key, run fx login google --api-key or set GEMINI_API_KEY",
                .gateway => "configure a Gateway credential first",
                .configured => profile_paths.displayText("configure the connection's auth in ~/.fx/settings.json first"),
            },
        );
        return false;
    };
    const catalog_provider = cfg.provider_set.select(target).model_catalog orelse {
        try writeProviderActivationError(alloc, deps, caller, switch (target) {
            .codex => "Codex model catalog is unavailable",
            .grok => "Grok model catalog is unavailable",
            .google => "Google model catalog is unavailable",
            .gateway => "Gateway model catalog is unavailable",
            .configured => "Configured model catalog is unavailable",
        });
        return false;
    };
    var credits_task: CliTeamCreditsTask = undefined;
    var credits_future: ?std.Io.Future(void) = null;
    if (comptime !builtin.single_threaded) {
        if (out_token_pass != null and target == .gateway and credential != null) {
            if (cfg.provider_set.select(.gateway).credits) |credits_provider| {
                credits_task = .{
                    .alloc = alloc,
                    .provider = credits_provider,
                    .credential = credential.?.token,
                    .credential_source = credential.?.source,
                    .tenant = credential.?.gatewayTeam(),
                };
                credits_future = io_mod.getIo().concurrent(CliTeamCreditsTask.run, .{&credits_task}) catch null;
            }
        }
    }
    defer if (credits_future) |*future| {
        credits_task.cancel.store(true, .seq_cst);
        future.await(io_mod.getIo());
        credits_task.snapshot.deinit(alloc);
    };

    const fetch_result = model_catalog.fetchWithPublicFallback(catalog_provider, alloc, .{
        .access = if (cfg.auth_mode == .host_managed)
            .host_managed
        else
            credentials.catalogAccessAt(
                credential.?.*,
                io_mod.milliTimestamp(),
            ).withExplicitAuthority(),
        .endpoint = cfg.models_path,
        .cancel_flag = &hangup_watch.cancel,
        .view = .picker,
    });
    // The terminal hung up while the list loaded: whatever the list returned,
    // also one fx would refuse or an empty one, the login stays saved, the
    // provider stays unchanged, and fx exits quietly.
    if (hangup_watch.hungUp()) {
        switch (fetch_result) {
            .loaded => |loaded| {
                var catalog = loaded.catalog;
                model_catalog.freeModelCatalog(alloc, &catalog);
            },
            .failed => {},
        }
        return error.TerminalHungUp;
    }
    var loaded = switch (fetch_result) {
        .loaded => |loaded| blk: {
            if (loaded.provenance.access.level != .authenticated or
                loaded.provenance.anonymous_fallback_used)
            {
                var rejected = loaded.catalog;
                model_catalog.freeModelCatalog(alloc, &rejected);
                try writeProviderActivationError(
                    alloc,
                    deps,
                    caller,
                    "target credential did not produce an authenticated model catalog",
                );
                return false;
            }
            break :blk loaded;
        },
        .failed => |failure| {
            const http_status: u16 = if (failure.failure.http_status) |code| @backingInt(code) else 0;
            debug_trace.logf("catalog", "provider selection catalog failed provider={s} category={s} http_status={d}", .{ @tagName(target), @tagName(failure.failure.category), http_status });
            // A lost connection keeps its own words, which scripts may match.
            const detail = if (failure.failure.category == .transport)
                try alloc.print(
                    "couldn't connect to {s} to load the target model catalog; check your network connection or firewall",
                    .{model_catalog.serviceName(target)},
                )
            else
                try catalog_failure_text.reason(alloc, target, failure.failure, .{
                    .surface = .cli,
                    .source = if (cfg.auth_mode == .host_managed) .host_managed else credential.?.source,
                });
            defer alloc.free(detail);
            try writeProviderActivationError(alloc, deps, caller, detail);
            return false;
        },
    };
    defer model_catalog.freeModelCatalog(alloc, &loaded.catalog);
    const saved_model = settings.models.get(target);
    // With no saved AI Gateway model, a team whose Token Pass pays for the
    // Token Pass default saves none: each session then starts on that default,
    // as one that nothing chose a model for does (`token_pass.startModel`),
    // says so, and leaves it when the pass ends.
    const token_pass_start = target == .gateway and saved_model == null and
        catalogPaysForTokenPassDefault(loaded.catalog.items);
    const selected_model = if (token_pass_start)
        token_pass.default_model
    else
        selectCatalogModel(loaded.catalog.items, saved_model) orelse {
            try writeProviderActivationError(alloc, deps, caller, "target model catalog is empty");
            return false;
        };
    var attempt = config_runtime.attemptUserPreferences(alloc, .{
        .provider = target,
        .model_preference = if (token_pass_start) null else .{ .provider = target, .model = selected_model },
        .credential_source = if (exact_source == .google_subscription) null else exact_source,
        .clear_credential_source = exact_source == .google_subscription and
            (settings.credential_source == .gemini_api_key or settings.credential_source == .google_subscription),
    });
    defer attempt.deinit(alloc);
    switch (attempt) {
        .failure => |failure| {
            debug_trace.logf("config", "provider selection persistence failed err={s}", .{@errorName(failure.err)});
            try writeProviderActivationError(alloc, deps, caller, "failed to save provider selection");
            return false;
        },
        .outcome => {},
    }
    if (out_switch_notice) |dest| {
        dest.line = try formatLoginProviderSwitchNotice(alloc, previous_provider, target, selected_model);
    }
    if (out_token_pass) |dest| {
        if (target == .gateway and credential != null) {
            var credits_snapshot: ?output_contracts.CreditsSnapshot = null;
            defer if (credits_snapshot) |*snapshot| snapshot.deinit(alloc);
            if (credits_future) |*future| {
                waitForTeamCredits(&credits_task, &hangup_watch.hung_up, auth_runtime.default_team_credits_wait_ms);
                const finished_in_time = credits_task.done.load(.acquire);
                future.await(io_mod.getIo());
                credits_future = null;
                if (finished_in_time) {
                    credits_snapshot = credits_task.snapshot;
                } else {
                    credits_task.snapshot.deinit(alloc);
                }
            }
            // The terminal hung up while the credits waited: fx saves no
            // Token Pass answer and exits quietly.
            if (hangup_watch.hungUp()) return error.TerminalHungUp;
            const catalog_has_marks = catalogHasTokenPassMarks(loaded.catalog.items);
            const credits_answer = if (credits_snapshot) |snapshot| token_pass_check.answerOf(snapshot) else null;
            if (credits_answer orelse (if (catalog_has_marks) token_pass.Answer.has_pass else null)) |answer| {
                saveCliTokenPassAnswer(alloc, credential.?.*, answer);
            }
            const notice = token_pass.resolveTeamNotice(credits_answer, token_pass_check.creditOf(credits_snapshot), catalog_has_marks);
            dest.* = .{
                .active = notice == .active,
                .line = try token_pass.formatTeamNotice(alloc, notice, .plain),
            };
        }
    }
    // As `fx login` does once it signed in: the sign-outs a refused retry
    // before the sign-in left kept go again.
    if (performed_login) |provider| try retryKeptSignOuts(alloc, cfg, deps, &hangup_watch, provider);
    if (performed_login) |provider| switch (provider) {
        .codex => try writeStdout(deps, "Signed in with Codex.\n"),
        .grok => try writeStdout(deps, "Signed in with Grok.\n"),
        .gateway, .google, .configured => {},
    };
    if (caller == .provider_command) {
        try writeStdout(deps, switch (target) {
            .gateway => "Provider set to Gateway.\n",
            .codex => "Provider set to Codex.\n",
            .grok => "Provider set to Grok.\n",
            .google => "Provider set to Google.\n",
            .configured => "Provider set to configured connection.\n",
        });
    }
    return true;
}

fn runIfRequestedWithDeps(alloc: Allocator, args: []const [:0]const u8, cfg: Config, deps: RunDeps) !RunResult {
    if (try runNoConfigIfRequestedWithDeps(alloc, args, cfg.version, cfg.command_catalog, deps)) return .handled_success;
    var parsed_launch = parseInteractiveLaunch(alloc, args, cfg.command_catalog) catch |err| {
        if (err == error.InvalidResumeArgs) {
            try writeTopLevelUsage(cfg.command_catalog, deps, .@"resume");
            return usage_failure;
        }
        if (removedSpellingHint(err)) |hint| {
            try writeStderr(deps, hint);
            return usage_failure;
        }
        var writer: std.Io.Writer.Allocating = .init(alloc);
        defer writer.deinit();
        switch (err) {
            error.PrintFlagUseAsk, error.UnknownCommandTypo, error.EmptyLaunchPrompt, error.UnquotedPrompt => {
                try writeLaunchWordProblem(&writer.writer, cfg.command_catalog, args, err);
                try writeStderr(deps, writer.written());
                return usage_failure;
            },
            else => {},
        }
        if (err == error.InvalidFlag or err == error.UnknownLaunchFlag) {
            try writer.writer.writeAll("fx: ");
            const failure = if (err == error.InvalidFlag) launchFlagFailure(args) else unknownLaunchFlagFailure(args);
            if (failure) |found| try found.write(&writer.writer);
            try writer.writer.writeAll("\n");
        } else if (globalLaunchErrorMessage(err)) |message| {
            try writer.writer.print("fx: {s}\n", .{message});
        } else {
            try writer.writer.print("fx: could not read the launch options: {f}\n", .{error_words.of(err)});
        }
        try writer.writer.writeAll(builtin_commands.launch_usage);
        try writeStderr(deps, writer.written());
        return usage_failure;
    };
    try writeOlderPlacementWarning(alloc, deps, switch (parsed_launch) {
        .interactive => |launch| launch.modifiers.tool_placement_overrides,
        .noninteractive => |launch| launch.global_args.modifiers.tool_placement_overrides,
    });
    switch (parsed_launch) {
        .interactive => |*launch| {
            if (launch.requested_resume) |*target| {
                if (try resolveResumeFolder(alloc, target)) |folder| {
                    var message: std.Io.Writer.Allocating = .init(alloc);
                    defer message.deinit();
                    try message.writer.print("fx: {f} is not a session folder in this profile\n", .{text_utils.terminalSafe(folder)});
                    try writeStderr(deps, message.written());
                    launch.deinit(alloc);
                    return usage_failure;
                }
            }
            if (launch.modifiers.profile_name) |name| {
                if (try app_profile_runtime.launchFailure(alloc, name)) |message| {
                    defer alloc.free(message);
                    try writeStderr(deps, message);
                    var rejected = launch.*;
                    rejected.deinit(alloc);
                    return .handled_failure;
                }
            }
            try writeMcpProfileWarningIfPresent(alloc, cfg, deps);
            return .{ .interactive = launch.* };
        },
        .noninteractive => |value| {
            var noninteractive = value;
            defer noninteractive.deinit(alloc);
            return runNonInteractiveWithDeps(alloc, &noninteractive, cfg, deps);
        },
    }
}

/// One warning for the older words, such as `toolbox`, that a run's
/// `--tool-placement` values used: what each is now, and the release that
/// stops taking them.
fn writeOlderPlacementWarning(alloc: Allocator, deps: RunDeps, overrides: []const config_runtime.tool_placement.Override) !void {
    const words = config_runtime.tool_placement.olderWordsOf(overrides);
    if (words.count() == 0) return;
    var line: std.Io.Writer.Allocating = .init(alloc);
    defer line.deinit();
    try line.writer.writeAll("fx: --tool-placement: ");
    try config_runtime.tool_placement.writeCommandLineWarning(&line.writer, words, command_specs.old_spelling_removal);
    try line.writer.writeByte('\n');
    try writeStderr(deps, line.written());
}

fn googleUsageReport(alloc: Allocator, account: []const u8, stop: *const std.atomic.Value(bool)) ![]u8 {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var credential = (try auth_runtime.readStoredCredential(alloc, .{ .source = .google_subscription, .account_id = account })) orelse return error.GoogleSignInRequired;
    defer credential.deinit(alloc);
    if (credential.needsRefreshAt(io_mod.milliTimestamp())) return error.GoogleSignInRequired;
    var label: usage_host.LabelBuffer = undefined;
    const plan = usage_host.fromCredential(credential, &label) orelse return error.UsageUnavailable;
    var dashboard = usage.Dashboard.init(alloc, usage_host.host(home));
    defer dashboard.deinit();
    if (stop.load(.seq_cst)) return error.Cancelled;
    dashboard.open(plan);
    dashboard.waitForFetchUnless(stop);
    if (stop.load(.seq_cst)) return error.Cancelled;
    var snapshot = try dashboard.snapshot(alloc);
    defer snapshot.deinit();
    return (output_contracts.UsageSnapshot{ .snapshot = &snapshot }).renderJson(alloc);
}

fn runNonInteractiveWithDeps(
    alloc: Allocator,
    parsed_launch: *NonInteractiveLaunch,
    cfg: Config,
    deps: RunDeps,
) !RunResult {
    const global_args = &parsed_launch.global_args;
    const effective_args = parsed_launch.effective_args;
    const parsed_command = parsed_launch.command;

    if (global_args.modifiers.hasWorkspaceModifiers() and
        !commandSupportsWorkspaceModifiers(parsed_command))
    {
        try writeWorkspaceModifierUsage(deps);
        return usage_failure;
    }

    const acp_ultrafast_override = switch (parsed_command) {
        .acp => global_args.modifiers.hasOnlyUltrafastOverride(),
        else => false,
    };
    if (global_args.modifiers.profile_name != null) {
        try writeStderr(deps, "fx: --profile applies to interactive sessions\n");
        return usage_failure;
    }
    if (global_args.modifiers.hasModelOverrides() and !acp_ultrafast_override) {
        try writeModelModifierUsage(alloc, deps, parsed_command, global_args.modifiers);
        return usage_failure;
    }
    if (global_args.modifiers.instances != null) {
        try writeStderr(deps, "fx: --instances applies to interactive sessions\n");
        return usage_failure;
    }
    if (global_args.modifiers.control_dir != null) {
        try writeStderr(deps, "fx: --control-dir applies to interactive sessions\n");
        return usage_failure;
    }

    if (isVersionFlag(effective_args[0])) {
        if (effective_args.len != 1) {
            try writeStderr(deps, version_usage);
            return usage_failure;
        }
        var line_buf: [update_target.max_version_label_bytes + 1]u8 = undefined;
        const build: update_target.CurrentBuild = .{
            .channel = cfg.build_channel,
            .version = cfg.version,
            .revision = cfg.revision,
        };
        const label = try build.writeVersionLabel(line_buf[0..update_target.max_version_label_bytes]);
        line_buf[label.len] = '\n';
        try writeStdout(deps, line_buf[0 .. label.len + 1]);
        return .handled_success;
    }

    // The MCP verbs print their own help, and pass `-h` after `--` to the server.
    if (topLevelHelpRequest(cfg.command_catalog, effective_args)) |kind| if (kind != .mcp) {
        try writeCommandHelp(alloc, cfg.command_catalog, deps, kind);
        return .handled_success;
    };

    switch (parsed_command) {
        .interactive, .resume_session => unreachable,
        .help => {
            try writeTopLevelHelp(alloc, cfg.command_catalog, deps, cfg.version, .stdout);
            return .handled_success;
        },
        .ask => |rest| {
            try writeMcpProfileWarningIfPresent(alloc, cfg, deps);
            const exit_code = try cli_ask.run(alloc, rest, workflowConfigWithLaunchModifiers(cfg, global_args.modifiers), cfg.context_registry, cfg.tool_set);
            return if (exit_code == 0) .handled_success else .{ .handled_exit = exit_code };
        },
        .acp => |rest| {
            var bad: ?BadAgentValue = null;
            var acp_opts = parseAcpArgs(alloc, rest, &bad) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    if (try acpLoginArgs(alloc, rest)) |login_rest| return runLoginCommand(alloc, cfg, deps, login_rest);
                    if (bad) |value| {
                        try writeBadAgentValue(alloc, deps, "acp", value);
                    } else {
                        try writeFlagFailure(alloc, deps, .acp, rest);
                    }
                    try writeStderr(deps, "usage: fx " ++ builtin_commands.acp_usage ++ "\n");
                    return usage_failure;
                },
            };
            defer acp_opts.deinit(alloc);
            // `--log-file` wins over FX_TRACE, FX_TRACE_LOG and FX_TRACE_STDERR:
            // the server opens it, and the trace can be set up only once.
            if (acp_opts.log_file == null) configureCommandTrace(alloc);
            try cfg.acp_runner.run(alloc, .{
                .google_usage = googleUsageReport,
                .auth_mode = cfg.auth_mode,
                .default_model = cfg.default_model,
                .default_agent_step_limit = cfg.default_agent_step_limit,
                .gateway_retry_count = cfg.gateway_retry_count,
                .gateway_chat_url = cfg.gateway_provider.chat_url.resolve(cfg.gateway_chat_url),
                .gateway_models_path = cfg.models_path,
                .gateway_provider = cfg.gateway_provider,
                .provider_set = cfg.provider_set,
                .process_provider = cfg.process_provider,
                .secret_store = cfg.secret_store,
                .prompt_policy = cfg.prompt_policy,
                .ignored_list_entries = cfg.ignored_list_entries,
                .max_list_entries = cfg.max_list_entries,
                .max_read_file_lines = cfg.max_read_file_lines,
                .max_read_file_line_len = cfg.max_read_file_line_len,
                .max_command_output_bytes = cfg.max_command_output_bytes,
                .max_tool_result_bytes = cfg.max_tool_result_bytes,
                .max_history_turns = cfg.max_history_turns,
                .context_registry = cfg.context_registry,
                .mode_registry = cfg.mode_registry,
                .context_limit_overrides = global_args.modifiers.context_limit_overrides,
                .tool_placement_overrides = global_args.modifiers.tool_placement_overrides,
                .additional_directories = global_args.modifiers.additional_directories,
                .saved_directories_suppressed = global_args.modifiers.saved_directories_suppressed,
                .model_override = acp_opts.agent.model,
                .effort_override = if (acp_opts.agent.effort) |*effort| effort.label() else null,
                .fast_override = acp_opts.agent.fast,
                .ultrafast_override = acp_opts.agent.ultrafast orelse global_args.modifiers.ultrafast_override,
                .provider_override = acp_opts.agent.provider,
                .permission_override = acp_opts.agent.permission,
                .log_file = acp_opts.log_file,
            });
            return .handled_success;
        },
        .pr => |rest| return runGithubWorkflow(alloc, rest, cfg, global_args.modifiers, deps, .pull_request),
        .issue => |rest| return runGithubWorkflow(alloc, rest, cfg, global_args.modifiers, deps, .issue),
        .login => |rest| return runLoginCommand(alloc, cfg, deps, rest),
        .logout => |rest| {
            const logout_args = parseLogoutArgs(rest) catch |err| {
                switch (err) {
                    error.DisconnectNeedsGoogle => try writeStderr(deps, "fx logout: --disconnect works only with google\n"),
                    error.InvalidLogoutArgs => {
                        try writeFlagFailure(alloc, deps, .logout, rest);
                        try writeStderr(deps, "usage: fx " ++ builtin_commands.logout_usage ++ "\n");
                    },
                }
                return usage_failure;
            };
            if (cfg.auth_mode == .host_managed) {
                try writeHostManagedAuthResult(deps);
                return .handled_success;
            }
            configureCommandTrace(alloc);
            // The watch covers the revocation and the kept sign-outs sent
            // after it. The login is removed before the revocation, so a
            // hang-up leaves it removed, keeps the sign-out for a later retry,
            // and ends fx quietly.
            var hangup_watch: StdoutHangupWatch = .{};
            hangup_watch.start();
            defer hangup_watch.stop();
            var revocation_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
            // Preserve the original `fx logout` behavior for scripts and users.
            const login_provider = logout_args.provider orelse .gateway;
            if (login_provider == .codex) {
                const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.codex };
                const outcome = chatgpt_oauth.logout(alloc, revocation_transport.provider(), wait_line.notice()) catch {
                    try writeStderr(deps, "fx logout: failed to durably remove saved Codex login\n");
                    return .handled_failure;
                };
                if (hangup_watch.hungUp()) return error.TerminalHungUp;
                if (outcome.revocation_failed) {
                    try writeStderr(deps, if (outcome.retry_kept)
                        "fx logout: local Codex session removed, but remote revocation could not be confirmed; " ++ pending_revocation.retry_later ++ "\n"
                    else
                        "fx logout: local Codex session removed, but remote revocation could not be confirmed\n");
                } else {
                    try retryKeptSignOuts(alloc, cfg, deps, &hangup_watch, .codex);
                }
                return switch (outcome.deletion) {
                    .deleted => result: {
                        try writeStdout(deps, "Signed out of Codex.\n");
                        break :result .handled_success;
                    },
                    .missing => result: {
                        try writeStdout(deps, "No Codex login session found.\n");
                        break :result .handled_success;
                    },
                    .deleted_not_durable => result: {
                        try writeStderr(deps, "fx logout: failed to durably remove saved Codex login\n");
                        break :result .handled_failure;
                    },
                };
            }
            if (login_provider == .grok) {
                const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.grok };
                const outcome = grok_oauth.logout(alloc, revocation_transport.provider(), wait_line.notice()) catch {
                    try writeStderr(deps, "fx logout: failed to durably remove saved Grok login\n");
                    return .handled_failure;
                };
                if (hangup_watch.hungUp()) return error.TerminalHungUp;
                if (outcome.revocation_failed) {
                    try writeStderr(deps, if (outcome.retry_kept)
                        "fx logout: local Grok session removed, but remote revocation could not be confirmed; " ++ pending_revocation.retry_later ++ "\n"
                    else
                        "fx logout: local Grok session removed, but remote revocation could not be confirmed\n");
                } else {
                    try retryKeptSignOuts(alloc, cfg, deps, &hangup_watch, .grok);
                }
                return switch (outcome.deletion) {
                    .deleted => result: {
                        try writeStdout(deps, "Signed out of Grok.\n");
                        break :result .handled_success;
                    },
                    .missing => result: {
                        try writeStdout(deps, "No Grok login session found.\n");
                        break :result .handled_success;
                    },
                    .deleted_not_durable => result: {
                        try writeStderr(deps, "fx logout: failed to durably remove saved Grok login\n");
                        break :result .handled_failure;
                    },
                };
            }
            if (login_provider == .google) return runGoogleLogout(alloc, cfg, deps, &hangup_watch, &revocation_transport, logout_args.disconnect);
            const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.fx_login };
            const result = login_flow.logout(alloc, revocation_transport.provider(), wait_line.notice()) catch |err| switch (err) {
                error.SessionDeleteFailed => {
                    try writeStderr(deps, "fx logout: failed to durably remove saved fx login\n");
                    return .handled_failure;
                },
            };
            if (!result.local_durability_failed) {
                var preference = config_runtime.attemptUserPreferences(
                    alloc,
                    .{ .clear_credential_source = true },
                );
                defer preference.deinit(alloc);
                switch (preference) {
                    .outcome => {},
                    .failure => |failure| {
                        debug_trace.logf(
                            "auth",
                            "logout credential preference clear failed err={t}",
                            .{failure.err},
                        );
                        if (hangup_watch.hungUp()) return error.TerminalHungUp;
                        try writeStderr(deps, "fx logout: signed out, but failed to clear the saved fx login selection\n");
                        return .handled_failure;
                    },
                }
            }
            // A hang-up during the revocation still lets the local sign-out
            // finish above: the login is gone, so its selection goes too.
            if (hangup_watch.hungUp()) return error.TerminalHungUp;
            if (result.local_durability_failed) {
                try writeStderr(deps, "fx logout: failed to durably remove saved fx login\n");
            } else {
                try writeStdout(
                    deps,
                    if (result.session_deleted) "Signed out of fx.\n" else "No fx login session found.\n",
                );
                try writeNoteLine(deps, gateway_endpoint.logoutNote());
            }
            if (result.remote_revocation_failed) {
                try writeStderr(deps, if (result.retry_kept) login_flow.remote_revocation_retry_warning else login_flow.remote_revocation_warning);
                try writeStderr(deps, "\n");
            } else {
                try retryKeptSignOuts(alloc, cfg, deps, &hangup_watch, .gateway);
            }
            return if (result.local_durability_failed) .handled_failure else .handled_success;
        },
        .teams => |rest| {
            if (rest.len != 0) {
                try writeStderr(deps, "usage: fx teams\n");
                return usage_failure;
            }
            if (cfg.auth_mode == .host_managed) {
                try writeHostManagedAuthResult(deps);
                return .handled_success;
            }
            configureCommandTrace(alloc);
            var hangup_watch: StdoutHangupWatch = .{};
            var validation_context = CliTeamValidationContext{
                .alloc = alloc,
                .cfg = &cfg,
                .gateway_ready = gatewayReadyForTeams(alloc, cfg),
                .hangup_watch = &hangup_watch,
            };
            defer validation_context.deinit();
            // While the gateway endpoint is set, the login goes to no Gateway
            // address, so no team is checked.
            const team_check: ?auth_runtime.GatewayTeamCheck = if (credentials.gatewayEndpointRefuses(.fx_login))
                null
            else if (cfg.provider_set.gateway.model_catalog) |provider|
                .{ .catalog_provider = provider, .models_path = cfg.models_path }
            else
                null;
            hangup_watch.start();
            const teams_result = login_flow.runTeams(
                alloc,
                cfg.gateway_provider.oauth_transport,
                .{
                    .context = &validation_context,
                    .validate_fn = validateCliTeamCredential,
                },
                if (team_check) |*check| check.checker() else null,
                &hangup_watch.cancel,
            );
            hangup_watch.stop();
            teams_result catch |err| {
                // The terminal hung up while the team list, a team's check,
                // or the pick's check waited: fx saves no team and exits
                // quietly.
                if (hangup_watch.hungUp()) return error.TerminalHungUp;
                if (isTerminalOrOutputGone(err)) return err;
                const message = switch (err) {
                    error.NoSession => "fx teams: run fx login first\n",
                    error.TeamNeedsSignIn => "fx teams: the selected team needs its own sign-in, such as SAML single sign-on; choose it with /login in fx\n",
                    error.SessionChanged => "fx teams: authentication changed; try again\n",
                    error.OldFxLoginChanged => "fx teams: " ++ credentials.older_fx_changed_login_cli_message ++ "\n",
                    error.TeamRequestFailed => "fx teams: failed to list Vercel teams\n",
                    error.InvalidTeamSelection => "fx teams: no team selected\n",
                    error.AccessDenied => "fx teams: authorization denied\n",
                    error.TeamValidationFailed => "fx teams: selected team could not access AI Gateway\n",
                    error.TeamUnanswered => {
                        const unanswered = validation_context.unanswered.?;
                        const reason = try login_flow.teamUnansweredSwitchText(alloc, unanswered.slug, unanswered.status);
                        defer alloc.free(reason);
                        const text = try alloc.print("fx teams: {s}\n", .{reason});
                        defer alloc.free(text);
                        try writeStderr(deps, text);
                        return .handled_failure;
                    },
                    else => "fx teams: failed to switch team\n",
                };
                try writeStderr(deps, message);
                return .handled_failure;
            };
            // While the gateway endpoint is set, the team and its login apply
            // once the setting is removed: the provider stays as it is.
            if (gateway_endpoint.isSet()) {
                if (!try saveTeamsLoginChoice(alloc, deps)) return .handled_failure;
                try writeNoteLine(deps, gateway_endpoint.inUseNote());
                return .handled_success;
            }
            // AI Gateway did not answer for the team, but it is already the
            // provider with a model: keep both, use the login, and warn. Its
            // model list is not needed until the next prompt.
            if (validation_context.unanswered) |unanswered| {
                if (!try saveTeamsLoginChoice(alloc, deps)) return .handled_failure;
                const reason = try login_flow.teamUnansweredText(alloc, unanswered.slug, unanswered.status);
                defer alloc.free(reason);
                const warning = try alloc.print("{s}\n", .{reason});
                defer alloc.free(warning);
                try writeStderr(deps, warning);
                return .handled_success;
            }
            var token_pass_notice: TokenPassLoginNotice = .{};
            defer token_pass_notice.deinit(alloc);
            var switch_notice: ProviderSwitchLoginNotice = .{};
            defer switch_notice.deinit(alloc);
            if (!try activateProviderSelection(
                alloc,
                cfg,
                deps,
                .gateway,
                .provider_login,
                .fx_login,
                &token_pass_notice,
                &switch_notice,
            )) return .handled_failure;
            if (token_pass_notice.line) |line| {
                try writeStdout(deps, line);
                try writeStdout(deps, "\n");
            }
            try switch_notice.write(deps);
            return .handled_success;
        },
        .provider => |rest| {
            if (rest.len != 1) {
                try writeStderr(deps, "usage: fx provider <name>\n");
                return usage_failure;
            }
            const target = model_provider.parse(rest[0]) orelse {
                try writeStderr(deps, "fx provider: expected " ++ provider_catalog.provider_name_list ++ ", or a configured name\n");
                return usage_failure;
            };
            configureCommandTrace(alloc);
            const activated = activateProviderSelection(alloc, cfg, deps, target, .provider_command, null, null, null) catch |err| switch (err) {
                error.UnknownConfiguredProvider => return usage_failure,
                else => return err,
            };
            return if (activated) .handled_success else .handled_failure;
        },
        .status => |rest| {
            const opts = parseLocalSurfaceArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .status, "status", err, rest);
                return usage_failure;
            };
            var startup = if (cfg.auth_mode == .host_managed)
                try deps.load_startup_status_with_auth_mode(
                    alloc,
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                    cfg.auth_mode,
                )
            else
                try deps.load_startup_status(
                    alloc,
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                );
            defer startup.deinit(alloc);
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);
            var mcp_inspection = try cfg.inspect_mcp_local_config(
                alloc,
                startup.workspace_root,
            );
            defer mcp_inspection.deinit(alloc);

            var snapshot = statusSnapshotFromStartupWithBuild(startup, .{
                .channel = cfg.build_channel,
                .version = cfg.version,
                .revision = cfg.revision,
            }, mcp_inspection.profile_diagnostic);
            snapshot.mcp = localMcpView(&mcp_inspection);
            snapshot.provider_endpoint = startup.provider_endpoint;
            snapshot.modes = statusModes(cfg.mode_registry, snapshot.permission_mode);
            snapshot.commands = &output_contracts.StatusSnapshot.native_acp_commands;
            const fx_home = try profile_paths.activeRoot(alloc, io_mod.homeDir());
            defer if (fx_home) |path| alloc.free(path);
            snapshot.fx_home = fx_home;
            // The hooks line reads the same files `fx hook list` reads. Its strings live until this command returns.
            var hooks_arena = std.heap.ArenaAllocator.init(alloc);
            defer hooks_arena.deinit();
            if (comptime experiment_build.included) {
                snapshot.hooks = deps.status_hooks(hooks_arena.allocator(), startup.experimental_hooks, io_mod.homeDir(), startup.workspace_root);
            }
            if (opts.format == .json) {
                try writeStatusJsonLine(alloc, deps, snapshot);
                return .handled_success;
            }

            const text = try snapshot.render(alloc, opts.format);
            defer alloc.free(text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .permissions => |rest| {
            const opts = parseLocalSurfaceArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .permissions, "permissions", err, rest);
                return usage_failure;
            };
            var startup = try deps.load_startup_state_without_credentials(alloc, cfg.default_model, cfg.default_agent_step_limit);
            defer startup.deinit(alloc);
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);
            const rules = try permissionRulesForSnapshot(alloc, startup.permission_rules);
            defer if (rules.rules.len > 0) alloc.free(rules.rules);
            // An exact allow of an MCP tool is checked against the trusted configured servers; an MCP config fx
            // can't read costs only that warning.
            const mcp_servers: [][]u8 = if (cfg.mcp_server_names) |names| names(alloc, startup.workspace_root) catch |err| blk: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                debug_trace.logf("permission", "MCP servers unread for rule warnings err={s}", .{@errorName(err)});
                break :blk &.{};
            } else &.{};
            defer {
                for (mcp_servers) |name| alloc.free(name);
                if (mcp_servers.len > 0) alloc.free(mcp_servers);
            }
            const exact_allows = try mcp_tool_names.exactAllowNames(alloc, rules);
            defer alloc.free(exact_allows);
            var permission_only_names: std.ArrayList([]const u8) = .empty;
            defer permission_only_names.deinit(alloc);
            for (exact_allows) |name| {
                if (mcp_tool_names.namesNoAlias(name, mcp_servers)) try permission_only_names.append(alloc, name);
            }

            const text = try (output_contracts.PermissionsSnapshot{
                .workspace_root = startup.workspace_root,
                .mode = permissionModeForSnapshot(startup.permission_mode),
                .grants = &.{},
                .rules = rules,
                .runtime_grants_available = false,
                .mcp_permission_only_names = permission_only_names.items,
                .tools = cfg.tool_set.registry,
                .mcp_servers = mcp_servers,
            }).render(alloc, opts.format);
            defer alloc.free(text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .slack => |rest| {
            if (rest.len == 0) {
                const help = try command_specs.renderTopLevelCommandHelp(alloc, cfg.command_catalog, .slack);
                defer alloc.free(help);
                try writeStdout(deps, help);
                return .handled_success;
            }
            const opts = slack_install.parse(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .slack, "slack", err, rest);
                return usage_failure;
            };
            var arena: std.heap.ArenaAllocator = .init(alloc);
            defer arena.deinit();
            var hangup_watch: StdoutHangupWatch = .{};
            hangup_watch.start();
            defer hangup_watch.stop();
            var slack_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
            const snapshot = slack_install.run(arena.allocator(), opts.action, slack_transport.provider(), cfg.url_opener) catch |err| {
                // The terminal hung up while a request waited: an exchange
                // that was sent ran to its end, and fx exits quietly.
                if (hangup_watch.hungUp()) return error.TerminalHungUp;
                if (isTerminalOrOutputGone(err)) return err;
                try writeCommandFailure(alloc, deps, "slack", err, opts.format);
                return .handled_failure;
            };
            if (hangup_watch.hungUp()) return error.TerminalHungUp;
            const text = try snapshot.render(alloc, opts.format);
            defer alloc.free(text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .mcp => |rest| {
            return runTopLevelMcp(alloc, rest, cfg, deps);
        },
        .hook => |rest| {
            if (comptime !experiment_build.included) return .handled_failure;
            return runTopLevelHook(alloc, rest, cfg, deps);
        },
        .models => |rest| {
            const opts = parseLocalSurfaceArgs(modelsListArgs(rest)) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .models, "models", err, rest);
                return usage_failure;
            };

            var hangup_watch: StdoutHangupWatch = .{};
            hangup_watch.start();
            defer hangup_watch.stop();
            var sign_in_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
            const startup_result = if (cfg.auth_mode == .host_managed)
                deps.load_catalog_startup_state_with_auth_mode(
                    alloc,
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                    cfg.auth_mode,
                    null,
                    null,
                )
            else
                deps.load_startup_state(
                    alloc,
                    sign_in_transport.provider(),
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                );
            var startup = startup_result catch |err| {
                if (hangup_watch.hungUp()) return error.TerminalHungUp;
                return err;
            };
            defer startup.deinit(alloc);
            // The terminal hung up while a sign-in refresh waited: fx exits
            // quietly before it asks for the list.
            if (hangup_watch.hungUp()) return error.TerminalHungUp;
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);
            if (try writeGatewayEndpointFailure(alloc, deps, "models", opts.format, &startup)) return .handled_failure;

            const catalog_access = startup.modelCatalogAccess();
            var available_providers = cfg.provider_set;
            available_providers.definitions = startup.configured_providers.definitions;
            const catalog_provider = available_providers.select(startup.provider).cli_model_catalog orelse {
                try writeStderr(deps, switch (startup.provider) {
                    .gateway => "fx models: Gateway model catalog is unavailable\n",
                    .codex => "fx models: Codex model catalog is unavailable\n",
                    .grok => "fx models: Grok model catalog is unavailable\n",
                    .google => "fx models: Google model catalog is unavailable\n",
                    .configured => "fx models: Configured model catalog is unavailable\n",
                });
                return .handled_failure;
            };
            const fetch_result = catalog_provider.fetch(alloc, .{
                .access = catalog_access,
                .endpoint = cfg.models_path,
                .cancel_flag = &hangup_watch.cancel,
            });
            hangup_watch.stop();
            const loaded = switch (fetch_result) {
                .loaded => |loaded| loaded,
                .failure => |failure| {
                    // The terminal hung up while the list loaded: fx exits quietly.
                    if (hangup_watch.hungUp()) return error.TerminalHungUp;
                    const error_name = @errorName(failure.failure.asError());
                    const message = try modelListFailureMessage(alloc, failure.failure, startup.provider);
                    defer alloc.free(message);
                    if (opts.format == .json) {
                        try writeJsonCommandFailureCode(
                            alloc,
                            deps,
                            "models",
                            error_name,
                            message,
                        );
                    } else {
                        try writeStderr(deps, "fx models: ");
                        try writeStderr(deps, message);
                        try writeStderr(deps, "\n");
                    }
                    return .handled_failure;
                },
            };
            var ids = loaded.ids;
            defer collections.freeStringList(alloc, &ids);
            var entries = loaded.entries;
            defer model_catalog.freeModelCatalog(alloc, &entries);
            defer if (loaded.notice) |notice| alloc.free(notice);
            // A custom connection whose list failed falls back to its models
            // in settings with a notice; after a hang-up fx writes neither.
            if (hangup_watch.hungUp()) return error.TerminalHungUp;
            if (loaded.notice) |notice| {
                try writeStderr(deps, "fx models: ");
                try writeStderr(deps, notice);
                try writeStderr(deps, "\n");
            }
            const details = try modelDetails(
                alloc,
                ids.items,
                entries.items,
                available_providers.select(startup.provider),
                startup.provider,
            );
            defer alloc.free(details);

            var connections: std.ArrayList(output_contracts.ConnectionModels) = .empty;
            defer {
                for (connections.items) |connection| alloc.free(connection.ids);
                connections.deinit(alloc);
            }
            for (startup.configured_providers.definitions) |definition| {
                if (startup.provider == .configured and std.mem.eql(u8, startup.provider.label(), definition.id)) continue;
                const declared = try alloc.alloc([]const u8, definition.model_metadata.len);
                errdefer alloc.free(declared);
                for (definition.model_metadata, declared) |metadata, *id| id.* = metadata.id;
                try connections.append(alloc, .{
                    .name = definition.id,
                    .ids = declared,
                });
            }

            const text = try (output_contracts.ModelListSnapshot{
                .ids = ids.items,
                .details = details,
                .provider = startup.provider,
                .private_models_hidden = loaded.provenance.access.private_models_may_be_hidden,
                .public_only_reason = loaded.provenance.access.public_only_reason,
                .connections = connections.items,
            }).render(alloc, opts.format);
            defer alloc.free(text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .doctor => |rest| {
            const parsed = parseDoctorArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .doctor, "doctor", err, rest);
                return usage_failure;
            };
            switch (parsed) {
                .run => |opts| return runDoctor(alloc, cfg, deps, opts),
                .area_problem => |problem| {
                    try writeDoctorAreaProblem(alloc, cfg, deps, problem, argsContainJson(.doctor, rest));
                    return usage_failure;
                },
            }
        },
        .session => |rest| {
            if (comptime experiment_build.included) {
                // While the experiment is off, `info` and `status` are session ids, as `current` is.
                if (rest.len > 0 and std.mem.eql(u8, rest[0], "info") and experiments.on(.child_cooperation)) {
                    const json = parseSessionInfoArgs(rest[1..]) catch |err| {
                        try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .session, "session", err, rest[1..]);
                        return usage_failure;
                    };
                    return runSessionInfo(alloc, deps, json);
                }
                if (rest.len > 0 and std.mem.eql(u8, rest[0], "status") and experiments.on(.child_cooperation)) {
                    const text = parseSessionStatusArgs(rest[1..]) catch |err| {
                        try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .session, "session", err, rest[1..]);
                        return usage_failure;
                    };
                    return runSessionStatus(alloc, deps, text);
                }
            }
            if (comptime experiment_build.native and intercom.supported) {
                // While `walkie_talkie` is off, `send` stays a session id.
                if (rest.len > 0 and std.mem.eql(u8, rest[0], "send") and experiments.on(.walkie_talkie)) {
                    return runSessionSend(alloc, deps, rest[1..]);
                }
            }
            if (rest.len > 0 and std.mem.eql(u8, rest[0], "fork")) {
                var fork = parseSessionForkArgs(alloc, rest[1..]) catch |err| {
                    try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .session, "session", err, rest[1..]);
                    return usage_failure;
                };
                defer fork.deinit(alloc);
                return runSessionFork(alloc, deps, fork);
            }
            if (rest.len > 0 and std.mem.eql(u8, rest[0], "recover")) {
                var recovery = parseSessionRecoveryArgs(
                    alloc,
                    rest[1..],
                ) catch |err| {
                    try writeUsageOrJsonError(
                        alloc,
                        cfg.command_catalog,
                        deps,
                        .session,
                        "session",
                        err,
                        rest[1..],
                    );
                    return usage_failure;
                };
                defer recovery.deinit(alloc);
                return runSessionRecovery(alloc, deps, recovery);
            }

            var opts = parseSessionDetailArgs(alloc, rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .session, "session", err, rest);
                return usage_failure;
            };
            defer opts.deinit(alloc);

            const target = opts.target orelse {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .session, "session", error.InvalidSessionDetailArgs, rest);
                return usage_failure;
            };
            return runSessionDetail(alloc, deps, target, opts.format, opts.tail);
        },
        .sessions => |rest| {
            if (rest.len > 0 and std.mem.eql(u8, rest[0], "convert")) {
                const format = parseSessionConvertArgs(rest[1..]) catch |err| {
                    try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .sessions, "sessions", err, rest);
                    return usage_failure;
                };
                return runSessionConvert(alloc, deps, format);
            }
            const opts = parseSessionListArgs(sessionListArgs(rest)) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .sessions, "sessions", err, rest);
                return usage_failure;
            };
            if (opts.live) {
                if (opts.paging_flag) |flag| {
                    try writeLivePagingError(alloc, cfg.command_catalog, deps, flag, opts.format);
                    return usage_failure;
                }
                return runLiveSessionList(alloc, deps, opts);
            }
            return runSessionList(alloc, deps, opts);
        },
        .workspace => |rest| {
            const opts = parseWorkspaceArgs(rest) catch |err| {
                try writeWorkspaceCommandError(alloc, cfg.command_catalog, deps, rest, err);
                return usage_failure;
            };
            var startup = deps.load_startup_state_without_credentials(
                alloc,
                cfg.default_model,
                cfg.default_agent_step_limit,
            ) catch |err| {
                try writeWorkspaceCommandError(alloc, cfg.command_catalog, deps, rest, err);
                return .handled_failure;
            };
            defer startup.deinit(alloc);
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);

            if (opts.action == null) {
                const snapshot = output_contracts.WorkspaceSnapshot.fromAccess(
                    startup.workspace_root,
                    &startup.workspace_access,
                );
                const text = try snapshot.render(alloc, opts.format);
                defer alloc.free(text);
                try writeFormattedOutput(deps, text, opts.format);
                return .handled_success;
            }

            var failure_phase: workspace_commands.FailurePhase = .stage;
            var result = workspace_commands.execute(
                alloc,
                startup.workspace_root,
                &startup.workspace_access,
                opts.action.?,
                &failure_phase,
            ) catch |err| {
                try writeWorkspaceCommandError(alloc, cfg.command_catalog, deps, rest, err);
                return .handled_failure;
            };
            defer result.deinit(alloc);

            switch (result) {
                .updated => |updated| {
                    var snapshot = output_contracts.WorkspaceSnapshot.fromAccess(startup.workspace_root, &updated.access);
                    snapshot.mutation = updated.mutation;
                    const text = try snapshot.render(alloc, opts.format);
                    defer alloc.free(text);
                    try writeFormattedOutput(deps, text, opts.format);
                    return .handled_success;
                },
                .indeterminate => |reconciliation| {
                    try writeWorkspaceIndeterminateError(alloc, deps, rest, reconciliation);
                    return .handled_failure;
                },
            }
        },
        .credits => |rest| {
            const opts = parseLocalSurfaceArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .credits, "credits", err, rest);
                return usage_failure;
            };
            var hangup_watch: StdoutHangupWatch = .{};
            hangup_watch.start();
            defer hangup_watch.stop();
            var sign_in_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
            const startup_result = if (cfg.auth_mode == .host_managed)
                deps.load_startup_state_with_auth_mode(
                    alloc,
                    sign_in_transport.provider(),
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                    cfg.auth_mode,
                )
            else
                deps.load_startup_state(
                    alloc,
                    sign_in_transport.provider(),
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                );
            var startup = startup_result catch |err| {
                if (hangup_watch.hungUp()) return error.TerminalHungUp;
                return err;
            };
            defer startup.deinit(alloc);
            // The terminal hung up while a sign-in refresh waited: fx exits
            // quietly before it asks for the credits.
            if (hangup_watch.hungUp()) return error.TerminalHungUp;
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);
            if (try writeGatewayEndpointFailure(alloc, deps, "credits", opts.format, &startup)) return .handled_failure;

            const credits = cfg.provider_set.select(startup.provider).credits orelse
                gateway_provider.unavailable_credits_provider;
            var snapshot = credits.fetch(alloc, .{
                .credential = startup.apiKey(),
                .credential_source = if (startup.auth_mode == .host_managed)
                    .host_managed
                else if (startup.credential) |credential|
                    credential.source
                else
                    null,
                .tenant = startup.gatewayTeam(),
                .cancel_flag = &hangup_watch.cancel,
            });
            hangup_watch.stop();
            defer snapshot.deinit(alloc);
            // The terminal hung up while the lookup waited: fx exits quietly.
            if (snapshot.err_message != null and hangup_watch.hungUp()) return error.TerminalHungUp;
            const text = try snapshot.render(alloc, opts.format);
            defer alloc.free(text);
            if (snapshot.err_message != null) {
                if (opts.format == .json) {
                    try writeFormattedOutput(deps, text, opts.format);
                } else {
                    try writeStderr(deps, text);
                }
                return .handled_failure;
            }
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .usage => |rest| {
            const opts = parseUsageArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .usage, "usage", err, rest);
                return usage_failure;
            };
            const home = io_mod.homeDir() orelse {
                try writeUsageCommandFailure(alloc, deps, error.HomeNotSet, opts.format);
                return .handled_failure;
            };
            var hangup_watch: StdoutHangupWatch = .{};
            hangup_watch.start();
            defer hangup_watch.stop();
            var sign_in_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
            var startup = (if (cfg.auth_mode == .host_managed)
                deps.load_startup_state_with_auth_mode(
                    alloc,
                    sign_in_transport.provider(),
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                    cfg.auth_mode,
                )
            else
                deps.load_startup_state(
                    alloc,
                    sign_in_transport.provider(),
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                )) catch |err| {
                if (hangup_watch.hungUp()) return error.TerminalHungUp;
                try writeUsageCommandFailure(alloc, deps, err, opts.format);
                return .handled_failure;
            };
            defer startup.deinit(alloc);
            // The terminal hung up while a sign-in refresh waited: fx exits
            // quietly before it asks for the usage.
            if (hangup_watch.hungUp()) return error.TerminalHungUp;
            if (try writeGatewayEndpointFailure(alloc, deps, "usage", opts.format, &startup)) return .handled_failure;

            var dashboard = usage.Dashboard.init(alloc, usage_host.host(home));
            defer dashboard.deinit();
            var label_buf: usage_host.LabelBuffer = undefined;
            if (startup.credential) |c| {
                if (usage_host.fromCredential(c, &label_buf)) |credential| {
                    dashboard.open(credential);
                } else {
                    dashboard.openUnavailable(usage_host.unavailableFor(c.source));
                }
            } else {
                dashboard.openUnavailable(.no_gateway_sign_in);
            }
            dashboard.waitForFetchUnless(&hangup_watch.hung_up);
            // The terminal hung up while the usage loaded: fx cancelled the
            // fetch and exits quietly.
            if (hangup_watch.hungUp()) return error.TerminalHungUp;
            hangup_watch.stop();
            var snapshot = try dashboard.snapshot(alloc);
            defer snapshot.deinit();
            const text = try (output_contracts.UsageSnapshot{ .snapshot = &snapshot, .period = opts.period }).render(alloc, opts.format);
            defer alloc.free(text);
            try writeFormattedOutput(deps, text, opts.format);
            return if (snapshot.status == .ready) .handled_success else .handled_failure;
        },
        .upgrade => |rest| {
            const upgrade_runtime = @import("../upgrade/upgrade_runtime.zig");
            var rejected_channel: ?[]const u8 = null;
            const opts = parseUpgradeArgs(rest, &rejected_channel) catch |err| {
                if (rejected_channel) |value| if (!argsContainJson(.upgrade, rest)) {
                    const line = try alloc.print("fx upgrade: invalid value for --channel: {f}\n", .{text_utils.terminalSafe(value)});
                    defer alloc.free(line);
                    try writeStderr(deps, line);
                };
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .upgrade, "upgrade", err, rest);
                return usage_failure;
            };

            var startup = deps.load_startup_state_without_credentials(
                alloc,
                cfg.default_model,
                cfg.default_agent_step_limit,
            ) catch |err| {
                if (opts.format == .json) {
                    try writeJsonCommandFailure(alloc, deps, "upgrade", err, "failed to load update settings");
                } else {
                    try writeStderr(deps, "fx upgrade: failed to load update settings\n");
                }
                return .handled_failure;
            };
            defer startup.deinit(alloc);
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);

            const channel = opts.channel orelse startup.update_channel;
            if (opts.format == .text and stdoutIsTerminal(deps)) {
                const header = try output_contracts.oneOffHeaderMessageStyled(alloc, !terminal_env.colorDisabled());
                defer alloc.free(header);
                try writeStdout(deps, header);
                try writeStdout(deps, "\n");
            }
            if (opts.channel) |selected| {
                var outcome = config_runtime.setUserPreferences(alloc, .{ .update_channel = selected }) catch |err| {
                    if (opts.format == .json) {
                        try writeJsonCommandFailure(alloc, deps, "upgrade", err, "failed to save update channel");
                    } else {
                        try writeStderr(deps, "fx upgrade: failed to save update channel\n");
                    }
                    return .handled_failure;
                };
                defer outcome.deinit(alloc);
                if (opts.format == .text) {
                    const line = try channelSavedLine(alloc, selected, outcome);
                    defer alloc.free(line);
                    try writeStdout(deps, line);
                }
            }

            var result = upgrade_runtime.run(alloc, .{
                .channel = cfg.build_channel,
                .version = cfg.version,
                .revision = cfg.revision,
                .build = cfg.build_number,
            }, channel, switch (opts.format) {
                .text => .text,
                .json => .json,
            });
            defer result.deinit(alloc);
            const text = result.snapshot.render(alloc, switch (opts.format) {
                .text => .text,
                .json => .json,
            }) catch {
                try writeStderr(deps, "fx upgrade: render failed\n");
                return .handled_failure;
            };
            defer alloc.free(text);
            try writeStdout(deps, text);
            if (opts.format == .json) try writeStdout(deps, "\n");
            return if (result.snapshot.status == .failed) .handled_failure else .handled_success;
        },
        .completion => |rest| {
            const shell = if (rest.len == 1) completion.parseShell(rest[0]) else null;
            if (shell == null) {
                if (rest.len == 1) {
                    try writeStderrLine(alloc, deps, "fx completion: unknown shell {s}; choose bash, zsh, or fish\n", rest[0]);
                }
                try writeTopLevelUsage(cfg.command_catalog, deps, .completion);
                return usage_failure;
            }
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try completion.writeScript(alloc, &out.writer, shell.?, cfg.command_catalog, builtin_commands.launch_options);
            try writeStdout(deps, out.written());
            return .handled_success;
        },
        .config => |rest| {
            var unknown_key: ?settings_keys.UnknownPart = null;
            var problem: ?[]const u8 = null;
            const opts = cli_config.parseArgs(rest, &unknown_key, &problem) catch |err| {
                if (problem) |text| {
                    if (argsContainJson(.config, rest)) {
                        try writeJsonCommandFailure(alloc, deps, "config", err, text);
                        return usage_failure;
                    }
                    try writeStderrLine(alloc, deps, "fx config: {s}\n", text);
                }
                if (!argsContainJson(.config, rest)) {
                    if (unknown_key) |part| {
                        const message = try settings_messages.formatUnknownPath(alloc, part);
                        defer alloc.free(message);
                        try writeStderrLine(alloc, deps, "fx config: {s}\n", message);
                    } else if (err == error.WorkspaceConfigWrite) {
                        try writeStderr(deps, "fx config: " ++ workspace_write_message ++ "\n");
                    }
                }
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .config, "config", err, rest);
                return usage_failure;
            };
            return switch (opts.action) {
                .list, .get => runConfig(alloc, cfg, deps, opts),
                .set, .unset => runConfigWrite(alloc, deps, opts, "config"),
                .schema => runConfigSchema(alloc, deps, opts),
            };
        },
        .theme => |rest| {
            const opts = cli_theme.parseArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .theme, "theme", err, rest);
                return usage_failure;
            };
            if (opts.verb == .set) return runConfigWrite(alloc, deps, cli_theme.configSetOptions(opts), "theme");
            return runTheme(alloc, cfg, deps, opts);
        },
        .replay => |rest| {
            const exit_code = try cli_replay.run(alloc, rest);
            return if (exit_code == 0) .handled_success else .{ .handled_exit = exit_code };
        },
        .unknown => |command| {
            try writeStderr(deps, "fx: unknown subcommand: ");
            try writeStderr(deps, command);
            try writeStderr(deps, "\n\n");
            try writeTopLevelHelp(alloc, cfg.command_catalog, deps, cfg.version, .stderr);
            return error.UnknownCliCommand;
        },
    }
}

const TopLevelHelpDestination = enum { stdout, stderr };

fn writeTopLevelHelp(
    alloc: Allocator,
    command_catalog: CommandCatalog,
    deps: RunDeps,
    version: []const u8,
    destination: TopLevelHelpDestination,
) !void {
    const text = try command_specs.renderTopLevelHelp(
        alloc,
        command_catalog,
        command_specs.top_level_help_default_width,
        version,
    );
    defer alloc.free(text);
    switch (destination) {
        .stdout => try writeStdout(deps, text),
        .stderr => try writeStderr(deps, text),
    }
}

fn runGithubWorkflow(
    alloc: Allocator,
    args: []const [:0]const u8,
    cfg: Config,
    launch_modifiers: LaunchModifiers,
    deps: RunDeps,
    workflow: github_workflows.Workflow,
) !RunResult {
    var bad: ?BadAgentValue = null;
    var opts = parseWorkflowArgs(alloc, args, &bad) catch |err| switch (err) {
        error.InvalidWorkflowArgs, error.InvalidAgentRunValue => {
            const kind: TopLevelKind = switch (workflow) {
                .pull_request => .pr,
                .issue => .issue,
            };
            if (bad) |value| {
                try writeBadAgentValue(alloc, deps, @tagName(kind), value);
            } else {
                try writeFlagFailure(alloc, deps, kind, args);
            }
            try writeTopLevelUsage(cfg.command_catalog, deps, kind);
            return usage_failure;
        },
        else => return err,
    };
    defer opts.deinit(alloc);

    const built = switch (workflow) {
        .pull_request => github_workflows.buildPrompt(alloc, workflow, workflowLanguagePlaceholder(), opts.context) catch |err| switch (err) {
            error.NotGitRepository => {
                try writeStderr(deps, "fx pr: requires running inside a git repository\n");
                return .handled_failure;
            },
            else => return err,
        },
        .issue => try github_workflows.buildPrompt(alloc, workflow, workflowLanguagePlaceholder(), opts.context),
    };
    defer built.deinit(alloc);

    const workflow_cfg = workflowConfigWithLaunchModifiers(cfg, launch_modifiers);
    if (!opts.create) {
        const exit_code = try cli_ask.runPrompt(alloc, built.prompt, built.untrusted_context, opts.agent, workflow_cfg, cfg.context_registry, cfg.tool_set);
        return if (exit_code == 0) .handled_success else .handled_failure;
    }

    const run_result = try cli_ask.runPromptCapture(alloc, built.prompt, built.untrusted_context, opts.agent, workflow_cfg, cfg.context_registry, cfg.tool_set);
    defer run_result.deinit(alloc);
    if (run_result.exit_code != 0) return .handled_failure;

    const draft = draftFromRun(alloc, run_result) catch {
        try writeStderr(deps, switch (workflow) {
            .pull_request => "fx pr: failed to parse drafted PR title/body\n",
            .issue => "fx issue: failed to parse drafted issue title/body\n",
        });
        return .handled_failure;
    };
    defer draft.deinit(alloc);

    const published = try github_publish.publish(alloc, switch (workflow) {
        .pull_request => .pull_request,
        .issue => .issue,
    }, draft);
    defer published.deinit(alloc);
    if (!published.ok) {
        try writeStderr(deps, switch (workflow) {
            .pull_request => "fx pr: ",
            .issue => "fx issue: ",
        });
        try writeStderr(deps, published.text);
        try writeStderr(deps, "\n");
        return .handled_failure;
    }
    try writeStdout(deps, published.text);
    try writeStdout(deps, "\n");
    return .handled_success;
}

/// Parses the draft from the completed final response only, so text the model
/// wrote before a tool call never becomes the title or body.
fn draftFromRun(alloc: Allocator, run_result: cli_ask.PromptRunResult) !github_publish.Draft {
    return github_publish.parseDraft(alloc, run_result.final_source);
}

fn writeStdout(deps: RunDeps, text: []const u8) !void {
    try deps.write_stdout(deps.stdout_ctx, text);
}

fn writeStderr(deps: RunDeps, text: []const u8) !void {
    try deps.write_stderr(deps.stderr_ctx, text);
}

/// Reads and stores an AI Gateway API key. `command` names the command in
/// failure messages, such as `fx login`.
fn runPasteSetup(
    alloc: Allocator,
    secret_store: host.SecretStore,
    deps: RunDeps,
    command: []const u8,
) !bool {
    if (!try deps.setup_terminal_available(deps.setup_ctx)) {
        try writePasteFailure(alloc, deps, command, "an interactive terminal is required to paste an API key");
        return false;
    }

    try writeStderr(deps, "Paste AI Gateway API key (input hidden): ");
    const stored_interactively = secret_store.storeInteractive() catch |err| {
        if (isTerminalOrOutputGone(err)) return err;
        try writeStderr(deps, "\n");
        try writePasteFailure(alloc, deps, command, "API key was not saved");
        return false;
    };
    if (!stored_interactively) {
        const key = deps.read_masked_key(
            deps.setup_ctx,
            alloc,
            deps.write_stderr,
            deps.stderr_ctx,
        ) catch |err| {
            if (isTerminalOrOutputGone(err)) return err;
            try writeStderr(deps, "\n");
            try writePasteFailure(alloc, deps, command, "API key was not saved");
            return false;
        };
        defer secret.zeroAndFree(alloc, key);
        try writeStderr(deps, "\n");
        secret_store.store(alloc, key) catch |err| {
            if (isTerminalOrOutputGone(err)) return err;
            if (err == error.StoredKeyUnsupportedForKeychain) {
                try writePasteFailure(alloc, deps, command, credentials.keychain_gateway_key_unsupported_message);
            } else {
                var buffer: [store_file.fix_text_bytes]u8 = undefined;
                try writeKeyNotSaved(alloc, deps, command, credentials.storedKeyRefusalText(&buffer));
            }
            return false;
        };
    }

    const message = try alloc.print(
        "Saved API key to {s}.\n",
        .{secret_store.backendLabel()},
    );
    defer alloc.free(message);
    try writeStdout(deps, message);
    return true;
}

/// A pasted key that was not saved, with why when the profile store refused
/// the file in its place, which fx never replaces.
fn writeKeyNotSaved(alloc: Allocator, deps: RunDeps, command: []const u8, refusal: ?[]const u8) !void {
    const why = refusal orelse return writePasteFailure(alloc, deps, command, "API key was not saved");
    const detail = try alloc.print("API key was not saved. {s}", .{why});
    defer alloc.free(detail);
    try writePasteFailure(alloc, deps, command, detail);
}

fn writePasteFailure(alloc: Allocator, deps: RunDeps, command: []const u8, problem: []const u8) !void {
    const message = try alloc.print("{s}: {s}\n", .{ command, problem });
    defer alloc.free(message);
    try writeStderr(deps, message);
}

/// Whether `fx acp`'s args, which the server refused, are the login a
/// client's terminal auth method starts: the client appends the method's
/// args (`login`, `login google`, or `login google --api-key`) to the command
/// its editor starts fx with, flags and all, so the args before `login` must
/// be flags the server takes. Called only after the server refused the args,
/// so `--log-file login` still serves.
fn acpLoginArgs(alloc: Allocator, rest: []const [:0]const u8) Allocator.Error!?[]const [:0]const u8 {
    var prefix: cli_flags.Parser = .initPrefix(builtin_commands.acp_options, rest);
    while (prefix.next() catch return null) |_| {}
    const start = prefix.index;
    if (start == rest.len or !std.mem.eql(u8, rest[start], "login")) return null;
    const login_rest = rest[start + 1 ..];
    const is_google_method = if (login_rest.len == 0)
        false
    else blk: {
        const login = parseLoginArgs(login_rest) catch return null;
        if ((login.provider orelse return null) != .google) return null;
        break :blk true;
    };
    var bad: ?BadAgentValue = null;
    var acp_opts = parseAcpArgs(alloc, rest[0..start], &bad) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer acp_opts.deinit(alloc);
    if (is_google_method) if (acp_opts.agent.provider) |provider| if (provider != .google) return null;
    return login_rest;
}

test "fx acp runs the login a client's terminal auth method appends to the editor's command" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 0), (try acpLoginArgs(alloc, &.{"login"})).?.len);
    try std.testing.expectEqual(@as(usize, 0), (try acpLoginArgs(alloc, &.{ "--full-access", "login" })).?.len);
    try std.testing.expectEqual(@as(usize, 0), (try acpLoginArgs(alloc, &.{ "--model", "provider/astra", "--effort", "high", "login" })).?.len);
    const google_plan = (try acpLoginArgs(alloc, &.{ "--provider", "google", "login", "google" })).?;
    try std.testing.expectEqual(@as(usize, 1), google_plan.len);
    try std.testing.expectEqualStrings("google", google_plan[0]);
    const google_key = (try acpLoginArgs(alloc, &.{ "--provider", "google", "login", "google", "--api-key" })).?;
    try std.testing.expectEqual(@as(usize, 2), google_key.len);
    try std.testing.expectEqualStrings("google", google_key[0]);
    try std.testing.expectEqualStrings("--api-key", google_key[1]);
    try std.testing.expect((try acpLoginArgs(alloc, &.{ "login", "google" })) != null);
    try std.testing.expect((try acpLoginArgs(alloc, &.{})) == null);
    try std.testing.expect((try acpLoginArgs(alloc, &.{ "login", "--model", "provider/astra" })) == null);
    try std.testing.expect((try acpLoginArgs(alloc, &.{ "--provider", "vercel", "login", "google" })) == null);
    try std.testing.expect((try acpLoginArgs(alloc, &.{ "--bogus", "login" })) == null);
    try std.testing.expect((try acpLoginArgs(alloc, &.{"--model"})) == null);
}

/// `fx login`. A client's terminal auth method runs it as `fx acp login`
/// when the client appends the method's args to the agent invocation.
fn runLoginCommand(alloc: Allocator, cfg: Config, deps: RunDeps, rest: []const [:0]const u8) !RunResult {
    const login_args = parseLoginArgs(rest) catch |err| {
        switch (err) {
            error.ApiKeyNeedsVercelOrGoogle => try writeStderr(deps, "fx login: --api-key works only with vercel or google\n"),
            error.InvalidLoginProviderArgs => {
                try writeFlagFailure(alloc, deps, .login, rest);
                try writeStderr(deps, "usage: fx " ++ builtin_commands.login_usage ++ "\n");
            },
        }
        return usage_failure;
    };
    if (cfg.auth_mode == .host_managed) {
        try writeHostManagedAuthResult(deps);
        return .handled_success;
    }
    configureCommandTrace(alloc);
    const login_provider = try loginProvider(alloc, deps, login_args) orelse {
        try writeStderr(deps, "fx login: no provider selected\n");
        return .handled_failure;
    };
    if (login_args.api_key) {
        const saved = if (login_provider == .google)
            try runGeminiPasteSetup(alloc, deps, "fx login google")
        else
            try runPasteSetup(alloc, cfg.secret_store, deps, "fx login");
        if (saved and login_provider != .google) try writeNoteLine(deps, gateway_endpoint.inUseNote());
        return if (saved) .handled_success else .handled_failure;
    }
    // A hung-up terminal still ends the login before any request
    // (`tests/e2e/cli.test.ts` "fx login vercel on a hung-up terminal
    // exits 129 before it sends the sign-outs earlier logins kept").
    // Then the sign-outs that earlier stopped logins or failed logouts kept are
    // sent first, so logins stopped one after another do not fill the
    // record past `pending_revocation.max_entries`, which drops the
    // oldest unrevoked. The trace starts before them, so it keeps
    // their failures.
    try failIfLoginTerminalHungUp();
    try retryKeptSignOutsWatched(alloc, cfg, deps, login_provider);
    if (login_provider == .google) {
        return runGooglePlanLogin(alloc, cfg, deps);
    }
    // Preserve the original `fx login` behavior for scripts and users.
    var kept_text: ?[]u8 = null;
    defer if (kept_text) |text| alloc.free(text);
    runProviderLoginWatched(alloc, cfg, login_provider, &kept_text) catch |err| {
        if (isTerminalOrOutputGone(err)) return err;
        // A Ctrl+C during the team check kept the saved login.
        if (err == error.Interrupted) return .{ .handled_exit = 130 };
        if (err == error.NewLoginKept) {
            const line = try alloc.print("fx login: {s}\n", .{kept_text orelse "fx kept your earlier login."});
            defer alloc.free(line);
            try writeStderr(deps, line);
            return .handled_failure;
        }
        try writeProviderLoginFailure(alloc, deps, login_provider, .provider_login, err);
        return .handled_failure;
    };
    var token_pass_notice: TokenPassLoginNotice = .{};
    defer token_pass_notice.deinit(alloc);
    var switch_notice: ProviderSwitchLoginNotice = .{};
    defer switch_notice.deinit(alloc);
    if (!try activateProviderSelection(
        alloc,
        cfg,
        deps,
        login_provider,
        .provider_login,
        if (login_provider == .gateway) .fx_login else null,
        if (login_provider == .gateway) &token_pass_notice else null,
        &switch_notice,
    )) return .handled_failure;
    try retryKeptSignOutsWatched(alloc, cfg, deps, login_provider);
    switch (login_provider) {
        .gateway => {
            try writeStdout(deps, "Signed in to Vercel.\n");
            if (!token_pass_notice.active) {
                try writeStdout(deps, "AI Gateway access may still require billing or API setup for the selected account.\n");
            }
            if (token_pass_notice.line) |line| {
                try writeStdout(deps, line);
                try writeStdout(deps, "\n");
            }
            try writeNoteLine(deps, gateway_endpoint.inUseNote());
        },
        .codex => try writeStdout(deps, "Signed in with Codex.\n"),
        .grok => try writeStdout(deps, "Signed in with Grok.\n"),
        .google => unreachable,
        .configured => try writeStdout(deps, configuredLoginNotice()),
    }
    try switch_notice.write(deps);
    return .handled_success;
}

/// `fx login google`, which starts the command trace first. On a terminal it
/// holds bracketed paste mode from the sign-in's start to the end, so a paste
/// during the sign-in has markers and never answers the retry question; what the sign-in reads from stdin goes
/// through the same paste tracker, and the end finishes a paste or line it
/// read part of.
fn runGooglePlanLogin(alloc: Allocator, cfg: Config, deps: RunDeps) !RunResult {
    var decision: decision_line.OneShot = .{};
    decision.beginSpan();
    defer decision.endSpan();
    login_flow.stdin_watch = if (decision.span) .{ .ctx = &decision, .note = noteSignInRead } else null;
    defer login_flow.stdin_watch = null;
    const email = runGoogleLoginAttempt(alloc, cfg, deps, false) catch |err| switch (err) {
        error.GoogleScopeMissing => blk: {
            try writeStderr(deps, "Google did not grant permission to run Gemini models on your Google AI Ultra plan.\n");
            if (!try deps.setup_terminal_available(deps.setup_ctx)) {
                try writeStderr(deps, "Run fx login google to try again.\n");
                return .handled_failure;
            }
            if (!try promptYesNoConsentRetry(deps, &decision)) {
                return .handled_failure;
            }
            break :blk runGoogleLoginAttempt(alloc, cfg, deps, true) catch |retry_err| {
                return try handleGoogleLoginError(alloc, deps, retry_err);
            };
        },
        else => return try handleGoogleLoginError(alloc, deps, err),
    };
    defer alloc.free(email);

    var switch_notice: ProviderSwitchLoginNotice = .{};
    defer switch_notice.deinit(alloc);
    if (!try activateProviderSelection(
        alloc,
        cfg,
        deps,
        .google,
        .provider_login,
        .google_subscription,
        null,
        &switch_notice,
    )) return .handled_failure;
    try retryKeptSignOutsWatched(alloc, cfg, deps, .google);

    const line = try alloc.print("Google AI Ultra plan connected ({f}).\n", .{text_utils.terminalSafe(email)});
    defer alloc.free(line);
    try writeStdout(deps, line);
    try writeStdout(
        deps,
        "Requests follow the Gemini API Unpaid Services Terms: https://ai.google.dev/gemini-api/terms#unpaid-services\n",
    );
    try switch_notice.write(deps);
    return .handled_success;
}

/// As `runProviderLogin`'s browser sign-ins, the sign-in's runtime stops its
/// own requests when its loop sees the hang-up, so no watch task runs here:
/// one look at stdout decides whether a failure ends quietly.
fn runGoogleLoginAttempt(alloc: Allocator, cfg: Config, _: RunDeps, force_consent: bool) ![]u8 {
    var look: StdoutHangupWatch = .{};
    return google_oauth.runLoginWithOptions(
        alloc,
        cfg.gateway_provider.oauth_transport,
        cfg.url_opener,
        .{ .force_consent = force_consent },
    ) catch |err| return signInFailure(&look, err);
}

fn handleGoogleLoginError(alloc: Allocator, deps: RunDeps, err: anyerror) !RunResult {
    if (isTerminalOrOutputGone(err)) return err;
    switch (err) {
        error.Interrupted => return .{ .handled_exit = 130 },
        error.GoogleAccessDenied => {
            try writeStderr(deps, "sign-in was canceled.\n");
            return .handled_failure;
        },
        error.GoogleClientNotConfigured => {
            try writeStderr(
                deps,
                "fx login google: this build has no Google client secret, so it cannot sign in with Google. Use fx login google --api-key.\n",
            );
            return .handled_failure;
        },
        error.GoogleScopeMissing => {
            try writeStderr(
                deps,
                "Google did not grant permission to run Gemini models on your Google AI Ultra plan. Run fx login google to try again.\n",
            );
            return .handled_failure;
        },
        error.InvalidGoogleCallbackUrl => {
            try writeStderr(
                deps,
                "fx login google: paste the full callback URL from your browser (http://127.0.0.1:.../oauth2callback?...)\n",
            );
            return .handled_failure;
        },
        error.GoogleOAuthStateMismatch => {
            try writeStderr(deps, "fx login google: sign-in state could not be verified\n");
            return .handled_failure;
        },
        error.LoginTimedOut => {
            try writeStderr(deps, "fx login google: sign-in timed out; run fx login google to try again\n");
            return .handled_failure;
        },
        else => {
            try writeProviderLoginFailure(alloc, deps, .google, .provider_login, err);
            return .handled_failure;
        },
    }
}

/// `login_flow.stdin_watch` for `fx login google`'s span.
fn noteSignInRead(ctx: *anyopaque, bytes: []const u8) void {
    const decision: *decision_line.OneShot = @ptrCast(@alignCast(ctx));
    decision.noteRead(bytes);
}

fn promptYesNoConsentRetry(deps: RunDeps, decision: *decision_line.OneShot) !bool {
    return promptYesNoConsentRetryFromFd(deps, std.posix.STDIN_FILENO, decision);
}

fn promptYesNoConsentRetryFromFd(deps: RunDeps, fd: std.posix.fd_t, decision: *decision_line.OneShot) !bool {
    // Only a "y" or "yes" typed after the question shows, outside every
    // paste, signs in again (`decision_line.zig`). Another fd is a test's.
    if (fd == std.posix.STDIN_FILENO) decision.begin();
    defer decision.end();
    // A closed stderr pipe ends the command as an output reader gone (exit 141). Only this prompt
    // needs BrokenPipe here, so isTerminalOrOutputGone stays as its other callers expect.
    writeStderr(deps, "Retry sign-in and ask for permission again? [y/N] ") catch |err| {
        if (isTerminalOrOutputGone(err) or err == error.BrokenPipe) return err;
        return false;
    };
    if (decision.notice()) |line| {
        writeStderr(deps, "\n") catch |err| if (isTerminalOrOutputGone(err) or err == error.BrokenPipe) return err;
        writeStderr(deps, line) catch |err| if (isTerminalOrOutputGone(err) or err == error.BrokenPipe) return err;
    }
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    return decision.readYes(file, &.{ "y", "yes" });
}

fn storeGeminiInteractiveDefault(_: ?*anyopaque) host.SecretStoreWriteError!bool {
    return gemini_api_key.storeInteractive();
}

fn storeGeminiKeyDefault(_: ?*anyopaque, alloc: Allocator, value: []const u8) host.SecretStoreWriteError!void {
    return gemini_api_key.save(alloc, value);
}

/// Reads a Gemini API key with the same choice as the AI Gateway paste: the
/// Keychain prompt when it stores the key, otherwise the hidden input here.
fn runGeminiPasteSetup(alloc: Allocator, deps: RunDeps, command: []const u8) !bool {
    if (!try deps.setup_terminal_available(deps.setup_ctx)) {
        try writePasteFailure(alloc, deps, command, "an interactive terminal is required to paste an API key");
        return false;
    }

    try writeStderr(deps, "Paste Gemini API key (input hidden): ");
    const stored_interactively = deps.store_gemini_interactive(deps.setup_ctx) catch |err| {
        if (isTerminalOrOutputGone(err)) return err;
        try writeStderr(deps, "\n");
        try writePasteFailure(alloc, deps, command, "API key was not saved");
        return false;
    };
    if (!stored_interactively) {
        const key = deps.read_masked_key(
            deps.setup_ctx,
            alloc,
            deps.write_stderr,
            deps.stderr_ctx,
        ) catch |err| {
            if (isTerminalOrOutputGone(err)) return err;
            try writeStderr(deps, "\n");
            try writePasteFailure(alloc, deps, command, "API key was not saved");
            return false;
        };
        defer secret.zeroAndFree(alloc, key);
        try writeStderr(deps, "\n");
        deps.store_gemini_key(deps.setup_ctx, alloc, key) catch |err| {
            if (isTerminalOrOutputGone(err)) return err;
            if (err == error.StoredKeyUnsupportedForKeychain) {
                try writePasteFailure(alloc, deps, command, credentials.keychain_gemini_key_unsupported_message);
            } else {
                var buffer: [store_file.fix_text_bytes]u8 = undefined;
                try writeKeyNotSaved(alloc, deps, command, gemini_api_key.refusalText(&buffer));
            }
            return false;
        };
    }

    const label = if (stored_interactively) gemini_api_key.keychain_label else gemini_api_key.backendLabel();
    const message = try alloc.print("Saved Gemini API key to {s}.\n", .{label});
    defer alloc.free(message);
    try writeStdout(deps, message);
    return true;
}

/// `fx logout google`. `revocation_transport` carries `hangup_watch`'s cancel,
/// so a hang-up stops the disconnect's revocation, which stays kept.
/// Why `fx logout google` left the saved Gemini API key: the file and the
/// fix when the profile store refuses it, as fx never deletes such a file.
fn writeGeminiKeyDeleteFailure(alloc: Allocator, deps: RunDeps) !void {
    var buffer: [store_file.fix_text_bytes]u8 = undefined;
    const why = gemini_api_key.refusalText(&buffer) orelse {
        try writeStderr(deps, "fx logout: failed to durably remove saved Gemini API key\n");
        return;
    };
    const line = try alloc.print("fx logout: kept the saved Gemini API key. {s}\n", .{why});
    defer alloc.free(line);
    try writeStderr(deps, line);
}

fn runGoogleLogout(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
    hangup_watch: *StdoutHangupWatch,
    revocation_transport: *oauth_transport.Cancellable,
    disconnect: bool,
) !RunResult {
    if (disconnect) {
        const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.google };
        _ = wait_line;
        const disconnect_res = google_oauth.disconnectAccount(alloc, revocation_transport.provider(), null) catch {
            try writeStderr(deps, "fx logout: failed to durably remove saved Google session\n");
            return .handled_failure;
        };
        const key_deleted = gemini_api_key.delete(alloc) catch {
            try writeGeminiKeyDeleteFailure(alloc, deps);
            return .handled_failure;
        };
        if (hangup_watch.hungUp()) return error.TerminalHungUp;
        if (key_deleted) try writeStdout(deps, "Signed out of Google.\n");
        if (disconnect_res.local_deleted) {
            if (disconnect_res.remote_revoked) {
                try retryKeptSignOuts(alloc, cfg, deps, hangup_watch, .google);
                try writeStdout(deps, "Disconnected your Google Account.\n");
            } else {
                try writeStderr(deps, if (disconnect_res.retry_kept)
                    "fx logout: local Google session removed, but remote revocation could not be confirmed; " ++ pending_revocation.retry_later ++ ".\n"
                else
                    "fx logout: local Google session removed, but remote revocation could not be confirmed.\n");
                try writeStderr(deps, "You can also remove fx at " ++ google_oauth.connections_url ++ ".\n");
            }
            if (google_oauth.savedWithoutActive(alloc)) try writeStdout(deps, credentials.google_others_saved_message ++ "\n");
            return .handled_success;
        }
        // No saved session to revoke, but an earlier disconnect or a stopped
        // sign-in may have kept one.
        try retryKeptSignOuts(alloc, cfg, deps, hangup_watch, .google);
        if (google_oauth.savedWithoutActive(alloc)) {
            try writeStdout(deps, credentials.google_others_saved_message ++ "\n");
        } else if (!key_deleted) try writeStdout(deps, "No Google Account session found.\n");
        return .handled_success;
    }

    const plan_deleted = google_oauth.signOutOnDevice(alloc, null) catch {
        try writeStderr(deps, "fx logout: failed to durably remove saved Google session\n");
        return .handled_failure;
    };
    const key_deleted = gemini_api_key.delete(alloc) catch {
        try writeGeminiKeyDeleteFailure(alloc, deps);
        return .handled_failure;
    };
    // Sign-outs that an earlier disconnect or a stopped sign-in kept are
    // sent now, as `fx logout codex` and `fx logout grok` do.
    try retryKeptSignOuts(alloc, cfg, deps, hangup_watch, .google);
    if (plan_deleted) try writeStdout(deps, "Signed out of Google AI Ultra plan on this device.\n");
    if (key_deleted) try writeStdout(deps, "Signed out of Google.\n");
    // No account becomes active after a sign-out; the person picks one.
    const others_saved = google_oauth.savedWithoutActive(alloc);
    if (others_saved) try writeStdout(deps, credentials.google_others_saved_message ++ "\n");
    if (!plan_deleted and !key_deleted and !others_saved) try writeStdout(deps, "No Google API key found.\n");
    return .handled_success;
}

/// Whether stdin and stderr are terminals a key can be pasted into. A
/// terminal that hung up is an error, so the command ends quietly instead of
/// saying it needs a terminal.
fn setupTerminalAvailableDefault(_: ?*anyopaque) error{TerminalHungUp}!bool {
    terminal_hangup.requireTerminals(std.posix.STDIN_FILENO, std.posix.STDERR_FILENO) catch |err| switch (err) {
        error.NotATerminal => return false,
        error.TerminalHungUp => return error.TerminalHungUp,
    };
    return true;
}

fn readMaskedKeyDefault(
    _: ?*anyopaque,
    alloc: Allocator,
    write_mask: WriteFn,
    write_ctx: ?*anyopaque,
) ![]u8 {
    var raw = try MaskedKeyRawMode.enable();
    defer raw.disable();

    var input: std.ArrayList(u8) = .empty;
    errdefer {
        if (input.capacity > 0) secret.zeroAndFree(alloc, input.allocatedSlice());
    }

    while (input.items.len < 8 * 1024) {
        var byte: [1]u8 = undefined;
        const n = std.posix.read(std.posix.STDIN_FILENO, &byte) catch |err| {
            if (terminal_hangup.terminalGone(std.posix.STDIN_FILENO, err)) return error.TerminalHungUp;
            return err;
        };
        if (n == 0) {
            if (terminal_hangup.terminalInputGone(std.posix.STDIN_FILENO)) return error.TerminalHungUp;
            return error.SetupCancelled;
        }
        switch (byte[0]) {
            '\r', '\n' => {
                if (input.items.len == 0) continue;
                // toOwnedSlice shrinks through realloc, which may move the buffer
                // and free the original without zeroing it. Copy out and wipe the
                // source so no unzeroed key is left behind in freed memory.
                const owned = try alloc.dupe(u8, input.items);
                secret.zeroAndFree(alloc, input.allocatedSlice());
                input = .empty;
                return owned;
            },
            3, 4, 0x1b => return error.SetupCancelled,
            8, 127 => if (input.items.len > 0) {
                _ = input.pop();
                try write_mask(write_ctx, "\x08 \x08");
            },
            0x20...0x7e => {
                try input.append(alloc, byte[0]);
                try write_mask(write_ctx, "•");
            },
            else => {},
        }
    }
    return error.SetupKeyTooLong;
}

const MaskedKeyRawMode = struct {
    original: std.posix.termios = undefined,
    stdin_fd: std.posix.fd_t = std.posix.STDIN_FILENO,
    active: bool = false,

    fn enable() !MaskedKeyRawMode {
        return enableFds(std.posix.STDIN_FILENO, std.posix.STDERR_FILENO);
    }

    fn enableFds(stdin_fd: std.posix.fd_t, stderr_fd: std.posix.fd_t) !MaskedKeyRawMode {
        try terminal_hangup.requireTerminals(stdin_fd, stderr_fd);

        var self: MaskedKeyRawMode = .{ .stdin_fd = stdin_fd };
        self.original = io_mod.tcgetattr(stdin_fd) catch |err| {
            if (terminal_hangup.terminalInputGone(stdin_fd)) return error.TerminalHungUp;
            return err;
        };
        var raw = self.original;
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.iflag.IXOFF = false;
        raw.cflag.CSIZE = .CS8;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;
        const vmin_idx = switch (builtin.target.os.tag) {
            .linux => 6,
            else => 16,
        };
        const vtime_idx = switch (builtin.target.os.tag) {
            .linux => 5,
            else => 17,
        };
        if (vmin_idx < raw.cc.len and vtime_idx < raw.cc.len) {
            raw.cc[vmin_idx] = 1;
            raw.cc[vtime_idx] = 0;
        }
        try terminal_hangup.tcsetattrOrHangUp(stdin_fd, raw);
        self.active = true;
        return self;
    }

    fn disable(self: *MaskedKeyRawMode) void {
        if (!self.active) return;
        io_mod.setTerminalMode(self.stdin_fd, self.original) catch {};
        self.active = false;
    }
};

fn writeConfigDiagnostics(
    alloc: Allocator,
    deps: RunDeps,
    diagnostics: []const config_runtime.ConfigDiagnostic,
) !void {
    for (diagnostics) |diagnostic| {
        const note = diagnostic.note();
        if (note == null and !diagnostic.reportAtStartup()) continue;
        var notice_writer: std.Io.Writer.Allocating = .init(alloc);
        defer notice_writer.deinit();
        if (note) |text| {
            // The same label `fx ask` and the TUI give this diagnostic.
            const label: []const u8 = if (diagnostic.isWarning()) "warning" else "note";
            try notice_writer.writer.print("fx: {s}: {s}", .{ label, text });
        } else {
            try notice_writer.writer.writeAll("fx: ");
            try config_runtime.writeDiagnosticLine(&notice_writer.writer, diagnostic);
        }
        try notice_writer.writer.writeByte('\n');
        const notice = try notice_writer.toOwnedSlice();
        defer alloc.free(notice);
        try writeStderr(deps, notice);
    }
}

fn writeFormattedOutput(deps: RunDeps, text: []const u8, format: output_contracts.OutputFormat) !void {
    switch (format) {
        .text => try writeStdout(deps, text),
        .json => try writeJsonLine(deps, text),
    }
}

fn writeJsonLine(deps: RunDeps, text: []const u8) !void {
    @setRuntimeSafety(false);
    var buf: [4096]u8 = undefined;
    if (text.len < buf.len) {
        @memcpy(buf[0..text.len], text);
        buf[text.len] = '\n';
        return writeStdout(deps, buf[0 .. text.len + 1]);
    }

    try writeStdout(deps, text);
    try writeStdout(deps, "\n");
}

const JsonLinePayload = union(enum) {
    status: output_contracts.StatusSnapshot,
    doctor: output_contracts.DoctorSnapshot,
};

fn writeRenderedJsonLine(alloc: Allocator, deps: RunDeps, fixed_buffer: []u8, payload: JsonLinePayload) !void {
    var writer: std.Io.Writer = .fixed(fixed_buffer);
    renderJsonLinePayload(&writer, payload) catch |err| switch (err) {
        error.WriteFailed => {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try renderJsonLinePayload(&out.writer, payload);
            return writeJsonLine(deps, out.writer.buffered());
        },
    };
    try writeJsonLine(deps, writer.buffered());
}

fn renderJsonLinePayload(writer: *std.Io.Writer, payload: JsonLinePayload) std.Io.Writer.Error!void {
    switch (payload) {
        .status => |snapshot| try snapshot.writeJson(writer),
        .doctor => |snapshot| try snapshot.writeJson(writer),
    }
}

fn writeStatusJsonLine(alloc: Allocator, deps: RunDeps, snapshot: output_contracts.StatusSnapshot) !void {
    var buf: [1024]u8 = undefined;
    try writeRenderedJsonLine(alloc, deps, buf[0..], .{ .status = snapshot });
}

fn statusSnapshotFromStartup(startup: startup_state.StartupStatus) output_contracts.StatusSnapshot {
    return statusSnapshotFromStartupWithBuild(startup, .{
        .channel = .stable,
        .version = "",
        .revision = "",
    }, .clear);
}

fn statusSnapshotFromStartupWithBuild(
    startup: startup_state.StartupStatus,
    build: update_target.CurrentBuild,
    mcp_config_diagnostic: mcp_contract.ProfileConfigDiagnostic,
) output_contracts.StatusSnapshot {
    return .{
        .model = startup.selected_model,
        .model_origin = startup.model_origin.label(),
        .effort = startup.effort,
        .provider = startup.provider,
        .auth = startup.auth,
        .auth_help = if (startup.auth_help) |help| help else startup.auth.missingHelp(.cli),
        .permission_mode = permissionModeForSnapshot(startup.permission_mode),
        .workspace_root = startup.workspace_root,
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = startup.agent_step_limit,
        .ultrafast_requested = startup.ultrafast_mode,
        .update_channel = startup.update_channel.label(),
        .build_channel = build.channel.label(),
        .build_revision = build.revision,
        .mcp_config_error = switch (mcp_config_diagnostic) {
            .clear, .warning => null,
            .failed => |err| @errorName(err),
        },
        .mcp_config_warning = switch (mcp_config_diagnostic) {
            .warning => |warning| warning,
            .clear, .failed => null,
        },
    };
}

fn writeDoctorJsonLine(alloc: Allocator, deps: RunDeps, snapshot: output_contracts.DoctorSnapshot) !void {
    var buf: [4096]u8 = undefined;
    try writeRenderedJsonLine(alloc, deps, buf[0..], .{ .doctor = snapshot });
}

fn doctorSnapshotFromRuntime(snapshot: doctor_runtime.Snapshot) output_contracts.DoctorSnapshot {
    return .{
        .workspace_root = snapshot.workspace_root,
        .model = snapshot.model,
        .provider = snapshot.provider,
        .auth = snapshot.auth,
        .permission_mode = permissionModeForSnapshot(snapshot.permission_mode),
        .agent_step_limit = snapshot.agent_step_limit,
        .checks = snapshot.checks,
    };
}

fn isTerminalOrOutputGone(err: anyerror) bool {
    return err == error.TerminalHungUp or
        err == error.TerminalInputClosed or
        err == error.OutputReaderGone;
}

fn writeRealStdout(ctx: ?*anyopaque, text: []const u8) !void {
    const written = if (comptime builtin.target.os.tag != .windows)
        writeFdAll(std.posix.STDOUT_FILENO, text)
    else
        std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
    written catch |err| {
        if (comptime builtin.target.os.tag != .windows) {
            if (terminal_hangup.terminalGone(std.posix.STDOUT_FILENO, err)) return error.TerminalHungUp;
        }
        OwnOutput.noteFailure(ctx, err);
        return err;
    };
}

fn writeRealStderr(ctx: ?*anyopaque, text: []const u8) !void {
    const written = if (comptime builtin.target.os.tag != .windows)
        writeFdAll(std.posix.STDERR_FILENO, text)
    else
        std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
    written catch |err| {
        if (comptime builtin.target.os.tag != .windows) {
            if (terminal_hangup.terminalGone(std.posix.STDERR_FILENO, err)) return error.TerminalHungUp;
        }
        OwnOutput.noteFailure(ctx, err);
        return err;
    };
}

fn writeFdAll(fd: std.posix.fd_t, text: []const u8) !void {
    @setRuntimeSafety(false);
    var remaining = text;
    while (remaining.len > 0) {
        const written = std.c.write(fd, remaining.ptr, remaining.len);
        if (written <= 0) {
            // Preserve PIPE and IO so callers separate pipe closes and terminal hang-ups from generic write errors.
            if (written < 0) switch (std.posix.errno(written)) {
                // A signal interrupted the write before it wrote anything: write again.
                .INTR => continue,
                // A full non-blocking descriptor: wait until it takes bytes, without spinning, then write again.
                .AGAIN => {
                    var ready = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                    _ = std.posix.poll(&ready, -1) catch return error.WriteFailed;
                    continue;
                },
                .PIPE => return error.BrokenPipe,
                .IO => return error.InputOutput,
                else => {},
            };
            return error.WriteFailed;
        }
        remaining = remaining[@intCast(written)..];
    }
}

fn environMapDefault(_: ?*anyopaque) ?*const std.process.Environ.Map {
    return io_mod.environMap();
}

fn writeTopLevelUsage(command_catalog: CommandCatalog, deps: RunDeps, kind: TopLevelKind) !void {
    try writeStderr(deps, "usage: fx ");
    try writeStderr(deps, command_specs.topLevelUsage(command_catalog, kind));
    try writeStderr(deps, "\n");
}

fn localMcpView(
    inspection: *const mcp_health.LocalConfigInspection,
) output_contracts.McpLocalSnapshot {
    return .{
        .servers = inspection.snapshot.servers,
        .configuration_issues = inspection.snapshot.configuration_issues,
        .inspection_error = inspection.inspection_error,
    };
}

/// `fx hook`: runs the verbs in `hook_verbs.zig`, the same code the TUI's `/hook` runs. The settings and
/// the workspace are read only when a verb runs. A usage error, and fx's own agent asking for a refused
/// trust change, read nothing. A settings file that does not parse is ignored with its diagnostic, as
/// `fx status` ignores it: hooks stay off and the verb still runs.
fn runTopLevelHook(alloc: Allocator, rest: []const [:0]const u8, cfg: Config, deps: RunDeps) !RunResult {
    _ = cfg;
    const agent_is_fx = hooks_host.trust.refusedForAgent(io_mod.getenv("AI_AGENT"));
    if (!hook_verbs.needsSettings(rest, agent_is_fx)) {
        return printHookRun(alloc, deps, rest, false, "", agent_is_fx);
    }
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    debug_trace.configureFromEnv(alloc, workspace_root);
    // The same loader and the same `experimental.hooks` value `fx status` reads. Unlike the startup state
    // loader, it has no guard for a rejected profile, so a malformed file is a diagnostic, not a failure.
    var detailed = deps.load_hook_settings(alloc, workspace_root) catch |err| {
        const line = try alloc.print("fx hook: could not read settings: {f}\n", .{error_words.of(err)});
        defer alloc.free(line);
        try writeStderr(deps, line);
        return .handled_failure;
    };
    defer detailed.deinit(alloc);
    try writeConfigDiagnostics(alloc, deps, detailed.diagnostics);
    return printHookRun(alloc, deps, rest, detailed.settings.experimental_hooks orelse false, workspace_root, agent_is_fx);
}

/// Runs the verbs with buffered output, then writes that output to the terminal.
fn printHookRun(
    alloc: Allocator,
    deps: RunDeps,
    rest: []const [:0]const u8,
    hooks_enabled: bool,
    workspace_root: []const u8,
    agent_is_fx: bool,
) !RunResult {
    var stdout_text: std.Io.Writer.Allocating = .init(alloc);
    defer stdout_text.deinit();
    var stderr_text: std.Io.Writer.Allocating = .init(alloc);
    defer stderr_text.deinit();
    // A signal ends the hook group too (RULES D7). Only this command-line path installs the handlers: the TUI runs the same
    // verbs on its job thread, and a handler there would replace the TUI's own signal closer (RULES P2).
    const code = blk: {
        hooks_host.installExitSignals(&hooks_host.surface_exit_signals);
        defer hooks_host.restoreExitSignals(&hooks_host.surface_exit_signals);
        break :blk hook_verbs.run(.{
            .gpa = alloc,
            .out = &stdout_text.writer,
            .err = &stderr_text.writer,
            .home = io_mod.homeDir(),
            .workspace_root = workspace_root,
            .hooks_enabled = hooks_enabled,
            .agent_is_fx = agent_is_fx,
        }, rest);
    };
    try writeStdout(deps, stdout_text.written());
    try writeStderr(deps, stderr_text.written());
    return switch (code) {
        0 => .handled_success,
        1 => .handled_failure,
        else => .{ .handled_exit = code },
    };
}

test "fx hook with a malformed settings file treats hooks as off, names the problem, and still lists" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    const settings_path = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", "settings.json" });
    defer alloc.free(settings_path);
    try io_mod.writeFileAtomic(alloc, settings_path, "{not json}");

    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    const deps = capture.deps();
    const result = try runIfRequestedWithDeps(
        alloc,
        &.{ @constCast("hook"), @constCast("list") },
        testConfig(),
        deps,
    );
    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expect(std.mem.find(u8, capture.stdout.written(), "experimental.hooks is off") != null);
    try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "fx: ~/.fx/settings.json is ignored: fx can't read it as settings\n") != null);
}

test "a config problem names its file and says what is wrong in words, never a cause's code" {
    const alloc = std.testing.allocator;
    var model_key = "model".*;
    var backup = "/Users/example/.fx/settings.json.bak".*;
    const diagnostics = [_]config_runtime.ConfigDiagnostic{
        .{ .layer = .user, .cause = .malformed_settings },
        .{ .layer = .user, .cause = .invalid_tool_placement },
        .{ .layer = .user, .cause = .retired_skill_match_fuzzy },
        .{ .layer = .user, .cause = .invalid_context_limits },
        .{ .layer = .project, .cause = .ignored_project_user_only_setting, .setting_key = &model_key },
        .{ .layer = .user, .cause = .manual_backup_available, .recovery_path = &backup },
        .{ .layer = .user, .cause = .invalid_permission_mode_override },
    };
    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    try writeConfigDiagnostics(alloc, capture.deps(), &diagnostics);
    try std.testing.expectEqualStrings(
        "fx: ~/.fx/settings.json is ignored: fx can't read it as settings\n" ++
            "fx: ~/.fx/settings.json: tool_placement is ignored, and other settings still load; each key must be a built-in tool that can move (" ++
            config_runtime.tool_placement.movable_list ++ "), with the value \"always\" or \"on_demand\"\n" ++
            "fx: ~/.fx/settings.json: skill_match_fuzzy is ignored, and other settings still load; fx no longer reads it; remove it, " ++
            "since fx now loads a skill only when it is asked for by name\n" ++
            "fx: ~/.fx/settings.json: context_limits is ignored, and other settings still load; each key must be one of " ++
            config_runtime.context_limits.name_list ++ ", with a whole number of bytes or \"off\"\n" ++
            "fx: .fx.json: model is ignored, since only ~/.fx/settings.json can set it\n" ++
            "fx: ~/.fx/settings.json: a backup you can restore is at /Users/example/.fx/settings.json.bak\n" ++
            "fx: FX_PERMISSION_MODE has a value fx can't use; it accepts ask, auto, or full-access\n",
        capture.stderr.written(),
    );
}

test "fx hook reads list, ls, and show with --json" {
    switch (parse(testCommandCatalog(), &.{ @constCast("hooks"), @constCast("ls"), @constCast("--json") })) {
        .hook => |rest| try std.testing.expectEqual(@as(usize, 2), rest.len),
        else => return error.TestExpectedEqual,
    }
    const listed = try hook_verbs.parseHookArgs(&.{ "ls", "--json" });
    try std.testing.expect(listed.json);
    try std.testing.expect(listed.command == .list);
    const shown = try hook_verbs.parseHookArgs(&.{ "show", "lint" });
    try std.testing.expectEqualStrings("lint", shown.command.show);
    try std.testing.expect(!shown.json);
    try std.testing.expectError(error.HookNeedsId, hook_verbs.parseHookArgs(&.{"show"}));
    try std.testing.expectError(error.HookNeedsCommand, hook_verbs.parseHookArgs(&.{"--json"}));
    try std.testing.expectError(error.UnknownHookCommand, hook_verbs.parseHookArgs(&.{"frob"}));
    try std.testing.expectError(error.TooManyHookArgs, hook_verbs.parseHookArgs(&.{ "list", "extra" }));
    try std.testing.expectError(error.InvalidHookFlag, hook_verbs.parseHookArgs(&.{ "list", "--nope" }));
    try std.testing.expectEqualStrings("list", hook_verbs.hookWordSuggestion("lst").?);
    try std.testing.expect(hook_verbs.hookWordSuggestion("frob") == null);
}

test "a typo of any hook verb suggests that verb" {
    try std.testing.expectEqualStrings("test", hook_verbs.hookWordSuggestion("tet").?);
    try std.testing.expectEqualStrings("log", hook_verbs.hookWordSuggestion("lg").?);
    try std.testing.expectEqualStrings("disable", hook_verbs.hookWordSuggestion("dsable").?);
    try std.testing.expect(hook_verbs.hookWordSuggestion("frob") == null);
}

fn runTopLevelMcp(
    alloc: Allocator,
    rest: []const [:0]const u8,
    cfg: Config,
    deps: RunDeps,
) !RunResult {
    return runMcpVerbs(alloc, rest, cfg, deps);
}

/// `fx mcp`: the verbs `/mcp` shares.
fn runMcpVerbs(alloc: Allocator, rest: []const [:0]const u8, cfg: Config, deps: RunDeps) !RunResult {
    const home = io_mod.homeDir() orelse {
        try writeStderr(deps, "fx mcp: " ++ io_mod.no_home_dir_reason ++ "\n");
        return .handled_failure;
    };
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    // `FX_TRACE` and `FX_TRACE_LOG` keep a trace here, as in the shell.
    debug_trace.configureFromEnv(alloc, workspace_root);
    const args = try alloc.alloc([]const u8, rest.len);
    defer alloc.free(args);
    for (rest, args) |r, *a| a.* = r;
    var out_buffer: [1024]u8 = undefined;
    var err_buffer: [512]u8 = undefined;
    var out: DepsWriter = .init(deps, .stdout, &out_buffer);
    var err: DepsWriter = .init(deps, .stderr, &err_buffer);
    var hosts: CliMcpHosts = .{ .alloc = alloc, .cfg = cfg, .workspace_root = workspace_root };
    const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.mcp_kept };
    // A hang-up stops the kept sign-outs a login, an add, or a logout sends
    // again, and a verb's wait on its server, such as a logout's wait for
    // its revocation; the sign-outs stay kept, and the verb ends quietly.
    var hangup_watch: StdoutHangupWatch = .{};
    hangup_watch.start();
    defer hangup_watch.stop();
    var kept_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
    var kept_hang_up: McpKeptSignOutHangUp = .quietAfterStdout(&err, &out, &hangup_watch);
    const code = mcp_verbs.run(.{
        .gpa = alloc,
        .out = &out.interface,
        .err = &err.interface,
        .surface = .cli,
        .home = home,
        .workspace_root = workspace_root,
        .hosts = .{ .context = &hosts, .get = CliMcpHosts.get, .release = CliMcpHosts.release, .changed = CliMcpHosts.changed },
        .agent_is_fx = hooks_host.trust.refusedForAgent(io_mod.getenv("AI_AGENT")),
        .cancel = &hangup_watch.cancel,
        .kept_sign_outs = .{
            .transport = kept_transport.provider(),
            .notice = wait_line.notice(),
            .hung_up = .{ .context = &kept_hang_up, .check = McpKeptSignOutHangUp.check },
        },
    }, args);
    // A stream that hung up ends the command as a hang-up, whatever the verb reported.
    if (out.hungUp() or err.hungUp() or hangup_watch.hungUp()) return error.TerminalHungUp;
    return switch (code) {
        0 => .handled_success,
        1 => .handled_failure,
        else => .{ .handled_exit = code },
    };
}

/// A host made for one `fx mcp` command.
const CliMcpHosts = struct {
    alloc: Allocator,
    cfg: Config,
    workspace_root: []const u8,

    fn get(context: *anyopaque, notify: ?mcp_verbs.Notify) anyerror!?*mcp_host.Host {
        const self: *CliMcpHosts = @ptrCast(@alignCast(context));
        const load = self.cfg.load_mcp_host orelse return null;
        return load(self.alloc, self.workspace_root, self.cfg.tool_set.registry, .{ .notify = notify });
    }

    /// `fx mcp` exits after its one command, so nothing waits for the
    /// servers; a logout already waited for its revocation.
    fn release(_: *anyopaque, _: *mcp_host.Host) void {
        mcp_host.signalServersForExit();
    }

    fn changed(_: *anyopaque) void {}
};

/// The hang-up check of `fx mcp`'s kept sign-out retries: stdout as its watch
/// sees it, or either stream that failed because its terminal hung up, such as
/// a stderr on a terminal that closed while stdout goes to a file. Then the
/// verb starts no sign-in or discovery after the retry
/// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`). It asks `err`'s own
/// rule for when it drops a line (`DepsWriter.hungUpProbe`): the retry counts
/// its dropped-sign-outs line as told only when this sees no hang-up after
/// the flush (`verbs.zig` "a dropped MCP sign-outs line that a hang-up drops
/// at its flush is not told, so its count stays").
const McpKeptSignOutHangUp = struct {
    err: *const DepsWriter,

    /// Makes `err` drop what it is given once `out` hung up or `watch` saw
    /// the hang-up, as `fx mcp` runs, since an error message after the
    /// hang-up would show after it; returns the check of the same streams.
    fn quietAfterStdout(err: *DepsWriter, out: *const DepsWriter, watch: *StdoutHangupWatch) McpKeptSignOutHangUp {
        err.quiet_after = out;
        err.quiet_after_watch = watch;
        return .{ .err = err };
    }

    fn check(context: *anyopaque) bool {
        const self: *McpKeptSignOutHangUp = @ptrCast(@alignCast(context));
        return DepsWriter.hungUpProbe(self.err);
    }
};

test "fx mcp's kept sign-out retries see a hang-up of stderr as well as of stdout" {
    // The test runner's stdout is a pipe, never a terminal that hung up.
    var watch: StdoutHangupWatch = .{};
    var recorder: StderrRecorder = .{};
    var out_buffer: [64]u8 = undefined;
    var err_buffer: [64]u8 = undefined;
    var out: DepsWriter = .init(.{ .stdout_ctx = &recorder, .write_stdout = StderrRecorder.write }, .stdout, &out_buffer);
    var err: DepsWriter = .init(.{ .write_stderr = writeStdoutBrokenPipe }, .stderr, &err_buffer);
    var probe: McpKeptSignOutHangUp = .quietAfterStdout(&err, &out, &watch);
    try std.testing.expect(!McpKeptSignOutHangUp.check(&probe));

    // stderr fails without a hang-up, as on /dev/full: the verb goes on.
    try std.testing.expectError(error.WriteFailed, err.emit("fx: line\n"));
    try std.testing.expect(!McpKeptSignOutHangUp.check(&probe));

    // stderr's terminal hung up while stdout still works.
    err.failure = null;
    err.deps = .{ .write_stderr = writeStdoutHungUp };
    try std.testing.expectError(error.WriteFailed, err.emit("fx: line\n"));
    try std.testing.expect(McpKeptSignOutHangUp.check(&probe));

    // stdout's terminal hung up.
    err.failure = null;
    try std.testing.expect(!McpKeptSignOutHangUp.check(&probe));
    out.deps = .{ .write_stdout = writeStdoutHungUp };
    try std.testing.expectError(error.WriteFailed, out.emit("listed\n"));
    try std.testing.expect(McpKeptSignOutHangUp.check(&probe));
}

test "every dropped-sign-outs line that fx mcp's stderr gives up at a hang-up is a hang-up its kept sign-out check sees" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const line = "fx: 3 earlier MCP sign-outs were dropped before fx could revoke them; they may stay active until they expire.\n";

    // stdout's terminal closes before anything reached it: only the watch sees it.
    {
        const pty = try test_pty.TestPty.open();
        var master: ?std.posix.fd_t = pty.master;
        defer if (master) |fd| test_pty.closeTestFd(fd);
        defer test_pty.closeTestFd(pty.slave);
        var recorder: StderrRecorder = .{};
        var out_buffer: [64]u8 = undefined;
        var err_buffer: [512]u8 = undefined;
        var out: DepsWriter = .init(.{ .stdout_ctx = &recorder, .write_stdout = StderrRecorder.write }, .stdout, &out_buffer);
        var err: DepsWriter = .init(.{ .stderr_ctx = &recorder, .write_stderr = StderrRecorder.write }, .stderr, &err_buffer);
        // The watch never started, as when its last look came just before the hang-up.
        var watch: StdoutHangupWatch = .{ .stdout = pty.slave };
        var probe: McpKeptSignOutHangUp = .quietAfterStdout(&err, &out, &watch);

        try err.interface.print("{s}", .{line});
        try err.interface.flush();
        try std.testing.expectEqual(line.len, recorder.bytes);
        try std.testing.expect(!McpKeptSignOutHangUp.check(&probe));

        test_pty.closeTestFd(pty.master);
        master = null;
        // The flush gives the line up without an error, so only the check can tell.
        try err.interface.print("{s}", .{line});
        try err.interface.flush();
        try std.testing.expectEqual(line.len, recorder.bytes);
        try std.testing.expect(err.failure == null);
        try std.testing.expect(McpKeptSignOutHangUp.check(&probe));
    }

    // stdout's own write found the hang-up, before the watch's next look.
    {
        var recorder: StderrRecorder = .{};
        var out_buffer: [64]u8 = undefined;
        var err_buffer: [512]u8 = undefined;
        var out: DepsWriter = .init(.{ .write_stdout = writeStdoutHungUp }, .stdout, &out_buffer);
        var err: DepsWriter = .init(.{ .stderr_ctx = &recorder, .write_stderr = StderrRecorder.write }, .stderr, &err_buffer);
        var watch: StdoutHangupWatch = .{};
        var probe: McpKeptSignOutHangUp = .quietAfterStdout(&err, &out, &watch);
        try std.testing.expectError(error.WriteFailed, out.emit("listed\n"));
        try err.interface.print("{s}", .{line});
        try err.interface.flush();
        try std.testing.expectEqual(@as(usize, 0), recorder.bytes);
        try std.testing.expect(err.failure == null);
        try std.testing.expect(McpKeptSignOutHangUp.check(&probe));
    }
}

/// Streams through `deps`, so `login` shows its address while it waits.
const DepsWriter = struct {
    deps: RunDeps,
    stream: enum { stdout, stderr },
    interface: std.Io.Writer,
    /// The error the stream failed with, which `std.Io.Writer` cannot carry.
    failure: ?anyerror = null,
    /// The stream whose hang-up ends the command: once it hung up, this one
    /// drops what it is given, so nothing shows after the hang-up
    /// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
    quiet_after: ?*const DepsWriter = null,
    /// The command's stdout watch: once it sees the hang-up, this stream drops
    /// what it is given too, such as the error of a wait the hang-up ended
    /// before anything reached stdout.
    quiet_after_watch: ?*StdoutHangupWatch = null,

    /// Whether the stream failed because its terminal hung up, which the caller
    /// ends quietly, as `commandFailure` does.
    fn hungUp(self: *const DepsWriter) bool {
        const failure = self.failure orelse return false;
        return failure == error.TerminalHungUp;
    }

    /// Whether a write found this stream's terminal, or its partner's, hung up, as a hang-up probe check.
    /// A stream that went quiet because its partner or its stdout watch saw a hang-up counts too
    /// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
    fn hungUpProbe(ctx: *const anyopaque) bool {
        const self: *const DepsWriter = @ptrCast(@alignCast(ctx));
        return self.quietCause() != null or self.hungUp();
    }

    /// Why this stream gives up what it is given now without an error.
    const QuietCause = enum {
        partner_hung_up,
        watch_saw_hang_up,

        fn reason(self: QuietCause) []const u8 {
            return switch (self) {
                .partner_hung_up => "its terminal partner hung up",
                .watch_saw_hang_up => "stdout hung up",
            };
        }
    };

    /// The one rule for when `emit` drops a line without an error, which
    /// `hungUpProbe` also reads: a caller that asks the probe after a flush
    /// sees every hang-up that dropped its line.
    fn quietCause(self: *const DepsWriter) ?QuietCause {
        if (self.quiet_after) |other| if (other.hungUp()) return .partner_hung_up;
        if (self.quiet_after_watch) |watch| if (watch.hungUp()) return .watch_saw_hang_up;
        return null;
    }

    fn init(deps: RunDeps, stream: @FieldType(DepsWriter, "stream"), buffer: []u8) DepsWriter {
        return .{ .deps = deps, .stream = stream, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn emit(self: *DepsWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        if (self.quietCause()) |cause| {
            debug_trace.logf("cli", "dropped {d} bytes of {s}: {s}", .{ bytes.len, @tagName(self.stream), cause.reason() });
            return;
        }
        const written = switch (self.stream) {
            .stdout => writeStdout(self.deps, bytes),
            .stderr => writeStderr(self.deps, bytes),
        };
        written catch |err| {
            if (!self.hungUp()) self.failure = err;
            return error.WriteFailed;
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *DepsWriter = @alignCast(@fieldParentPtr("interface", w));
        // A stream that failed drops what it could not write, so the next write starts from an empty buffer.
        const buffered = w.buffered();
        w.end = 0;
        try self.emit(buffered);
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.emit(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.emit(last);
        return n + last.len * splat;
    }
};

fn writeStdoutHungUp(_: ?*anyopaque, _: []const u8) anyerror!void {
    return error.TerminalHungUp;
}

fn writeStdoutBrokenPipe(_: ?*anyopaque, _: []const u8) anyerror!void {
    return error.BrokenPipe;
}

const StderrRecorder = struct {
    bytes: usize = 0,

    fn write(ctx: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *StderrRecorder = @ptrCast(@alignCast(ctx.?));
        self.bytes += bytes.len;
    }
};

test "a deps writer drops its bytes once the stream it is quiet after hung up" {
    var recorder: StderrRecorder = .{};
    var out_buffer: [64]u8 = undefined;
    var err_buffer: [64]u8 = undefined;
    var out: DepsWriter = .init(.{ .write_stdout = writeStdoutHungUp, .stderr_ctx = &recorder, .write_stderr = StderrRecorder.write }, .stdout, &out_buffer);
    var err: DepsWriter = .init(.{ .write_stdout = writeStdoutHungUp, .stderr_ctx = &recorder, .write_stderr = StderrRecorder.write }, .stderr, &err_buffer);
    err.quiet_after = &out;

    try err.emit("before");
    try std.testing.expectEqual(@as(usize, 6), recorder.bytes);
    try std.testing.expectError(error.WriteFailed, out.emit("listing"));
    try err.emit("fx mcp: something went wrong\n");
    try std.testing.expectEqual(@as(usize, 6), recorder.bytes);
    try std.testing.expect(err.failure == null);
}

test "a deps writer drops its bytes once its stdout watch sees the hang-up, before stdout was written" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    var master: ?std.posix.fd_t = pty.master;
    defer if (master) |fd| test_pty.closeTestFd(fd);
    defer test_pty.closeTestFd(pty.slave);
    var recorder: StderrRecorder = .{};
    var err_buffer: [64]u8 = undefined;
    var err: DepsWriter = .init(.{ .stderr_ctx = &recorder, .write_stderr = StderrRecorder.write }, .stderr, &err_buffer);
    // The watch never started, as when its last look came just before the hang-up.
    var watch: StdoutHangupWatch = .{ .stdout = pty.slave };
    err.quiet_after_watch = &watch;

    try err.emit("before");
    try std.testing.expectEqual(@as(usize, 6), recorder.bytes);
    test_pty.closeTestFd(pty.master);
    master = null;
    try err.emit("fx mcp: something went wrong\n");
    try std.testing.expectEqual(@as(usize, 6), recorder.bytes);
    try std.testing.expect(err.failure == null);
}

test "a sign-in failure ends quietly once stdout hung up, and keeps its error before" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    var master: ?std.posix.fd_t = pty.master;
    defer if (master) |fd| test_pty.closeTestFd(fd);
    defer test_pty.closeTestFd(pty.slave);
    var watch: StdoutHangupWatch = .{ .stdout = pty.slave };
    try std.testing.expectEqual(error.TeamRequestFailed, signInFailure(&watch, error.TeamRequestFailed));

    test_pty.closeTestFd(pty.master);
    master = null;
    // A request the watch cancelled, or one that failed just after the
    // hang-up, before the watch looked again.
    try std.testing.expectEqual(error.TerminalHungUp, signInFailure(&watch, error.Cancelled));
    try std.testing.expectEqual(error.TerminalHungUp, signInFailure(&watch, error.ChatGptOAuthRequestFailed));
    // A gone stream keeps its own error.
    try std.testing.expectEqual(error.OutputReaderGone, signInFailure(&watch, error.OutputReaderGone));
}

test "a deps writer still writes its stream when the stream it is quiet after failed with a broken pipe" {
    var recorder: StderrRecorder = .{};
    var out_buffer: [64]u8 = undefined;
    var err_buffer: [64]u8 = undefined;
    const deps: RunDeps = .{ .write_stdout = writeStdoutBrokenPipe, .stderr_ctx = &recorder, .write_stderr = StderrRecorder.write };
    var out: DepsWriter = .init(deps, .stdout, &out_buffer);
    var err: DepsWriter = .init(deps, .stderr, &err_buffer);
    err.quiet_after = &out;

    try std.testing.expectError(error.WriteFailed, out.emit("listing"));
    const message = "fx mcp: something went wrong\n";
    try err.emit(message);
    try std.testing.expectEqual(message.len, recorder.bytes);
    try std.testing.expect(err.failure == null);
}

/// Keeps every byte written to it.
const StderrCapture = struct {
    out: std.Io.Writer.Allocating,

    fn write(ctx: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *StderrCapture = @ptrCast(@alignCast(ctx.?));
        try self.out.writer.writeAll(bytes);
    }
};

fn loadHookSettingsDenied(_: Allocator, _: []const u8) anyerror!config_runtime.DetailedSettings {
    return error.AccessDenied;
}

test "fx hook says in words why it could not read the settings" {
    var capture: StderrCapture = .{ .out = .init(std.testing.allocator) };
    defer capture.out.deinit();
    const deps: RunDeps = .{ .stderr_ctx = &capture, .write_stderr = StderrCapture.write, .load_hook_settings = loadHookSettingsDenied };
    const rest = [_][:0]const u8{"list"};
    const result = try runTopLevelHook(std.testing.allocator, &rest, undefined, deps);
    try std.testing.expect(result == .handled_failure);
    try std.testing.expectEqualStrings("fx hook: could not read settings: access was denied\n", capture.out.written());
}

test "a deps writer whose terminal hung up keeps the hang-up for its caller" {
    var buffer: [64]u8 = undefined;
    var writer: DepsWriter = .init(.{ .write_stdout = writeStdoutHungUp }, .stdout, &buffer);
    try std.testing.expectError(error.WriteFailed, writer.emit("hello"));
    try std.testing.expect(writer.hungUp());
}

test "a deps writer whose pipe broke is not a hang-up" {
    var buffer: [64]u8 = undefined;
    var writer: DepsWriter = .init(.{ .write_stdout = writeStdoutBrokenPipe }, .stdout, &buffer);
    try std.testing.expectError(error.WriteFailed, writer.emit("hello"));
    try std.testing.expect(!writer.hungUp());
}

/// Counts the bytes it is given, then fails every write as a broken pipe.
const BytesSeenBrokenPipe = struct {
    bytes: usize = 0,

    fn write(ctx: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *BytesSeenBrokenPipe = @ptrCast(@alignCast(ctx.?));
        self.bytes += bytes.len;
        return error.BrokenPipe;
    }
};

test "a stdout deps writer whose flush failed keeps no bytes, so its next flush writes only new bytes" {
    var seen: BytesSeenBrokenPipe = .{};
    var out_buffer: [64]u8 = undefined;
    const deps: RunDeps = .{ .stdout_ctx = &seen, .write_stdout = BytesSeenBrokenPipe.write };
    var out: DepsWriter = .init(deps, .stdout, &out_buffer);

    try out.interface.writeAll("hello");
    try std.testing.expectError(error.WriteFailed, out.interface.flush());
    try std.testing.expectEqual(@as(usize, 5), seen.bytes);
    try std.testing.expectEqual(@as(usize, 0), out.interface.buffered().len);

    try out.interface.writeAll("again");
    try std.testing.expectError(error.WriteFailed, out.interface.flush());
    try std.testing.expectEqual(@as(usize, 10), seen.bytes);
}

var deps_writer_calls: usize = 0;

fn writeStdoutHangUpThenBrokenPipe(_: ?*anyopaque, _: []const u8) anyerror!void {
    deps_writer_calls += 1;
    if (deps_writer_calls == 1) return error.TerminalHungUp;
    return error.BrokenPipe;
}

test "a deps writer keeps a hang-up when a later write breaks" {
    deps_writer_calls = 0;
    var buffer: [64]u8 = undefined;
    var writer: DepsWriter = .init(.{ .write_stdout = writeStdoutHangUpThenBrokenPipe }, .stdout, &buffer);
    try std.testing.expectError(error.WriteFailed, writer.emit("hello"));
    try std.testing.expectError(error.WriteFailed, writer.emit("again"));
    try std.testing.expectEqual(@as(usize, 2), deps_writer_calls);
    try std.testing.expect(writer.hungUp());
}

test "a stderr deps writer whose quiet_after partner hung up reports the hang-up to its caller" {
    var recorder: StderrRecorder = .{};
    var out_buffer: [64]u8 = undefined;
    var err_buffer: [64]u8 = undefined;
    const deps: RunDeps = .{ .write_stdout = writeStdoutHungUp, .stderr_ctx = &recorder, .write_stderr = StderrRecorder.write };
    var out: DepsWriter = .init(deps, .stdout, &out_buffer);
    var err: DepsWriter = .init(deps, .stderr, &err_buffer);
    err.quiet_after = &out;

    try std.testing.expectError(error.WriteFailed, out.emit("listing"));
    try std.testing.expect(!err.hungUp());
    try std.testing.expect(DepsWriter.hungUpProbe(&err));
    try err.emit("fx mcp: something went wrong\n");
    try std.testing.expectEqual(@as(usize, 0), recorder.bytes);
    try std.testing.expect(DepsWriter.hungUpProbe(&err));
}

test "a stderr deps writer that went quiet because the stdout watch saw a hang-up reports the hang-up to its caller" {
    var recorder: StderrRecorder = .{};
    var err_buffer: [64]u8 = undefined;
    var err: DepsWriter = .init(.{ .stderr_ctx = &recorder, .write_stderr = StderrRecorder.write }, .stderr, &err_buffer);
    // The test runner's stdout is a pipe, never a terminal that hung up.
    var watch: StdoutHangupWatch = .{};
    err.quiet_after_watch = &watch;
    try std.testing.expect(!DepsWriter.hungUpProbe(&err));

    watch.hung_up.store(true, .seq_cst);
    try err.emit("fx mcp: something went wrong\n");
    try std.testing.expectEqual(@as(usize, 0), recorder.bytes);
    try std.testing.expect(DepsWriter.hungUpProbe(&err));
}

test "a stderr deps writer whose partner broke with a broken pipe does not report a hang-up" {
    var recorder: StderrRecorder = .{};
    var out_buffer: [64]u8 = undefined;
    var err_buffer: [64]u8 = undefined;
    const deps: RunDeps = .{ .write_stdout = writeStdoutBrokenPipe, .stderr_ctx = &recorder, .write_stderr = StderrRecorder.write };
    var out: DepsWriter = .init(deps, .stdout, &out_buffer);
    var err: DepsWriter = .init(deps, .stderr, &err_buffer);
    err.quiet_after = &out;

    try std.testing.expectError(error.WriteFailed, out.emit("listing"));
    try std.testing.expect(!DepsWriter.hungUpProbe(&err));
}

fn writeMcpProfileWarningIfPresent(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
) !void {
    const diagnostic = try cfg.inspect_mcp_profile_config(alloc);
    const warning = switch (diagnostic) {
        .warning => |value| value,
        .clear, .failed => return,
    };
    try writeMcpProfileWarning(alloc, deps, warning);
}

fn writeMcpProfileWarning(
    alloc: Allocator,
    deps: RunDeps,
    warning: mcp_contract.ProfileConfigWarning,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.print(
        "fx: {s}/mcp.json warning: {s}",
        .{ profile_paths.displayRoot(), @tagName(warning.cause) },
    );
    if (warning.key()) |key| {
        var encoded = try text_utils.encodeTerminalSafe(alloc, key, 128);
        defer encoded.deinit(alloc);
        try out.writer.print(" key={s}", .{encoded.bytes});
    }
    try out.writer.print(
        " additional_matches={d}\n",
        .{warning.additional_matches},
    );
    try writeStderr(deps, out.written());
}

fn writeUsageOrJsonError(
    alloc: Allocator,
    command_catalog: CommandCatalog,
    deps: RunDeps,
    usage_kind: TopLevelKind,
    output_kind: []const u8,
    err: anyerror,
    args: anytype,
) !void {
    if (argsContainJson(usage_kind, args)) {
        if (try flagProblem(alloc, usage_kind, args)) |problem| {
            defer alloc.free(problem);
            return writeJsonCommandFailure(alloc, deps, output_kind, err, problem);
        }
        try writeCommandFailure(alloc, deps, output_kind, err, .json);
    } else {
        try writeFlagFailure(alloc, deps, usage_kind, args);
        try writeTopLevelUsage(command_catalog, deps, usage_kind);
    }
}

/// The options a command's parser reads through `cli_flags`, so a usage
/// error can say which flag was wrong. Commands with their own parser are
/// absent.
fn parsedOptions(kind: TopLevelKind) ?command_specs.PackedOptionList {
    return switch (kind) {
        .status, .models, .permissions, .credits, .theme => builtin_commands.json_only_options,
        .doctor => builtin_commands.doctor_options,
        .slack => command_specs.packed_slack_options,
        .sessions => builtin_commands.sessions_options,
        .login => builtin_commands.login_options,
        .logout => builtin_commands.google_logout_options,
        .usage => builtin_commands.usage_options,
        .upgrade => builtin_commands.upgrade_options,
        .workspace => builtin_commands.workspace_options,
        .hook => if (comptime experiment_build.included) builtin_commands.hook_parse_options else null,
        .config => builtin_commands.config_parse_options,
        .session => builtin_commands.session_options,
        .acp => builtin_commands.acp_options,
        .pr, .issue => builtin_commands.pr_options,
        else => null,
    };
}

/// Writes `fx <command>: <problem>` when `flagProblem` finds one.
fn writeFlagFailure(alloc: Allocator, deps: RunDeps, kind: TopLevelKind, args: anytype) !void {
    const problem = try flagProblem(alloc, kind, args) orelse return;
    defer alloc.free(problem);
    try writeStderrLine(alloc, deps, "fx {s}: ", @tagName(kind));
    try writeStderr(deps, problem);
    try writeStderr(deps, "\n");
}

/// What is wrong with the flags in `args`: a malformed flag, or a value
/// outside the range its placeholder names, such as `--limit <1-100>`.
/// Null when the flags are fine. The caller frees the result.
fn flagProblem(alloc: Allocator, kind: TopLevelKind, args: anytype) !?[]u8 {
    const docs = parsedOptions(kind) orelse return null;
    const parser = commandParser(kind, docs, args);
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    if (cli_flags.failureOf(parser)) |failure| {
        try failure.write(&writer.writer);
        switch (kind) {
            .acp, .pr, .issue => try flag_placement.writeLaunchFlagHint(&writer.writer, @tagName(kind), failure),
            else => {},
        }
    } else if (!try cli_flags.writeRangeFailure(&writer.writer, parser)) {
        return null;
    }
    return try writer.toOwnedSlice();
}

test "a doctor usage error names the flag that is wrong, not --fix" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{ "--fix", "--bogus" };
    const problem = (try flagProblem(alloc, .doctor, @as([]const [:0]const u8, &args))).?;
    defer alloc.free(problem);
    try std.testing.expect(std.mem.find(u8, problem, "--bogus") != null);
    try std.testing.expect(std.mem.find(u8, problem, "--fix") == null);
}

fn writeUsageCommandFailure(
    alloc: Allocator,
    deps: RunDeps,
    err: anyerror,
    format: output_contracts.OutputFormat,
) !void {
    const message = usageFailureMessage(err);
    if (format == .json) {
        return writeJsonCommandFailure(
            alloc,
            deps,
            "usage",
            err,
            message,
        );
    }
    try writeStderr(deps, "fx usage: ");
    try writeStderr(deps, message);
    try writeStderr(deps, "\n");
}

fn usageFailureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.HomeNotSet => io_mod.no_home_dir_reason,
        error.DurablePathUnsafe,
        error.PrivateStatePermissionsUnsupported,
        => "the ~/.fx folder is unsafe",
        else => "couldn't load the fx profile",
    };
}

fn writeWorkspaceCommandError(
    alloc: Allocator,
    command_catalog: CommandCatalog,
    deps: RunDeps,
    args: []const [:0]const u8,
    err: anyerror,
) !void {
    if (!argsContainJson(.workspace, args)) {
        if (output_contracts.workspaceErrorMessage(err)) |message| {
            try writeStderr(deps, "fx workspace: ");
            try writeStderr(deps, message);
            try writeStderr(deps, "\n");
            return;
        }
        try writeFlagFailure(alloc, deps, .workspace, args);
        try writeTopLevelUsage(command_catalog, deps, .workspace);
        return;
    }

    const message = output_contracts.workspaceErrorMessage(err) orelse "invalid arguments";
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"kind\":\"workspace\",\"error\":");
    try text_utils.writeJsonCompact(message, &out.writer);
    try out.writer.writeAll(",\"code\":");
    try text_utils.writeJsonCompact(@errorName(err), &out.writer);
    try out.writer.writeByte('}');
    try writeJsonLine(deps, out.writer.buffered());
}

fn writeWorkspaceIndeterminateError(
    alloc: Allocator,
    deps: RunDeps,
    args: []const [:0]const u8,
    reconciliation: workspace_commands.Reconciliation,
) !void {
    const message = switch (reconciliation) {
        .intended => "settings durability is uncertain; reloaded settings match the requested update",
        .previous => "settings durability is uncertain; reloaded settings match the previous state, so the update was not applied",
        .unconfirmed => "settings durability is uncertain; reloaded settings match neither the requested nor previous state",
    };
    if (!argsContainJson(.workspace, args)) {
        try writeStderr(deps, "fx workspace: ");
        try writeStderr(deps, message);
        try writeStderr(deps, "\n");
        return;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"kind\":\"workspace\",\"error\":");
    try text_utils.writeJsonCompact(message, &out.writer);
    try out.writer.writeAll(",\"code\":\"SettingsCommitIndeterminate\"}");
    try writeJsonLine(deps, out.writer.buffered());
}

fn argsContainJson(kind: TopLevelKind, args: []const [:0]const u8) bool {
    const docs = parsedOptions(kind) orelse return false;
    return cli_flags.hasJsonFlag(commandParser(kind, docs, args));
}

/// The parser a command reads its words with, so a usage error reports what
/// that parser hit. `fx session`, `fx config`, and `fx theme` take operands
/// that may start with a dash, such as an ID, `-5`, or a theme named `-dark`.
fn commandParser(kind: TopLevelKind, docs: command_specs.PackedOptionList, args: []const [:0]const u8) cli_flags.Parser {
    return switch (kind) {
        .session, .config, .theme => .initDashOperands(docs, args),
        else => .init(docs, args),
    };
}

test "argsContainJson uses cli_flags and skips flag values and operands after --" {
    try std.testing.expect(!argsContainJson(.upgrade, &.{ "--channel", "--json" }));
    try std.testing.expect(argsContainJson(.upgrade, &.{ "--channel", "dev", "--json" }));
    try std.testing.expect(!argsContainJson(.upgrade, &.{ "--", "--json" }));
    try std.testing.expect(!argsContainJson(.sessions, &.{ "--cursor", "--json" }));
    try std.testing.expect(argsContainJson(.config, &.{ "list", "--json" }));
    try std.testing.expect(!argsContainJson(.config, &.{ "set", "model", "--", "--json" }));
}

fn workflowLanguagePlaceholder() types.ConversationLanguage {
    return types.ConversationLanguage.default();
}

/// The session modes `fx status` reports, so a client can show the mode
/// choice before an ACP session exists. Null for a registry without modes.
fn statusModes(registry: mode_registry.Registry, permission_mode: types.PermissionMode) ?output_contracts.StatusSnapshot.SessionModes {
    if (registry.modes.len == 0) return null;
    return .{ .current = registry.startingModeId(permission_mode), .all = registry.modes };
}

test "status reports the mode a new session starts in" {
    const modes = [_]mode_registry.ModeSpec{
        .{ .id = "auto", .name = "Auto", .permission_mode = .auto },
        .{ .id = "ask", .name = "Ask", .permission_mode = .ask },
        .{ .id = "full-access", .name = "Full access", .permission_mode = .yolo },
    };
    const registry = mode_registry.Registry{ .default_mode_id = "auto", .modes = modes[0..] };

    const full = statusModes(registry, .yolo) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("full-access", full.current);
    try std.testing.expectEqual(@as(usize, 3), full.all.len);
    try std.testing.expectEqualStrings("ask", statusModes(registry, .ask).?.current);
    try std.testing.expect(statusModes(.{ .default_mode_id = "surface" }, .auto) == null);
}

fn permissionModeForSnapshot(mode: anytype) types.PermissionMode {
    return switch (mode) {
        .ask => .ask,
        .auto => .auto,
        .yolo => .yolo,
    };
}

fn permissionModeLabel(mode: anytype) []const u8 {
    return switch (mode) {
        .ask => "ask",
        .auto => "auto",
        .yolo => "yolo",
    };
}

fn permissionRulesForSnapshot(alloc: Allocator, active_rules: anytype) !types.PermissionRuleSet {
    if (active_rules.rules.len == 0) return .{};
    const rules = try alloc.alloc(types.PermissionRule, active_rules.rules.len);
    for (active_rules.rules, 0..) |rule, i| {
        rules[i] = .{
            .permission = rule.permission,
            .pattern = rule.pattern,
            .action = switch (rule.action) {
                .allow => .allow,
                .ask => .ask,
                .deny => .deny,
            },
            .inherited = rule.inherited,
        };
    }
    return .{ .rules = rules };
}

/// One detail per id when the provider described its models, by the same capability merge a
/// session uses for its effort and speed options; Ultrafast follows `model_capabilities.ultrafastSupported`. Empty when
/// there are no entries. Names borrow from `entries`. Caller frees the returned slice.
fn modelDetails(
    alloc: Allocator,
    ids: []const []const u8,
    entries: []const model_catalog.ModelCatalogEntry,
    bundle: provider_set.Bundle,
    provider: model_provider.ProviderId,
) ![]const output_contracts.ModelDetail {
    if (entries.len == 0) return &.{};
    const details = try alloc.alloc(output_contracts.ModelDetail, ids.len);
    for (ids, details) |id, *detail| {
        const entry = for (entries) |candidate| {
            if (std.mem.eql(u8, candidate.id, id)) break candidate;
        } else null;
        const capabilities = model_capabilities.mergeCapabilities(
            bundle.fallbackModelCapabilities(id),
            if (entry) |found| model_catalog_metadata.fromCatalogEntry(found) else null,
        );
        detail.* = .{
            .name = if (entry) |found| found.name else null,
            .efforts = capabilities.reasoning_efforts,
            .fast = capabilities.supports_fast_mode,
            .ultrafast = model_capabilities.ultrafastSupported(capabilities, provider, id),
        };
    }
    return details;
}

/// What `fx models` says when it could not load the catalog. A connection fx
/// could not make is named as one. The caller owns the text.
fn modelListFailureMessage(alloc: Allocator, failure: model_catalog.Failure, provider: model_provider.ProviderId) Allocator.Error![]u8 {
    if (failure.category == .transport) {
        if (provider == .gateway) if (gateway_endpoint.baseUrl()) |base| if (gateway_endpoint.unreachableText(base)) |text| {
            return alloc.print("could not list models: {s}", .{text});
        };
        return alloc.print(
            "could not list models: couldn't connect to {s}; check your network connection or firewall",
            .{model_catalog.serviceName(provider)},
        );
    }
    return alloc.print("could not list models: {s}", .{catalogFailureDetail(failure)});
}

fn catalogFailureDetail(failure: model_catalog.Failure) []const u8 {
    return switch (failure.category) {
        .authentication => "AuthenticationRejected",
        .cancellation => "the request was cancelled",
        .malformed_response => "MalformedResponse",
        .resource_exhausted => "OutOfMemory",
        .rate_limited, .gateway_unavailable, .transport, .http_status, .runtime => "Unavailable",
    };
}

fn writeCommandFailure(
    alloc: Allocator,
    deps: RunDeps,
    kind: []const u8,
    err: anyerror,
    format: output_contracts.OutputFormat,
) !void {
    if (format != .json) return err;
    const message = commandFailureMessage(err) orelse return err;
    return writeJsonCommandFailure(alloc, deps, kind, err, message);
}

fn writeJsonCommandFailure(
    alloc: Allocator,
    deps: RunDeps,
    kind: []const u8,
    err: anyerror,
    message: []const u8,
) !void {
    return writeJsonCommandFailureCode(
        alloc,
        deps,
        kind,
        @errorName(err),
        message,
    );
}

fn writeJsonCommandFailureCode(
    alloc: Allocator,
    deps: RunDeps,
    kind: []const u8,
    code: []const u8,
    message: []const u8,
) !void {
    const json = try (output_contracts.CommandFailureSnapshot{
        .kind = kind,
        .message = message,
        .code = code,
    }).renderJson(alloc);
    defer alloc.free(json);
    try writeJsonLine(deps, json);
}

/// How `fx sessions` prints for a person: in color and fitted to the window
/// when it writes to a terminal that takes color, with ages counted from
/// now. A pipe, `NO_COLOR`, or `TERM=dumb` gets plain text with whole titles,
/// and output a test captures is plain, so it reads the same everywhere.
fn sessionListStyle(deps: RunDeps) output_contracts.ListStyle {
    const styled = deps.write_stdout == &writeRealStdout and
        terminal_env.stdoutIsTerminal() and
        !terminal_env.colorDisabled();
    return .{
        .color = styled,
        .columns = if (styled) terminal_env.stdoutColumns() else null,
        .now_ms = io_mod.milliTimestamp(),
        .home = io_mod.homeDir(),
    };
}

fn writeSessionList(
    alloc: Allocator,
    deps: RunDeps,
    page: session_store.SessionListPage,
    opts: SessionListOptions,
) !RunResult {
    var next_cursor_buf: [session_store.list_cursor_max_bytes]u8 = undefined;
    const next_cursor = if (page.has_more and page.summaries.items.len > 0)
        try session_store.formatListCursor(&next_cursor_buf, .{
            .updated_at_ms = page.summaries.items[page.summaries.items.len - 1].updated_at_ms,
            .id = page.summaries.items[page.summaries.items.len - 1].id,
        })
    else
        null;

    const text = try (output_contracts.SessionListSnapshot{
        .sessions = page.summaries.items,
        .has_more = page.has_more,
        .next_cursor = next_cursor,
        .skipped_invalid = page.skipped_invalid,
        .all_workspaces = opts.scope == .all_workspaces,
        .style = sessionListStyle(deps),
    }).render(alloc, opts.format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, opts.format);
    return .handled_success;
}

fn writeSessionSummary(
    alloc: Allocator,
    deps: RunDeps,
    summary: session_store.SessionSummary,
    format: output_contracts.OutputFormat,
) !RunResult {
    const text = try (output_contracts.SessionSummarySnapshot{ .summary = summary }).render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
    return .handled_success;
}

fn writeSessionDetail(
    alloc: Allocator,
    deps: RunDeps,
    state: session_codec.DurableSessionState,
    format: output_contracts.OutputFormat,
    tail: ?usize,
    address: ?[]const u8,
) !RunResult {
    const text = try (output_contracts.SessionDetailSnapshot{ .state = state, .tail = tail, .address = address }).render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
    return .handled_success;
}

fn writeSessionRecovery(
    alloc: Allocator,
    deps: RunDeps,
    result: session_store.SessionRecoveryResult,
    format: output_contracts.OutputFormat,
) !RunResult {
    const text = try (output_contracts.SessionRecoverySnapshot{ .result = result }).render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
    return if (result.status == .recovered) .handled_success else .handled_failure;
}

fn writeSessionFork(
    alloc: Allocator,
    deps: RunDeps,
    result: session_store.SessionForkResult,
    format: output_contracts.OutputFormat,
) !RunResult {
    const text = try (output_contracts.SessionForkSnapshot{ .result = result }).render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
    return .handled_success;
}

/// `fx sessions` on v2: the page v1 shows, from the v2 catalog.
fn runSessionList(alloc: Allocator, deps: RunDeps, opts: SessionListOptions) !RunResult {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), opts.format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    const scope: ?[]const u8 = switch (opts.scope) {
        .current_workspace => workspace_root,
        .all_workspaces => null,
    };
    var page = session_adapter.listPage(&store, alloc, scope, opts.continuation, opts.limit) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), opts.format);
        return .handled_failure;
    };
    defer page.deinit(alloc);
    return writeSessionList(alloc, deps, page, opts);
}

/// `fx sessions --live`: the sessions an fx process has open now, with
/// their subagents (`session_adapter.listLive`). Reads every session in the
/// scope and writes none.
fn runLiveSessionList(alloc: Allocator, deps: RunDeps, opts: SessionListOptions) !RunResult {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), opts.format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    const scope: ?[]const u8 = switch (opts.scope) {
        .current_workspace => workspace_root,
        .all_workspaces => null,
    };
    var list = session_adapter.listLive(&store, alloc, scope) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), opts.format);
        return .handled_failure;
    };
    defer list.deinit();
    const text = try renderLiveSessionList(
        alloc,
        list.sessions,
        scope,
        opts.scope == .all_workspaces,
        sessionListStyle(deps),
        opts.format,
    );
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, opts.format);
    return .handled_success;
}

/// Renders `fx sessions --live` from `base`, enriching with a read-only
/// intercom scan when `walkie_talkie` is active. Caller owns the returned slice.
fn renderLiveSessionList(
    alloc: Allocator,
    base: []const session_store.LiveSession,
    workspace_filter: ?[]const u8,
    all_workspaces: bool,
    style: output_contracts.ListStyle,
    format: output_contracts.OutputFormat,
) ![]u8 {
    if (comptime experiment_build.native and intercom.supported) {
        if (experiments.on(.walkie_talkie)) {
            const parent = profile_paths.fxHomeParent() orelse io_mod.homeDir();
            var scope_buf: [intercom.max_scope_bytes]u8 = undefined;
            const scope_id = intercom.scopeId(&scope_buf);
            var host_buf: [intercom.max_host_bytes]u8 = undefined;
            const host_name = intercom.hostName(&host_buf);
            return renderLiveSessionListWithIntercom(
                alloc,
                io_mod.getIo(),
                base,
                workspace_filter,
                all_workspaces,
                style,
                format,
                if (parent) |p| profile_paths.rootParent(p) else null,
                profile_paths.rootName(),
                scope_id,
                host_name,
            );
        }
    }
    return (output_contracts.LiveSessionListSnapshot{
        .sessions = base,
        .all_workspaces = all_workspaces,
        .style = style,
    }).render(alloc, format);
}

fn openIntercomScopeReadOnly(io: std.Io, parent_path: []const u8, root_name: []const u8, scope_id: []const u8) !?std.Io.Dir {
    if (!std.Io.Dir.path.isAbsolute(parent_path)) return error.InvalidPath;
    const parent_dir = std.Io.Dir.openDirAbsolute(io, parent_path, .{ .iterate = true }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => err,
    };
    defer parent_dir.close(io);
    const root = intercom.openPrivateDirAt(parent_dir, root_name) catch |err| return switch (err) {
        error.FileNotFound => null,
        else => err,
    };
    defer root.close(io);
    return intercom.openScopeFolderReadOnly(io, root, scope_id);
}

fn renderLiveSessionListWithIntercom(
    alloc: Allocator,
    io: std.Io,
    base: []const session_store.LiveSession,
    workspace_filter: ?[]const u8,
    all_workspaces: bool,
    style: output_contracts.ListStyle,
    format: output_contracts.OutputFormat,
    parent_path: ?[]const u8,
    root_name: []const u8,
    scope_id: ?[]const u8,
    host_name: []const u8,
) ![]u8 {
    var scope_dir: ?std.Io.Dir = null;
    if (parent_path) |parent| if (scope_id) |sid| {
        scope_dir = openIntercomScopeReadOnly(io, parent, root_name, sid) catch |err| blk: {
            debug_trace.logf("intercom", "event=live_scan_skipped err={s}", .{@errorName(err)});
            break :blk null;
        };
    };
    defer if (scope_dir) |dir| dir.close(io);

    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const merged = if (scope_dir) |dir| blk: {
        var scanned = intercom.scan(alloc, io, dir, .{
            .host = host_name,
            .prune_stale = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("intercom", "event=live_scan_failed err={s}", .{@errorName(err)});
                break :blk try mergeLiveSessionsWithContacts(arena, base, &.{}, workspace_filter);
            },
        };
        defer scanned.deinit();
        break :blk try mergeLiveSessionsWithContacts(arena, base, scanned.found, workspace_filter);
    } else try mergeLiveSessionsWithContacts(arena, base, &.{}, workspace_filter);

    return (output_contracts.LiveSessionListSnapshot{
        .sessions = merged.sessions,
        .intercom = merged.intercom,
        .show_intercom = true,
        .all_workspaces = all_workspaces,
        .style = style,
    }).render(alloc, format);
}

const MergedLiveSessions = struct {
    sessions: []const session_store.LiveSession,
    intercom: []const output_contracts.LiveIntercom,
};

fn contactNewerFirst(_: void, a: intercom.Contact, b: intercom.Contact) bool {
    const a_ms = @max(a.activity_ms, a.started_ms);
    const b_ms = @max(b.activity_ms, b.started_ms);
    if (a_ms != b_ms) return a_ms > b_ms;
    return std.mem.lessThan(u8, a.id, b.id);
}

fn canonicalContactMode(raw: []const u8) ?[]const u8 {
    const mode = output_contracts.parseWirePermissionMode(raw) orelse return null;
    return mode.label();
}

/// Unions `base` (from `session_adapter.listLive`) with live local-host
/// intercom `contacts`, deduplicating by session id, filtering unsaved contacts
/// to `workspace_filter` when set, and assigning deterministic handles
/// disambiguated across `base` and all scanned valid contacts before applying
/// `workspace_filter`. Copies live in `arena`; entries from `base` continue to
/// borrow their slices from `base`.
fn mergeLiveSessionsWithContacts(
    arena: Allocator,
    base: []const session_store.LiveSession,
    contacts: []const intercom.Contact,
    workspace_filter: ?[]const u8,
) Allocator.Error!MergedLiveSessions {
    var contact_by_id: collections.StringArrayMap(intercom.Contact) = .empty;
    for (contacts) |entry| {
        if (!intercom.validId(entry.id)) continue;
        if (!contact_by_id.contains(entry.id)) {
            try contact_by_id.put(arena, entry.id, entry);
        }
    }

    var seen_ids: collections.StringArrayMap(void) = .empty;
    var sessions: std.ArrayList(session_store.LiveSession) = .empty;
    var meta: std.ArrayList(output_contracts.LiveIntercom) = .empty;

    for (base) |entry| {
        if (seen_ids.contains(entry.summary.id)) continue;
        try seen_ids.put(arena, entry.summary.id, {});
        try sessions.append(arena, entry);
        if (contact_by_id.get(entry.summary.id)) |matched| {
            try meta.append(arena, .{
                .permission_mode = canonicalContactMode(matched.mode),
                .reachable = true,
            });
        } else {
            try meta.append(arena, .{
                .reachable = false,
            });
        }
    }

    var extra: std.ArrayList(intercom.Contact) = .empty;
    for (contact_by_id.values()) |entry| {
        if (seen_ids.contains(entry.id)) continue;
        if (workspace_filter) |root| if (!std.mem.eql(u8, entry.folder, root)) continue;
        try seen_ids.put(arena, entry.id, {});
        try extra.append(arena, entry);
    }
    sort_utils.sort(intercom.Contact, extra.items, {}, contactNewerFirst);

    for (extra.items) |entry| {
        const id_copy = try arena.dupe(u8, entry.id);
        const folder_copy = try arena.dupe(u8, entry.folder);
        const title_copy: ?[]u8 = if (entry.title.len > 0) try arena.dupe(u8, entry.title) else null;
        try sessions.append(arena, .{
            .summary = .{
                .id = id_copy,
                .workspace_root = folder_copy,
                .title = title_copy,
                .created_at_ms = entry.started_ms,
                .updated_at_ms = @max(entry.activity_ms, entry.started_ms),
                .conversation_language = types.ConversationLanguage.default(),
                .history_len = 0,
            },
            .saved_model = null,
            .state = switch (entry.state) {
                .working => .working,
                .idle => .idle,
            },
            .agents = &.{},
            .pid = if (entry.pid > 0) @as(i64, entry.pid) else null,
        });
        try meta.append(arena, .{
            .permission_mode = canonicalContactMode(entry.mode),
            .reachable = true,
        });
    }

    var base_counts: collections.StringArrayMap(usize) = .empty;
    const base_handles = try arena.alloc(?[]const u8, sessions.items.len);
    for (sessions.items, 0..) |entry, i| {
        var buf: [intercom.max_handle_bytes]u8 = undefined;
        if (intercom.formatHandle(entry.summary.id, false, &buf)) |raw_handle| {
            const duped = try arena.dupe(u8, raw_handle);
            base_handles[i] = duped;
            const gop = try base_counts.getOrPut(arena, duped);
            if (gop.found_existing) gop.value_ptr.* += 1 else gop.value_ptr.* = 1;
        } else {
            base_handles[i] = null;
        }
    }
    // Count filtered-out local-host contacts too so handles stay disambiguated
    // against the full scope that `fx session send` resolves over.
    for (contact_by_id.values()) |entry| {
        if (seen_ids.contains(entry.id)) continue;
        var buf: [intercom.max_handle_bytes]u8 = undefined;
        if (intercom.formatHandle(entry.id, false, &buf)) |raw_handle| {
            if (base_counts.getPtr(raw_handle)) |count| count.* += 1;
        }
    }
    for (sessions.items, 0..) |entry, i| {
        const base_handle = base_handles[i] orelse continue;
        if ((base_counts.get(base_handle) orelse 0) <= 1) {
            meta.items[i].handle = base_handle;
        } else {
            var buf: [intercom.max_handle_bytes]u8 = undefined;
            if (intercom.formatHandle(entry.summary.id, true, &buf)) |full_handle| {
                meta.items[i].handle = try arena.dupe(u8, full_handle);
            }
        }
    }

    return .{
        .sessions = sessions.items,
        .intercom = meta.items,
    };
}

test "live session list flag off matches baseline text and json byte-for-byte" {
    const alloc = std.testing.allocator;
    const previous = experiments.on(.walkie_talkie);
    defer experiments.forceForTest(.walkie_talkie, previous);
    experiments.forceForTest(.walkie_talkie, false);

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const parent_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(parent_path);
    const fx_home = try std.Io.Dir.path.join(alloc, &.{ parent_path, "absent-fx" });
    defer alloc.free(fx_home);
    try profile_paths.useFxHome(fx_home, parent_path);
    defer profile_paths.resetFxHomeForTest();

    const base = [_]session_store.LiveSession{.{
        .summary = .{
            .id = @constCast("sess-example-1"),
            .title = @constCast("API"),
            .workspace_root = @constCast("/Users/example/api"),
            .created_at_ms = 10,
            .updated_at_ms = 20,
            .conversation_language = types.ConversationLanguage.default(),
            .history_len = 1,
        },
        .saved_model = "openai/gpt-5",
        .state = .working,
        .agents = &.{},
        .pid = 4242,
    }};
    const style: output_contracts.ListStyle = .{ .now_ms = 100 };

    const expected_text = try (output_contracts.LiveSessionListSnapshot{ .sessions = &base, .style = style }).render(alloc, .text);
    defer alloc.free(expected_text);
    const expected_json = try (output_contracts.LiveSessionListSnapshot{ .sessions = &base, .style = style }).render(alloc, .json);
    defer alloc.free(expected_json);

    const got_text = try renderLiveSessionList(alloc, &base, "/Users/example/api", false, style, .text);
    defer alloc.free(got_text);
    const got_json = try renderLiveSessionList(alloc, &base, "/Users/example/api", false, style, .json);
    defer alloc.free(got_json);

    try std.testing.expectEqualStrings(expected_text, got_text);
    try std.testing.expectEqualStrings(expected_json, got_json);
    try std.testing.expect(std.mem.find(u8, got_json, "\"handle\"") == null);
    try std.testing.expect(std.mem.find(u8, got_json, "\"permission_mode\"") == null);
    try std.testing.expect(std.mem.find(u8, got_json, "\"reachable\"") == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "absent-fx", .{}));
}

test "live session list deduplicates saved and unsaved contacts, respects workspace scope, and disambiguates handles" {
    if (comptime !experiment_build.native or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = [_]session_store.LiveSession{
        .{
            .summary = .{
                .id = @constCast("sess-example-1"),
                .title = @constCast("API"),
                .workspace_root = @constCast("/Users/example/api"),
                .created_at_ms = 10,
                .updated_at_ms = 20,
                .conversation_language = types.ConversationLanguage.default(),
                .history_len = 1,
            },
            .saved_model = "openai/gpt-5",
            .state = .working,
            .agents = &.{},
            .pid = 100,
        },
        .{
            .summary = .{
                .id = @constCast("saved-only-1"),
                .title = @constCast("Saved only"),
                .workspace_root = @constCast("/Users/example/api"),
                .created_at_ms = 5,
                .updated_at_ms = 15,
                .conversation_language = types.ConversationLanguage.default(),
                .history_len = 1,
            },
            .saved_model = null,
            .state = .idle,
            .agents = &.{},
            .pid = 101,
        },
    };
    // `sess-example-1` and `cand-251046` share the `round-yak` base handle (`core.zig`).
    const contacts = [_]intercom.Contact{
        .{ .id = "sess-example-1", .title = "API", .folder = "/Users/example/api", .mode = "full-access", .state = .working, .activity_ms = 25, .pid = 100, .started_ms = 10, .host = "studio" },
        .{ .id = "cand-251046", .title = "Dup", .folder = "/Users/example/api", .mode = "ask", .state = .idle, .activity_ms = 30, .pid = 102, .started_ms = 10, .host = "studio" },
        .{ .id = "other-ws-1", .title = "Web", .folder = "/Users/example/web", .mode = "auto", .state = .idle, .activity_ms = 40, .pid = 103, .started_ms = 10, .host = "studio" },
        .{ .id = "legacy-mode-1", .title = "Legacy", .folder = "/Users/example/api", .mode = "yolo", .state = .idle, .activity_ms = 10, .pid = 104, .started_ms = 10, .host = "studio" },
    };

    const local = try mergeLiveSessionsWithContacts(arena, &base, &contacts, "/Users/example/api");
    try std.testing.expectEqual(@as(usize, 4), local.sessions.len);
    try std.testing.expectEqual(@as(usize, 4), local.intercom.len);
    try std.testing.expectEqualStrings("sess-example-1", local.sessions[0].summary.id);
    try std.testing.expectEqualStrings("round-yak.22f7", local.intercom[0].handle.?);
    try std.testing.expectEqualStrings("full-access", local.intercom[0].permission_mode.?);
    try std.testing.expectEqual(@as(?bool, true), local.intercom[0].reachable);

    try std.testing.expectEqualStrings("saved-only-1", local.sessions[1].summary.id);
    try std.testing.expect(local.intercom[1].handle != null);
    try std.testing.expect(local.intercom[1].permission_mode == null);
    try std.testing.expectEqual(@as(?bool, false), local.intercom[1].reachable);

    try std.testing.expectEqualStrings("cand-251046", local.sessions[2].summary.id);
    try std.testing.expectEqualStrings("round-yak.63fc", local.intercom[2].handle.?);
    try std.testing.expectEqualStrings("ask", local.intercom[2].permission_mode.?);
    try std.testing.expectEqual(@as(?bool, true), local.intercom[2].reachable);

    try std.testing.expectEqualStrings("legacy-mode-1", local.sessions[3].summary.id);
    try std.testing.expect(local.intercom[3].permission_mode == null);
    try std.testing.expectEqual(@as(?bool, true), local.intercom[3].reachable);

    const all = try mergeLiveSessionsWithContacts(arena, &base, &contacts, null);
    try std.testing.expectEqual(@as(usize, 5), all.sessions.len);

    // Deduplicated self-match does not disambiguate against itself.
    const single = try mergeLiveSessionsWithContacts(arena, base[0..1], contacts[0..1], "/Users/example/api");
    try std.testing.expectEqual(@as(usize, 1), single.sessions.len);
    try std.testing.expectEqualStrings("round-yak", single.intercom[0].handle.?);
}

test "live session list disambiguates handles against filtered-out cross-workspace contacts" {
    if (comptime !experiment_build.native or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = [_]session_store.LiveSession{.{
        .summary = .{
            .id = @constCast("sess-example-1"),
            .title = @constCast("API"),
            .workspace_root = @constCast("/Users/example/api"),
            .created_at_ms = 10,
            .updated_at_ms = 20,
            .conversation_language = types.ConversationLanguage.default(),
            .history_len = 1,
        },
        .saved_model = null,
        .state = .working,
        .agents = &.{},
        .pid = 100,
    }};
    const api_contact: intercom.Contact = .{
        .id = "sess-example-1",
        .title = "API",
        .folder = "/Users/example/api",
        .mode = "auto",
        .state = .working,
        .activity_ms = 25,
        .pid = 100,
        .started_ms = 10,
        .host = "studio",
    };
    const web_collider: intercom.Contact = .{
        .id = "cand-251046",
        .title = "Web dup",
        .folder = "/Users/example/web",
        .mode = "full-access",
        .state = .idle,
        .activity_ms = 30,
        .pid = 102,
        .started_ms = 10,
        .host = "studio",
    };
    const web_other: intercom.Contact = .{
        .id = "other-ws-1",
        .title = "Web",
        .folder = "/Users/example/web",
        .mode = "auto",
        .state = .idle,
        .activity_ms = 40,
        .pid = 103,
        .started_ms = 10,
        .host = "studio",
    };

    // Unreachable local `base` session must still disambiguate against a cross-workspace contact.
    const unreachable_local = try mergeLiveSessionsWithContacts(arena, &base, &.{web_collider}, "/Users/example/api");
    try std.testing.expectEqual(@as(usize, 1), unreachable_local.sessions.len);
    try std.testing.expectEqualStrings("round-yak.22f7", unreachable_local.intercom[0].handle.?);
    try std.testing.expectEqual(@as(?bool, false), unreachable_local.intercom[0].reachable);

    // Reachable local session (saved and unsaved) also disambiguates against the filtered-out contact.
    const reachable_local = try mergeLiveSessionsWithContacts(arena, &base, &.{ api_contact, web_collider }, "/Users/example/api");
    try std.testing.expectEqual(@as(usize, 1), reachable_local.sessions.len);
    try std.testing.expectEqualStrings("round-yak.22f7", reachable_local.intercom[0].handle.?);
    try std.testing.expectEqual(@as(?bool, true), reachable_local.intercom[0].reachable);

    const unsaved_local = try mergeLiveSessionsWithContacts(arena, &.{}, &.{ api_contact, web_collider }, "/Users/example/api");
    try std.testing.expectEqual(@as(usize, 1), unsaved_local.sessions.len);
    try std.testing.expectEqualStrings("round-yak.22f7", unsaved_local.intercom[0].handle.?);

    // A non-colliding contact in another workspace keeps the bare handle (and does not double-count `api_contact`).
    const non_colliding = try mergeLiveSessionsWithContacts(arena, &.{}, &.{ api_contact, web_other }, "/Users/example/api");
    try std.testing.expectEqual(@as(usize, 1), non_colliding.sessions.len);
    try std.testing.expectEqualStrings("round-yak", non_colliding.intercom[0].handle.?);
}

test "live session list intercom scan never creates or deletes on absent or read-only directories" {
    if (comptime !experiment_build.native or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const parent_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(parent_path);

    // Absent directory: zero creates.
    try std.testing.expect((try openIntercomScopeReadOnly(io, parent_path, "missing-fx", "scope1")) == null);
    const absent = try renderLiveSessionListWithIntercom(alloc, io, &.{}, null, true, .{}, .json, parent_path, "missing-fx", "scope1", "studio");
    defer alloc.free(absent);
    try std.testing.expectEqualStrings("{\"kind\":\"live_sessions\",\"count\":0,\"sessions\":[]}", absent);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "missing-fx", .{}));

    // Empty 0o555 read-only directory: fails closed (NotOwned), zero creates.
    try tmp.dir.createDir(io, "ro555-empty", .fromMode(0o700));
    const ro555_empty = try tmp.dir.openDir(io, "ro555-empty", .{ .iterate = true });
    defer ro555_empty.close(io);
    defer ro555_empty.setPermissions(io, .fromMode(0o700)) catch {}; // best-effort restore for tmpDir cleanup
    try ro555_empty.setPermissions(io, .fromMode(0o555));
    try std.testing.expectError(error.NotOwned, openIntercomScopeReadOnly(io, parent_path, "ro555-empty", "scope1"));
    const ro_empty_json = try renderLiveSessionListWithIntercom(alloc, io, &.{}, null, true, .{}, .json, parent_path, "ro555-empty", "scope1", "studio");
    defer alloc.free(ro_empty_json);
    try std.testing.expectEqualStrings("{\"kind\":\"live_sessions\",\"count\":0,\"sessions\":[]}", ro_empty_json);
    try ro555_empty.setPermissions(io, .fromMode(0o700));
    try std.testing.expectError(error.FileNotFound, ro555_empty.statFile(io, "intercom", .{}));

    // 0o555 read-only directory with existing stale pair: fails closed, zero deletes.
    try tmp.dir.createDir(io, "ro555-fx", .fromMode(0o700));
    const ro555_dir = try tmp.dir.openDir(io, "ro555-fx", .{ .iterate = true });
    defer ro555_dir.close(io);
    defer ro555_dir.setPermissions(io, .fromMode(0o700)) catch {}; // best-effort restore for tmpDir cleanup
    const ro555_dirs = try intercom.openScopeFolder(io, ro555_dir, "scope1");
    defer ro555_dirs.close(io);
    var stale_555 = try intercom.Offer.take(io, ro555_dirs.scope, "stale-555");
    try stale_555.write(io, ro555_dirs.scope, .{ .id = "stale-555", .title = "Old", .folder = "/Users/example/api", .mode = "auto", .state = .idle, .activity_ms = 10, .pid = 200, .started_ms = 10, .host = "studio" });
    var stale_555_stem_buf: [intercom.stem_buffer_bytes]u8 = undefined;
    const stale_555_stem = stale_555.stem(&stale_555_stem_buf);
    var stale_555_json_buf: [intercom.stem_buffer_bytes + 5]u8 = undefined;
    var stale_555_lock_buf: [intercom.stem_buffer_bytes + 5]u8 = undefined;
    const stale_555_json = try std.mem.print(&stale_555_json_buf, "{s}.json", .{stale_555_stem});
    const stale_555_lock = try std.mem.print(&stale_555_lock_buf, "{s}.lock", .{stale_555_stem});
    stale_555.lock.close(io);
    try ro555_dir.setPermissions(io, .fromMode(0o555));
    const ro555_out = try renderLiveSessionListWithIntercom(alloc, io, &.{}, null, true, .{}, .json, parent_path, "ro555-fx", "scope1", "studio");
    defer alloc.free(ro555_out);
    try std.testing.expectEqualStrings("{\"kind\":\"live_sessions\",\"count\":0,\"sessions\":[]}", ro555_out);
    try ro555_dir.setPermissions(io, .fromMode(0o700));
    _ = try ro555_dirs.scope.statFile(io, stale_555_json, .{});
    _ = try ro555_dirs.scope.statFile(io, stale_555_lock, .{});

    // 0o500 private read-only scope: scans live local-host contact, preserves stale pair, skips foreign host.
    try tmp.dir.createDir(io, "ro500-fx", .fromMode(0o700));
    const ro500_dir = try tmp.dir.openDir(io, "ro500-fx", .{ .iterate = true });
    defer ro500_dir.close(io);
    const ro500_dirs = try intercom.openScopeFolder(io, ro500_dir, "scope1");
    defer ro500_dirs.close(io);
    defer ro500_dirs.scope.setPermissions(io, .fromMode(0o700)) catch {}; // best-effort restore for tmpDir cleanup

    var stale_500 = try intercom.Offer.take(io, ro500_dirs.scope, "stale-500");
    try stale_500.write(io, ro500_dirs.scope, .{ .id = "stale-500", .title = "Stale", .folder = "/Users/example/api", .mode = "ask", .state = .idle, .activity_ms = 10, .pid = 201, .started_ms = 10, .host = "studio" });
    var stale_500_stem_buf: [intercom.stem_buffer_bytes]u8 = undefined;
    const stale_500_stem = stale_500.stem(&stale_500_stem_buf);
    var stale_500_json_buf: [intercom.stem_buffer_bytes + 5]u8 = undefined;
    var stale_500_lock_buf: [intercom.stem_buffer_bytes + 5]u8 = undefined;
    const stale_500_json = try std.mem.print(&stale_500_json_buf, "{s}.json", .{stale_500_stem});
    const stale_500_lock = try std.mem.print(&stale_500_lock_buf, "{s}.lock", .{stale_500_stem});
    stale_500.lock.close(io);

    var live_500 = try intercom.Offer.take(io, ro500_dirs.scope, "live-500");
    defer live_500.lock.close(io);
    try live_500.write(io, ro500_dirs.scope, .{ .id = "live-500", .title = "Live", .folder = "/Users/example/api", .mode = "full-access", .state = .working, .activity_ms = 20, .pid = 202, .started_ms = 10, .host = "studio" });

    var foreign_500 = try intercom.Offer.take(io, ro500_dirs.scope, "foreign-500");
    defer foreign_500.lock.close(io);
    try foreign_500.write(io, ro500_dirs.scope, .{ .id = "foreign-500", .title = "Remote", .folder = "/Users/example/api", .mode = "auto", .state = .idle, .activity_ms = 20, .pid = 203, .started_ms = 10, .host = "other-host" });

    try ro500_dirs.scope.setPermissions(io, .fromMode(0o500));
    const json = try renderLiveSessionListWithIntercom(alloc, io, &.{}, "/Users/example/api", false, .{ .now_ms = 100 }, .json, parent_path, "ro500-fx", "scope1", "studio");
    defer alloc.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"id\":\"live-500\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"permission_mode\":\"full-access\",\"reachable\":true") != null);
    try std.testing.expect(std.mem.find(u8, json, "stale-500") == null);
    try std.testing.expect(std.mem.find(u8, json, "foreign-500") == null);
    try std.testing.expect(std.mem.find(u8, json, "yolo") == null);

    const text = try renderLiveSessionListWithIntercom(alloc, io, &.{}, "/Users/example/api", false, .{ .now_ms = 100 }, .text, parent_path, "ro500-fx", "scope1", "studio");
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "HANDLE") != null);
    try std.testing.expect(std.mem.find(u8, text, "full access") != null);
    try std.testing.expect(std.mem.find(u8, text, "fx session send @<handle> \"<message>\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "yolo") == null);

    _ = try ro500_dirs.scope.statFile(io, stale_500_json, .{});
    _ = try ro500_dirs.scope.statFile(io, stale_500_lock, .{});
}

/// `--live` with `--limit` or `--cursor`: it lists every live session at
/// once, so it has no pages.
fn writeLivePagingError(
    alloc: Allocator,
    command_catalog: CommandCatalog,
    deps: RunDeps,
    flag: []const u8,
    format: output_contracts.OutputFormat,
) !void {
    const message = try alloc.print("--live lists every live session, so it takes no {s}", .{flag});
    defer alloc.free(message);
    if (format == .json) return writeJsonCommandFailure(alloc, deps, "sessions", error.InvalidLocalSurfaceArgs, message);
    try writeStderrLine(alloc, deps, "fx sessions: {s}\n", message);
    try writeTopLevelUsage(command_catalog, deps, .sessions);
}

const SessionConvertFlag = enum { json };
const session_convert_flag_ids = cli_flags.idTable(SessionConvertFlag, builtin_commands.sessions_convert_options);

fn parseSessionConvertArgs(args: []const [:0]const u8) !output_contracts.OutputFormat {
    var format: output_contracts.OutputFormat = .text;
    var parser: cli_flags.Parser = .init(builtin_commands.sessions_convert_options, args);
    while (parser.next() catch return error.InvalidLocalSurfaceArgs) |item| switch (item) {
        .positional => return error.InvalidLocalSurfaceArgs,
        .option => |match| switch (session_convert_flag_ids[match.index].?) {
            .json => format = .json,
        },
    };
    return format;
}

test "sessions convert reads its flags through the shared parser" {
    try std.testing.expectEqual(output_contracts.OutputFormat.text, try parseSessionConvertArgs(&.{}));
    try std.testing.expectEqual(output_contracts.OutputFormat.json, try parseSessionConvertArgs(&.{"--json"}));
    try std.testing.expectEqual(output_contracts.OutputFormat.json, try parseSessionConvertArgs(&.{ "--json", "--json" }));
    try std.testing.expectError(error.InvalidLocalSurfaceArgs, parseSessionConvertArgs(&.{"--jsno"}));
    try std.testing.expectError(error.InvalidLocalSurfaceArgs, parseSessionConvertArgs(&.{"extra"}));
}

/// `fx sessions convert`: converts every v1 session v2 does not hold yet,
/// and fails when it skipped any (D61).
fn runSessionConvert(alloc: Allocator, deps: RunDeps, format: output_contracts.OutputFormat) !RunResult {
    // Each conversion is traced (`[convert]`), as an open's is.
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    debug_trace.configureFromEnv(alloc, workspace_root);
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    var report = session_adapter.convertAll(&store, alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), format);
        return .handled_failure;
    };
    defer report.deinit(alloc);
    const skipped = try alloc.alloc(output_contracts.SessionConvertSnapshot.Skipped, report.skipped.items.len);
    defer alloc.free(skipped);
    for (report.skipped.items, skipped) |from, *to| to.* = .{ .id = from.id, .code = from.code, .reason = from.reason };
    const left_out = try alloc.alloc(output_contracts.SessionConvertSnapshot.LeftOut, report.left_out.items.len);
    defer alloc.free(left_out);
    var reasons = std.heap.ArenaAllocator.init(alloc);
    defer reasons.deinit();
    for (report.left_out.items, left_out) |from, *to| to.* = .{
        .id = from.id,
        .member = from.file.member,
        .file = from.file.file,
        .cause = @tagName(from.file.cause),
        .reason = try from.file.reason(reasons.allocator()),
        .bytes = from.file.bytes,
        .limit = session_adapter.ConvertReport.file_limit_bytes,
    };
    const kept = try alloc.alloc(output_contracts.SessionConvertSnapshot.Kept, report.kept_children.len);
    defer alloc.free(kept);
    for (report.kept_children, kept) |from, *to| to.* = .{ .id = from.id, .reason = from.reason };
    const snapshot: output_contracts.SessionConvertSnapshot = .{
        .converted = report.converted,
        .busy = report.busy,
        .unreadable = report.unreadable,
        .skipped = skipped,
        .left_out = left_out,
        .kept = kept,
    };
    const text = try snapshot.render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
    return if (skipped.len == 0) .handled_success else .handled_failure;
}

/// `fx session last|current|{id}|{id}/{agent}` on v2, read without the
/// session's lock (D37). `last` alone is a summary; with `--tail` it is the
/// newest session's last turns. `current` reads `{id}` or `{id}/{agent}` from
/// the environment that fx gives its agent's commands.
fn runSessionDetail(
    alloc: Allocator,
    deps: RunDeps,
    target: SessionDetailTarget,
    format: output_contracts.OutputFormat,
    tail: ?usize,
) !RunResult {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "session", session_adapter.commandError(err), format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    switch (target) {
        .last => {
            const workspace_root = try io_mod.realpathAlloc(alloc, ".");
            defer alloc.free(workspace_root);
            var page = session_adapter.listPage(&store, alloc, workspace_root, null, 1) catch |err| {
                try writeLookupFailure(alloc, deps, "session", session_adapter.commandError(err), format);
                return .handled_failure;
            };
            defer page.deinit(alloc);
            if (page.summaries.items.len == 0) {
                try writeLookupFailure(alloc, deps, "session", session_adapter.noLatestError(&store, alloc), format);
                return .handled_failure;
            }
            if (tail == null) return writeSessionSummary(alloc, deps, page.summaries.items[0], format);
            return writeRootDetail(alloc, deps, &store, page.summaries.items[0].id, format, tail);
        },
        .current => {
            if (comptime !experiment_build.included) return .handled_failure;
            const identity: child_env.Identity = .{
                .session_id = io_mod.getenv(child_env.session_id_name),
                .agent = io_mod.getenv(child_env.agent_name),
            };
            const named = child_env.sessionTarget(alloc, identity) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidSessionId => {
                    try writeLookupFailure(alloc, deps, "session", err, format);
                    return .handled_failure;
                },
            };
            const id = named orelse {
                try writeLookupFailure(alloc, deps, "session", error.NotInFxSession, format);
                return .handled_failure;
            };
            defer alloc.free(id);
            return writeTargetDetail(alloc, deps, &store, id, format, tail);
        },
        .id => |id| return writeTargetDetail(alloc, deps, &store, id, format, tail),
    }
}

/// `fx session {id}` or `fx session {id}/{agent}`.
fn writeTargetDetail(
    alloc: Allocator,
    deps: RunDeps,
    store: *session_adapter.Store,
    id: []const u8,
    format: output_contracts.OutputFormat,
    tail: ?usize,
) !RunResult {
    const parsed = session_adapter.parseSessionTarget(id) catch |err| {
        try writeLookupFailure(alloc, deps, "session", err, format);
        return .handled_failure;
    };
    switch (parsed) {
        .session => return writeRootDetail(alloc, deps, store, id, format, tail),
        .agent => |address| return writeAgentDetail(alloc, deps, store, id, address, format, tail),
        .invalid => |problem| {
            try writeAgentAddressInvalid(alloc, deps, id, problem, format);
            return .handled_failure;
        },
    }
}

fn writeRootDetail(
    alloc: Allocator,
    deps: RunDeps,
    store: *session_adapter.Store,
    id: []const u8,
    format: output_contracts.OutputFormat,
    tail: ?usize,
) !RunResult {
    var resumed = session_adapter.readSession(store, alloc, id) catch |err| {
        try writeSessionDetailFailure(alloc, deps, id, session_adapter.commandError(err), store.problem.text(), format);
        return .handled_failure;
    };
    defer resumed.deinit(alloc);
    return writeSessionDetail(alloc, deps, resumed.state, format, tail, null);
}

/// `fx session {id}/{agent}`: a subagent by the names its parents gave it.
fn writeAgentDetail(
    alloc: Allocator,
    deps: RunDeps,
    store: *session_adapter.Store,
    target: []const u8,
    address: session_adapter.AgentAddress,
    format: output_contracts.OutputFormat,
    tail: ?usize,
) !RunResult {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const lookup = session_adapter.resolveAgent(store, arena.allocator(), address) catch |err| {
        try writeSessionDetailFailure(alloc, deps, target, session_adapter.commandError(err), store.problem.text(), format);
        return .handled_failure;
    };
    const child_id = switch (lookup) {
        .found => |id| id,
        .missing => |missing| {
            try writeAgentMissing(alloc, deps, missing.parent, missing.name, missing.names, format);
            return .handled_failure;
        },
    };
    var resumed = session_adapter.readChild(store, alloc, child_id) catch |err| {
        try writeSessionDetailFailure(alloc, deps, target, session_adapter.commandError(err), store.problem.text(), format);
        return .handled_failure;
    };
    defer resumed.deinit(alloc);
    return writeSessionDetail(alloc, deps, resumed.state, format, tail, target);
}

/// `text` is an agent address no subagent can have: says which part is at
/// fault and why.
fn writeAgentAddressInvalid(
    alloc: Allocator,
    deps: RunDeps,
    text: []const u8,
    problem: session_adapter.AddressProblem,
    format: output_contracts.OutputFormat,
) !void {
    var message: std.Io.Writer.Allocating = .init(alloc);
    defer message.deinit();
    try problem.describe(&message.writer, text);
    if (format == .json) return writeJsonCommandFailureCode(alloc, deps, "session", "InvalidAgentAddress", message.written());
    try writeStderrLine(alloc, deps, "fx session: {s}\n", message.written());
}

/// No subagent of `parent` goes by `name`: says so, with the names its
/// subagents do go by.
fn writeAgentMissing(
    alloc: Allocator,
    deps: RunDeps,
    parent: []const u8,
    name: []const u8,
    names: []const []const u8,
    format: output_contracts.OutputFormat,
) !void {
    var message: std.Io.Writer.Allocating = .init(alloc);
    defer message.deinit();
    try message.writer.print("session {s} has no agent named {s}; ", .{ parent, name });
    if (names.len == 0) {
        try message.writer.writeAll("it has no agents");
    } else {
        try message.writer.writeAll("its agents: ");
        for (names, 0..) |known, i| {
            if (i > 0) try message.writer.writeAll(", ");
            try message.writer.writeAll(known);
        }
    }
    if (format == .json) return writeJsonCommandFailureCode(alloc, deps, "session", "AgentNotFound", message.written());
    try writeStderrLine(alloc, deps, "fx session: {s}\n", message.written());
}

/// `fx session recover` on v2 (D15): a copy up to the last good turn.
fn runSessionRecovery(alloc: Allocator, deps: RunDeps, recovery: SessionRecoveryOptions) !RunResult {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "session", session_adapter.commandError(err), recovery.format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    var recovered = session_adapter.recover(&store, alloc, recovery.session_id) catch |err| {
        const failure = session_adapter.commandError(err);
        // A v1 folder others can write: the reason names it and its fix (D61).
        if (failure == error.DurablePathUnsafe and store.problem.len > 0) {
            try writeRecoveryUnsafe(alloc, deps, recovery.session_id, store.problem.text(), recovery.format);
            return .handled_failure;
        }
        try writeLookupFailure(alloc, deps, "session", failure, recovery.format);
        return .handled_failure;
    };
    defer recovered.deinit(alloc);
    const source_id = try alloc.dupe(u8, recovery.session_id);
    const recovered_id = alloc.dupe(u8, recovered.id) catch |err| {
        alloc.free(source_id);
        return err;
    };
    var result: session_store.SessionRecoveryResult = .{
        .source_session_id = source_id,
        .recovered_session_id = recovered_id,
        .history_len = recovered.history_len,
        .status = if (recovered.files_complete) .recovered else .recovered_with_unverified_artifacts,
        .permission_rules_dropped = recovered.permission_rules_dropped,
    };
    defer result.deinit(alloc);
    return writeSessionRecovery(alloc, deps, result, recovery.format);
}

/// `reason` names a v1 folder others can write, and its fix (D61).
fn writeRecoveryUnsafe(
    alloc: Allocator,
    deps: RunDeps,
    session_id: []const u8,
    reason: []const u8,
    format: output_contracts.OutputFormat,
) !void {
    const message = try alloc.print("session {s} can't be recovered safely: {s}", .{ session_id, reason });
    defer alloc.free(message);
    if (format == .json) return writeJsonCommandFailure(alloc, deps, "session", error.DurablePathUnsafe, message);
    try writeSessionReasonLine(alloc, deps, message);
}

/// `fx session fork <last|id>` (D5): copies a saved or live root session up
/// to its last finished turn. The result borrows the source id and the fork,
/// which this function frees.
fn runSessionFork(alloc: Allocator, deps: RunDeps, fork: SessionForkOptions) !RunResult {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "session", session_adapter.commandError(err), fork.format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    const source_id = (try resolveForkSource(alloc, deps, &store, fork.target, fork.format)) orelse return .handled_failure;
    defer alloc.free(source_id);
    var forked = session_adapter.forkSession(&store, alloc, source_id) catch |err| {
        try writeSessionDetailFailure(alloc, deps, source_id, session_adapter.commandError(err), store.problem.text(), fork.format);
        return .handled_failure;
    };
    defer forked.deinit(alloc);
    return writeSessionFork(alloc, deps, .{
        .source_session_id = source_id,
        .fork_session_id = forked.id,
        .workspace_root = forked.workspace_root,
        .history_len = forked.history_len,
        .copied_agents = forked.copied_agents,
        .files_complete = forked.files_complete,
    }, fork.format);
}

/// The saved session `fork` copies: the id given, or the newest one in this
/// workspace for `last`. Null after a lookup failure has been written. Caller
/// owns the id.
fn resolveForkSource(
    alloc: Allocator,
    deps: RunDeps,
    store: *session_adapter.Store,
    target: SessionForkTarget,
    format: output_contracts.OutputFormat,
) !?[]u8 {
    switch (target) {
        .id => |id| return try alloc.dupe(u8, id),
        .last => {
            const workspace_root = try io_mod.realpathAlloc(alloc, ".");
            defer alloc.free(workspace_root);
            var page = session_adapter.listPage(store, alloc, workspace_root, null, 1) catch |err| {
                try writeLookupFailure(alloc, deps, "session", session_adapter.commandError(err), format);
                return null;
            };
            defer page.deinit(alloc);
            if (page.summaries.items.len == 0) {
                try writeLookupFailure(alloc, deps, "session", session_adapter.noLatestError(store, alloc), format);
                return null;
            }
            return try alloc.dupe(u8, page.summaries.items[0].id);
        },
    }
}

fn writeLookupFailure(
    alloc: Allocator,
    deps: RunDeps,
    kind: []const u8,
    err: anyerror,
    format: output_contracts.OutputFormat,
) !void {
    if (format == .json) {
        return writeCommandFailure(alloc, deps, kind, err, format);
    }

    switch (err) {
        error.NoSavedSessions => {
            try writeStderr(deps, "fx session: no saved sessions for this workspace\n");
        },
        error.NoReadableSessions => {
            try writeStderr(deps, "fx session: saved sessions are unreadable; run `" ++ doctor_areas.Area.command(.sessions) ++ "` for recovery guidance\n");
        },
        error.SessionNotFound => {
            try writeStderr(deps, "fx session: record not found\n");
        },
        error.InvalidSessionFormat => {
            try writeStderr(
                deps,
                "fx session: record is corrupt; run `" ++ doctor_areas.Area.command(.sessions) ++ "` for recovery guidance\n",
            );
        },
        error.UnsupportedSessionSchema => {
            try writeStderr(
                deps,
                "fx session: record uses an unsupported session version\n",
            );
        },
        error.InvalidSessionId => {
            try writeStderr(deps, "fx session: invalid session id\n");
        },
        error.NotInFxSession => {
            try writeStderr(deps, "fx session: " ++ not_in_fx_session_message ++ "\n");
        },
        error.SessionRecoveryNotNeeded => {
            try writeStderr(
                deps,
                "fx session: recovery was refused because the session has a valid commit boundary; resume it normally\n",
            );
        },
        error.SessionRecoveryBoundaryInvalid => {
            try writeStderr(
                deps,
                "fx session: no exact trustworthy recovery boundary was found; the source was left unchanged\n",
            );
        },
        error.SessionBusy => {
            try writeStderr(
                deps,
                "fx session: session is busy or the filesystem cannot provide the required lock\n",
            );
        },
        error.DurablePathUnsafe => {
            try writeStderr(
                deps,
                "fx session: durable session storage is unsafe or does not support required private permissions\n",
            );
        },
        error.SessionStoreUnavailable => {
            try writeStderr(deps, "fx session: durable session store is unavailable\n");
        },
        error.HomeNotSet => {
            try writeStderr(deps, "fx ");
            try writeStderr(deps, kind);
            try writeStderr(deps, ": " ++ io_mod.no_home_dir_reason ++ "\n");
        },
        else => return err,
    }
}

/// `reason` names the file and the problem of a v1 session v1's reader
/// refuses (D78), and is empty otherwise.
fn writeSessionDetailFailure(
    alloc: Allocator,
    deps: RunDeps,
    session_id: []const u8,
    err: anyerror,
    reason: []const u8,
    format: output_contracts.OutputFormat,
) !void {
    const message = switch (err) {
        error.InvalidSessionFormat => if (reason.len > 0) try alloc.print(
            "session {s} can't be read: {s}; run `" ++ doctor_areas.Area.command(.sessions) ++ "`",
            .{ session_id, reason },
        ) else try alloc.print(
            "session {s} is corrupt; run `fx session recover {s}`",
            .{ session_id, session_id },
        ),
        error.UnsupportedSessionSchema => try alloc.print(
            "session {s} uses an unsupported session version",
            .{session_id},
        ),
        // A v1 folder others can write: the reason names it and its fix (D61).
        error.DurablePathUnsafe => if (reason.len > 0) try alloc.print(
            "session {s} can't be read safely: {s}",
            .{ session_id, reason },
        ) else return writeLookupFailure(alloc, deps, "session", err, format),
        else => return writeLookupFailure(
            alloc,
            deps,
            "session",
            err,
            format,
        ),
    };
    defer alloc.free(message);
    if (format == .json) {
        return writeJsonCommandFailure(
            alloc,
            deps,
            "session",
            err,
            message,
        );
    }
    try writeSessionReasonLine(alloc, deps, message);
}

/// `message` can name a file in a v1 session's folder, which may hold any
/// bytes, so its line shows them as text (RULES S8). JSON keeps the name as it
/// is: its encoder escapes the bytes below U+0020, and a reader decodes it.
fn writeSessionReasonLine(alloc: Allocator, deps: RunDeps, message: []const u8) !void {
    const line = try alloc.print("fx session: {f}\n", .{text_utils.terminalSafeTextLine(message)});
    defer alloc.free(line);
    try writeStderr(deps, line);
}

fn commandFailureMessage(err: anyerror) ?[]const u8 {
    if (lookupFailureMessage(err)) |message| return message;
    return switch (err) {
        error.InvalidLocalSurfaceArgs,
        error.InvalidUsageArgs,
        error.InvalidSessionDetailArgs,
        error.InvalidSessionMigrationArgs,
        error.InvalidSessionRecoveryArgs,
        error.InvalidSessionForkArgs,
        error.InvalidSessionInfoArgs,
        error.InvalidSessionStatusArgs,
        error.InvalidResumeArgs,
        error.InvalidUpgradeArgs,
        error.InvalidConfigArgs,
        error.InvalidThemeArgs,
        error.InvalidSlackArguments,
        => "invalid arguments",
        error.UnknownConfigSetting => "unknown setting",
        error.WorkspaceConfigWrite => workspace_write_message,
        else => null,
    };
}

/// Why `fx session current` has no session to read.
const not_in_fx_session_message = "FX_SESSION_ID is not set, so this command does not run in an fx session; use fx session last or fx session <id>";

fn lookupFailureMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.NoSavedSessions => "no saved sessions for this workspace",
        error.NoReadableSessions => "saved sessions are unreadable; run `" ++ doctor_areas.Area.command(.sessions) ++ "` for recovery guidance",
        error.SessionNotFound => "record not found",
        error.InvalidSessionFormat => "record is corrupt; run `" ++ doctor_areas.Area.command(.sessions) ++ "` for recovery guidance",
        error.UnsupportedSessionSchema => "record uses an unsupported session version",
        error.InvalidSessionId => "invalid session id",
        error.NotInFxSession => not_in_fx_session_message,
        error.SessionRecoveryNotNeeded => "recovery was refused because the session has a valid commit boundary; resume it normally",
        error.SessionRecoveryBoundaryInvalid => "no exact trustworthy recovery boundary was found; the source was left unchanged",
        error.SessionBusy => "session is busy or the filesystem cannot provide the required lock",
        error.SessionPathUnsafe,
        error.DurablePathUnsafe,
        error.PrivateStatePermissionsUnsupported,
        => "durable session storage is unsafe or does not support required private permissions",
        error.SessionStoreUnavailable => "durable session store is unavailable",
        error.HomeNotSet => io_mod.no_home_dir_reason,
        else => null,
    };
}

test "session detail failure names an older fx's damaged file and points at doctor (D78)" {
    var text = CaptureOutput.init(std.testing.allocator);
    defer text.deinit();
    try writeSessionDetailFailure(std.testing.allocator, text.deps(), "old-session", error.InvalidSessionFormat, "events.jsonl can't be read (AccessDenied)", .text);
    try std.testing.expectEqualStrings(
        "fx session: session old-session can't be read: events.jsonl can't be read (AccessDenied); run `fx doctor sessions`\n",
        text.stderr.written(),
    );
    var json = CaptureOutput.init(std.testing.allocator);
    defer json.deinit();
    try writeSessionDetailFailure(std.testing.allocator, json.deps(), "old-session", error.InvalidSessionFormat, "events.jsonl can't be read (AccessDenied)", .json);
    try std.testing.expect(std.mem.find(u8, json.stdout.written(), "\"code\":\"InvalidSessionFormat\"") != null);
    try std.testing.expect(std.mem.find(u8, json.stdout.written(), "run `fx doctor sessions`") != null);
}

test "session detail failure shows a v1 file name's escape bytes as text and keeps them in JSON (RULES S8)" {
    const reason = "images/bad\x1b[31m\x1b]999;owned\x07img \u{1f469}\u{200d}\u{1f4bb}\n.png can't be read (DurablePathUnsafe)";
    var text = CaptureOutput.init(std.testing.allocator);
    defer text.deinit();
    try writeSessionDetailFailure(std.testing.allocator, text.deps(), "old-session", error.InvalidSessionFormat, reason, .text);
    try std.testing.expectEqualStrings(
        "fx session: session old-session can't be read: images/bad\\x1b[31m\\x1b]999;owned\\x07img \u{1f469}\u{200d}\u{1f4bb}\\x0a.png can't be read (DurablePathUnsafe); run `fx doctor sessions`\n",
        text.stderr.written(),
    );

    var json = CaptureOutput.init(std.testing.allocator);
    defer json.deinit();
    try writeSessionDetailFailure(std.testing.allocator, json.deps(), "old-session", error.DurablePathUnsafe, reason, .json);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json.stdout.written(), .{});
    defer parsed.deinit();
    const message = parsed.value.object.get("error").?.string;
    try std.testing.expect(std.mem.find(u8, message, reason) != null);
}

test "an unsafe recovery's reason shows a v1 name's escape bytes as text and keeps them in JSON (RULES S8)" {
    const reason = "subagent/bad\x1b]0;owned\x07 \u{1f469}\u{200d}\u{1f4bb}\n can be written by others";
    var text = CaptureOutput.init(std.testing.allocator);
    defer text.deinit();
    try writeRecoveryUnsafe(std.testing.allocator, text.deps(), "old-session", reason, .text);
    try std.testing.expectEqualStrings(
        "fx session: session old-session can't be recovered safely: subagent/bad\\x1b]0;owned\\x07 \u{1f469}\u{200d}\u{1f4bb}\\x0a can be written by others\n",
        text.stderr.written(),
    );

    var json = CaptureOutput.init(std.testing.allocator);
    defer json.deinit();
    try writeRecoveryUnsafe(std.testing.allocator, json.deps(), "old-session", reason, .json);
    try std.testing.expect(std.mem.findScalar(u8, json.stdout.written(), 0x1b) == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json.stdout.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("DurablePathUnsafe", parsed.value.object.get("code").?.string);
    try std.testing.expect(std.mem.find(u8, parsed.value.object.get("error").?.string, reason) != null);
}

test "session detail failures separate corruption from unsupported schema" {
    var corrupt_text = CaptureOutput.init(std.testing.allocator);
    defer corrupt_text.deinit();
    try writeSessionDetailFailure(
        std.testing.allocator,
        corrupt_text.deps(),
        "broken-session",
        error.InvalidSessionFormat,
        "",
        .text,
    );
    try std.testing.expectEqualStrings("", corrupt_text.stdout.written());
    try std.testing.expectEqualStrings(
        "fx session: session broken-session is corrupt; run `fx session recover broken-session`\n",
        corrupt_text.stderr.written(),
    );

    var corrupt_json = CaptureOutput.init(std.testing.allocator);
    defer corrupt_json.deinit();
    try writeSessionDetailFailure(
        std.testing.allocator,
        corrupt_json.deps(),
        "broken-session",
        error.InvalidSessionFormat,
        "",
        .json,
    );
    try std.testing.expectEqualStrings("", corrupt_json.stderr.written());
    try std.testing.expect(
        std.mem.find(
            u8,
            corrupt_json.stdout.written(),
            "\"error\":\"session broken-session is corrupt; run `fx session recover broken-session`\"",
        ) != null,
    );
    try std.testing.expect(
        std.mem.find(
            u8,
            corrupt_json.stdout.written(),
            "\"code\":\"InvalidSessionFormat\"",
        ) != null,
    );

    var unsupported_text = CaptureOutput.init(std.testing.allocator);
    defer unsupported_text.deinit();
    try writeSessionDetailFailure(
        std.testing.allocator,
        unsupported_text.deps(),
        "future-session",
        error.UnsupportedSessionSchema,
        "",
        .text,
    );
    try std.testing.expectEqualStrings("", unsupported_text.stdout.written());
    try std.testing.expectEqualStrings(
        "fx session: session future-session uses an unsupported session version\n",
        unsupported_text.stderr.written(),
    );
}

test "session recovery boundary failures keep stable text and json guidance" {
    var text_output = CaptureOutput.init(std.testing.allocator);
    defer text_output.deinit();
    try writeLookupFailure(
        std.testing.allocator,
        text_output.deps(),
        "session",
        error.SessionRecoveryBoundaryInvalid,
        .text,
    );
    try std.testing.expectEqualStrings("", text_output.stdout.written());
    try std.testing.expectEqualStrings(
        "fx session: no exact trustworthy recovery boundary was found; the source was left unchanged\n",
        text_output.stderr.written(),
    );

    var json_output = CaptureOutput.init(std.testing.allocator);
    defer json_output.deinit();
    try writeLookupFailure(
        std.testing.allocator,
        json_output.deps(),
        "session",
        error.SessionRecoveryBoundaryInvalid,
        .json,
    );
    try std.testing.expectEqualStrings("", json_output.stderr.written());
    try std.testing.expect(
        std.mem.find(
            u8,
            json_output.stdout.written(),
            "\"code\":\"SessionRecoveryBoundaryInvalid\"",
        ) != null,
    );
    try std.testing.expect(
        std.mem.find(
            u8,
            json_output.stdout.written(),
            "\"error\":\"no exact trustworthy recovery boundary was found; the source was left unchanged\"",
        ) != null,
    );
}

fn workflowConfig(cfg: Config) @import("cli_ask.zig").Config {
    return .{
        .auth_mode = cfg.auth_mode,
        .command_usage = command_specs.topLevelUsage(cfg.command_catalog, .ask),
        .default_model = cfg.default_model,
        .default_agent_step_limit = cfg.default_agent_step_limit,
        .gateway_retry_count = cfg.gateway_retry_count,
        .gateway_chat_url = cfg.gateway_provider.chat_url.resolve(cfg.gateway_chat_url),
        .gateway_models_path = cfg.models_path,
        .gateway_provider = cfg.gateway_provider,
        .provider_set = cfg.provider_set,
        .process_provider = cfg.process_provider,
        .secret_store = cfg.secret_store,
        .prompt_policy = cfg.prompt_policy,
        .skill_root_policy = cfg.skill_root_policy,
        .ignored_list_entries = cfg.ignored_list_entries,
        .max_list_entries = cfg.max_list_entries,
        .max_read_file_lines = cfg.max_read_file_lines,
        .max_read_file_line_len = cfg.max_read_file_line_len,
        .max_command_output_bytes = cfg.max_command_output_bytes,
        .max_tool_result_bytes = cfg.max_tool_result_bytes,
        .max_history_turns = cfg.max_history_turns,
        .mode_registry = cfg.mode_registry,
        .load_mcp_host = cfg.load_mcp_host,
    };
}

fn workflowConfigWithLaunchModifiers(
    cfg: Config,
    modifiers: LaunchModifiers,
) @import("cli_ask.zig").Config {
    var result = workflowConfig(cfg);
    result.context_limit_overrides = modifiers.context_limit_overrides;
    result.tool_placement_overrides = modifiers.tool_placement_overrides;
    result.additional_directories = modifiers.additional_directories;
    result.saved_directories_suppressed = modifiers.saved_directories_suppressed;
    return result;
}

fn commandSupportsWorkspaceModifiers(command: Command) bool {
    return switch (command) {
        .interactive, .ask, .acp, .pr, .issue, .resume_session => true,
        else => false,
    };
}

fn writeWorkspaceModifierUsage(deps: RunDeps) !void {
    try writeStderr(
        deps,
        "fx: --add-dir and --no-additional-dirs are only supported for interactive, resume, ask, ACP, PR, and issue launches\n",
    );
}

/// For an agent-run flag before a command, says where it goes, as in
/// `fx: put agent-run flags after the command, as in fx ask --model <id>`.
fn writeModelModifierUsage(alloc: Allocator, deps: RunDeps, command: Command, modifiers: LaunchModifiers) !void {
    const example = firstAgentRunFlag(modifiers);
    const routing = modifiers.provider_order_override != null or modifiers.provider_strict_override != null;
    const target: ?[]const u8 = switch (command) {
        .ask => "ask",
        .pr => "pr",
        .issue => "issue",
        // ACP sessions don't apply gateway provider routing.
        .acp => if (routing) null else "acp",
        else => null,
    };
    const message = if (target) |name|
        try alloc.print("fx: put agent-run flags after the command, as in fx {s} {s}\n", .{ name, example })
    else
        try alloc.print("fx: agent-run flags such as {s} apply to a session and to fx ask, fx pr, fx issue, and fx acp\n", .{example[0 .. std.mem.findScalar(u8, example, ' ') orelse example.len]});
    defer alloc.free(message);
    try writeStderr(deps, message);
}

/// The documented spelling of the first agent-run flag set before a command.
fn firstAgentRunFlag(modifiers: LaunchModifiers) []const u8 {
    if (modifiers.permission_override != null) return "--permission-mode <mode>";
    if (modifiers.provider_override != null) return "--provider <name>";
    if (modifiers.model_override != null) return "--model <id>";
    if (modifiers.effort_override != null) return "--effort <level>";
    if (modifiers.fast_override) |fast| return if (fast) "--fast" else "--no-fast";
    if (modifiers.ultrafast_override) |ultrafast| return if (ultrafast) "--ultrafast" else "--no-ultrafast";
    if (modifiers.provider_order_override != null) return "--provider-order <a,b,...>";
    return if (modifiers.provider_strict_override == true) "--provider-strict" else "--no-provider-strict";
}

fn globalLaunchErrorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.MissingAddDirectoryValue => "--add-dir requires a directory path",
        error.MissingModelValue => "--model requires a model id",
        error.MissingProfileValue => "--profile requires a profile name",
        error.InvalidProfileName => "--profile names use lowercase letters, digits, '-', or '_'",
        error.InvalidInstancesValue => "--instances takes a whole number from 1 to 64",
        error.MissingControlDirValue => "--control-dir requires a directory path",
        error.MissingControlKeyFd => "--control-dir requires --control-key-fd <n>, the fd fx reads its signing key from",
        error.MissingControlDirForKey => "--control-key-fd applies only with --control-dir",
        error.InvalidControlKeyFdValue => "--control-key-fd takes a file descriptor number of at least 3",
        error.InvalidEffortValue => "--effort value is not a valid reasoning effort",
        error.InvalidProviderValue => agent_run_flags.valueRule(.provider),
        error.InvalidProviderOrderValue => agent_run_flags.valueRule(.provider_order),
        error.InvalidPermissionModeValue => agent_run_flags.valueRule(.permission_mode),
        error.InvalidToolPlacementOverride => "--tool-placement takes <tool>=always or <tool>=on_demand",
        error.UnknownToolPlacementTool => "--tool-placement names a built-in tool that can move: " ++ config_runtime.tool_placement.movable_list,
        error.InvalidToolPlacementValue => "--tool-placement takes always or on_demand after the tool's name",
        error.UnknownContextLimit => "--context-limit names one of these limits: " ++ config_runtime.context_limits.name_list,
        error.InvalidContextLimitOverride => "--context-limit takes <limit>=<bytes> or <limit>=off",
        error.InvalidContextLimitValue => "--context-limit takes a whole number of bytes or off after its limit's name",
        else => null,
    };
}

const AcpFlag = enum { permission_mode, ask, auto, full_access, yolo, provider, model, effort, fast, no_fast, ultrafast, no_ultrafast, log_file };
const acp_flag_ids = cli_flags.idTable(AcpFlag, builtin_commands.acp_options);

fn parseAcpArgs(alloc: Allocator, args: []const [:0]const u8, bad: *?BadAgentValue) !AcpOptions {
    var opts = AcpOptions{};
    errdefer opts.deinit(alloc);
    var parser: cli_flags.Parser = .init(builtin_commands.acp_options, args);
    while (parser.next() catch return error.InvalidAcpArgs) |item| switch (item) {
        .positional => return error.InvalidAcpArgs,
        .option => |match| {
            const id = acp_flag_ids[match.index].?;
            if (agent_run_flags.fromId(id)) |flag| {
                try applyAgentFlag(alloc, &opts.agent, flag, builtin_commands.acp_options, match, bad);
                continue;
            }
            switch (id) {
                .log_file => opts.log_file = match.value.?,
                else => unreachable,
            }
        },
    };
    return opts;
}

test "ACP arguments take the agent-run flags and a log file" {
    const alloc = std.testing.allocator;
    var bad: ?BadAgentValue = null;
    var enabled = try parseAcpArgs(alloc, &.{ "--model", "provider/astra", "--ultrafast" }, &bad);
    defer enabled.deinit(alloc);
    try std.testing.expectEqualStrings("provider/astra", enabled.agent.model.?);
    try std.testing.expectEqual(@as(?bool, true), enabled.agent.ultrafast);

    var last = try parseAcpArgs(alloc, &.{ "--ultrafast", "--no-ultrafast", "--model=a", "--model", "b", "--effort", "high", "--fast", "--ask", "--provider", "codex", "--log-file", "/tmp/acp.log" }, &bad);
    defer last.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, false), last.agent.ultrafast);
    try std.testing.expectEqualStrings("b", last.agent.model.?);
    try std.testing.expectEqualStrings("high", last.agent.effort.?.label());
    try std.testing.expect(last.agent.fast.?);
    try std.testing.expectEqual(types.PermissionMode.ask, last.agent.permission.?);
    try std.testing.expectEqualStrings("codex", last.agent.provider.?.label());
    try std.testing.expectEqualStrings("/tmp/acp.log", last.log_file.?);

    try std.testing.expectError(error.InvalidAgentRunValue, parseAcpArgs(alloc, &.{ "--effort", "high effort" }, &bad));
    try std.testing.expectEqualStrings("--effort", bad.?.flag);
    try std.testing.expectEqualStrings("high effort", bad.?.value);
    // ACP sessions don't apply gateway provider routing, so the flag isn't offered.
    try std.testing.expectError(error.InvalidAcpArgs, parseAcpArgs(alloc, &.{ "--provider-order", "a" }, &bad));
}

test "pr and issue take the agent-run flags before their context" {
    const alloc = std.testing.allocator;
    var bad: ?BadAgentValue = null;
    var opts = try parseWorkflowArgs(alloc, &.{ "--auto", "--model", "m", "--effort=low", "--provider-order", "a,b", "--create", "fix", "the", "--model", "x" }, &bad);
    defer opts.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.auto, opts.agent.permission.?);
    try std.testing.expectEqualStrings("m", opts.agent.model.?);
    try std.testing.expectEqual(@as(usize, 2), opts.agent.provider_order.?.len);
    try std.testing.expect(opts.create);
    // Flags after the context are part of it.
    try std.testing.expectEqualStrings("fix the --model x", opts.context);

    try std.testing.expectError(error.InvalidAgentRunValue, parseWorkflowArgs(alloc, &.{ "--permission-mode", "sometimes" }, &bad));
    try std.testing.expectEqualStrings("--permission-mode", bad.?.flag);
}

/// Prints the settings `fx config list` or `fx config get` asks for. `get` of a
/// key that isn't set prints nothing and fails, as `git config get` does.
fn runConfigSchema(alloc: Allocator, deps: RunDeps, opts: cli_config.Options) !RunResult {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try settings_schema.write(&out.writer, if (opts.project) .project else .profile);
    try writeStdout(deps, out.written());
    return .handled_success;
}

fn runTheme(alloc: Allocator, cfg: Config, deps: RunDeps, opts: cli_theme.Options) !RunResult {
    if (opts.verb == .schema) {
        // The schema reads no setting, so a profile fx can't read does not
        // stop it, as fx config schema does not.
        var schema_arena: std.heap.ArenaAllocator = .init(alloc);
        defer schema_arena.deinit();
        const schema = try cli_theme.render(schema_arena.allocator(), opts, null, .global);
        try writeStdout(deps, schema.text);
        return .handled_success;
    }
    var startup = deps.load_startup_state_without_credentials(alloc, cfg.default_model, cfg.default_agent_step_limit) catch |err| {
        try writeCommandFailure(alloc, deps, "theme", err, opts.format);
        return .handled_failure;
    };
    defer startup.deinit(alloc);
    try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    // The merge that picked the value says where it is set.
    const setting_origin: cli_theme.SettingOrigin = if (startup.theme_setting_source == .user_workspace) .workspace else .global;
    const output = try cli_theme.render(arena_state.allocator(), opts, startup.theme, setting_origin);
    try writeFormattedOutput(deps, output.text, opts.format);
    return if (output.failed) .handled_failure else .handled_success;
}

fn runConfig(alloc: Allocator, cfg: Config, deps: RunDeps, opts: cli_config.Options) !RunResult {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    var paths = try config_runtime.discoverPaths(alloc, workspace_root);
    defer paths.deinit(alloc);

    var failed_file: ?[]const u8 = null;
    var loaded = cli_config.load(alloc, paths, workspace_root, opts.scope, &failed_file) catch |err| {
        const file = failed_file orelse return err;
        const message = try alloc.print("{s} {s}", .{ file, cli_config.loadFailureReason(err) });
        defer alloc.free(message);
        if (opts.format == .json) {
            try writeJsonCommandFailure(alloc, deps, "config", err, message);
        } else {
            try writeStderrLine(alloc, deps, "fx config: {s}\n", message);
        }
        return .handled_failure;
    };
    defer loaded.deinit(alloc);

    // list shows what each file sets, as git config --list does. get without a
    // scope reports the value a run uses, defaults included, so it reads the
    // settings the runtime resolves.
    var resolved_arena: std.heap.ArenaAllocator = .init(alloc);
    defer resolved_arena.deinit();
    const shown: []const settings_entries.Entry = if (opts.scope == .all and opts.key != null)
        resolvedConfigEntries(alloc, resolved_arena.allocator(), cfg, deps, opts.format, workspace_root, loaded.entries.items) catch |err| blk: {
            debug_trace.logf("config", "resolving settings failed err={s}; showing file values", .{@errorName(err)});
            break :blk loaded.entries.items;
        }
    else
        loaded.entries.items;

    const matches: ?[]settings_entries.Entry = if (opts.key) |key|
        try cli_config.lookupEntries(alloc, shown, key)
    else
        null;
    defer if (matches) |found| alloc.free(found);
    const entries = matches orelse shown;
    const snapshot: output_contracts.ConfigSnapshot = .{
        .entries = entries,
        .unknown = if (opts.key == null) loaded.unknown else &.{},
        .workspace_root = workspace_root,
        .show_origin = opts.show_origin,
        .value_only = opts.key != null and entries.len == 1 and cli_config.sameEntryKey(entries[0].key, opts.key.?),
    };
    if (opts.format == .text) {
        for (snapshot.unknown) |unknown| {
            const message = try settings_messages.formatUnknownSetting(alloc, unknown.key, unknown.file);
            defer alloc.free(message);
            try writeStderrLine(alloc, deps, "fx config: {s}\n", message);
        }
    }

    // Like git config --get, a key with no value prints nothing and exits 1;
    // JSON names the key, so a script can tell why.
    if (opts.format == .json and opts.key != null and entries.len == 0) {
        const message = try alloc.print("{s} isn't set", .{opts.key.?});
        defer alloc.free(message);
        try writeJsonCommandFailureCode(alloc, deps, "config", "ConfigKeyNotSet", message);
        return .handled_failure;
    }
    const text = try snapshot.render(alloc, opts.format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, opts.format);
    return if (opts.key != null and entries.len == 0) .handled_failure else .handled_success;
}

/// The entries `fx config get` looks a key up in without a scope: each value
/// as a run resolves it, through the same `resolveSettings` the session uses.
fn resolvedConfigEntries(
    alloc: Allocator,
    arena: Allocator,
    cfg: Config,
    deps: RunDeps,
    format: output_contracts.OutputFormat,
    workspace_root: []const u8,
    set: []const settings_entries.Entry,
) ![]settings_entries.Entry {
    var detailed = try config_runtime.loadMergedSettingsDetailed(alloc, workspace_root);
    defer detailed.deinit(alloc);
    // The same warnings fx status prints, such as a profile fx rejects, which
    // explain a value shown as the default.
    if (format == .text) try writeConfigDiagnostics(alloc, deps, detailed.diagnostics);
    var state = startup_state.StartupState{ .agent_step_limit = cfg.default_agent_step_limit };
    defer state.deinit(alloc);
    state.model_source = detailed.model_source orelse .compiled_default;
    try startup_state.resolveSettings(alloc, &state, &detailed);
    const selection = try config_runtime.selectProviderModel(cfg.default_model, &detailed.settings, null, config_runtime.modelEnvOverride());
    const entries = try cli_config.effectiveEntries(arena, &state, selection.provider, set, .of(&detailed));
    // Values borrow from `state`, which is freed on return.
    for (entries) |*entry| entry.value = try dupeJsonValue(arena, entry.value);
    return entries;
}

fn dupeJsonValue(arena: Allocator, value: std.json.Value) !std.json.Value {
    return switch (value) {
        .string => |text| .{ .string = try arena.dupe(u8, text) },
        .number_string => |text| .{ .number_string = try arena.dupe(u8, text) },
        .array => |array| blk: {
            var copy: std.json.Array = .init(arena);
            for (array.items) |item| try copy.append(try dupeJsonValue(arena, item));
            break :blk .{ .array = copy };
        },
        else => value,
    };
}

const workspace_write_message = "preferences apply to every workspace, so set and unset don't take --workspace";

/// Saves what `fx config set` or `fx config unset` asks for to the profile's
/// top level and prints one line naming the key, the value, and the file.
/// `command` is the group the person typed, `config` or `theme` for
/// `fx theme set`, and names it in each message.
fn runConfigWrite(alloc: Allocator, deps: RunDeps, opts: cli_config.Options, comptime command: []const u8) !RunResult {
    const message_line = "fx " ++ command ++ ": {s}\n";
    const agent_is_fx = hooks_host.trust.refusedForAgent(io_mod.getenv("AI_AGENT"));
    var problem: cli_config.WriteProblem = .none;
    const planned = cli_config.change(opts, agent_is_fx, &problem) catch |err| {
        const message = try cli_config.formatWriteProblem(alloc, opts.key.?, opts.value, problem, "fx " ++ command);
        defer alloc.free(message);
        if (opts.format == .json) {
            try writeJsonCommandFailure(alloc, deps, command, err, message);
        } else {
            try writeStderrLine(alloc, deps, message_line, message);
        }
        return usage_failure;
    };
    if (try cli_config.checkThemeValue(alloc, planned.patch)) |message| {
        defer alloc.free(message);
        if (opts.format == .json) {
            try writeJsonCommandFailure(alloc, deps, command, error.InvalidConfigValue, message);
        } else {
            try writeStderrLine(alloc, deps, message_line, message);
        }
        return usage_failure;
    }

    var patch = planned.patch;
    patch.from_fx_config = true;
    var outcome = config_runtime.setUserPreferences(alloc, patch) catch |err| {
        const message = try alloc.print("failed to save {s}/settings.json: {s}", .{ profile_paths.displayRoot(), cli_config.saveFailureReason(err) });
        defer alloc.free(message);
        if (opts.format == .json) {
            try writeJsonCommandFailure(alloc, deps, command, err, message);
        } else {
            try writeStderrLine(alloc, deps, message_line, message);
        }
        return .handled_failure;
    };
    defer outcome.deinit(alloc);

    const snapshot: output_contracts.ConfigChangeSnapshot = .{
        .unset = opts.action == .unset,
        .key = opts.key.?,
        .value = planned.value,
        .changed = outcome == .committed,
    };
    const text = try snapshot.render(alloc, opts.format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, opts.format);
    if (try cli_config.themeWarning(alloc, planned.patch)) |warning| {
        defer alloc.free(warning);
        try writeStderrLine(alloc, deps, message_line, warning);
    }
    const older = cli_config.olderWordOf(opts.key.?, opts.value);
    if (older.count() > 0) {
        var warning: std.Io.Writer.Allocating = .init(alloc);
        defer warning.deinit();
        try config_runtime.tool_placement.writeCommandLineWarning(&warning.writer, older, command_specs.old_spelling_removal);
        try writeStderrLine(alloc, deps, message_line, warning.written());
    }
    return .handled_success;
}

fn writeStderrLine(alloc: Allocator, deps: RunDeps, comptime format: []const u8, value: []const u8) !void {
    const line = try alloc.print(format, .{value});
    defer alloc.free(line);
    try writeStderr(deps, line);
}

fn modelsListArgs(rest: []const [:0]const u8) []const [:0]const u8 {
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "ls")) return rest[1..];
    return rest;
}

fn parseLocalSurfaceArgs(args: []const [:0]const u8) !LocalSurfaceOptions {
    var options = LocalSurfaceOptions{};
    var parser: cli_flags.Parser = .init(builtin_commands.json_only_options, args);
    while (parser.next() catch return error.InvalidLocalSurfaceArgs) |item| switch (item) {
        .positional => return error.InvalidLocalSurfaceArgs,
        .option => options.format = .json,
    };
    return options;
}

const DoctorOptions = struct {
    format: output_contracts.OutputFormat = .text,
    fix: bool = false,
    deep: bool = false,
    /// Never empty: a run that names no area is a usage error.
    areas: doctor_areas.Selection = .empty,
};
const DoctorFlag = enum { json, all, fix, deep };
const doctor_flag_ids = cli_flags.idTable(DoctorFlag, builtin_commands.doctor_options);

/// Why a `fx doctor` command line names nothing doctor can check.
const DoctorAreaProblem = union(enum) {
    /// No area and no `--all`.
    missing,
    /// A word that names no area; it borrows from the arguments.
    unknown: []const u8,
    /// A `--<name>` flag that looks like an area name rather than a doctor flag.
    area_flag: struct { flag: []const u8, suggestion: doctor_areas.Area },
};

const DoctorArgs = union(enum) {
    run: DoctorOptions,
    area_problem: DoctorAreaProblem,
};

fn nearestArea(word: []const u8) ?doctor_areas.Area {
    if (doctor_areas.Area.parse(word)) |exact| return exact;
    var nearest: cli_flags.Nearest = .{ .word = word };
    for (std.enums.values(doctor_areas.Area)) |area| nearest.offer(@tagName(area));
    return if (nearest.best) |best| doctor_areas.Area.parse(best) else null;
}

fn nearestAreaFlag(flag: []const u8) ?doctor_areas.Area {
    if (!std.mem.startsWith(u8, flag, "--") or flag.len <= 2) return null;
    return nearestArea(flag[2..]);
}

fn configuredMcpServerCount(alloc: Allocator, cfg: Config) ?usize {
    // The usage error must still print when cwd or MCP config cannot be read.
    const workspace_root = io_mod.realpathAlloc(alloc, ".") catch return null;
    defer alloc.free(workspace_root);
    var inspection = cfg.inspect_mcp_local_config(alloc, workspace_root) catch return null;
    defer inspection.deinit(alloc);
    if (inspection.inspection_error != null or inspection.profile_diagnostic == .failed) return null;
    return inspection.snapshot.servers.len;
}

/// The usage error for a doctor command line that names no area doctor
/// knows: on stderr, or as JSON on stdout with `--json`. It starts no checks.
fn writeDoctorAreaProblem(alloc: Allocator, cfg: Config, deps: RunDeps, problem: DoctorAreaProblem, json: bool) !void {
    var usage_error: output_contracts.DoctorAreaUsageSnapshot = .{
        .deadline_ms = doctor_probes.deadlineMs(),
        .mcp_servers = configuredMcpServerCount(alloc, cfg),
    };
    switch (problem) {
        .missing => {},
        .unknown => |word| {
            usage_error.unknown = word;
            usage_error.suggestion = nearestArea(word);
        },
        .area_flag => |flag| {
            usage_error.unknown = flag.flag;
            usage_error.unknown_is_flag = true;
            usage_error.suggestion = flag.suggestion;
        },
    }
    if (json) {
        const text = try usage_error.renderJson(alloc);
        defer alloc.free(text);
        return writeJsonLine(deps, text);
    }
    const text = try usage_error.renderText(alloc);
    defer alloc.free(text);
    try writeStderr(deps, text);
}

/// `--fix` and `--deep` change only the session check, so either one checks
/// sessions when no area names them.
fn parseDoctorArgs(args: []const [:0]const u8) error{InvalidLocalSurfaceArgs}!DoctorArgs {
    var options = DoctorOptions{};
    var all = false;
    var unknown: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.doctor_options, args);
    while (parser.next() catch |err| switch (err) {
        error.InvalidFlag => {
            if (parser.failure) |failure| switch (failure) {
                .unknown => |flag| if (flag.suggestion == null) if (nearestAreaFlag(flag.flag)) |area| {
                    return .{ .area_problem = .{ .area_flag = .{ .flag = flag.flag, .suggestion = area } } };
                },
                else => {},
            };
            return error.InvalidLocalSurfaceArgs;
        },
    }) |item| switch (item) {
        .positional => |word| if (doctor_areas.Area.parse(word)) |area| options.areas.insert(area) else if (unknown == null) {
            unknown = word;
        },
        .option => |match| switch (doctor_flag_ids[match.index].?) {
            .json => options.format = .json,
            .all => all = true,
            .fix => options.fix = true,
            .deep => options.deep = true,
        },
    };
    if (unknown) |word| return .{ .area_problem = .{ .unknown = word } };
    if (all) options.areas = .full;
    if (options.fix or options.deep) options.areas.insert(.sessions);
    if (options.areas.count() == 0) return .{ .area_problem = .missing };
    return .{ .run = options };
}

test "doctor checks only the areas named, every area with --all, and sessions for --fix and --deep" {
    const Case = struct { args: []const [:0]const u8, areas: []const doctor_areas.Area };
    const cases = [_]Case{
        .{ .args = &.{"mcp"}, .areas = &.{.mcp} },
        .{ .args = &.{ "themes", "--json", "mcp", "mcp" }, .areas = &.{ .mcp, .themes } },
        .{ .args = &.{"--deep"}, .areas = &.{.sessions} },
        .{ .args = &.{ "git", "--fix" }, .areas = &.{ .sessions, .git } },
        .{ .args = &.{ "--all", "mcp" }, .areas = std.enums.values(doctor_areas.Area) },
    };
    for (cases) |case| {
        const parsed = try parseDoctorArgs(case.args);
        var expected: doctor_areas.Selection = .empty;
        for (case.areas) |area| expected.insert(area);
        try std.testing.expect(parsed.run.areas.eql(expected));
    }
    try std.testing.expectEqual(DoctorAreaProblem.missing, (try parseDoctorArgs(&.{})).area_problem);
    try std.testing.expectEqual(DoctorAreaProblem.missing, (try parseDoctorArgs(&.{"--json"})).area_problem);
    // An unknown word wins over --all, so a typo is never checked as everything.
    try std.testing.expectEqualStrings("mpc", (try parseDoctorArgs(&.{ "--all", "mpc", "auht" })).area_problem.unknown);
    // Flag-shaped area names suggest the positional area instead of a bare unknown-flag error.
    const install_flag = (try parseDoctorArgs(&.{"--install"})).area_problem.area_flag;
    try std.testing.expectEqualStrings("--install", install_flag.flag);
    try std.testing.expectEqual(doctor_areas.Area.install, install_flag.suggestion);
    const mcps_flag = (try parseDoctorArgs(&.{ "--all", "--mcps" })).area_problem.area_flag;
    try std.testing.expectEqualStrings("--mcps", mcps_flag.flag);
    try std.testing.expectEqual(doctor_areas.Area.mcp, mcps_flag.suggestion);
    // Real-flag typos and unrelated flags keep the standard flag error path.
    try std.testing.expectError(error.InvalidLocalSurfaceArgs, parseDoctorArgs(&.{"--al"}));
    try std.testing.expectError(error.InvalidLocalSurfaceArgs, parseDoctorArgs(&.{ "mcp", "--bogus" }));
}

/// The network and process checks `fx doctor` started, until `wait` stops
/// and joins them. Probes are allocated with `std.heap.c_allocator` and left
/// to the process exit, which follows the report.
const DoctorProbes = struct {
    deadline: i64,
    /// The limit `deadline` ends, in milliseconds.
    limit_ms: i64,
    catalog: ?*doctor_probes.CatalogProbe = null,
    /// The MCP server checks first, then gh.
    processes: std.ArrayList(*doctor_probes.ProcessProbe) = .empty,
    server_children: usize = 0,
    /// The MCP server checks, which `wait` starts from as slots free.
    servers: doctor_probes.ServerChecks = .{},
    gh: ?*doctor_probes.ProcessProbe = null,
    waiters: std.Io.Group = .init,
    mcp_statuses: []const mcp_runtime.Status = &.{},
    mcp_checked: bool = false,
    /// Watches stdout while doctor waits on its checks. When the terminal
    /// hangs up, no check starts, `wait` stops the ones running, and doctor
    /// exits quietly with no report (`tests/tla/cli_hangup/CliHangup.tla`
    /// `GoneIsQuiet`).
    hangup_watch: *StdoutHangupWatch,

    /// Starts the provider, MCP server, and gh checks of the areas in
    /// `areas`, and no other. Whatever it started before an error is still in
    /// `self`, for `wait` to stop.
    fn start(self: *DoctorProbes, cfg: Config, deps: RunDeps, snapshot: *const doctor_runtime.Snapshot, workspace_root: []const u8, areas: doctor_areas.Selection) !void {
        const probe_alloc = std.heap.c_allocator;
        // An expired login is reported as it is: doctor never refreshes it. A
        // configured provider's model list comes from its settings, with no
        // request, so asking it would confirm nothing.
        if (areas.contains(.auth) and snapshot.auth.missingHelp(.cli) == null and !snapshot.auth.expired and snapshot.model.len > 0 and snapshot.provider != .configured) {
            try self.startCatalog(cfg, deps, snapshot.model);
        }
        const load_mcp_host = if (areas.contains(.mcp)) cfg.load_mcp_host else null;
        if (load_mcp_host) |load| {
            // A config doctor cannot load is already a check of its own.
            const doctor_host = load(probe_alloc, workspace_root, cfg.tool_set.registry, .{}) catch |err| blk: {
                debug_trace.logf("doctor", "MCP server checks skipped: host failed to load err={s}", .{@errorName(err)});
                break :blk null;
            };
            if (doctor_host) |loaded_host| {
                self.mcp_statuses = try loaded_host.runtime.statuses(probe_alloc);
                const exe_path = try self_exe.pathForReexec(probe_alloc);
                defer self.server_children = self.processes.items.len;
                self.servers = try doctor_probes.startServerChildren(probe_alloc, &self.waiters, &self.processes, self.mcp_statuses, exe_path, self.deadline, self.limit_ms, doctor_probes.serverCap(), &self.hangup_watch.hung_up);
                self.mcp_checked = true;
            }
        }
        // gh matters only to fx pr and fx issue, which need a repository; outside
        // one, doctor does not run it, so gh writes nothing on its behalf. Unit
        // tests run inside this repository and must not reach GitHub.
        if (areas.contains(.git) and snapshot.in_git_repository and !builtin.is_test) {
            self.gh = try doctor_probes.startGh(probe_alloc, &self.waiters, &self.processes, &self.hangup_watch.hung_up);
        }
    }

    /// Starts the provider catalog request, when the provider has a catalog.
    fn startCatalog(self: *DoctorProbes, cfg: Config, deps: RunDeps, model: []const u8) !void {
        const probe_alloc = std.heap.c_allocator;
        const startup = try probe_alloc.create(startup_state.StartupState);
        var sign_in_transport = self.hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
        startup.* = (if (cfg.auth_mode == .host_managed)
            deps.load_catalog_startup_state_with_auth_mode(probe_alloc, cfg.secret_store, cfg.default_model, cfg.default_agent_step_limit, cfg.auth_mode, null, null)
        else
            deps.load_startup_state(probe_alloc, sign_in_transport.provider(), cfg.secret_store, cfg.default_model, cfg.default_agent_step_limit)) catch |err| {
            if (self.hangup_watch.hungUp()) return error.TerminalHungUp;
            // Startup itself refuses this setup, and the config check says why.
            debug_trace.logf("doctor", "provider check skipped: startup state failed err={s}", .{@errorName(err)});
            return;
        };
        // The terminal hung up while a sign-in refresh waited: doctor starts
        // no check.
        if (self.hangup_watch.hungUp()) return error.TerminalHungUp;
        var available = cfg.provider_set;
        available.definitions = startup.configured_providers.definitions;
        const catalog = available.select(startup.provider).cli_model_catalog orelse return;
        const probe = try probe_alloc.create(doctor_probes.CatalogProbe);
        probe.* = .{
            .provider = catalog,
            .access = startup.modelCatalogAccess(),
            .endpoint = cfg.models_path,
            .model = try probe_alloc.dupe(u8, model),
        };
        probe.start();
        self.catalog = probe;
    }

    /// Waits for the checks until the deadline, then stops and joins them.
    /// The ending signal that stopped the checks, if one did.
    fn wait(self: *DoctorProbes, alloc: Allocator, progress: *DoctorProgress, provider: model_provider.ProviderId) ?std.posix.SIG {
        var observer: ProbeProgress = .{ .alloc = alloc, .progress = progress, .provider = provider };
        const hook: ?doctor_probes.Progress = if (progress.enabled) .{
            .context = &observer,
            .report = ProbeProgress.report,
        } else null;
        return doctor_probes.waitWithProgress(
            self.deadline,
            self.catalog,
            self.processes.items,
            self.server_children,
            &self.waiters,
            &self.servers,
            &self.hangup_watch.hung_up,
            hook,
        );
    }

    /// One line on stderr while doctor waits on its network checks, so a slow
    /// one does not look like a hang.
    fn writeWaitNotice(self: *const DoctorProbes, alloc: Allocator, progress: *DoctorProgress, provider: model_provider.ProviderId, deadline_ms: i64) !void {
        if (!progress.enabled or self.hangup_watch.hungUp() or doctor_probes.stopRequested()) return;
        const catalog_started = if (self.catalog) |catalog| catalog.start_error == null else false;
        var servers: usize = 0;
        for (self.processes.items[0..self.server_children]) |probe| {
            if (!probe.not_started and probe.spawn_error == null) servers += 1;
        }
        const gh_started = if (self.gh) |gh| !gh.not_started and gh.spawn_error == null else false;
        const notice = try doctor_probes.waitNotice(alloc, .{
            .provider = if (catalog_started) provider else null,
            .mcp_servers = servers,
            .gh = if (gh_started) .checking else .not_checked,
        }, deadline_ms) orelse return;
        defer alloc.free(notice);
        progress.line(notice);
    }

    /// The probe check lines, and what doctor found for each MCP server.
    fn checks(
        self: *const DoctorProbes,
        alloc: Allocator,
        provider: model_provider.ProviderId,
        deadline_ms: i64,
        out: *std.ArrayList(doctor_runtime.Check),
        results: *std.ArrayList(output_contracts.McpServerResult),
    ) !void {
        if (self.catalog) |probe| try doctor_probes.catalogChecks(out, alloc, probe, provider, deadline_ms);
        try doctor_probes.serverStatusChecks(out, alloc, self.mcp_statuses);
        try doctor_probes.serverChildChecks(out, results, alloc, self.processes.items[0..self.server_children], deadline_ms);
        try doctor_probes.ghCheck(out, alloc, self.gh, deadline_ms);
    }
};

/// The line `fx logout` writes to a terminal's stderr while it waits for the
/// provider to revoke the login, so a slow provider does not look like a hang.
/// Like doctor's wait notice, pipes and unit tests never get it.
const LogoutWaitLine = struct {
    deps: RunDeps,
    text: []const u8,

    const request_s = oauth_transport.default_request_timeout_ms / std.time.ms_per_s;
    const codex = std.fmt.comptimePrint("revoking the Codex login at OpenAI (up to {d} s)...\n", .{request_s});
    const grok = std.fmt.comptimePrint("revoking the Grok login at xAI (up to {d} s)...\n", .{request_s});
    const google = std.fmt.comptimePrint("disconnecting your Google Account (up to {d} s)...\n", .{request_s});
    /// The fx login asks for its issuer's endpoints, then revokes two tokens
    /// (`login_flow.revokeLoggedOutSession`), each request with its own limit.
    const fx_login = std.fmt.comptimePrint("revoking the fx login at Vercel (up to {d} s)...\n", .{3 * request_s});

    /// Before a retry of sign-outs that earlier logouts kept
    /// (`pending_revocation.retry`), which sends one sign-out after another.
    const codex_kept = std.fmt.comptimePrint("revoking earlier Codex sign-outs at OpenAI (up to {d} s each)...\n", .{request_s});
    const grok_kept = std.fmt.comptimePrint("revoking earlier Grok sign-outs at xAI (up to {d} s each)...\n", .{request_s});
    const google_kept = std.fmt.comptimePrint("revoking earlier Google sign-outs (up to {d} s each)...\n", .{request_s});
    const fx_login_kept = std.fmt.comptimePrint("revoking earlier fx sign-outs at Vercel (up to {d} s each)...\n", .{3 * request_s});
    const mcp_kept = std.fmt.comptimePrint("revoking earlier MCP sign-outs at their servers (up to {d} s each)...\n", .{request_s});

    fn notice(self: *const LogoutWaitLine) ?oauth.BeforeRevocation {
        if (builtin.is_test or !stderrIsTerminal()) return null;
        return .{ .context = self, .run = write };
    }

    fn write(context: *const anyopaque) void {
        const self: *const LogoutWaitLine = @ptrCast(@alignCast(context));
        writeStderr(self.deps, self.text) catch |err| {
            debug_trace.logf("auth", "logout wait line not written err={s}", .{@errorName(err)});
        };
    }
};

/// Ends `fx login`, or the sign-in of `fx provider`, before its first request
/// when its terminal hung up, with the same check each sign-in starts with.
fn failIfLoginTerminalHungUp() error{TerminalHungUp}!void {
    try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
}

/// Revokes the provider's sign-outs that earlier logouts kept because it did
/// not confirm them (`pending_revocation`). A refused retry keeps them for the
/// next one and prints nothing: the logout that kept them already warned.
/// Sign-outs fx dropped before it could revoke them get one stderr line.
/// `hangup_watch` stops the revocation in flight when the terminal hangs up;
/// it stays kept, and fx exits quietly (`tests/tla/cli_hangup/CliHangup.tla`
/// `GoneIsQuiet`).
fn retryKeptSignOuts(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
    hangup_watch: *StdoutHangupWatch,
    provider: model_provider.ProviderId,
) error{TerminalHungUp}!void {
    const Retry = *const fn (Allocator, oauth_transport.Provider, ?oauth.BeforeRevocation) pending_revocation.RetryOutcome;
    const source: pending_revocation.Source, const label: []const u8, const wait_text: []const u8, const retry: Retry = switch (provider) {
        .codex => .{ .codex, "Codex", LogoutWaitLine.codex_kept, chatgpt_oauth.retryKeptSignOuts },
        .grok => .{ .grok, "Grok", LogoutWaitLine.grok_kept, grok_oauth.retryKeptSignOuts },
        .google => .{ .google, "Google", LogoutWaitLine.google_kept, google_oauth.retryKeptSignOuts },
        .gateway => .{ .fx_login, "Vercel", LogoutWaitLine.fx_login_kept, login_flow.retryKeptSignOuts },
        .configured => return,
    };
    var transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
    const wait_line: LogoutWaitLine = .{ .deps = deps, .text = wait_text };
    const outcome = retry(alloc, transport.provider(), wait_line.notice());
    writeDroppedKeptSignOuts(alloc, deps, hangup_watch, label, outcome.dropped) catch |err| {
        // Nobody heard of the dropped count, so it stays in the record for
        // the next retry to tell. Only a hang-up, of stdout or of stderr,
        // ends fx quietly; a line that failed on a live terminal, such as on
        // a full disk, leaves the command to go on and end as it would.
        pending_revocation.endDropped(alloc, source, outcome, .not_told);
        if (err == error.TerminalHungUp or hangup_watch.hungUp()) return error.TerminalHungUp;
        return;
    };
    pending_revocation.endDropped(alloc, source, outcome, .told);
}

/// `retryKeptSignOuts` for a command that runs no watch of its own: stdout is
/// watched only while the retry waits.
fn retryKeptSignOutsWatched(alloc: Allocator, cfg: Config, deps: RunDeps, provider: model_provider.ProviderId) error{TerminalHungUp}!void {
    var hangup_watch: StdoutHangupWatch = .{};
    hangup_watch.start();
    defer hangup_watch.stop();
    try retryKeptSignOuts(alloc, cfg, deps, &hangup_watch, provider);
}

/// Tells the person on stderr how many of `provider`'s kept sign-outs fx
/// dropped before it could revoke them, when the retry reports any. Fails with
/// `error.TerminalHungUp` when stdout's terminal hung up or stderr's did as the
/// line was written, and with `error.NotTold` when the line could not be made
/// or written otherwise: either way nobody heard of them, and the caller puts
/// the count back, and ends quietly on a hang-up
/// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
fn writeDroppedKeptSignOuts(alloc: Allocator, deps: RunDeps, hangup_watch: *StdoutHangupWatch, provider: []const u8, dropped: u32) error{ NotTold, TerminalHungUp }!void {
    if (hangup_watch.hungUp()) return error.TerminalHungUp;
    if (dropped == 0) return;
    const notice: pending_revocation.DroppedNotice = .{ .count = dropped, .provider = provider };
    const line = alloc.print("fx: {f}\n", .{notice}) catch |err| {
        debug_trace.logf("auth", "dropped kept sign-outs not reported, kept for the next retry provider={s} count={d} err={s}", .{ provider, dropped, @errorName(err) });
        return error.NotTold;
    };
    defer alloc.free(line);
    writeStderr(deps, line) catch |err| {
        debug_trace.logf("auth", "dropped kept sign-outs not reported, kept for the next retry provider={s} count={d} err={s}", .{ provider, dropped, @errorName(err) });
        if (err == error.TerminalHungUp) return error.TerminalHungUp;
        return error.NotTold;
    };
}

test "the dropped kept sign-outs are told on a working terminal, and kept back when they cannot be" {
    const alloc = std.testing.allocator;
    // The test runner's stdout is a pipe, never a terminal that hung up.
    var live: StdoutHangupWatch = .{};
    var recorder: StderrRecorder = .{};
    const working: RunDeps = .{ .stderr_ctx = &recorder, .write_stderr = StderrRecorder.write };
    try writeDroppedKeptSignOuts(alloc, working, &live, "Codex", 2);
    const line = "fx: 2 earlier Codex sign-outs were dropped before fx could revoke them; they may stay active until they expire.\n";
    try std.testing.expectEqual(line.len, recorder.bytes);
    // Nothing dropped: nothing to tell.
    try writeDroppedKeptSignOuts(alloc, working, &live, "Codex", 0);
    try std.testing.expectEqual(line.len, recorder.bytes);

    // stderr's own terminal hung up, while stdout, such as a file, still works.
    const hung_up_stderr: RunDeps = .{ .write_stderr = writeStdoutHungUp };
    try std.testing.expectError(error.TerminalHungUp, writeDroppedKeptSignOuts(alloc, hung_up_stderr, &live, "Codex", 2));
    // A stderr that fails without a hang-up, such as /dev/full.
    const failing: RunDeps = .{ .write_stderr = writeStdoutBrokenPipe };
    try std.testing.expectError(error.NotTold, writeDroppedKeptSignOuts(alloc, failing, &live, "Codex", 2));

    // The watch saw the hang-up: nothing is written, even with nothing dropped.
    var gone: StdoutHangupWatch = .{};
    gone.hung_up.store(true, .seq_cst);
    try std.testing.expectError(error.TerminalHungUp, writeDroppedKeptSignOuts(alloc, working, &gone, "Codex", 2));
    try std.testing.expectError(error.TerminalHungUp, writeDroppedKeptSignOuts(alloc, working, &gone, "Codex", 0));
    try std.testing.expectEqual(line.len, recorder.bytes);
}

/// Whether doctor's stderr is a terminal, for its wait notice.
fn stderrIsTerminal() bool {
    return std.Io.File.stderr().isTty(io_mod.getIo()) catch false;
}

/// The local checks with the probe checks after them. The provider's answer
/// replaces the local auth line, which only saw a credential; a credential
/// the provider was asked about and never answered for is not confirmed.
/// `unconfirmed` holds that line's detail, which the caller frees.
fn mergeDoctorChecks(
    alloc: Allocator,
    local: []const doctor_runtime.Check,
    probe_checks: []const doctor_runtime.Check,
    provider_asked: bool,
    out: *std.ArrayList(doctor_runtime.Check),
    unconfirmed: *?[]u8,
) !void {
    var verified_auth = false;
    for (probe_checks) |entry| verified_auth = verified_auth or entry.name == .auth;
    for (local) |entry| {
        if (entry.name == .auth and entry.status == .ok) {
            if (verified_auth) continue;
            if (provider_asked) {
                unconfirmed.* = try alloc.print("{s}; the provider did not confirm it", .{entry.detail});
                try out.append(alloc, .{ .name = entry.name, .status = .warn, .detail = unconfirmed.*.?, .fix = doctor_areas.Area.again(.auth) ++ " once the provider check passes" });
                continue;
            }
        }
        try out.append(alloc, entry);
    }
    try out.appendSlice(alloc, probe_checks);
}

/// The lines doctor adds to its MCP area beside the ones its checks gave. Each
/// one stands on its own, whatever other MCP lines the area has:
/// - an MCP config fx could not read fails, unless the profile's own line
///   already says it could not be loaded;
/// - servers that are configured but that doctor did not check, as with no
///   HOME or a config fx could not read, where fx starts no MCP server, are
///   counted with the reason;
/// - an area with no server, nothing unread, and no other line says that no
///   server is configured.
/// Each detail it prints is allocated in `details`.
fn appendMcpAreaChecks(
    alloc: Allocator,
    details: Allocator,
    checks: *std.ArrayList(doctor_runtime.Check),
    inspection: *const mcp_health.LocalConfigInspection,
    servers_checked: bool,
) !void {
    if (inspection.inspection_error) |reason| if (inspection.profile_diagnostic != .failed) {
        try checks.append(alloc, .{
            .name = .mcp_config,
            .status = .fail,
            .detail = try details.print("the MCP config could not be read: {f}", .{error_words.named(reason)}),
            .fix = profile_paths.displayText("check that .mcp.json and ~/.fx/mcp.json can be read, then " ++ doctor_areas.Area.again(.mcp)),
        });
    };
    const configured = inspection.snapshot.servers.len;
    if (configured > 0 and !servers_checked) {
        const Why = struct { reason: []const u8, fix: []const u8 };
        const why: Why = if (io_mod.homeDir() == null)
            .{ .reason = io_mod.no_home_dir_reason, .fix = "set HOME, then " ++ doctor_areas.Area.again(.mcp) }
        else if (inspection.inspection_error != null)
            .{ .reason = "the MCP config could not be read", .fix = "fix the MCP config, then " ++ doctor_areas.Area.again(.mcp) }
        else
            .{ .reason = "fx could not load them", .fix = "fx mcp list" };
        try checks.append(alloc, .{
            .name = .mcp,
            .status = .warn,
            .detail = try details.print("{d} MCP server{s} not checked: {s}", .{
                configured,
                if (configured == 1) " was" else "s were",
                why.reason,
            }),
            .fix = why.fix,
        });
        return;
    }
    if (configured > 0 or inspection.inspection_error != null) return;
    for (checks.items) |entry| if (entry.name.area() == .mcp) return;
    try checks.append(alloc, .{ .name = .mcp_config, .status = .ok, .detail = "no MCP server is configured" });
}

/// `fx doctor <area>...`: the local checks of the areas named, then their
/// provider, MCP, and gh checks under one deadline (`doctor_probes.zig`). An
/// area the person did not name starts nothing. Exits 1 when a check fails.
fn runDoctor(alloc: Allocator, cfg: Config, deps: RunDeps, opts: DoctorOptions) !RunResult {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    const stderr_tty = !builtin.is_test and stderrIsTerminal();
    var progress: DoctorProgress = .{
        .deps = deps,
        // Text runs emit plain progress on non-TTY stderr too (so piped callers
        // and models see progress), while `--json` stays quiet on stderr.
        .enabled = opts.format == .text and !builtin.is_test,
        .erase = stderr_tty and !terminal_env.dumbTerminal(),
        .columns = if (stderr_tty) terminal_env.stderrColumns() else null,
    };
    // Never leaves a progress line above the report, or above an error, on an erasable TTY.
    defer progress.clear();
    if (progress.erase) progress.line("checking fx setup...\n");
    var mcp_inspection = try cfg.inspect_mcp_local_config(alloc, workspace_root);
    defer mcp_inspection.deinit(alloc);
    // A rule warning's advice names the configured servers; an MCP config fx can't read costs only that.
    const mcp_servers: [][]u8 = if (cfg.mcp_server_names) |names| names(alloc, workspace_root) catch |err| blk: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf("doctor", "MCP servers unread for rule warnings err={s}", .{@errorName(err)});
        break :blk &.{};
    } else &.{};
    defer {
        for (mcp_servers) |name| alloc.free(name);
        if (mcp_servers.len > 0) alloc.free(mcp_servers);
    }
    var snapshot = try doctor_runtime.collect(
        alloc,
        cfg.secret_store,
        cfg.default_model,
        cfg.default_agent_step_limit,
        mcp_inspection.profile_diagnostic,
        mcp_inspection.snapshot.configuration_issues,
        .{
            .version = cfg.version,
            .channel = cfg.build_channel.label(),
            .skill_root_policy = cfg.skill_root_policy,
            .summarize_hooks = deps.summarize_hooks,
            .areas = opts.areas,
            .tools = cfg.tool_set.registry,
            .mcp_servers = mcp_servers,
        },
    );
    defer snapshot.deinit(alloc);
    progress.clear();

    var hangup_watch: StdoutHangupWatch = .{};
    hangup_watch.start();
    defer hangup_watch.stop();
    const deadline_ms = doctor_probes.deadlineMs();
    var probes: DoctorProbes = .{ .deadline = io_mod.milliTimestamp() + deadline_ms, .limit_ms = deadline_ms, .hangup_watch = &hangup_watch };
    const started = probes.start(cfg, deps, &snapshot, workspace_root, opts.areas);
    probes.writeWaitNotice(alloc, &progress, snapshot.provider, deadline_ms) catch |err| {
        debug_trace.logf("doctor", "wait notice not written err={s}", .{@errorName(err)});
    };

    var state_checks: std.ArrayList(doctor_runtime.Check) = .empty;
    defer {
        for (state_checks.items) |*entry| entry.deinit(alloc);
        state_checks.deinit(alloc);
    }
    var stop: DoctorSessionStop = .{ .deadline = if (opts.deep) null else probes.deadline, .probes = if (opts.deep) null else &probes, .hung_up = &hangup_watch.hung_up };
    const state_options: doctor_runtime.StateOptions = .{
        .orphans = if (opts.fix) .remove else .count,
        .blobs = if (opts.deep) .hash else .exists,
        .stop = .{ .context = &stop, .requested = DoctorSessionStop.requested },
        .halt = .{ .context = &stop, .requested = DoctorSessionStop.halted },
        .progress = .{ .context = &progress, .report = DoctorProgress.sessions },
        .limit_ms = if (opts.deep) null else deadline_ms,
        .intercom_check = if (comptime experiment_build.native and intercom.supported) doctor_intercom.append else null,
    };
    // Doctor checks the sessions while the network checks run, within their
    // deadline. `--deep` has no limit, so it checks them after. After a
    // hang-up or a signal, doctor checks and removes nothing.
    const check_sessions = opts.areas.contains(.sessions);
    if (check_sessions) doctor_test_controls.holdBeforeSessionCheck();
    const state_result: anyerror!void = if (!check_sessions or opts.deep or stop.haltedBeforeStart(&hangup_watch)) {} else doctor_runtime.appendStateChecks(&state_checks, alloc, state_options);
    // Runs on every path, so nothing doctor started outlives it.
    if (probes.wait(alloc, &progress, snapshot.provider)) |sig| doctor_probes.endBySignal(sig);
    // The terminal hung up: every check has stopped, and doctor exits
    // quietly with no report.
    if (hangup_watch.hungUp()) return error.TerminalHungUp;
    try started;
    try state_result;
    if (opts.deep) try doctor_runtime.appendStateChecks(&state_checks, alloc, state_options);
    // The terminal hung up during the `--deep` session check, which stopped.
    if (hangup_watch.hungUp()) return error.TerminalHungUp;
    hangup_watch.stop();
    progress.clear();

    var probe_checks: std.ArrayList(doctor_runtime.Check) = .empty;
    defer {
        for (probe_checks.items) |*entry| entry.deinit(alloc);
        probe_checks.deinit(alloc);
    }
    var server_results: std.ArrayList(output_contracts.McpServerResult) = .empty;
    defer server_results.deinit(alloc);
    try probes.checks(alloc, snapshot.provider, deadline_ms, &probe_checks, &server_results);

    var local: std.ArrayList(doctor_runtime.Check) = .empty;
    defer local.deinit(alloc);
    try local.appendSlice(alloc, snapshot.checks);
    try local.appendSlice(alloc, state_checks.items);
    var checks: std.ArrayList(doctor_runtime.Check) = .empty;
    defer checks.deinit(alloc);
    var unconfirmed: ?[]u8 = null;
    defer if (unconfirmed) |detail| alloc.free(detail);
    try mergeDoctorChecks(alloc, local.items, probe_checks.items, probes.catalog != null, &checks, &unconfirmed);
    var mcp_details = std.heap.ArenaAllocator.init(alloc);
    defer mcp_details.deinit();
    if (opts.areas.contains(.mcp)) {
        try appendMcpAreaChecks(alloc, mcp_details.allocator(), &checks, &mcp_inspection, probes.mcp_checked);
    }

    var failed = false;
    for (checks.items) |entry| failed = failed or entry.status == .fail;
    var output_snapshot = doctorSnapshotFromRuntime(snapshot);
    output_snapshot.version = cfg.version;
    output_snapshot.checks = checks.items;
    output_snapshot.areas = opts.areas;
    var mcp_view = localMcpView(&mcp_inspection);
    if (probes.mcp_checked) {
        mcp_view.connection_check = .checked;
        mcp_view.results = server_results.items;
    }
    output_snapshot.mcp = mcp_view;
    try writeDoctorReport(alloc, deps, output_snapshot, opts.format);
    return if (failed) .handled_failure else .handled_success;
}

/// Stops doctor's session check at its deadline, when an ending signal
/// reached doctor while its handler was in place, or when the terminal hung
/// up. Each time it is asked, it also starts the queued MCP server checks a
/// free slot allows, as `wait` does, so the session check costs them none of
/// the limit.
const DoctorSessionStop = struct {
    deadline: ?i64,
    /// Null once `wait` has stopped the probes, as for `--deep`.
    probes: ?*DoctorProbes,
    hung_up: *const std.atomic.Value(bool),

    fn requested(context: *anyopaque) bool {
        const self: *DoctorSessionStop = @ptrCast(@alignCast(context));
        if (self.probes) |probes| probes.servers.startMore(&probes.waiters, probes.deadline);
        if (halted(context)) return true;
        const deadline = self.deadline orelse return false;
        return io_mod.milliTimestamp() >= deadline;
    }

    /// An ending signal or a hang-up, but not the deadline: after one,
    /// doctor removes nothing (`--fix`), since it writes no report.
    fn halted(context: *anyopaque) bool {
        const self: *DoctorSessionStop = @ptrCast(@alignCast(context));
        return doctor_probes.stopRequested() or self.hung_up.load(.seq_cst);
    }

    /// `halted`, asked once before the session check starts. The watch looks
    /// at stdout only every `StdoutHangupWatch.check_interval_ms`, so this
    /// also looks itself: a hang-up the watch has not seen yet must not let
    /// `fx doctor --fix` remove anything. The checks during the session check
    /// read only the watch's flag, since they run once for each session, and
    /// this look records the hang-up for them (`tests/e2e/cli.test.ts`, "fx
    /// doctor --fix whose terminal closes just before its session check exits
    /// 129 and removes nothing").
    fn haltedBeforeStart(self: *DoctorSessionStop, hangup_watch: *StdoutHangupWatch) bool {
        return halted(self) or hangup_watch.hungUp();
    }
};

test "doctor starts no session check, so --fix removes nothing, once stdout hung up, before the watch looks again" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    var master: ?std.posix.fd_t = pty.master;
    defer if (master) |fd| test_pty.closeTestFd(fd);
    defer test_pty.closeTestFd(pty.slave);
    // The watch never started, as when its last look came just before the hang-up.
    var watch: StdoutHangupWatch = .{ .stdout = pty.slave };
    var stop: DoctorSessionStop = .{ .deadline = null, .probes = null, .hung_up = &watch.hung_up };
    try std.testing.expect(!stop.haltedBeforeStart(&watch));

    test_pty.closeTestFd(pty.master);
    master = null;
    // The watch's flag has not caught up yet.
    try std.testing.expect(!DoctorSessionStop.halted(&stop));
    try std.testing.expect(stop.haltedBeforeStart(&watch));
    // The look recorded the hang-up, so each per-session check stops too.
    try std.testing.expect(DoctorSessionStop.halted(&stop));
    try std.testing.expect(watch.cancel.load(.seq_cst));
}

/// What doctor is doing, on stderr while it works: whole lines, and on an
/// erasable terminal one line it rewrites in place. `clear` erases them all so
/// the report starts on a clean screen. On a terminal, each line is cut to fit
/// one row, since `clear` erases one row per line. Pipes and `TERM=dumb` get
/// plain newline-terminated lines without cursor movement, and session progress
/// is throttled between the first and last session. `--json` and unit tests
/// disable progress unless a test builds `DoctorProgress` directly.
const DoctorProgress = struct {
    /// Minimum time between intermediate session progress lines when `!erase`.
    const session_interval_ms: i64 = 1_000;

    deps: RunDeps,
    enabled: bool,
    erase: bool,
    /// The terminal's width, when known.
    columns: ?usize = null,
    /// Whole lines written since the last `clear`.
    lines: usize = 0,
    /// Whether the cursor is at the end of a line `rewrite` wrote.
    open_line: bool = false,
    /// Timestamp of the last plain session progress line emitted when `!erase`.
    last_session_ms: i64 = 0,

    /// `text` ends with a newline.
    fn line(self: *DoctorProgress, text: []const u8) void {
        if (!self.enabled) return;
        self.closeOpenLine();
        self.write(self.fit(text[0 .. text.len - 1]));
        self.write("\n");
        self.lines += 1;
    }

    fn rewrite(self: *DoctorProgress, text: []const u8) void {
        if (!self.enabled or !self.erase) return;
        self.write(if (self.open_line) "\r\x1b[2K" else "");
        self.write(self.fit(text));
        self.open_line = true;
    }

    /// `text` cut short of the last column, so it never wraps or splits a glyph.
    fn fit(self: *const DoctorProgress, text: []const u8) []const u8 {
        const columns = self.columns orelse return text;
        return display_width.cutPrefixIgnoringAnsi(text, columns -| 1);
    }

    fn sessions(context: *anyopaque, done: usize, total: usize) void {
        const self: *DoctorProgress = @ptrCast(@alignCast(context));
        if (!self.enabled or total == 0) return;
        var buf: [96]u8 = undefined;
        const step = @min(done + 1, total);
        if (self.erase) {
            const text = std.mem.print(&buf, "checking saved sessions ({d} of {d})...", .{ step, total }) catch return;
            self.rewrite(text);
            return;
        }
        const now = io_mod.milliTimestamp();
        if (done != 0 and step < total and now - self.last_session_ms < session_interval_ms) return;
        self.last_session_ms = now;
        const text = std.mem.print(&buf, "checking saved sessions ({d} of {d})...\n", .{ step, total }) catch return;
        self.line(text);
    }

    fn clear(self: *DoctorProgress) void {
        if (!self.enabled or !self.erase) return;
        if (self.open_line) self.write("\r\x1b[2K");
        self.open_line = false;
        while (self.lines > 0) : (self.lines -= 1) self.write("\x1b[1A\x1b[2K");
    }

    fn closeOpenLine(self: *DoctorProgress) void {
        if (!self.open_line) return;
        self.write("\n");
        self.open_line = false;
        self.lines += 1;
    }

    fn write(self: *const DoctorProgress, text: []const u8) void {
        if (text.len == 0) return;
        writeStderr(self.deps, text) catch |err| {
            debug_trace.logf("doctor", "progress line not written err={s}", .{@errorName(err)});
        };
    }
};

const ProbeProgress = struct {
    alloc: Allocator,
    progress: *DoctorProgress,
    provider: model_provider.ProviderId,

    fn report(context: *anyopaque, event: doctor_probes.Completion) void {
        const self: *ProbeProgress = @ptrCast(@alignCast(context));
        // Best-effort diagnostic line: skip on OOM so the probe wait still finishes.
        const text = doctor_probes.completionNotice(self.alloc, event, self.provider) catch return;
        defer self.alloc.free(text);
        self.progress.line(text);
    }
};

test "DoctorProgress writes plain throttled lines without erase and cuts wide glyphs on a TTY" {
    const alloc = std.testing.allocator;
    const Sink = struct {
        out: std.Io.Writer.Allocating,
        fn write(ctx: ?*anyopaque, text: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            try self.out.writer.writeAll(text);
        }
    };

    var piped_sink: Sink = .{ .out = .init(alloc) };
    defer piped_sink.out.deinit();
    var piped: DoctorProgress = .{
        .deps = .{ .stderr_ctx = &piped_sink, .write_stderr = Sink.write },
        .enabled = true,
        .erase = false,
    };
    piped.line("checking AI Gateway (up to 5 s)...\n");
    DoctorProgress.sessions(&piped, 0, 5);
    DoctorProgress.sessions(&piped, 1, 5);
    DoctorProgress.sessions(&piped, 2, 5);
    DoctorProgress.sessions(&piped, 4, 5);
    piped.clear();
    try std.testing.expectEqualStrings(
        "checking AI Gateway (up to 5 s)...\nchecking saved sessions (1 of 5)...\nchecking saved sessions (5 of 5)...\n",
        piped_sink.out.written(),
    );

    var tty_sink: Sink = .{ .out = .init(alloc) };
    defer tty_sink.out.deinit();
    var tty: DoctorProgress = .{
        .deps = .{ .stderr_ctx = &tty_sink, .write_stderr = Sink.write },
        .enabled = true,
        .erase = true,
        .columns = 5,
    };
    // "ab\u{6f22}c" has widths 1+1+2+1=5; budget is columns-1=4, keeping "ab\u{6f22}".
    tty.line("ab\u{6f22}c\n");
    tty.clear();
    try std.testing.expectEqualStrings("ab\u{6f22}\n\x1b[1A\x1b[2K", tty_sink.out.written());
}

fn writeDoctorReport(alloc: Allocator, deps: RunDeps, snapshot: output_contracts.DoctorSnapshot, format: output_contracts.OutputFormat) !void {
    if (format == .json) return writeDoctorJsonLine(alloc, deps, snapshot);
    const terminal = !builtin.is_test and terminal_env.stdoutIsTerminal();
    const text = try snapshot.renderTextStyled(alloc, .{
        .color = terminal and !terminal_env.colorDisabled(),
        .columns = if (terminal) terminal_env.stdoutColumns() else null,
    });
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
}

const UpgradeFlag = enum { channel, json };
const upgrade_flag_ids = cli_flags.idTable(UpgradeFlag, builtin_commands.upgrade_options);

/// On a `--channel` value that names no channel, sets `rejected_channel` to it,
/// borrowed from `args`.
fn parseUpgradeArgs(args: []const [:0]const u8, rejected_channel: *?[]const u8) !UpgradeOptions {
    var options = UpgradeOptions{};
    var parser: cli_flags.Parser = .init(builtin_commands.upgrade_options, args);
    while (parser.next() catch return error.InvalidUpgradeArgs) |item| switch (item) {
        .positional => return error.InvalidUpgradeArgs,
        .option => |match| switch (upgrade_flag_ids[match.index].?) {
            .channel => options.channel = update_target.Channel.parse(match.value.?) orelse {
                rejected_channel.* = match.value.?;
                return error.InvalidUpgradeArgs;
            },
            .json => options.format = .json,
        },
    };
    return options;
}

/// The line `fx upgrade --channel` prints after saving, so the user knows the
/// channel persists and where. Caller owns the result.
fn channelSavedLine(
    alloc: Allocator,
    channel: update_target.Channel,
    outcome: config_runtime.CommitOutcome,
) ![]u8 {
    return switch (outcome) {
        .unchanged => alloc.print("release channel is already {s}.\n", .{channel.label()}),
        .committed => alloc.print("release channel set to {s} in {s}/settings.json.\n", .{ channel.label(), profile_paths.displayRoot() }),
    };
}

const SessionListFlag = enum { live, all, limit, cursor, json };
const session_list_flag_ids = cli_flags.idTable(SessionListFlag, builtin_commands.sessions_options);

/// The `sessions` arguments that name the list action. `fx sessions` lists by
/// default, and `fx sessions ls` names the same action.
fn sessionListArgs(rest: []const [:0]const u8) []const [:0]const u8 {
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "ls")) return rest[1..];
    return rest;
}

fn parseSessionListArgs(args: []const [:0]const u8) !SessionListOptions {
    var options = SessionListOptions{};
    var parser: cli_flags.Parser = .init(builtin_commands.sessions_options, args);
    while (parser.next() catch return error.InvalidLocalSurfaceArgs) |item| switch (item) {
        .positional => return error.InvalidLocalSurfaceArgs,
        .option => |match| switch (session_list_flag_ids[match.index].?) {
            .live => options.live = true,
            .all => options.scope = .all_workspaces,
            .limit => {
                options.limit = std.fmt.parseUnsigned(usize, match.value.?, 10) catch
                    return error.InvalidLocalSurfaceArgs;
                if (options.limit == 0 or options.limit > session_store.session_list_max_limit)
                    return error.InvalidLocalSurfaceArgs;
                if (options.paging_flag == null) options.paging_flag = "--limit";
            },
            .cursor => {
                options.continuation = session_store.parseListCursor(match.value.?) catch
                    return error.InvalidLocalSurfaceArgs;
                if (options.paging_flag == null) options.paging_flag = "--cursor";
            },
            .json => options.format = .json,
        },
    };
    return options;
}

test "fx sessions ls names the default list action" {
    try std.testing.expectEqual(@as(usize, 0), sessionListArgs(&.{"ls"}).len);
    try std.testing.expectEqualStrings("--json", sessionListArgs(&.{ "ls", "--json" })[0]);
    try std.testing.expectEqualStrings("--json", sessionListArgs(&.{"--json"})[0]);
}

test "fx models ls names the default list action" {
    try std.testing.expectEqual(@as(usize, 0), modelsListArgs(&.{"ls"}).len);
    try std.testing.expectEqualStrings("--json", modelsListArgs(&.{ "ls", "--json" })[0]);
    try std.testing.expectEqualStrings("--json", modelsListArgs(&.{"--json"})[0]);
}

test "fx sessions --live reads through the shared parser and names the paging flag it refuses" {
    const live = try parseSessionListArgs(&.{ "--live", "--all", "--json" });
    try std.testing.expect(live.live);
    try std.testing.expectEqual(session_store.SessionListScope.all_workspaces, live.scope);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, live.format);
    try std.testing.expectEqual(@as(?[]const u8, null), live.paging_flag);
    try std.testing.expectEqualStrings("--cursor", (try parseSessionListArgs(&.{ "--cursor", "v1:1:abc", "--live", "--limit", "5" })).paging_flag.?);
    try std.testing.expectEqualStrings("--limit", (try parseSessionListArgs(&.{ "--live", "--limit=5" })).paging_flag.?);
    try std.testing.expect(!(try parseSessionListArgs(&.{})).live);
    try std.testing.expectError(error.InvalidLocalSurfaceArgs, parseSessionListArgs(&.{"--liv"}));
}

const UsageFlag = enum { period, json };
const usage_flag_ids = cli_flags.idTable(UsageFlag, builtin_commands.usage_options);

fn parseUsageArgs(args: []const [:0]const u8) !UsageOptions {
    var options = UsageOptions{};
    var parser: cli_flags.Parser = .init(builtin_commands.usage_options, args);
    while (parser.next() catch return error.InvalidUsageArgs) |item| switch (item) {
        .positional => return error.InvalidUsageArgs,
        .option => |match| switch (usage_flag_ids[match.index].?) {
            .period => {
                const period = match.value.?;
                options.period = if (std.mem.eql(u8, period, "today"))
                    .today
                else if (std.mem.eql(u8, period, "7d"))
                    .days_7
                else if (std.mem.eql(u8, period, "month"))
                    .month
                else
                    return error.InvalidUsageArgs;
            },
            .json => options.format = .json,
        },
    };
    return options;
}

fn parseWorkspaceArgs(args: []const [:0]const u8) !WorkspaceOptions {
    var positional: [2][]const u8 = undefined;
    var positional_len: usize = 0;
    var options = WorkspaceOptions{};
    var parser: cli_flags.Parser = .init(builtin_commands.workspace_options, args);
    while (parser.next() catch return error.InvalidWorkspaceArgs) |item| switch (item) {
        // `--json` is the only flag.
        .option => options.format = .json,
        .positional => |arg| {
            if (positional_len >= positional.len) return error.InvalidWorkspaceArgs;
            positional[positional_len] = arg;
            positional_len += 1;
        },
    };

    if (positional_len == 0) return options;
    if (std.mem.eql(u8, positional[0], "list")) {
        if (positional_len != 1) return error.InvalidWorkspaceArgs;
        return options;
    }
    if (std.mem.eql(u8, positional[0], "clear")) {
        if (positional_len != 1) return error.InvalidWorkspaceArgs;
        options.action = .clear;
        return options;
    }
    if (std.mem.eql(u8, positional[0], "add")) {
        if (positional_len != 2 or positional[1].len == 0) return error.InvalidWorkspaceArgs;
        options.action = .{ .add = positional[1] };
        return options;
    }
    if (std.mem.eql(u8, positional[0], "remove")) {
        if (positional_len != 2 or positional[1].len == 0) return error.InvalidWorkspaceArgs;
        options.action = .{ .remove = positional[1] };
        return options;
    }
    return error.InvalidWorkspaceArgs;
}

const SessionFlag = enum { id, tail, json };
const session_flag_ids = cli_flags.idTable(SessionFlag, builtin_commands.session_options);

/// The flags and the one target shared by `fx session` and
/// `fx session recover`. A repeated `--id` keeps its last value; two
/// targets, or a positional target with `--id`, are an error.
const SessionTargetArgs = struct {
    format: output_contracts.OutputFormat = .text,
    /// Trimmed and non-empty; null when no target was given.
    target: ?[]const u8 = null,
    /// The target came from `--id`, so `last` and `current` are literal IDs.
    exact_id: bool = false,
    /// `--tail`, from 1 to `session_tail_max_turns`; only `fx session` takes it.
    tail: ?usize = null,
};

fn parseSessionTargetArgs(args: []const [:0]const u8) error{InvalidSessionArgs}!SessionTargetArgs {
    var parsed: SessionTargetArgs = .{};
    var positional: ?[]const u8 = null;
    var id_flag: ?[]const u8 = null;
    var parser: cli_flags.Parser = .initDashOperands(builtin_commands.session_options, args);
    while (parser.next() catch return error.InvalidSessionArgs) |item| switch (item) {
        .positional => |arg| {
            if (positional != null) return error.InvalidSessionArgs;
            positional = arg;
        },
        .option => |match| switch (session_flag_ids[match.index].?) {
            .id => id_flag = match.value.?,
            .tail => {
                const count = std.fmt.parseUnsigned(usize, match.value.?, 10) catch return error.InvalidSessionArgs;
                if (count == 0 or count > builtin_commands.session_tail_max_turns) return error.InvalidSessionArgs;
                parsed.tail = count;
            },
            .json => parsed.format = .json,
        },
    };
    if (positional != null and id_flag != null) return error.InvalidSessionArgs;
    const raw = id_flag orelse positional orelse return parsed;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidSessionArgs;
    parsed.target = trimmed;
    parsed.exact_id = id_flag != null;
    return parsed;
}

fn parseSessionDetailArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
) !SessionDetailOptions {
    const parsed = parseSessionTargetArgs(args) catch return error.InvalidSessionDetailArgs;
    var options = SessionDetailOptions{ .format = parsed.format, .tail = parsed.tail };
    const target = parsed.target orelse return options;
    options.target = if (!parsed.exact_id and std.mem.eql(u8, target, "last"))
        .last
    else if (experiment_build.included and !parsed.exact_id and std.mem.eql(u8, target, "current") and experiments.on(.child_cooperation))
        .current
    else
        .{ .id = try alloc.dupe(u8, target) };
    return options;
}

fn parseSessionRecoveryArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
) !SessionRecoveryOptions {
    const parsed = parseSessionTargetArgs(args) catch return error.InvalidSessionRecoveryArgs;
    // A recovery copies the whole session; it shows no turns to tail.
    if (parsed.tail != null) return error.InvalidSessionRecoveryArgs;
    const target = parsed.target orelse return error.InvalidSessionRecoveryArgs;
    return .{
        .format = parsed.format,
        .session_id = try alloc.dupe(u8, target),
    };
}

/// `fx session info`'s arguments: only `--json`, which it returns.
fn parseSessionInfoArgs(args: []const [:0]const u8) error{InvalidSessionInfoArgs}!bool {
    var json = false;
    for (args) |arg| {
        if (!std.mem.eql(u8, arg, "--json") or json) return error.InvalidSessionInfoArgs;
        json = true;
    }
    return json;
}

/// Runs `fx session info` through the client `fx mcp call` uses, and writes
/// what it printed, with its exit code.
fn runSessionInfo(alloc: Allocator, deps: RunDeps, json: bool) !RunResult {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const code = try mcp_call_client.runSessionInfo(arena, io_mod.getIo(), &out.writer, &err.writer, json);
    if (out.written().len > 0) try writeStdout(deps, out.written());
    if (err.written().len > 0) try writeStderr(deps, err.written());
    return .{ .handled_exit = code };
}

/// `fx session status`'s one TEXT, which may be empty to clear the line. A
/// TEXT that starts with `-` follows `--`, so a mistyped option is a usage
/// error and never a status.
fn parseSessionStatusArgs(args: []const [:0]const u8) error{InvalidSessionStatusArgs}![]const u8 {
    const words = if (args.len > 0 and std.mem.eql(u8, args[0], "--")) args[1..] else args;
    if (words.len != 1) return error.InvalidSessionStatusArgs;
    if (words.len == args.len and std.mem.startsWith(u8, words[0], "-")) return error.InvalidSessionStatusArgs;
    return words[0];
}

/// Runs `fx session status TEXT` through the client `fx mcp call` uses, and
/// writes what it printed, with its exit code.
fn runSessionStatus(alloc: Allocator, deps: RunDeps, text: []const u8) !RunResult {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var err: std.Io.Writer.Allocating = .init(arena);
    const code = try mcp_call_client.runSessionStatus(arena, io_mod.getIo(), &err.writer, text);
    if (err.written().len > 0) try writeStderr(deps, err.written());
    return .{ .handled_exit = code };
}

const session_send_usage = "usage: fx session send <target> <text|-> [--wait [--timeout <1-300>]] [--json] [--idempotency-key <id>] [--]\n";
const session_send_idem_domain = "fx-intercom-cli-idem-v1\x00";
const session_send_poll_interval_ms: i64 = 50;
const session_send_max_candidates: usize = 16;

const SessionSendFlag = enum { wait, timeout, idempotency_key, json };
const session_send_flag_ids = cli_flags.idTable(SessionSendFlag, builtin_commands.session_send_options);

const SessionSendBody = union(enum) {
    literal: []const u8,
    stdin,
};

const SessionSendOptions = struct {
    target: []const u8,
    body: SessionSendBody,
    wait: bool = false,
    timeout_s: u16 = builtin_commands.session_send_default_timeout_s,
    idempotency_key: ?[]const u8 = null,
    format: output_contracts.OutputFormat = .text,
};

const SessionSendEnv = struct {
    io: std.Io,
    home_parent: ?[]const u8,
    root_name: []const u8,
    scope_id: ?[]const u8,
    host_name: []const u8,
    agent_env: ?[]const u8,
    ai_agent_env: ?[]const u8 = null,
    stdin_override: ?[]const u8 = null,
    wait_timeout_ms_override: ?i64 = null,
};

fn parseSessionSendArgs(
    args: []const [:0]const u8,
    detail: *?[]const u8,
) error{InvalidSessionSendArgs}!SessionSendOptions {
    var parser: cli_flags.Parser = .initDashOperands(builtin_commands.session_send_options, args);
    var pos_count: usize = 0;
    var target: []const u8 = "";
    var body: SessionSendBody = .{ .literal = "" };
    var wait = false;
    var timeout_s: ?u16 = null;
    var idempotency_key: ?[]const u8 = null;
    var format: output_contracts.OutputFormat = .text;

    while (parser.next() catch return error.InvalidSessionSendArgs) |item| switch (item) {
        .positional => |word| {
            switch (pos_count) {
                0 => {
                    if (word.len == 0) {
                        detail.* = "target must not be empty";
                        return error.InvalidSessionSendArgs;
                    }
                    target = word;
                },
                1 => {
                    if (!parser.options_ended and std.mem.eql(u8, word, "-")) {
                        body = .stdin;
                    } else if (word.len == 0) {
                        detail.* = "message body must not be empty";
                        return error.InvalidSessionSendArgs;
                    } else {
                        body = .{ .literal = word };
                    }
                },
                else => {
                    detail.* = "expected exactly two positional arguments: <target> <text|->";
                    return error.InvalidSessionSendArgs;
                },
            }
            pos_count += 1;
        },
        .option => |match| switch (session_send_flag_ids[match.index].?) {
            .wait => wait = true,
            .timeout => {
                const parsed = std.fmt.parseUnsigned(u16, match.value.?, 10) catch return error.InvalidSessionSendArgs;
                if (parsed < builtin_commands.session_send_min_timeout_s or parsed > builtin_commands.session_send_max_timeout_s) {
                    return error.InvalidSessionSendArgs;
                }
                timeout_s = parsed;
            },
            .idempotency_key => {
                const key = match.value.?;
                if (!intercom.validId(key)) {
                    detail.* = "--idempotency-key must be 1 to 128 bytes of letters, digits, '.', '_', or '-' and not start with '.'";
                    return error.InvalidSessionSendArgs;
                }
                idempotency_key = key;
            },
            .json => format = .json,
        },
    };

    if (pos_count != 2) {
        detail.* = "expected exactly two positional arguments: <target> <text|->";
        return error.InvalidSessionSendArgs;
    }
    if (timeout_s != null and !wait) {
        detail.* = "--timeout requires --wait";
        return error.InvalidSessionSendArgs;
    }
    return .{
        .target = target,
        .body = body,
        .wait = wait,
        .timeout_s = timeout_s orelse builtin_commands.session_send_default_timeout_s,
        .idempotency_key = idempotency_key,
        .format = format,
    };
}

fn writeSessionSendFailure(
    alloc: Allocator,
    deps: RunDeps,
    format: output_contracts.OutputFormat,
    code: []const u8,
    message: []const u8,
) !void {
    if (format == .json) {
        return writeJsonCommandFailureCode(alloc, deps, "session_send", code, message);
    }
    const line = try alloc.print("fx session send: {f}\n", .{text_utils.terminalSafeTextLine(message)});
    defer alloc.free(line);
    try writeStderr(deps, line);
}

fn writeSessionSendUsageError(
    alloc: Allocator,
    deps: RunDeps,
    args: []const [:0]const u8,
    detail: ?[]const u8,
) !void {
    const parser: cli_flags.Parser = .initDashOperands(builtin_commands.session_send_options, args);
    const want_json = cli_flags.hasJsonFlag(parser);
    var problem_buf: std.Io.Writer.Allocating = .init(alloc);
    defer problem_buf.deinit();
    if (cli_flags.failureOf(parser)) |failure| {
        try failure.write(&problem_buf.writer);
    } else if (!try cli_flags.writeRangeFailure(&problem_buf.writer, parser)) {
        try problem_buf.writer.writeAll(detail orelse "invalid arguments");
    }
    const problem = problem_buf.written();
    if (want_json) {
        return writeJsonCommandFailureCode(alloc, deps, "session_send", "InvalidSessionSendArgs", problem);
    }
    try writeSessionSendFailure(alloc, deps, .text, "InvalidSessionSendArgs", problem);
    try writeStderr(deps, session_send_usage);
}

fn writeSessionSendOutcome(
    alloc: Allocator,
    deps: RunDeps,
    format: output_contracts.OutputFormat,
    snapshot: output_contracts.SessionSendSnapshot,
    ok: bool,
) !RunResult {
    const rendered = try snapshot.render(alloc, format);
    defer alloc.free(rendered);
    try writeFormattedOutput(deps, rendered, format);
    return if (ok) .handled_success else .handled_failure;
}

fn writeTargetOffline(
    alloc: Allocator,
    deps: RunDeps,
    format: output_contracts.OutputFormat,
    session_id: []const u8,
) !RunResult {
    const message = try alloc.print("session {s} is offline; resume it with `fx session resume {s}`", .{ session_id, session_id });
    defer alloc.free(message);
    try writeSessionSendFailure(alloc, deps, format, "TargetOffline", message);
    return .handled_failure;
}

fn deriveCliIdempotencyMsgId(to_id: []const u8, key: []const u8, out: *[intercom.msg_id_bytes]u8) []const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(session_send_idem_domain);
    hasher.update(to_id);
    hasher.update("\x00");
    hasher.update(key);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    out.* = std.fmt.bytesToHex(digest[0..16].*, .lower);
    return out[0..];
}

fn findOfflineSessionId(
    alloc: Allocator,
    home_parent: []const u8,
    stale_ids: []const []const u8,
    target: []const u8,
) error{OutOfMemory}!?[]const u8 {
    const explicit_handle = std.mem.startsWith(u8, target, "@");
    if (explicit_handle) {
        const trimmed = target[1..];
        if (trimmed.len > 0) {
            const has_dot = std.mem.findScalar(u8, trimmed, '.') != null;
            var matched: ?[]const u8 = null;
            var ambiguous = false;
            var hbuf: [intercom.max_handle_bytes]u8 = undefined;
            for (stale_ids) |stale_id| {
                if (matched) |prev| if (std.mem.eql(u8, prev, stale_id)) continue;
                const label = intercom.formatHandle(stale_id, has_dot, &hbuf) orelse continue;
                if (!std.ascii.eqlIgnoreCase(label, trimmed)) continue;
                if (matched != null) {
                    ambiguous = true;
                    break;
                }
                matched = stale_id;
            }
            if (matched != null and !ambiguous) return matched;
        }
        return null;
    }
    for (stale_ids) |stale_id| {
        if (std.mem.eql(u8, stale_id, target)) return stale_id;
    }
    if (intercom.validId(target)) {
        const folder = session_adapter.sessionFolderInProfile(alloc, home_parent, target) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("intercom", "event=send_offline_probe_failed err={s}", .{@errorName(err)});
                return null;
            },
        };
        if (folder) |owned| {
            alloc.free(owned);
            return target;
        }
    }
    return null;
}

fn isTargetHeld(
    alloc: Allocator,
    io: std.Io,
    scope_dir: std.Io.Dir,
    host_name: []const u8,
    target_id: []const u8,
    fallback: bool,
) bool {
    var scanned = intercom.scan(alloc, io, scope_dir, .{
        .host = host_name,
        .prune_stale = false,
    }) catch return fallback;
    defer scanned.deinit();
    for (scanned.found) |entry| {
        if (std.mem.eql(u8, entry.id, target_id)) return entry.blocked == .hold;
    }
    return fallback;
}

fn runSessionSend(alloc: Allocator, deps: RunDeps, args: []const [:0]const u8) !RunResult {
    var scope_buf: [intercom.max_scope_bytes]u8 = undefined;
    var host_buf: [intercom.max_host_bytes]u8 = undefined;
    return runSessionSendWithEnv(alloc, deps, args, .{
        .io = io_mod.getIo(),
        .home_parent = profile_paths.fxHomeParent() orelse io_mod.homeDir(),
        .root_name = profile_paths.rootName(),
        .scope_id = intercom.scopeId(&scope_buf),
        .host_name = intercom.hostName(&host_buf),
        .agent_env = io_mod.getenv(child_env.agent_name),
        .ai_agent_env = io_mod.getenv("AI_AGENT"),
    });
}

fn runSessionSendWithEnv(
    alloc: Allocator,
    deps: RunDeps,
    args: []const [:0]const u8,
    env: SessionSendEnv,
) !RunResult {
    var usage_detail: ?[]const u8 = null;
    const opts = parseSessionSendArgs(args, &usage_detail) catch {
        try writeSessionSendUsageError(alloc, deps, args, usage_detail);
        return usage_failure;
    };

    if (env.agent_env) |agent| {
        if (agent.len > 0) {
            try writeSessionSendFailure(alloc, deps, opts.format, "SubagentCallerRefused", "subagent callers cannot run fx session send");
            return .handled_failure;
        }
    }
    if (hooks_host.trust.refusedForAgent(env.ai_agent_env)) {
        try writeSessionSendFailure(alloc, deps, opts.format, "AgentCallerRefused", "agent callers cannot run fx session send; use the session_message tool instead");
        return .handled_failure;
    }

    var owned_body: ?[]u8 = null;
    defer if (owned_body) |buf| alloc.free(buf);
    const body: []const u8 = switch (opts.body) {
        .literal => |text| blk: {
            if (text.len > intercom.max_message_bytes) {
                try writeSessionSendFailure(alloc, deps, opts.format, "MessageTooLarge", "message exceeds the 64 KiB limit (too_large)");
                return .handled_failure;
            }
            break :blk text;
        },
        .stdin => blk: {
            const bytes = if (env.stdin_override) |override| override else read_blk: {
                var stdin_file = std.Io.File.stdin();
                const read = io_mod.readFileToEnd(alloc, &stdin_file, intercom.max_message_bytes + 1) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.StreamTooLong => {
                        try writeSessionSendFailure(alloc, deps, opts.format, "MessageTooLarge", "message exceeds the 64 KiB limit (too_large)");
                        return .handled_failure;
                    },
                    else => {
                        try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "could not read message from stdin");
                        return .handled_failure;
                    },
                };
                owned_body = read;
                break :read_blk read;
            };
            if (bytes.len > intercom.max_message_bytes) {
                try writeSessionSendFailure(alloc, deps, opts.format, "MessageTooLarge", "message exceeds the 64 KiB limit (too_large)");
                return .handled_failure;
            }
            if (bytes.len == 0) {
                try writeSessionSendFailure(alloc, deps, opts.format, "InvalidSessionSendArgs", "message body must not be empty");
                return usage_failure;
            }
            break :blk bytes;
        },
    };

    const home_parent = env.home_parent orelse {
        try writeSessionSendFailure(alloc, deps, opts.format, "HomeNotSet", io_mod.no_home_dir_reason);
        return .handled_failure;
    };
    const scope_id = env.scope_id orelse {
        try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "could not determine local intercom scope");
        return .handled_failure;
    };

    if (std.mem.eql(u8, opts.target, "cli")) {
        try writeSessionSendFailure(alloc, deps, opts.format, "SessionNotFound", "no matching live session found");
        return .handled_failure;
    }

    const scope_dir = (openIntercomScopeReadOnly(env.io, profile_paths.rootParent(home_parent), env.root_name, scope_id) catch {
        try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "could not open intercom scope directory");
        return .handled_failure;
    }) orelse {
        if (try findOfflineSessionId(alloc, home_parent, &.{}, opts.target)) |offline_id| {
            return writeTargetOffline(alloc, deps, opts.format, offline_id);
        }
        try writeSessionSendFailure(alloc, deps, opts.format, "SessionNotFound", "no matching live session found");
        return .handled_failure;
    };
    defer scope_dir.close(env.io);

    var scanned = intercom.scan(alloc, env.io, scope_dir, .{
        .host = env.host_name,
        .prune_stale = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "could not scan live sessions");
            return .handled_failure;
        },
    };
    defer scanned.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Leading `@` selects title lookup with handle fallback; bare targets match
    // session ids only so a chosen session id cannot shadow a handle lookup or
    // fall through from self_id.
    var matches_buf: [session_send_max_candidates]*const intercom.Contact = undefined;
    const resolved = if (std.mem.startsWith(u8, opts.target, "@")) blk: {
        const by_title = intercom.resolveByTitle(scanned.found, scanned.truncated, scanned.unreadable.len, "cli", opts.target, &matches_buf);
        break :blk switch (by_title) {
            .not_found => intercom.resolveTarget(scanned.found, scanned.truncated, scanned.unreadable.len, "cli", .{ .handle = opts.target }, &matches_buf),
            .match, .ambiguous, .incomplete => by_title,
        };
    } else intercom.resolveTarget(scanned.found, scanned.truncated, scanned.unreadable.len, "cli", .{ .id = opts.target }, &matches_buf);

    const target: *const intercom.Contact = switch (resolved) {
        .match => |contact| contact,
        .incomplete => {
            try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "live session scan was incomplete; retry");
            return .handled_failure;
        },
        .ambiguous => |count| {
            const shown = @min(count, matches_buf.len);
            const candidates = try arena.alloc([]const u8, shown);
            var written: usize = 0;
            for (matches_buf[0..shown]) |entry| {
                var hbuf: [intercom.max_handle_bytes]u8 = undefined;
                const label = intercom.formatHandle(entry.id, true, &hbuf) orelse continue;
                candidates[written] = try arena.dupe(u8, label);
                written += 1;
            }
            sort_utils.sort([]const u8, candidates[0..written], {}, sort_utils.lessThanBytes);
            const joined = try std.mem.join(arena, ", ", candidates[0..written]);
            const message = try alloc.print("multiple live sessions match that handle: {s}", .{joined});
            defer alloc.free(message);
            try writeSessionSendFailure(alloc, deps, opts.format, "AmbiguousTarget", message);
            return .handled_failure;
        },
        .not_found => {
            if (try findOfflineSessionId(alloc, home_parent, scanned.stale, opts.target)) |offline_id| {
                return writeTargetOffline(alloc, deps, opts.format, offline_id);
            }
            try writeSessionSendFailure(alloc, deps, opts.format, "SessionNotFound", "no matching live session found");
            return .handled_failure;
        },
    };

    if (std.mem.eql(u8, target.id, "cli") or !std.mem.eql(u8, target.host, env.host_name)) {
        try writeSessionSendFailure(alloc, deps, opts.format, "SessionNotFound", "no matching live session found");
        return .handled_failure;
    }
    if (!intercom.hasBusyLockForId(env.io, scope_dir, target.id)) {
        return writeTargetOffline(alloc, deps, opts.format, target.id);
    }

    var msg_id_buf: [intercom.msg_id_bytes]u8 = undefined;
    const msg_id: []const u8 = if (opts.idempotency_key) |key|
        deriveCliIdempotencyMsgId(target.id, key, &msg_id_buf)
    else blk: {
        intercom.randomHex32(env.io, &msg_id_buf);
        break :blk msg_id_buf[0..];
    };

    const now_ms: i64 = @max(io_mod.milliTimestamp(), 0);
    // CLI messages are always framed as `.ask` (clamped to `prompting`),
    // ignoring `FX_PERMISSION_MODE` and `settings.json` permission mode.
    const enqueued = intercom.spoolEnqueue(env.io, scope_dir, .{
        .msg_id = msg_id,
        .source = .cli,
        .from_id = "cli",
        .from_name = "cli",
        .from_mode = .ask,
        .to_id = target.id,
        .sent_ms = now_ms,
        .hop = 0,
        .host = env.host_name,
        .body = body,
    }, now_ms) catch |err| switch (err) {
        error.MessageTooLarge => {
            try writeSessionSendFailure(alloc, deps, opts.format, "MessageTooLarge", "encoded message exceeds the 64 KiB limit (too_large)");
            return .handled_failure;
        },
        error.Invalid => {
            try writeSessionSendFailure(alloc, deps, opts.format, "InvalidMessage", "message contains invalid UTF-8 or disallowed control characters");
            return .handled_failure;
        },
        else => {
            try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "could not enqueue message");
            return .handled_failure;
        },
    };

    var deduplicated = false;
    switch (enqueued) {
        .queue_full => {
            try writeSessionSendFailure(alloc, deps, opts.format, "QueueFull", "recipient inbox is full; retry later");
            return .handled_failure;
        },
        .queued => {
            if (target.doorbell) |doorbell_path| {
                const scope_path = io_mod.dirRealpathAlloc(arena, scope_dir, ".") catch "";
                intercom.ringInScope(scope_path, io_mod.getenv("TMPDIR"), doorbell_path);
            }
        },
        .duplicate => {
            deduplicated = true;
            if (opts.idempotency_key != null) {
                switch (try intercom.matchPendingBodyForSender(arena, env.io, scope_dir, target.id, "cli", msg_id, .cli, body)) {
                    .match, .not_found => {},
                    .mismatch => {
                        try writeSessionSendFailure(alloc, deps, opts.format, "IdempotencyConflict", "idempotency key was already used with a different message body");
                        return .handled_failure;
                    },
                    .invalid => {
                        try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "existing pending message for idempotency key is invalid");
                        return .handled_failure;
                    },
                    .read_error => {
                        try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "could not inspect existing pending message for idempotency key");
                        return .handled_failure;
                    },
                }
            }
            switch (try intercom.readAckForSender(arena, env.io, scope_dir, target.id, "cli", msg_id)) {
                .found => |ack| {
                    if (opts.idempotency_key != null and !intercom.ackBodyHashMatches(ack, body)) {
                        try writeSessionSendFailure(alloc, deps, opts.format, "IdempotencyConflict", "idempotency key was already used with a different message body");
                        return .handled_failure;
                    }
                    return writeSessionSendOutcome(alloc, deps, opts.format, .{
                        .status = @tagName(ack.status),
                        .message_id = msg_id,
                        .target_id = target.id,
                        .reason = ack.reason,
                        .deduplicated = true,
                    }, ack.status == .delivered);
                },
                .invalid => {
                    try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "recipient acknowledgment is invalid");
                    return .handled_failure;
                },
                .read_error => {
                    try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "could not read recipient acknowledgment");
                    return .handled_failure;
                },
                .not_found => {},
            }
        },
    }

    if (!opts.wait) {
        return writeSessionSendOutcome(alloc, deps, opts.format, .{
            .status = "queued",
            .message_id = msg_id,
            .target_id = target.id,
            .deduplicated = deduplicated,
        }, true);
    }

    const timeout_ms: i64 = env.wait_timeout_ms_override orelse @as(i64, opts.timeout_s) * std.time.ms_per_s;
    const deadline_ms: i64 = io_mod.awakeMilliTimestamp() +| @max(timeout_ms, 0);
    var poll_arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer poll_arena_state.deinit();
    while (true) {
        _ = poll_arena_state.reset(.retain_capacity);
        switch (try intercom.readAckForSender(poll_arena_state.allocator(), env.io, scope_dir, target.id, "cli", msg_id)) {
            .found => |ack| {
                if (deduplicated and opts.idempotency_key != null and !intercom.ackBodyHashMatches(ack, body)) {
                    try writeSessionSendFailure(alloc, deps, opts.format, "IdempotencyConflict", "idempotency key was already used with a different message body");
                    return .handled_failure;
                }
                return writeSessionSendOutcome(alloc, deps, opts.format, .{
                    .status = @tagName(ack.status),
                    .message_id = msg_id,
                    .target_id = target.id,
                    .reason = ack.reason,
                    .deduplicated = deduplicated,
                }, ack.status == .delivered);
            },
            .invalid => {
                try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "recipient acknowledgment is invalid");
                return .handled_failure;
            },
            .read_error => {
                try writeSessionSendFailure(alloc, deps, opts.format, "IoError", "could not read recipient acknowledgment");
                return .handled_failure;
            },
            .not_found => {},
        }
        const now_awake = io_mod.awakeMilliTimestamp();
        if (now_awake >= deadline_ms) break;
        const sleep_ms = @min(session_send_poll_interval_ms, deadline_ms - now_awake);
        // Stop waiting if the task is canceled and report the timed-out status.
        std.Io.sleep(env.io, .fromMilliseconds(sleep_ms), .awake) catch break;
    }

    const held = isTargetHeld(alloc, env.io, scope_dir, env.host_name, target.id, target.blocked == .hold);
    return writeSessionSendOutcome(alloc, deps, opts.format, .{
        .status = if (held) "held" else "queued",
        .message_id = msg_id,
        .target_id = target.id,
        .reason = "timeout",
        .deduplicated = deduplicated,
    }, false);
}

fn parseSessionForkArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
) !SessionForkOptions {
    const parsed = parseSessionTargetArgs(args) catch return error.InvalidSessionForkArgs;
    // A fork copies up to a turn boundary; it shows no turns to tail.
    if (parsed.tail != null) return error.InvalidSessionForkArgs;
    const target = parsed.target orelse return error.InvalidSessionForkArgs;
    return .{
        .format = parsed.format,
        .target = if (!parsed.exact_id and std.mem.eql(u8, target, "last"))
            .last
        else
            .{ .id = try alloc.dupe(u8, target) },
    };
}

fn parseResumeArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
    top_level_alias: bool,
) !ResumeTarget {
    if (args.len == 0) return .last;

    if (top_level_alias) {
        const flag = args[0];
        if (std.mem.startsWith(u8, flag, resume_inline_prefix)) {
            if (args.len != 1) return error.InvalidResumeArgs;
            return resumeValueTarget(alloc, flag[resume_inline_prefix.len..]);
        }
        if (std.mem.eql(u8, flag, "--resume") or std.mem.eql(u8, flag, resume_short_flag)) {
            return switch (args.len) {
                1 => .pick,
                2 => resumeValueTarget(alloc, args[1]),
                else => error.InvalidResumeArgs,
            };
        }
        if (std.mem.eql(u8, flag, "--resume-last")) return error.RemovedResumeLast;
        if (std.mem.startsWith(u8, flag, resume_id_alias_prefix)) return error.RemovedResumeIdAlias;
        if (args.len != 1) return error.InvalidResumeArgs;
        if (std.mem.eql(u8, flag, "-c") or std.mem.eql(u8, flag, "--continue")) return .remembered;
        return error.InvalidResumeArgs;
    }

    if (std.mem.eql(u8, args[0], "--resume")) return error.RemovedResumeLastFlag;
    if (std.mem.eql(u8, args[0], "--id")) return error.RemovedResumeIdFlag;
    if (args.len != 1) return error.InvalidResumeArgs;
    return resumeValueTarget(alloc, args[0]);
}

/// The session a resume value names: `last`, a session's folder (a value
/// that starts with `/`), or an exact ID. `--resume`, `-r`, and
/// `session resume` all read their value here.
fn resumeValueTarget(alloc: Allocator, value: []const u8) !ResumeTarget {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidResumeArgs;
    if (std.mem.eql(u8, trimmed, "last")) return .last;
    if (std.mem.startsWith(u8, trimmed, "/")) return .{ .folder = try alloc.dupe(u8, trimmed) };
    return .{ .id = try alloc.dupe(u8, trimmed) };
}

/// Replaces a `--resume <folder>` target with the ID of the session the
/// folder names. A folder that names no session in this profile is returned
/// instead, and the target stays as it was.
pub fn resolveResumeFolder(alloc: Allocator, target: *ResumeTarget) !?[]const u8 {
    const folder = switch (target.*) {
        .folder => |value| value,
        else => return null,
    };
    const id = session_adapter.sessionIdFromProfileFolder(alloc, io_mod.homeDir(), folder) catch |err| switch (err) {
        error.NotSessionFolder => return folder,
        error.OutOfMemory => return err,
    };
    alloc.free(folder);
    target.* = .{ .id = id };
    return null;
}

/// The hint for a removed spelling, such as `fx resume`, or null for any other error.
fn removedSpellingHint(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.RemovedResumeLast => "fx: --resume-last was removed; use fx --resume last\n",
        error.RemovedResumeIdAlias => "fx: --resume-<id> was removed; use fx --resume <id>\n",
        error.RemovedResumeCommand => "fx: fx resume was removed; use fx --resume [last|<id>] or fx session resume [last|<id>]\n",
        error.RemovedResumeIdFlag => "fx session resume: --id was removed; use fx session resume <id>\n",
        error.RemovedResumeLastFlag => "fx session resume: --resume --last was removed; use fx session resume last\n",
        error.RemovedSetupCommand => "fx: fx setup was removed; use fx login vercel --api-key\n",
        else => null,
    };
}

const WorkflowFlag = enum { permission_mode, ask, auto, full_access, yolo, provider, model, effort, fast, no_fast, ultrafast, no_ultrafast, provider_order, provider_strict, no_provider_strict, create };
// `fx issue` documents the same flags as `fx pr`.
const workflow_flag_ids = cli_flags.idTable(WorkflowFlag, builtin_commands.pr_options);

/// Reads `--auto` and `--create`, then joins the rest into the context.
fn parseWorkflowArgs(alloc: Allocator, args: []const [:0]const u8, bad: *?BadAgentValue) !WorkflowOptions {
    var opts: WorkflowOptions = .{};
    errdefer opts.agent.deinit(alloc);
    var parser: cli_flags.Parser = .initPrefix(builtin_commands.pr_options, args);
    // Prefix mode stops at positionals, so every item is an option.
    while (parser.next() catch return error.InvalidWorkflowArgs) |item| {
        const id = workflow_flag_ids[item.option.index].?;
        if (agent_run_flags.fromId(id)) |flag| {
            try applyAgentFlag(alloc, &opts.agent, flag, builtin_commands.pr_options, item.option, bad);
            continue;
        }
        switch (id) {
            .create => opts.create = true,
            else => unreachable,
        }
    }
    // Context starts at the first argument that isn't a flag. A dash word
    // there is a flag this command doesn't take, such as a typo, not
    // context: context that starts with a dash follows `--`. Words after the
    // context starts are all context.
    var context_start = parser.index;
    if (context_start < args.len) {
        const arg = args[context_start];
        if (std.mem.eql(u8, arg, "--")) {
            context_start += 1;
        } else if (arg.len >= 2 and arg[0] == '-') {
            return error.InvalidWorkflowArgs;
        }
    }
    opts.context = try joinArgs(alloc, args[context_start..]);
    return opts;
}

fn joinArgs(alloc: Allocator, args: []const [:0]const u8) ![]u8 {
    if (args.len == 0) return alloc.dupe(u8, "");

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (args, 0..) |arg, i| {
        if (i > 0) try out.writer.writeByte(' ');
        try out.writer.writeAll(arg);
    }
    return try out.toOwnedSlice();
}

fn isVersionFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v");
}

fn testCommandCatalog() CommandCatalog {
    return builtin_commands.top_level_registry;
}

test "launch flags may follow the resume word and its target" {
    const alloc = std.testing.allocator;
    const command_catalog = testCommandCatalog();
    const Case = struct { args: []const [:0]const u8, target: std.meta.Tag(ResumeTarget), model: ?[]const u8 = null, fast: ?bool = null, prompt: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .args = &.{ "-c", "--model", "x" }, .target = .remembered, .model = "x" },
        .{ .args = &.{ "--continue", "--fast" }, .target = .remembered, .fast = true },
        .{ .args = &.{ "--resume", "last", "--model", "x" }, .target = .last, .model = "x" },
        .{ .args = &.{ "-r", "--model", "x" }, .target = .pick, .model = "x" },
        .{ .args = &.{ "-c", "hello world", "--model", "x" }, .target = .remembered, .model = "x", .prompt = "hello world" },
        .{ .args = &.{ "--model", "y", "-c", "--model", "x" }, .target = .remembered, .model = "x" },
        .{ .args = &.{ "session", "resume", "last", "--fast" }, .target = .last, .fast = true },
    };
    for (cases) |case| {
        var parsed = try parseInteractiveLaunch(alloc, case.args, command_catalog);
        switch (parsed) {
            .interactive => |*launch| {
                defer launch.deinit(alloc);
                try std.testing.expectEqual(case.target, std.meta.activeTag(launch.requested_resume.?));
                if (case.model) |model| try std.testing.expectEqualStrings(model, launch.modifiers.model_override.?);
                if (case.fast) |fast| try std.testing.expectEqual(fast, launch.modifiers.fast_override.?);
                if (case.prompt) |prompt| try std.testing.expectEqualStrings(prompt, launch.initial_prompt.?) else try std.testing.expect(launch.initial_prompt == null);
            },
            .noninteractive => |*value| {
                value.deinit(alloc);
                return error.TestExpectedInteractiveLaunch;
            },
        }
    }

    const bad: []const [:0]const u8 = &.{ "-c", "--bogus" };
    try std.testing.expectError(error.InvalidFlag, parseInteractiveLaunch(alloc, bad, command_catalog));
    try std.testing.expectEqualStrings("--bogus", launchFlagFailure(bad).?.unknown.flag);
    try std.testing.expectError(error.InvalidResumeArgs, parseInteractiveLaunch(alloc, &.{ "session", "resume", "last", "hello" }, command_catalog));
}

test "control-dir launch flags parse together, stay out of relaunch_args, and refuse each other's absence" {
    const alloc = std.testing.allocator;
    const command_catalog = testCommandCatalog();
    var parsed = try parseInteractiveLaunch(alloc, &.{ "--control-dir", "/tmp/fx-ctrl", "--control-key-fd", "3" }, command_catalog);
    const launch = switch (parsed) {
        .interactive => |*launch| launch,
        .noninteractive => |*value| {
            value.deinit(alloc);
            return error.TestExpectedInteractiveLaunch;
        },
    };
    defer launch.deinit(alloc);
    try std.testing.expectEqualStrings("/tmp/fx-ctrl", launch.modifiers.control_dir.?);
    try std.testing.expectEqual(@as(?i32, 3), launch.modifiers.control_key_fd);
    try std.testing.expectEqual(@as(usize, 0), launch.modifiers.relaunch_args.len);
    try std.testing.expectError(error.MissingControlDirValue, parseInteractiveLaunch(alloc, &.{ "--control-dir=", "--control-key-fd=3" }, command_catalog));
    try std.testing.expectError(error.MissingControlKeyFd, parseInteractiveLaunch(alloc, &.{ "--control-dir", "/tmp/fx-ctrl" }, command_catalog));
    try std.testing.expectError(error.MissingControlDirForKey, parseInteractiveLaunch(alloc, &.{ "--control-key-fd", "3" }, command_catalog));
    try std.testing.expectError(error.InvalidControlKeyFdValue, parseInteractiveLaunch(alloc, &.{ "--control-dir", "/tmp/fx-ctrl", "--control-key-fd", "1" }, command_catalog));
}

test "a launch keeps its flags as argv words that start the same launch again in a session's folder (D112)" {
    const alloc = std.testing.allocator;
    const command_catalog = testCommandCatalog();
    var parsed = try parseInteractiveLaunch(alloc, &.{ "--ask", "--model", "x", "--instances", "2", "-r", "--effort", "low", "--add-dir", "rel/extra", "--add-dir=/abs/extra", "--context-limit", "skill_file_bytes=1" }, command_catalog);
    const launch = switch (parsed) {
        .interactive => |*launch| launch,
        .noninteractive => |*value| {
            value.deinit(alloc);
            return error.TestExpectedInteractiveLaunch;
        },
    };
    defer launch.deinit(alloc);
    const words = launch.modifiers.relaunch_args;
    try std.testing.expectEqual(@as(usize, 6), words.len);
    try std.testing.expectEqualStrings("--ask", words[0]);
    try std.testing.expectEqualStrings("--model=x", words[1]);
    try std.testing.expectEqualStrings("--effort=low", words[2]);
    const here = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(here);
    const relative = try std.Io.Dir.path.join(alloc, &.{ here, "rel/extra" });
    defer alloc.free(relative);
    try std.testing.expect(std.mem.startsWith(u8, words[3], "--add-dir="));
    try std.testing.expectEqualStrings(relative, words[3]["--add-dir=".len..]);
    try std.testing.expectEqualStrings("--add-dir=/abs/extra", words[4]);
    try std.testing.expectEqualStrings("--context-limit=skill_file_bytes=1", words[5]);

    // The words and `--resume <id>` give the same launch, but in one instance.
    var line: std.ArrayList([:0]const u8) = .empty;
    defer {
        for (line.items) |word| alloc.free(word);
        line.deinit(alloc);
    }
    for (words) |word| try line.append(alloc, try alloc.dupeSentinel(u8, word, 0));
    try line.append(alloc, try alloc.dupeSentinel(u8, "--resume", 0));
    try line.append(alloc, try alloc.dupeSentinel(u8, "abc123", 0));
    var again = try parseInteractiveLaunch(alloc, line.items, command_catalog);
    const relaunched = switch (again) {
        .interactive => |*value| value,
        .noninteractive => |*value| {
            value.deinit(alloc);
            return error.TestExpectedInteractiveLaunch;
        },
    };
    defer relaunched.deinit(alloc);
    try std.testing.expectEqualStrings("abc123", relaunched.requested_resume.?.id);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), relaunched.modifiers.permission_override);
    try std.testing.expectEqualStrings("x", relaunched.modifiers.model_override.?);
    try std.testing.expectEqualStrings("low", relaunched.modifiers.effort_override.?.label());
    try std.testing.expectEqual(@as(?usize, null), relaunched.modifiers.instances);
    try std.testing.expectEqual(@as(usize, 2), relaunched.modifiers.additional_directories.len);
    try std.testing.expectEqualStrings(relative, relaunched.modifiers.additional_directories[0]);
    try std.testing.expectEqual(@as(usize, 1), relaunched.modifiers.context_limit_overrides.len);
    try std.testing.expectEqual(words.len, relaunched.modifiers.relaunch_args.len);
}

test "interactive invocation is the bare launch, not another command" {
    const command_catalog = testCommandCatalog();
    try std.testing.expect(isInteractiveInvocation(command_catalog, &.{}));
    try std.testing.expect(!isInteractiveInvocation(command_catalog, &.{@constCast("help")}));
    try std.testing.expect(!isInteractiveInvocation(command_catalog, &.{ @constCast("ask"), @constCast("hello") }));
}

test "parse recognizes every top-level command and preserves unknown commands" {
    const command_catalog = testCommandCatalog();
    try std.testing.expectEqual(Command.interactive, parse(command_catalog, &.{}));
    try std.testing.expectEqual(Command.help, parse(command_catalog, &.{@constCast("help")}));

    switch (parse(command_catalog, &.{ @constCast("ask"), @constCast("hello") })) {
        .ask => |rest| try std.testing.expectEqual(@as(usize, 1), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("acp"), @constCast("--model"), @constCast("m") })) {
        .acp => |rest| try std.testing.expectEqual(@as(usize, 2), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("pr"), @constCast("ready") })) {
        .pr => |rest| try std.testing.expectEqual(@as(usize, 1), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("issue"), @constCast("flaky") })) {
        .issue => |rest| try std.testing.expectEqual(@as(usize, 1), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("status"), @constCast("--json") })) {
        .status => |rest| try std.testing.expectEqual(@as(usize, 1), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{@constCast("permissions")})) {
        .permissions => |rest| try std.testing.expectEqual(@as(usize, 0), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("models"), @constCast("--json") })) {
        .models => |rest| try std.testing.expectEqual(@as(usize, 1), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("models"), @constCast("ls"), @constCast("--json") })) {
        .models => |rest| try std.testing.expectEqual(@as(usize, 2), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("mcp"), @constCast("add"), @constCast("fixture"), @constCast("node") })) {
        .mcp => |rest| try std.testing.expectEqual(@as(usize, 3), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{@constCast("doctor")})) {
        .doctor => |rest| try std.testing.expectEqual(@as(usize, 0), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{@constCast("background")})) {
        .unknown => |command| try std.testing.expectEqualStrings("background", command),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("session"), @constCast("last") })) {
        .session => |rest| try std.testing.expectEqual(@as(usize, 1), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("session"), @constCast("resume"), @constCast("last") })) {
        .resume_session => |invocation| try std.testing.expectEqual(@as(usize, 1), invocation.args.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("sessions"), @constCast("--json") })) {
        .sessions => |rest| try std.testing.expectEqual(@as(usize, 1), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("sessions"), @constCast("ls"), @constCast("--json") })) {
        .sessions => |rest| try std.testing.expectEqual(@as(usize, 2), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("resume"), @constCast("last") })) {
        .resume_session => |invocation| try std.testing.expectEqual(@as(usize, 1), invocation.args.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("credits"), @constCast("--json") })) {
        .credits => |rest| try std.testing.expectEqual(@as(usize, 1), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("usage"), @constCast("--period"), @constCast("24h") })) {
        .usage => |rest| try std.testing.expectEqual(@as(usize, 2), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{@constCast("upgrade")})) {
        .upgrade => |rest| try std.testing.expectEqual(@as(usize, 0), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("update"), @constCast("--channel"), @constCast("dev") })) {
        .upgrade => |rest| try std.testing.expectEqual(@as(usize, 2), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{ @constCast("replay"), @constCast("tape") })) {
        .replay => |rest| try std.testing.expectEqual(@as(usize, 1), rest.len),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{@constCast("wat")})) {
        .unknown => |value| try std.testing.expectEqualStrings("wat", value),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{@constCast("task")})) {
        .unknown => |value| try std.testing.expectEqualStrings("task", value),
        else => return error.TestExpectedEqual,
    }
    switch (parse(command_catalog, &.{@constCast("tasks")})) {
        .unknown => |value| try std.testing.expectEqualStrings("tasks", value),
        else => return error.TestExpectedEqual,
    }
}

test "help aliases route to help" {
    const command_catalog = testCommandCatalog();
    try std.testing.expectEqual(Command.help, parse(command_catalog, &.{@constCast("--help")}));
    try std.testing.expectEqual(Command.help, parse(command_catalog, &.{@constCast("-h")}));
}

test "usage arguments accept today, 7d or 30d and one JSON flag" {
    const defaults = try parseUsageArgs(&.{});
    try std.testing.expectEqual(usage.Period.month, defaults.period);
    try std.testing.expectEqual(output_contracts.OutputFormat.text, defaults.format);

    const selected = try parseUsageArgs(&.{
        @constCast("--json"),
        @constCast("--period"),
        @constCast("7d"),
    });
    try std.testing.expectEqual(usage.Period.days_7, selected.period);
    try std.testing.expectEqual(usage.Period.today, (try parseUsageArgs(&.{ @constCast("--period"), @constCast("today") })).period);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, selected.format);

    for ([_][]const [:0]const u8{
        &.{@constCast("--period")},
        &.{ @constCast("--period"), @constCast("session") },
        &.{ @constCast("--period"), @constCast("24h") },
        &.{@constCast("--period=")},
        &.{@constCast("--json=1")},
        &.{@constCast("30d")},
    }) |invalid| {
        try std.testing.expectError(error.InvalidUsageArgs, parseUsageArgs(invalid));
    }

    const last = try parseUsageArgs(&.{ "--period", "today", "--period=7d", "--json", "--json" });
    try std.testing.expectEqual(usage.Period.days_7, last.period);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, last.format);
}

test "global launch modifiers preserve repeatable context limits before the command" {
    var parsed = try parseGlobalLaunchArgs(std.testing.allocator, &.{
        @constCast("--context-limit"),
        @constCast("skill_chunk_bytes=4096"),
        @constCast("--context-limit=mcp_description_bytes=off"),
        @constCast("ask"),
        @constCast("hello"),
    });
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), parsed.modifiers.context_limit_overrides.len);
    try std.testing.expectEqual(config_runtime.context_limits.Name.skill_chunk_bytes, parsed.modifiers.context_limit_overrides[0].name);
    try std.testing.expectEqual(@as(usize, 4096), parsed.modifiers.context_limit_overrides[0].value.bytes);
    try std.testing.expectEqual(config_runtime.context_limits.Name.mcp_description_bytes, parsed.modifiers.context_limit_overrides[1].name);
    try std.testing.expect(parsed.modifiers.context_limit_overrides[1].value == .off);
    try std.testing.expectEqualStrings("ask", parsed.remaining[0]);
    try std.testing.expectEqualStrings("hello", parsed.remaining[1]);
}

test "global context limits reject missing values and stop at the command" {
    try std.testing.expectError(
        error.InvalidFlag,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--context-limit")}),
    );
    var parsed = try parseGlobalLaunchArgs(std.testing.allocator, &.{
        @constCast("ask"),
        @constCast("--context-limit"),
        @constCast("skill_chunk_bytes=1"),
    });
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), parsed.modifiers.context_limit_overrides.len);
    try std.testing.expectEqual(@as(usize, 3), parsed.remaining.len);
}

test "--instances takes a whole number of at least 1" {
    const invalid = [_][]const [:0]const u8{
        &.{ @constCast("--instances"), @constCast("0") },
        &.{@constCast("--instances=0")},
        &.{@constCast("--instances=65")},
        &.{@constCast("--instances=1_0")},
        &.{ @constCast("--instances"), @constCast("two") },
        &.{@constCast("--instances=-1")},
        &.{@constCast("--instances=")},
    };
    for (invalid) |args| try std.testing.expectError(error.InvalidInstancesValue, parseGlobalLaunchArgs(std.testing.allocator, args));
    // A bare `--instances` is the shared parser's missing value.
    try std.testing.expectError(error.InvalidFlag, parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--instances")}));
    try std.testing.expectEqualStrings("--instances", launchFlagFailure(&.{@constCast("--instances")}).?.missing_value);
    try std.testing.expectEqualStrings("--instances takes a whole number from 1 to 64", globalLaunchErrorMessage(error.InvalidInstancesValue).?);

    var parsed = try parseGlobalLaunchArgs(std.testing.allocator, &.{ @constCast("--instances"), @constCast("3") });
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?usize, 3), parsed.modifiers.instances);
}

test "global launch modifiers own repeatable additional directories and suppression" {
    var parsed = try parseGlobalLaunchArgs(std.testing.allocator, &.{
        @constCast("--add-dir"),
        @constCast("/tmp/shared one"),
        @constCast("--context-limit=skill_chunk_bytes=2048"),
        @constCast("--add-dir=/tmp/shared-two"),
        @constCast("--no-additional-dirs"),
        @constCast("ask"),
        @constCast("inspect"),
    });
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), parsed.modifiers.additional_directories.len);
    try std.testing.expectEqualStrings("/tmp/shared one", parsed.modifiers.additional_directories[0]);
    try std.testing.expectEqualStrings("/tmp/shared-two", parsed.modifiers.additional_directories[1]);
    try std.testing.expect(parsed.modifiers.saved_directories_suppressed);
    try std.testing.expectEqualStrings("ask", parsed.remaining[0]);
}

test "global launch modifiers own provider model effort and fast overrides before the command" {
    var parsed = try parseGlobalLaunchArgs(std.testing.allocator, &.{
        @constCast("--provider"),
        @constCast("grok"),
        @constCast("--model"),
        @constCast("provider/launch-model"),
        @constCast("--effort=high"),
        @constCast("--fast"),
        @constCast("--add-dir"),
        @constCast("/tmp/shared"),
    });
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?model_provider.ProviderId, .grok), parsed.modifiers.provider_override);
    try std.testing.expectEqualStrings("provider/launch-model", parsed.modifiers.model_override.?);
    try std.testing.expect(parsed.modifiers.effort_override.?.eql(types.ReasoningEffort.literal("high")));
    try std.testing.expectEqual(@as(?bool, true), parsed.modifiers.fast_override);
    try std.testing.expect(parsed.modifiers.hasModelOverrides());
    try std.testing.expectEqual(@as(usize, 1), parsed.modifiers.additional_directories.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.remaining.len);

    var routed = try parseGlobalLaunchArgs(std.testing.allocator, &.{
        @constCast("--provider-order"),
        @constCast("azure, anthropic"),
        @constCast("--provider-strict"),
    });
    defer routed.deinit(std.testing.allocator);
    const order = routed.modifiers.provider_order_override.?;
    try std.testing.expectEqual(@as(usize, 2), order.len);
    try std.testing.expectEqualStrings("azure", order[0]);
    try std.testing.expectEqualStrings("anthropic", order[1]);
    try std.testing.expectEqual(@as(?bool, true), routed.modifiers.provider_strict_override);

    var spaced = try parseGlobalLaunchArgs(std.testing.allocator, &.{
        @constCast("--model= provider/spaced "),
        @constCast("--effort"),
        @constCast("low"),
        @constCast("--no-fast"),
    });
    defer spaced.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("provider/spaced", spaced.modifiers.model_override.?);
    try std.testing.expect(spaced.modifiers.effort_override.?.eql(types.ReasoningEffort.literal("low")));
    try std.testing.expectEqual(@as(?bool, false), spaced.modifiers.fast_override);

    var untouched = try parseGlobalLaunchArgs(std.testing.allocator, &.{ @constCast("ask"), @constCast("--fast") });
    defer untouched.deinit(std.testing.allocator);
    try std.testing.expect(!untouched.modifiers.hasModelOverrides());
    try std.testing.expectEqual(@as(usize, 2), untouched.remaining.len);
}

test "global launch modifiers accept configured provider names" {
    var parsed = try parseGlobalLaunchArgs(std.testing.allocator, &.{
        @constCast("--provider"),
        @constCast("my-llm"),
    });
    defer parsed.deinit(std.testing.allocator);

    const provider = parsed.modifiers.provider_override.?;
    try std.testing.expect(provider == .configured);
    try std.testing.expectEqualStrings("my-llm", provider.label());
}

test "global model overrides fail closed when malformed" {
    try std.testing.expectError(
        error.InvalidFlag,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--provider")}),
    );
    try std.testing.expectError(
        error.InvalidProviderValue,
        parseGlobalLaunchArgs(std.testing.allocator, &.{ @constCast("--provider"), @constCast("bogus name") }),
    );
    try std.testing.expectError(
        error.InvalidFlag,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--model")}),
    );
    try std.testing.expectError(
        error.MissingModelValue,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--model=")}),
    );
    try std.testing.expectError(
        error.InvalidFlag,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--effort")}),
    );
    try std.testing.expectError(
        error.InvalidEffortValue,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--effort=not an effort")}),
    );
    try std.testing.expectError(
        error.InvalidFlag,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--provider-order")}),
    );
    try std.testing.expectError(
        error.InvalidProviderOrderValue,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--provider-order=Bad Slug")}),
    );
    try std.testing.expectError(
        error.InvalidProviderOrderValue,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--provider-order=azure,azure")}),
    );
    try std.testing.expectError(
        error.InvalidPermissionModeValue,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--permission-mode=never")}),
    );
    try std.testing.expectError(
        error.InvalidFlag,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--fast=1")}),
    );
    try std.testing.expectEqualStrings("--model", launchFlagFailure(&.{@constCast("--model")}).?.missing_value);
    try std.testing.expectEqualStrings("--fast", launchFlagFailure(&.{@constCast("--fast=1")}).?.unexpected_value);
    try std.testing.expect(launchFlagFailure(&.{ @constCast("--fast"), @constCast("ask") }) == null);
}

test "global launch flags let the last one win" {
    const cases = [_]struct {
        args: []const [:0]const u8,
        fast: ?bool = null,
        ultrafast: ?bool = null,
        strict: ?bool = null,
        permission: ?types.PermissionMode = null,
    }{
        .{ .args = &.{ "--fast", "--no-fast" }, .fast = false, .ultrafast = false },
        .{ .args = &.{ "--no-fast", "--fast" }, .fast = true, .ultrafast = false },
        .{ .args = &.{ "--ultrafast", "--fast" }, .fast = true, .ultrafast = false },
        .{ .args = &.{ "--fast", "--ultrafast" }, .fast = false, .ultrafast = true },
        .{ .args = &.{ "--provider-strict", "--no-provider-strict" }, .strict = false },
        .{ .args = &.{ "--ask", "--full-access" }, .permission = .yolo },
        .{ .args = &.{ "--yolo", "--permission-mode", "auto" }, .permission = .auto },
        .{ .args = &.{ "--permission-mode=full-access", "--ask" }, .permission = .ask },
    };
    for (cases) |case| {
        var parsed = try parseGlobalLaunchArgs(std.testing.allocator, case.args);
        defer parsed.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.fast, parsed.modifiers.fast_override);
        try std.testing.expectEqual(case.ultrafast, parsed.modifiers.ultrafast_override);
        try std.testing.expectEqual(case.strict, parsed.modifiers.provider_strict_override);
        try std.testing.expectEqual(case.permission, parsed.modifiers.permission_override);
        try std.testing.expectEqual(@as(usize, 0), parsed.remaining.len);
    }

    var repeated = try parseGlobalLaunchArgs(std.testing.allocator, &.{ "--model=a", "--model", "b", "--no-additional-dirs", "--no-additional-dirs", "-c" });
    defer repeated.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("b", repeated.modifiers.model_override.?);
    try std.testing.expect(repeated.modifiers.saved_directories_suppressed);
    try std.testing.expectEqualStrings("-c", repeated.remaining[0]);
}

test "argsAfterGlobalLaunchArgs skips provider routing flags" {
    const remaining = argsAfterGlobalLaunchArgs(&.{
        @constCast("--provider-order"),
        @constCast("azure,anthropic"),
        @constCast("--provider-strict"),
        @constCast("ask"),
    });
    try std.testing.expectEqual(@as(usize, 1), remaining.len);
    try std.testing.expectEqualStrings("ask", remaining[0]);

    const equals_form = argsAfterGlobalLaunchArgs(&.{
        @constCast("--provider-order=azure"),
        @constCast("--no-provider-strict"),
        @constCast("ask"),
    });
    try std.testing.expectEqual(@as(usize, 1), equals_form.len);
    try std.testing.expectEqualStrings("ask", equals_form[0]);
}

test "additional directory flags fail closed when malformed" {
    try std.testing.expectError(
        error.InvalidFlag,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--add-dir")}),
    );
    try std.testing.expectError(
        error.MissingAddDirectoryValue,
        parseGlobalLaunchArgs(std.testing.allocator, &.{@constCast("--add-dir=")}),
    );
}

test "parse acp args extracts known flags and rejects invalid arguments" {
    const alloc = std.testing.allocator;
    var bad: ?BadAgentValue = null;
    var opts = try parseAcpArgs(alloc, &.{ "--model", "openai/gpt-4o", "--log-file", "/tmp/fx.log" }, &bad);
    defer opts.deinit(alloc);
    try std.testing.expectEqualStrings("openai/gpt-4o", opts.agent.model.?);
    try std.testing.expectEqualStrings("/tmp/fx.log", opts.log_file.?);

    try std.testing.expectError(error.InvalidAcpArgs, parseAcpArgs(alloc, &.{"--unknown"}, &bad));
    try std.testing.expectError(error.InvalidAcpArgs, parseAcpArgs(alloc, &.{"--model"}, &bad));
    try std.testing.expectError(error.InvalidAcpArgs, parseAcpArgs(alloc, &.{"--log-file"}, &bad));
    try std.testing.expectError(error.InvalidAcpArgs, parseAcpArgs(alloc, &.{ "--model", "first", "stray" }, &bad));
}

test "ACP command routes parsed options and launch config through the injected runner" {
    const Capture = struct {
        expected: Config,
        calls: usize = 0,
        config_matches: bool = false,
        launch_matches: bool = false,

        fn run(raw: ?*anyopaque, _: Allocator, cfg: acp_runner.Config) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            const expected = self.expected;
            self.config_matches =
                std.mem.eql(u8, cfg.default_model, expected.default_model) and
                cfg.default_agent_step_limit == expected.default_agent_step_limit and
                cfg.gateway_retry_count == expected.gateway_retry_count and
                std.mem.eql(
                    u8,
                    cfg.gateway_chat_url,
                    expected.gateway_provider.chat_url.resolve(expected.gateway_chat_url),
                ) and
                std.mem.eql(u8, cfg.gateway_models_path, expected.models_path) and
                cfg.gateway_provider.chat_url.resolve_fn == expected.gateway_provider.chat_url.resolve_fn and
                std.mem.eql(u8, cfg.prompt_policy.system_prompt, expected.prompt_policy.system_prompt) and
                cfg.ignored_list_entries.len == expected.ignored_list_entries.len and
                cfg.max_list_entries == expected.max_list_entries and
                cfg.max_read_file_lines == expected.max_read_file_lines and
                cfg.max_read_file_line_len == expected.max_read_file_line_len and
                cfg.max_command_output_bytes == expected.max_command_output_bytes and
                cfg.max_tool_result_bytes == expected.max_tool_result_bytes and
                cfg.max_history_turns == expected.max_history_turns and
                std.mem.eql(
                    u8,
                    cfg.context_registry.defaultProvider().id,
                    expected.context_registry.defaultProvider().id,
                ) and
                std.mem.eql(u8, cfg.mode_registry.default_mode_id, expected.mode_registry.default_mode_id) and
                cfg.provider_set.gateway.permission_reviewer.?.review_fn == expected.provider_set.gateway.permission_reviewer.?.review_fn;

            const limit_matches = cfg.context_limit_overrides.len == 1 and
                cfg.context_limit_overrides[0].name == .project_instructions_total_bytes and
                switch (cfg.context_limit_overrides[0].value) {
                    .bytes => |bytes| bytes == 1234,
                    .off => false,
                };
            self.launch_matches =
                limit_matches and
                cfg.additional_directories.len == 1 and
                std.mem.eql(u8, cfg.additional_directories[0], "/tmp/acp-extra") and
                cfg.saved_directories_suppressed and
                std.mem.eql(u8, cfg.model_override.?, "model-override") and
                std.mem.eql(u8, cfg.log_file.?, "/tmp/acp.log");
        }
    };

    var cfg = testConfig();
    cfg.provider_set.gateway.permission_reviewer = test_builtin_gateway.permission_reviewer.provider;
    var capture = Capture{ .expected = cfg };
    cfg.acp_runner = .{ .context = &capture, .run_fn = Capture.run };
    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{
            @constCast("--context-limit"),
            @constCast("project_instructions_total_bytes=1234"),
            @constCast("--add-dir"),
            @constCast("/tmp/acp-extra"),
            @constCast("--no-additional-dirs"),
            @constCast("acp"),
            @constCast("--model"),
            @constCast("model-override"),
            @constCast("--log-file"),
            @constCast("/tmp/acp.log"),
        },
        cfg,
        .{},
    );

    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    try std.testing.expect(capture.config_matches);
    try std.testing.expect(capture.launch_matches);
}

test "ACP runner errors preserve their identity" {
    const Fixture = struct {
        fn run(_: ?*anyopaque, _: Allocator, _: acp_runner.Config) anyerror!void {
            return error.TestAcpRunnerFailed;
        }
    };

    var cfg = testConfig();
    cfg.acp_runner = .{ .run_fn = Fixture.run };
    try std.testing.expectError(
        error.TestAcpRunnerFailed,
        runIfRequested(std.testing.allocator, &.{@constCast("acp")}, cfg),
    );
}

test "parse local surface args accepts only json" {
    const empty = try parseLocalSurfaceArgs(&.{});
    try std.testing.expectEqual(output_contracts.OutputFormat.text, empty.format);

    const opts = try parseLocalSurfaceArgs(&.{@constCast("--json")});
    try std.testing.expectEqual(output_contracts.OutputFormat.json, opts.format);

    try std.testing.expectError(error.InvalidLocalSurfaceArgs, parseLocalSurfaceArgs(&.{@constCast("--wat")}));
}

test "parse upgrade args accepts a remembered release channel" {
    var rejected: ?[]const u8 = null;
    const defaults = try parseUpgradeArgs(&.{}, &rejected);
    try std.testing.expectEqual(output_contracts.OutputFormat.text, defaults.format);
    try std.testing.expect(defaults.channel == null);

    const selected = try parseUpgradeArgs(&.{
        @constCast("--channel"),
        @constCast("dev"),
        @constCast("--json"),
    }, &rejected);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, selected.format);
    try std.testing.expectEqual(update_target.Channel.dev, selected.channel.?);

    const stable = try parseUpgradeArgs(&.{@constCast("--channel=stable")}, &rejected);
    try std.testing.expectEqual(update_target.Channel.stable, stable.channel.?);
    try std.testing.expect(rejected == null);

    try std.testing.expectError(
        error.InvalidUpgradeArgs,
        parseUpgradeArgs(&.{ @constCast("--channel"), @constCast("nightly") }, &rejected),
    );
    try std.testing.expectEqualStrings("nightly", rejected.?);

    rejected = null;
    const last = try parseUpgradeArgs(&.{ "--channel=dev", "--channel", "stable" }, &rejected);
    try std.testing.expectEqual(update_target.Channel.stable, last.channel.?);
}

test "upgrade channel saved line says whether the file changed" {
    const alloc = std.testing.allocator;
    const set = try channelSavedLine(alloc, .dev, .{ .committed = .{ .scope = .user } });
    defer alloc.free(set);
    try std.testing.expectEqualStrings("release channel set to dev in ~/.fx/settings.json.\n", set);

    const same = try channelSavedLine(alloc, .stable, .unchanged);
    defer alloc.free(same);
    try std.testing.expectEqualStrings("release channel is already stable.\n", same);
}

test "runIfRequested names an upgrade channel that does not exist" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("upgrade"), @constCast("--channel=nightly") },
        testConfig(),
        capture.deps(),
    );
    try std.testing.expectEqual(usage_failure, result);
    try std.testing.expectEqualStrings("", capture.stdout.written());
    try std.testing.expect(std.mem.startsWith(
        u8,
        capture.stderr.written(),
        "fx upgrade: invalid value for --channel: nightly\nusage: fx upgrade",
    ));
}

test "runIfRequested reports bad upgrade arguments as json with --json" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("upgrade"), @constCast("--json"), @constCast("--channel=nightly") },
        testConfig(),
        capture.deps(),
    );
    try std.testing.expectEqual(usage_failure, result);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"upgrade\",\"error\":\"invalid arguments\",\"code\":\"InvalidUpgradeArgs\"}\n",
        capture.stdout.written(),
    );
    try std.testing.expectEqualStrings("", capture.stderr.written());
}

test "parse session list args supports bounded canonical pagination" {
    const empty = try parseSessionListArgs(&.{});
    try std.testing.expectEqual(output_contracts.OutputFormat.text, empty.format);
    try std.testing.expectEqual(session_store.session_list_default_limit, empty.limit);
    try std.testing.expect(empty.continuation == null);

    const paged = try parseSessionListArgs(&.{
        @constCast("--json"),
        @constCast("--all"),
        @constCast("--limit"),
        @constCast("2"),
        @constCast("--cursor"),
        @constCast("v1:20:session-a"),
    });
    try std.testing.expectEqual(output_contracts.OutputFormat.json, paged.format);
    try std.testing.expectEqual(session_store.SessionListScope.all_workspaces, paged.scope);
    try std.testing.expectEqual(@as(usize, 2), paged.limit);
    try std.testing.expectEqual(@as(i64, 20), paged.continuation.?.updated_at_ms);
    try std.testing.expectEqualStrings("session-a", paged.continuation.?.id);
    const far_past = try parseSessionListArgs(&.{ @constCast("--cursor"), @constCast("v1:-9223372036854775808:session-a") });
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), far_past.continuation.?.updated_at_ms);

    const repeated = try parseSessionListArgs(&.{ "--all", "--all", "--limit=5", "--limit", "3" });
    try std.testing.expectEqual(session_store.SessionListScope.all_workspaces, repeated.scope);
    try std.testing.expectEqual(@as(usize, 3), repeated.limit);
    try std.testing.expectError(
        error.InvalidLocalSurfaceArgs,
        parseSessionListArgs(&.{ @constCast("--limit"), @constCast("0") }),
    );
    try std.testing.expectError(
        error.InvalidLocalSurfaceArgs,
        parseSessionListArgs(&.{ @constCast("--limit"), @constCast("101") }),
    );
    try std.testing.expectError(
        error.InvalidLocalSurfaceArgs,
        parseSessionListArgs(&.{@constCast("--cursor")}),
    );
    try std.testing.expectError(
        error.InvalidLocalSurfaceArgs,
        parseSessionListArgs(&.{ @constCast("--cursor"), @constCast("v1:020:session-a") }),
    );
    try std.testing.expectError(
        error.InvalidLocalSurfaceArgs,
        parseSessionListArgs(&.{ @constCast("--cursor"), @constCast("v2:20:session-a") }),
    );
    try std.testing.expectError(
        error.InvalidLocalSurfaceArgs,
        parseSessionListArgs(&.{ @constCast("--cursor"), @constCast("v1:20:../unsafe") }),
    );
}

test "parse session detail args owns string ids and frees through deinit" {
    var latest = try parseSessionDetailArgs(std.testing.allocator, &.{ @constCast("last"), @constCast("--json") });
    defer latest.deinit(std.testing.allocator);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, latest.format);
    try std.testing.expectEqual(SessionDetailTarget.last, latest.target.?);

    var specific = try parseSessionDetailArgs(std.testing.allocator, &.{@constCast(" sess-1 ")});
    defer specific.deinit(std.testing.allocator);
    switch (specific.target.?) {
        .id => |value| try std.testing.expectEqualStrings("sess-1", value),
        else => return error.TestExpectedEqual,
    }

    try std.testing.expectError(error.InvalidSessionDetailArgs, parseSessionDetailArgs(std.testing.allocator, &.{ @constCast("a"), @constCast("b") }));
    try std.testing.expectError(error.InvalidSessionDetailArgs, parseSessionDetailArgs(std.testing.allocator, &.{@constCast("")}));
}

test "session detail args read current as this session, and --id current as an id" {
    var current = try parseSessionDetailArgs(std.testing.allocator, &.{ "current", "--tail", "2", "--json" });
    defer current.deinit(std.testing.allocator);
    try std.testing.expectEqual(SessionDetailTarget.current, current.target.?);
    try std.testing.expectEqual(@as(?usize, 2), current.tail);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, current.format);

    var exact = try parseSessionDetailArgs(std.testing.allocator, &.{ "--id", "current" });
    defer exact.deinit(std.testing.allocator);
    switch (exact.target.?) {
        .id => |value| try std.testing.expectEqualStrings("current", value),
        else => return error.TestExpectedExactId,
    }
}

test "with experimental.walkie_talkie off, send stays a session id and help gates it independently of child_cooperation" {
    const alloc = std.testing.allocator;
    const prev_child = experiments.on(.child_cooperation);
    const prev_wt = experiments.on(.walkie_talkie);
    defer experiments.forceForTest(.child_cooperation, prev_child);
    defer experiments.forceForTest(.walkie_talkie, prev_wt);

    experiments.forceForTest(.walkie_talkie, false);
    var detail = try parseSessionDetailArgs(alloc, &.{ "send", "--json" });
    defer detail.deinit(alloc);
    try std.testing.expectEqualStrings("send", detail.target.?.id);

    // `fx sessions send` (plural) stays invalid and exits 2.
    try std.testing.expectError(error.InvalidLocalSurfaceArgs, parseSessionListArgs(sessionListArgs(&.{"send"})));

    if (comptime !experiment_build.native or !intercom.supported) return;
    for ([_]bool{ false, true }) |child_on| {
        for ([_]bool{ false, true }) |wt_on| {
            experiments.forceForTest(.child_cooperation, child_on);
            experiments.forceForTest(.walkie_talkie, wt_on);
            const help = try command_specs.renderTopLevelCommandHelp(alloc, builtin_commands.topLevelRegistry(), .session);
            defer alloc.free(help);
            try std.testing.expectEqual(child_on, std.mem.find(u8, help, "info [--json]") != null);
            try std.testing.expectEqual(wt_on, std.mem.find(u8, help, "send <target> <text|->") != null);
        }
    }
}

test "topLevelHelpRequest stops at -- so --help and -h pass through as message text" {
    const catalog = builtin_commands.top_level_registry;
    try std.testing.expectEqual(@as(?TopLevelKind, .session), topLevelHelpRequest(catalog, &.{ "session", "send", "--help" }));
    try std.testing.expectEqual(@as(?TopLevelKind, null), topLevelHelpRequest(catalog, &.{ "session", "send", "target", "--", "--help" }));
    try std.testing.expectEqual(@as(?TopLevelKind, null), topLevelHelpRequest(catalog, &.{ "session", "send", "target", "--", "-h" }));
}

test "parseSessionSendArgs parses dash operands, --, -, timeout bounds, and idempotency key" {
    if (comptime !experiment_build.native or !intercom.supported) return error.SkipZigTest;
    var detail: ?[]const u8 = null;

    const stdin_before = try parseSessionSendArgs(&.{ "-_u88j00skyI", "-", "--json" }, &detail);
    try std.testing.expectEqualStrings("-_u88j00skyI", stdin_before.target);
    try std.testing.expect(stdin_before.body == .stdin);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, stdin_before.format);
    try std.testing.expectEqual(@as(u16, 30), stdin_before.timeout_s);

    const literal_after = try parseSessionSendArgs(&.{ "target", "--", "-" }, &detail);
    try std.testing.expectEqualStrings("-", literal_after.body.literal);

    const flag_after = try parseSessionSendArgs(&.{ "--", "-t", "--wait" }, &detail);
    try std.testing.expectEqualStrings("-t", flag_after.target);
    try std.testing.expectEqualStrings("--wait", flag_after.body.literal);
    try std.testing.expect(!flag_after.wait);

    const waited = try parseSessionSendArgs(&.{ "t", "hi", "--wait", "--timeout=300", "--idempotency-key", "req-1_a.b" }, &detail);
    try std.testing.expect(waited.wait);
    try std.testing.expectEqual(@as(u16, 300), waited.timeout_s);
    try std.testing.expectEqualStrings("req-1_a.b", waited.idempotency_key.?);

    const bad_cases = [_][]const [:0]const u8{
        &.{},
        &.{"only-target"},
        &.{ "t", "a", "b" },
        &.{ "", "hi" },
        &.{ "t", "" },
        &.{ "t", "hi", "--timeout", "10" },
        &.{ "t", "hi", "--wait", "--timeout", "0" },
        &.{ "t", "hi", "--wait", "--timeout", "301" },
        &.{ "t", "hi", "--idempotency-key", "" },
        &.{ "t", "hi", "--idempotency-key", ".dot" },
        &.{ "t", "hi", "--idempotency-key", "a/b" },
        &.{ "t", "hi", "--permission-mode", "full-access" },
    };
    for (bad_cases) |args| {
        detail = null;
        try std.testing.expectError(error.InvalidSessionSendArgs, parseSessionSendArgs(args, &detail));
    }
}

test "runSessionSendWithEnv enforces FX_AGENT, offline fail-fast, stdin cap, idempotency, doorbell, and wait" {
    if (comptime !experiment_build.native or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const parent_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(parent_path);
    const fx_home = try std.Io.Dir.path.join(alloc, &.{ parent_path, "fx-send" });
    defer alloc.free(fx_home);
    try tmp.dir.createDir(io, "fx-send", .fromMode(0o700));
    try profile_paths.useFxHome(fx_home, parent_path);
    defer profile_paths.resetFxHomeForTest();

    const base_env: SessionSendEnv = .{
        .io = io,
        .home_parent = parent_path,
        .root_name = "fx-send",
        .scope_id = "scope1",
        .host_name = "studio",
        .agent_env = null,
    };

    // Non-empty FX_AGENT is refused with exit 1 and SubagentCallerRefused.
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        var env = base_env;
        env.agent_env = "child1";
        try std.testing.expectEqual(RunResult.handled_failure, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "t", "hi", "--json" }, env));
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"code\":\"SubagentCallerRefused\"") != null);
    }

    // Empty stdin body exits 2; > 64 KiB exits 1 with too_large.
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        var env = base_env;
        env.stdin_override = "";
        try std.testing.expectEqual(usage_failure, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "t", "-", "--json" }, env));
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"code\":\"InvalidSessionSendArgs\"") != null);
    }
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        const huge = try alloc.alloc(u8, intercom.max_message_bytes + 1);
        defer alloc.free(huge);
        @memset(huge, 'a');
        var env = base_env;
        env.stdin_override = huge;
        try std.testing.expectEqual(RunResult.handled_failure, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "t", "-", "--json" }, env));
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "too_large") != null);
    }

    // Missing scope returns SessionNotFound without creating intercom/.
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        try std.testing.expectEqual(RunResult.handled_failure, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "missing", "hi", "--json" }, base_env));
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"code\":\"SessionNotFound\"") != null);
        const root = try tmp.dir.openDir(io, "fx-send", .{});
        defer root.close(io);
        try std.testing.expectError(error.FileNotFound, root.statFile(io, "intercom", .{}));
    }

    // Create scope with one stale (offline) contact and two colliding live contacts (`round-yak`).
    const root_dir = try tmp.dir.openDir(io, "fx-send", .{ .iterate = true });
    defer root_dir.close(io);
    const scope_dirs = try intercom.openScopeFolder(io, root_dir, "scope1");
    defer scope_dirs.close(io);

    var stale = try intercom.Offer.take(io, scope_dirs.scope, "offline-1");
    try stale.write(io, scope_dirs.scope, .{ .id = "offline-1", .title = "Old", .folder = "/Users/example/api", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 10, .started_ms = 1, .host = "studio" });
    stale.lock.close(io);

    const scope_path = try io_mod.dirRealpathAlloc(alloc, scope_dirs.scope, ".");
    defer alloc.free(scope_path);
    var bell = try intercom.Doorbell.bind(io, scope_dirs.scope, scope_path, "/tmp");
    defer bell.close(io);
    var live_a = try intercom.Offer.take(io, scope_dirs.scope, "sess-example-1");
    defer live_a.lock.close(io);
    try live_a.write(io, scope_dirs.scope, .{ .id = "sess-example-1", .title = "A", .folder = "/Users/example/api", .mode = "auto", .state = .idle, .activity_ms = 2, .pid = 11, .started_ms = 1, .host = "studio", .doorbell = bell.path() });

    var live_b = try intercom.Offer.take(io, scope_dirs.scope, "cand-251046");
    defer live_b.lock.close(io);
    try live_b.write(io, scope_dirs.scope, .{ .id = "cand-251046", .title = "B", .folder = "/Users/example/api", .mode = "ask", .state = .idle, .activity_ms = 3, .pid = 12, .started_ms = 1, .host = "studio" });

    // Stale/offline contact fails fast with TargetOffline and resume hint.
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        try std.testing.expectEqual(RunResult.handled_failure, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "offline-1", "hi", "--json" }, base_env));
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"code\":\"TargetOffline\"") != null);
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "fx session resume offline-1") != null);
    }

    // Bare handles (without `@`) never fall back from `.id` to `.handle` (live or stale).
    {
        var offline_hbuf: [intercom.max_handle_bytes + 1]u8 = undefined;
        const offline_handle = intercom.formatHandle("offline-1", true, offline_hbuf[0..intercom.max_handle_bytes]) orelse return error.TestUnexpectedResult;
        offline_hbuf[offline_handle.len] = 0;
        const offline_handle_z: [:0]const u8 = offline_hbuf[0..offline_handle.len :0];
        for ([_][:0]const u8{ "round-yak", "round-yak.22f7", offline_handle_z, "cli" }) |bare| {
            var cap = CaptureOutput.init(alloc);
            defer cap.deinit();
            try std.testing.expectEqual(RunResult.handled_failure, try runSessionSendWithEnv(alloc, cap.deps(), &.{ bare, "hi", "--json" }, base_env));
            try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"code\":\"SessionNotFound\"") != null);
        }
    }

    // Ambiguous `@handle` returns AmbiguousTarget listing opaque candidates.
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        try std.testing.expectEqual(RunResult.handled_failure, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "@round-yak", "hi", "--json" }, base_env));
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"code\":\"AmbiguousTarget\"") != null);
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "round-yak.22f7") != null);
    }

    // Async enqueue with idempotency key queues message and rings doorbell; no schema_version.
    var expected_id_buf: [intercom.msg_id_bytes]u8 = undefined;
    const expected_id = deriveCliIdempotencyMsgId("sess-example-1", "key-1", &expected_id_buf);
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        try std.testing.expectEqual(RunResult.handled_success, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "@round-yak.22f7", "hello", "--idempotency-key", "key-1", "--json" }, base_env));
        try std.testing.expect(bell.drain());
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "schema_version") == null);
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"kind\":\"session_send\"") != null);
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"status\":\"queued\"") != null);
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), expected_id) != null);
    }

    // Same idempotency key + same body deduplicates cleanly.
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        try std.testing.expectEqual(RunResult.handled_success, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "sess-example-1", "hello", "--idempotency-key", "key-1", "--json" }, base_env));
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"deduplicated\":true") != null);
    }

    // Same idempotency key + different body returns IdempotencyConflict (exit 1).
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        try std.testing.expectEqual(RunResult.handled_failure, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "sess-example-1", "other", "--idempotency-key", "key-1", "--json" }, base_env));
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"code\":\"IdempotencyConflict\"") != null);
    }

    // `--wait` timeout reports status queued (or held when blocked) and reason timeout.
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        var env = base_env;
        env.wait_timeout_ms_override = 0;
        try std.testing.expectEqual(RunResult.handled_failure, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "sess-example-1", "hello", "--idempotency-key", "key-1", "--wait", "--json" }, env));
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"reason\":\"timeout\"") != null);
    }

    // Once drained and acked delivered, deduplicated send returns delivered and exit 0.
    {
        var drain = intercom.DrainSession.open(io, scope_dirs.scope, "sess-example-1") orelse return error.TestUnexpectedResult;
        defer drain.close(io);
        var entries: [intercom.max_scan_entries]intercom.PendingEntry = undefined;
        const count = drain.listPending(io, &entries);
        try std.testing.expectEqual(@as(usize, 1), count);
        var msg_arena: std.heap.ArenaAllocator = .init(alloc);
        defer msg_arena.deinit();
        const msg = switch (drain.readMessage(msg_arena.allocator(), io, &entries[0])) {
            .ok => |m| m,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(intercom.Source.cli, msg.source);
        try std.testing.expectEqualStrings("cli", msg.from_id);
        try std.testing.expectEqualStrings("cli", msg.from_name);
        try std.testing.expectEqual(intercom.SenderMode.ask, msg.from_mode);
        try std.testing.expectEqual(@as(u8, 0), msg.hop);
        _ = try drain.ackAndUnlink(io, entries[0].name(), .{
            .msg_id = expected_id,
            .status = .delivered,
            .at_ms = 10,
        });
    }
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        try std.testing.expectEqual(RunResult.handled_success, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "sess-example-1", "hello", "--idempotency-key", "key-1", "--json" }, base_env));
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"status\":\"delivered\"") != null);
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"deduplicated\":true") != null);
    }

    // A contact whose id equals another peer's handle cannot shadow `@handle`;
    // bare `"cli"` stays rejected even when a live `"cli"` contact is present.
    {
        var shadow = try intercom.Offer.take(io, scope_dirs.scope, "round-yak.22f7");
        defer shadow.lock.close(io);
        try shadow.write(io, scope_dirs.scope, .{ .id = "round-yak.22f7", .title = "Shadow", .folder = "/Users/example/api", .mode = "auto", .state = .idle, .activity_ms = 4, .pid = 13, .started_ms = 1, .host = "studio" });

        var cli_contact = try intercom.Offer.take(io, scope_dirs.scope, "cli");
        defer cli_contact.lock.close(io);
        try cli_contact.write(io, scope_dirs.scope, .{ .id = "cli", .title = "Self", .folder = "/Users/example/api", .mode = "auto", .state = .idle, .activity_ms = 4, .pid = 14, .started_ms = 1, .host = "studio" });

        var cap_handle = CaptureOutput.init(alloc);
        defer cap_handle.deinit();
        try std.testing.expectEqual(RunResult.handled_success, try runSessionSendWithEnv(alloc, cap_handle.deps(), &.{ "@round-yak.22f7", "ping-handle", "--json" }, base_env));
        try std.testing.expect(std.mem.find(u8, cap_handle.stdout.written(), "\"target_id\":\"sess-example-1\"") != null);

        var cap_id = CaptureOutput.init(alloc);
        defer cap_id.deinit();
        try std.testing.expectEqual(RunResult.handled_success, try runSessionSendWithEnv(alloc, cap_id.deps(), &.{ "round-yak.22f7", "ping-id", "--json" }, base_env));
        try std.testing.expect(std.mem.find(u8, cap_id.stdout.written(), "\"target_id\":\"round-yak.22f7\"") != null);

        var cap_cli = CaptureOutput.init(alloc);
        defer cap_cli.deinit();
        try std.testing.expectEqual(RunResult.handled_failure, try runSessionSendWithEnv(alloc, cap_cli.deps(), &.{ "cli", "ping-cli", "--json" }, base_env));
        try std.testing.expect(std.mem.find(u8, cap_cli.stdout.written(), "\"code\":\"SessionNotFound\"") != null);
    }

    // Leading `@` resolves a quoted session title; bare titles stay rejected.
    {
        var titled = try intercom.Offer.take(io, scope_dirs.scope, "sess-release-notes");
        defer titled.lock.close(io);
        try titled.write(io, scope_dirs.scope, .{ .id = "sess-release-notes", .title = "Release Notes", .folder = "/Users/example/api", .mode = "auto", .state = .idle, .activity_ms = 5, .pid = 15, .started_ms = 1, .host = "studio" });

        var cap_title = CaptureOutput.init(alloc);
        defer cap_title.deinit();
        try std.testing.expectEqual(RunResult.handled_success, try runSessionSendWithEnv(alloc, cap_title.deps(), &.{ "@\"Release Notes\"", "ping-title", "--json" }, base_env));
        try std.testing.expect(std.mem.find(u8, cap_title.stdout.written(), "\"target_id\":\"sess-release-notes\"") != null);

        var cap_bare = CaptureOutput.init(alloc);
        defer cap_bare.deinit();
        try std.testing.expectEqual(RunResult.handled_failure, try runSessionSendWithEnv(alloc, cap_bare.deps(), &.{ "Release Notes", "ping-bare", "--json" }, base_env));
        try std.testing.expect(std.mem.find(u8, cap_bare.stdout.written(), "\"code\":\"SessionNotFound\"") != null);
    }
}

test "runSessionSendWithEnv refuses AI_AGENT=fx and allows null" {
    if (comptime !experiment_build.native or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const parent_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(parent_path);
    const fx_home = try std.Io.Dir.path.join(alloc, &.{ parent_path, "fx-agent-send" });
    defer alloc.free(fx_home);
    try tmp.dir.createDir(io, "fx-agent-send", .fromMode(0o700));
    try profile_paths.useFxHome(fx_home, parent_path);
    defer profile_paths.resetFxHomeForTest();

    const root_dir = try tmp.dir.openDir(io, "fx-agent-send", .{ .iterate = true });
    defer root_dir.close(io);
    const scope_dirs = try intercom.openScopeFolder(io, root_dir, "scope1");
    defer scope_dirs.close(io);
    var target = try intercom.Offer.take(io, scope_dirs.scope, "target-1");
    defer target.lock.close(io);
    try target.write(io, scope_dirs.scope, .{ .id = "target-1", .title = "T", .folder = "/Users/example/api", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 11, .started_ms = 1, .host = "studio" });

    const base_env: SessionSendEnv = .{
        .io = io,
        .home_parent = parent_path,
        .root_name = "fx-agent-send",
        .scope_id = "scope1",
        .host_name = "studio",
        .agent_env = null,
        .ai_agent_env = null,
    };

    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        var env = base_env;
        env.ai_agent_env = "fx";
        try std.testing.expectEqual(RunResult.handled_failure, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "target-1", "hi", "--json" }, env));
        try std.testing.expect(std.mem.find(u8, cap.stdout.written(), "\"code\":\"AgentCallerRefused\"") != null);
        try std.testing.expect(!intercom.hasPendingMail(io, scope_dirs.scope, "target-1"));
    }
    {
        var cap = CaptureOutput.init(alloc);
        defer cap.deinit();
        try std.testing.expectEqual(RunResult.handled_success, try runSessionSendWithEnv(alloc, cap.deps(), &.{ "target-1", "hi", "--json" }, base_env));
        try std.testing.expect(intercom.hasPendingMail(io, scope_dirs.scope, "target-1"));
    }
}

test "with experimental.child_cooperation off, current is a session id, and help and completion leave it out" {
    const alloc = std.testing.allocator;
    const on_help = try command_specs.renderTopLevelCommandHelp(alloc, builtin_commands.topLevelRegistry(), .session);
    defer alloc.free(on_help);
    try std.testing.expect(std.mem.find(u8, on_help, "FX_SESSION_ID") != null);
    try std.testing.expect(std.mem.find(u8, on_help, "info [--json]") != null);
    try std.testing.expect(std.mem.find(u8, on_help, "status TEXT") != null);

    experiments.forceForTest(.child_cooperation, false);
    defer experiments.forceForTest(.child_cooperation, true);
    var current = try parseSessionDetailArgs(alloc, &.{ "current", "--json" });
    defer current.deinit(alloc);
    switch (current.target.?) {
        .id => |value| try std.testing.expectEqualStrings("current", value),
        else => return error.TestExpectedId,
    }

    const dark = builtin_commands.topLevelRegistry();
    const help = try command_specs.renderTopLevelCommandHelp(alloc, dark, .session);
    defer alloc.free(help);
    try std.testing.expect(std.mem.find(u8, help, "recover <id>") != null);
    try std.testing.expect(std.mem.find(u8, help, "FX_SESSION_ID") == null);
    try std.testing.expect(std.mem.find(u8, help, "  current ") == null);
    try std.testing.expect(std.mem.find(u8, help, "info [--json]") == null);
    try std.testing.expect(std.mem.find(u8, help, "status TEXT") == null);
    // Completion reads the same subcommand list (`completion.zig`'s test of
    // `withoutChildCooperation`).
}

test "fx session status takes one TEXT, an empty one too, and a TEXT that starts with a dash only after --" {
    try std.testing.expectEqualStrings("linking 3/7", try parseSessionStatusArgs(&.{"linking 3/7"}));
    try std.testing.expectEqualStrings("", try parseSessionStatusArgs(&.{""}));
    try std.testing.expectEqualStrings("--json", try parseSessionStatusArgs(&.{ "--", "--json" }));
    try std.testing.expectEqualStrings("-3 left", try parseSessionStatusArgs(&.{ "--", "-3 left" }));
    for ([_][]const [:0]const u8{ &.{}, &.{"--"}, &.{ "a", "b" }, &.{"--json"}, &.{"-"}, &.{ "--", "a", "b" } }) |args| {
        try std.testing.expectError(error.InvalidSessionStatusArgs, parseSessionStatusArgs(args));
    }
}

test "session target flags keep the last --id and reject two targets" {
    var repeated = try parseSessionDetailArgs(std.testing.allocator, &.{ "--id=a", "--id", "last", "--json" });
    defer repeated.deinit(std.testing.allocator);
    switch (repeated.target.?) {
        .id => |value| try std.testing.expectEqualStrings("last", value),
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectEqual(output_contracts.OutputFormat.json, repeated.format);

    try std.testing.expectError(error.InvalidSessionDetailArgs, parseSessionDetailArgs(std.testing.allocator, &.{ "last", "--id", "a" }));
}

test "session targets accept a generated id that starts with a dash" {
    const alloc = std.testing.allocator;
    const id = "-_u88j00skyI";

    var detail = try parseSessionDetailArgs(alloc, &.{ "--json", id });
    defer detail.deinit(alloc);
    try std.testing.expectEqualStrings(id, detail.target.?.id);

    var recovery = try parseSessionRecoveryArgs(alloc, &.{ id, "--json" });
    defer recovery.deinit(alloc);
    try std.testing.expectEqualStrings(id, recovery.session_id);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, recovery.format);

    try std.testing.expectError(error.InvalidSessionRecoveryArgs, parseSessionRecoveryArgs(alloc, &.{ id, "--jsno" }));
    try std.testing.expectError(error.InvalidSessionDetailArgs, parseSessionDetailArgs(alloc, &.{ id, "-other" }));
}

test "parse session detail args accepts explicit id flag" {
    var specific = try parseSessionDetailArgs(std.testing.allocator, &.{
        @constCast("--id"),
        @constCast("release.2026.06"),
        @constCast("--json"),
    });
    defer specific.deinit(std.testing.allocator);

    try std.testing.expectEqual(output_contracts.OutputFormat.json, specific.format);
    switch (specific.target.?) {
        .last, .current => return error.TestExpectedExactResumeId,
        .id => |id| try std.testing.expectEqualStrings("release.2026.06", id),
    }
}

test "parse session detail args treats last after id flag as exact id" {
    var specific = try parseSessionDetailArgs(std.testing.allocator, &.{
        @constCast("--id"),
        @constCast("last"),
    });
    defer specific.deinit(std.testing.allocator);

    switch (specific.target.?) {
        .last, .current => return error.TestExpectedExactResumeId,
        .id => |id| try std.testing.expectEqualStrings("last", id),
    }
}

test "parse session recovery args accepts exact ids and rejects ambiguity" {
    var positional = try parseSessionRecoveryArgs(
        std.testing.allocator,
        &.{
            @constCast("session.v3"),
            @constCast("--json"),
        },
    );
    defer positional.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("session.v3", positional.session_id);
    try std.testing.expectEqual(
        output_contracts.OutputFormat.json,
        positional.format,
    );

    var exact = try parseSessionRecoveryArgs(
        std.testing.allocator,
        &.{
            @constCast("--id"),
            @constCast("last"),
        },
    );
    defer exact.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("last", exact.session_id);

    try std.testing.expectError(
        error.InvalidSessionRecoveryArgs,
        parseSessionRecoveryArgs(
            std.testing.allocator,
            &.{@constCast("--id")},
        ),
    );
    try std.testing.expectError(
        error.InvalidSessionRecoveryArgs,
        parseSessionRecoveryArgs(
            std.testing.allocator,
            &.{
                @constCast("first"),
                @constCast("second"),
            },
        ),
    );
}

test "parse session fork args takes an id, last, or the exact id flag and rejects bad input" {
    const alloc = std.testing.allocator;

    var by_id = try parseSessionForkArgs(alloc, &.{ "release.2026.06", "--json" });
    defer by_id.deinit(alloc);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, by_id.format);
    switch (by_id.target) {
        .last => return error.TestExpectedExactId,
        .id => |id| try std.testing.expectEqualStrings("release.2026.06", id),
    }

    var newest = try parseSessionForkArgs(alloc, &.{ "last", "--json" });
    defer newest.deinit(alloc);
    switch (newest.target) {
        .last => {},
        .id => return error.TestExpectedLast,
    }

    var exact = try parseSessionForkArgs(alloc, &.{ "--id", "last" });
    defer exact.deinit(alloc);
    switch (exact.target) {
        .last => return error.TestExpectedExactId,
        .id => |id| try std.testing.expectEqualStrings("last", id),
    }

    try std.testing.expectError(error.InvalidSessionForkArgs, parseSessionForkArgs(alloc, &.{"--json"}));
    try std.testing.expectError(error.InvalidSessionForkArgs, parseSessionForkArgs(alloc, &.{ "id", "--tail", "5" }));
    try std.testing.expectError(error.InvalidSessionForkArgs, parseSessionForkArgs(alloc, &.{ "id", "--jsno" }));
    try std.testing.expectError(error.InvalidSessionForkArgs, parseSessionForkArgs(alloc, &.{ "a", "--id", "b" }));
    try std.testing.expectError(error.InvalidSessionForkArgs, parseSessionForkArgs(alloc, &.{ "a", "b" }));
}

test "parse resume args defaults to last owns ids and rejects invalid input" {
    const implicit = try parseResumeArgs(std.testing.allocator, &.{}, false);
    try std.testing.expectEqual(ResumeTarget.last, implicit);

    const explicit = try parseResumeArgs(std.testing.allocator, &.{@constCast("last")}, false);
    try std.testing.expectEqual(ResumeTarget.last, explicit);

    var target = try parseResumeArgs(std.testing.allocator, &.{@constCast(" session-123 ")}, false);
    defer target.deinit(std.testing.allocator);
    switch (target) {
        .id => |value| try std.testing.expectEqualStrings("session-123", value),
        else => return error.TestExpectedEqual,
    }

    try std.testing.expectError(error.InvalidResumeArgs, parseResumeArgs(std.testing.allocator, &.{ @constCast("a"), @constCast("b") }, false));
    try std.testing.expectError(error.InvalidResumeArgs, parseResumeArgs(std.testing.allocator, &.{@constCast("   ")}, false));
}

test "removed resume spellings fail with a hint" {
    const cases = [_]struct { args: []const [:0]const u8, top_level_alias: bool, err: anyerror }{
        .{ .args = &.{ "--id", "release.2026.06" }, .top_level_alias = false, .err = error.RemovedResumeIdFlag },
        .{ .args = &.{ "--resume", "--last" }, .top_level_alias = false, .err = error.RemovedResumeLastFlag },
        .{ .args = &.{"--resume-last"}, .top_level_alias = true, .err = error.RemovedResumeLast },
        .{ .args = &.{"--resume-session.123"}, .top_level_alias = true, .err = error.RemovedResumeIdAlias },
    };
    for (cases) |case| {
        try std.testing.expectError(case.err, parseResumeArgs(std.testing.allocator, case.args, case.top_level_alias));
        try std.testing.expect(removedSpellingHint(case.err) != null);
    }
}

test "removed setup exits 2 with a hint that names its replacement, without a terminal" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    var cfg = testConfig();
    cfg.secret_store = capture.secretStore();

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("setup"), @constCast("extra") },
        cfg,
        capture.deps(),
    );

    switch (result) {
        .handled_exit => |code| try std.testing.expectEqual(output_contracts.usage_exit_code, code),
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectEqualStrings("fx: fx setup was removed; use fx login vercel --api-key\n", capture.stderr.written());
    try std.testing.expectEqualStrings("", capture.stdout.written());
    try std.testing.expectEqual(@as(usize, 0), capture.setup_store_calls);
}

test "parse resume args accepts an operand on the top-level resume flag" {
    var target = try parseResumeArgs(std.testing.allocator, &.{
        @constCast("--resume"),
        @constCast("session-123"),
    }, true);
    defer target.deinit(std.testing.allocator);

    switch (target) {
        .remembered, .pick, .last, .folder => return error.TestExpectedExactResumeId,
        .id => |id| try std.testing.expectEqualStrings("session-123", id),
    }

    const latest = try parseResumeArgs(std.testing.allocator, &.{
        @constCast("--resume"),
        @constCast("last"),
    }, true);
    try std.testing.expectEqual(ResumeTarget.last, latest);
}

test "parse resume args reads a value that starts with a slash as a folder" {
    const alloc = std.testing.allocator;
    var flag = try parseResumeArgs(alloc, &.{ @constCast("--resume"), @constCast("/abs/path") }, true);
    defer flag.deinit(alloc);
    try std.testing.expectEqualStrings("/abs/path", flag.folder);

    var inline_flag = try parseResumeArgs(alloc, &.{@constCast("--resume=/abs/path")}, true);
    defer inline_flag.deinit(alloc);
    try std.testing.expectEqualStrings("/abs/path", inline_flag.folder);

    var session_form = try parseResumeArgs(alloc, &.{@constCast("/abs/path")}, false);
    defer session_form.deinit(alloc);
    try std.testing.expectEqualStrings("/abs/path", session_form.folder);

    var id_form = try parseResumeArgs(alloc, &.{@constCast("session-123")}, false);
    defer id_form.deinit(alloc);
    try std.testing.expectEqualStrings("session-123", id_form.id);
}

test "parseInteractiveLaunch takes a folder after --resume and session resume" {
    const alloc = std.testing.allocator;
    const command_catalog = testCommandCatalog();
    const cases = [_][]const [:0]const u8{
        &.{ "--resume", "/abs/path" },
        &.{ "session", "resume", "/abs/path" },
    };
    for (cases) |args| {
        var parsed = try parseInteractiveLaunch(alloc, args, command_catalog);
        switch (parsed) {
            .interactive => |*launch| {
                defer launch.deinit(alloc);
                try std.testing.expectEqualStrings("/abs/path", launch.requested_resume.?.folder);
            },
            .noninteractive => |*value| {
                value.deinit(alloc);
                return error.TestExpectedInteractiveLaunch;
            },
        }
    }
}

test "runIfRequested refuses a resume folder outside the profile with a usage error" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("--resume"), @constCast("/Users/example/outside/session-789") },
        testConfig(),
        capture.deps(),
    );
    try std.testing.expectEqual(usage_failure, result);
    try std.testing.expectEqualStrings(
        "fx: /Users/example/outside/session-789 is not a session folder in this profile\n",
        capture.stderr.written(),
    );
    try std.testing.expectEqualStrings("", capture.stdout.written());
}

test "parseInteractiveLaunch accepts legacy and revision-bearing upgrade relaunches" {
    const alloc = std.testing.allocator;
    const command_catalog = testCommandCatalog();
    const revision = "abcdef0123456789abcdef0123456789abcdef01";

    const cases = [_]struct {
        args: []const [:0]const u8,
        expected_revision: ?[]const u8,
    }{
        .{
            .args = &.{ @constCast("resume"), @constCast("session-123"), @constCast("--upgrade-relaunch") },
            .expected_revision = null,
        },
        .{
            .args = &.{ @constCast("resume"), @constCast("session-123"), @constCast("--upgrade-relaunch"), @constCast(revision) },
            .expected_revision = revision,
        },
    };

    for (cases) |case| {
        const parsed = try parseInteractiveLaunch(alloc, case.args, command_catalog);
        switch (parsed) {
            .interactive => |value| {
                var launch = value;
                defer launch.deinit(alloc);
                const relaunch = launch.upgrade_relaunch orelse return error.TestExpectedUpgradeRelaunch;
                if (case.expected_revision) |expected| {
                    try std.testing.expectEqualStrings(expected, relaunch.previous_revision.?);
                } else try std.testing.expect(relaunch.previous_revision == null);
            },
            .noninteractive => |value| {
                var noninteractive = value;
                defer noninteractive.deinit(alloc);
                return error.TestExpectedInteractiveLaunch;
            },
        }
    }

    try std.testing.expectError(
        error.InvalidResumeArgs,
        parseInteractiveLaunch(alloc, &.{
            @constCast("resume"),
            @constCast("session-123"),
            @constCast("--upgrade-relaunch"),
            @constCast("not-a-revision"),
        }, command_catalog),
    );
}

test "parseInteractiveLaunch shares native resume grammar" {
    const alloc = std.testing.allocator;
    const command_catalog = testCommandCatalog();
    const cases = [_]struct {
        args: []const [:0]const u8,
        expected_id: ?[]const u8,
    }{
        .{ .args = &.{ @constCast("--resume"), @constCast("last") }, .expected_id = null },
        .{ .args = &.{ @constCast("--resume"), @constCast("session-123") }, .expected_id = "session-123" },
        .{ .args = &.{@constCast("--resume=session-123")}, .expected_id = "session-123" },
        .{ .args = &.{ @constCast("-r"), @constCast("last") }, .expected_id = null },
        .{ .args = &.{ @constCast("-r"), @constCast("session-123") }, .expected_id = "session-123" },
        .{ .args = &.{ @constCast("session"), @constCast("resume"), @constCast("last") }, .expected_id = null },
        .{ .args = &.{ @constCast("session"), @constCast("resume"), @constCast("session.v3") }, .expected_id = "session.v3" },
    };
    for (cases) |case| {
        const parsed = try parseInteractiveLaunch(alloc, case.args, command_catalog);
        switch (parsed) {
            .interactive => |value| {
                var launch = value;
                defer launch.deinit(alloc);
                const target = launch.requested_resume orelse return error.TestExpectedResumeTarget;
                if (case.expected_id) |expected_id| switch (target) {
                    .id => |id| try std.testing.expectEqualStrings(expected_id, id),
                    .remembered, .pick, .last, .folder => return error.TestExpectedExactResumeId,
                } else try std.testing.expectEqual(ResumeTarget.last, target);
            },
            .noninteractive => |value| {
                var noninteractive = value;
                defer noninteractive.deinit(alloc);
                return error.TestExpectedInteractiveLaunch;
            },
        }
    }

    try std.testing.expectError(
        error.InvalidResumeArgs,
        parseInteractiveLaunch(
            alloc,
            &.{ @constCast("--resume"), @constCast("one"), @constCast("a prompt"), @constCast("three") },
            command_catalog,
        ),
    );
    try std.testing.expectError(
        error.InvalidFlag,
        parseInteractiveLaunch(alloc, &.{@constCast("--add-dir")}, command_catalog),
    );
}

test "workflow drafts come only from the completed final response" {
    const alloc = std.testing.allocator;
    const final = "Add greeting constant\n\n## Summary\n\n- Export `greeting` from **greeting.ts**.";

    const draft = try draftFromRun(alloc, .{
        .exit_code = 0,
        .assistant_output = @constCast("Let me look at the branch first.\n\n" ++ final),
        .final_source = @constCast(final),
    });
    defer draft.deinit(alloc);
    try std.testing.expectEqualStrings("Add greeting constant", draft.title);
    try std.testing.expectEqualStrings("## Summary\n\n- Export `greeting` from **greeting.ts**.", draft.body);

    for ([_][]const u8{ "", "Done." }) |final_source| {
        try std.testing.expectError(error.InvalidGithubDraft, draftFromRun(alloc, .{
            .exit_code = 0,
            .assistant_output = @constCast("Let me look at the branch first."),
            .final_source = @constCast(final_source),
        }));
    }
}

test "parse workflow args consumes leading flags and joins remaining context exactly" {
    var bad: ?BadAgentValue = null;
    var opts = try parseWorkflowArgs(std.testing.allocator, &.{ "--auto", "--create", "ready", "for", "review" }, &bad);
    defer opts.deinit(std.testing.allocator);
    try std.testing.expectEqual(types.PermissionMode.auto, opts.agent.permission.?);
    try std.testing.expect(opts.create);
    try std.testing.expectEqualStrings("ready for review", opts.context);

    var later_flag = try parseWorkflowArgs(std.testing.allocator, &.{ "context", "--auto" }, &bad);
    defer later_flag.deinit(std.testing.allocator);
    try std.testing.expect(later_flag.agent.permission == null);
    try std.testing.expect(!later_flag.create);
    try std.testing.expectEqualStrings("context --auto", later_flag.context);

    var empty = try parseWorkflowArgs(std.testing.allocator, &.{}, &bad);
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", empty.context);
}

test "pr and issue reject a flag they don't take instead of sending it as context" {
    var bad: ?BadAgentValue = null;
    try std.testing.expectError(error.InvalidWorkflowArgs, parseWorkflowArgs(std.testing.allocator, &.{ "--modle", "x" }, &bad));
    try std.testing.expectError(error.InvalidWorkflowArgs, parseWorkflowArgs(std.testing.allocator, &.{ "--auto", "--add-dir", "/tmp" }, &bad));
    try std.testing.expectError(error.InvalidWorkflowArgs, parseWorkflowArgs(std.testing.allocator, &.{ "--config", "fast_mode=true" }, &bad));

    var dashed = try parseWorkflowArgs(std.testing.allocator, &.{ "--create", "--", "--verbose", "is", "gone" }, &bad);
    defer dashed.deinit(std.testing.allocator);
    try std.testing.expect(dashed.create);
    try std.testing.expectEqualStrings("--verbose is gone", dashed.context);
}

test "runIfRequested help writes top-level help" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{@constCast("help")}, testConfig(), capture.deps());
    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expect(std.mem.startsWith(u8, capture.stdout.written(), "𝒇x v0.0.0\nFast, native coding agent for the terminal."));
    try std.testing.expect(std.mem.find(u8, capture.stdout.written(), testConfig().version) != null);
    try std.testing.expectEqualStrings("", capture.stderr.written());
}

// `builtins/mcp.zig` "fx mcp approve saves the approval of a project server"
// checks what approving saves.
test "top-level MCP approve runs without interactive startup" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    try environ.put("PATH", "");
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    var deps = capture.deps();
    deps.load_startup_state_without_credentials = failingStartupStateWithoutCredentials;

    const result = try runIfRequestedWithDeps(
        alloc,
        &.{ @constCast("mcp"), @constCast("approve"), @constCast("fixture") },
        testConfig(),
        deps,
    );
    // The test config loads no host, so there is no project server to approve.
    try std.testing.expectEqual(RunResult.handled_failure, result);
    try std.testing.expectEqualStrings("", capture.stdout.written());
    try std.testing.expectEqualStrings("No project server named fixture in .mcp.json.\n", capture.stderr.written());
}

test "top-level MCP and usage treat a relative HOME as unset" {
    const alloc = std.testing.allocator;
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", "relative/home");
    try environ.put("PATH", "");
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();

    const commands = [_][]const [:0]u8{
        &.{ @constCast("mcp"), @constCast("add"), @constCast("probe"), @constCast("/bin/echo") },
        &.{@constCast("usage")},
    };
    for (commands) |argv| {
        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();
        const result = try runIfRequestedWithDeps(alloc, argv, testConfig(), capture.deps());
        try std.testing.expectEqual(RunResult.handled_failure, result);
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "HOME") != null);
    }
}

test "workspace launch modifiers preserve supported command help" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    const deps = capture.deps();

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("--add-dir"), @constCast("/tmp/shared"), @constCast("ask"), @constCast("--help") },
        testConfig(),
        deps,
    );
    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expect(std.mem.startsWith(u8, capture.stdout.written(), "fx ask\n\n"));
    try std.testing.expectEqualStrings("", capture.stderr.written());
}

test "workspace launch modifiers still reject unsupported local command help" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    const deps = capture.deps();

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("--add-dir"), @constCast("/tmp/shared"), @constCast("status"), @constCast("--help") },
        testConfig(),
        deps,
    );
    try std.testing.expectEqual(usage_failure, result);
    try std.testing.expectEqualStrings("", capture.stdout.written());
    try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "only supported for interactive, resume, ask, ACP, PR, and issue launches") != null);
}

test "global workspace launch option errors use user-facing copy" {
    const cases = [_]struct {
        args: []const [:0]const u8,
        expected: []const u8,
    }{
        .{
            .args = &.{@constCast("--add-dir")},
            .expected = "fx: --add-dir needs a value\n",
        },
        .{
            .args = &.{@constCast("--add-dir=")},
            .expected = "fx: --add-dir requires a directory path\n",
        },
        .{
            .args = &.{@constCast("--fast=on")},
            .expected = "fx: --fast doesn't take a value\n",
        },
    };

    for (cases) |case| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();
        const deps = capture.deps();

        const result = try runIfRequestedWithDeps(std.testing.allocator, case.args, testConfig(), deps);
        try std.testing.expectEqual(usage_failure, result);
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expect(std.mem.startsWith(u8, capture.stderr.written(), case.expected));
        try std.testing.expect(std.mem.endsWith(u8, capture.stderr.written(), "<command>\n"));
    }
}

test "a bad --context-limit says what it takes, in words" {
    const cases = [_]struct {
        args: []const [:0]const u8,
        expected: []const u8,
    }{
        .{
            .args = &.{ @constCast("--context-limit"), @constCast("nope=1"), @constCast("status") },
            .expected = "fx: --context-limit names one of these limits: " ++ config_runtime.context_limits.name_list ++ "\n",
        },
        .{
            .args = &.{ @constCast("--context-limit"), @constCast("skill_catalog_bytes"), @constCast("status") },
            .expected = "fx: --context-limit takes <limit>=<bytes> or <limit>=off\n",
        },
        .{
            .args = &.{ @constCast("--context-limit"), @constCast("skill_catalog_bytes=-1"), @constCast("status") },
            .expected = "fx: --context-limit takes a whole number of bytes or off after its limit's name\n",
        },
    };

    for (cases) |case| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(std.testing.allocator, case.args, testConfig(), capture.deps());
        try std.testing.expectEqual(usage_failure, result);
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expect(std.mem.startsWith(u8, capture.stderr.written(), case.expected));
        try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "invalid global launch option") == null);
    }
}

test "--tool-placement takes always and on_demand quietly, and the older words with one warning that names the new words" {
    const cases = [_]struct { args: []const [:0]const u8, stderr: []const u8 }{
        .{ .args = &.{ @constCast("--tool-placement"), @constCast("web_search=on_demand"), @constCast("--tool-placement=shell=Always"), @constCast("--version") }, .stderr = "" },
        .{
            .args = &.{ @constCast("--tool-placement"), @constCast("web_search=toolbox"), @constCast("--version") },
            .stderr = "fx: --tool-placement: toolbox is now on_demand; fx " ++ command_specs.old_spelling_removal ++ " stops taking the older word\n",
        },
        .{
            .args = &.{ @constCast("--tool-placement"), @constCast("web_search=toolbox"), @constCast("--tool-placement"), @constCast("shell=direct"), @constCast("--tool-placement"), @constCast("web_fetch=toolbox"), @constCast("--version") },
            .stderr = "fx: --tool-placement: toolbox is now on_demand, and direct is now always; fx " ++ command_specs.old_spelling_removal ++ " stops taking the older words\n",
        },
    };
    for (cases) |case| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();
        const result = try runIfRequestedWithDeps(std.testing.allocator, case.args, testConfig(), capture.deps());
        try std.testing.expectEqual(RunResult.handled_success, result);
        try std.testing.expectEqualStrings("0.0.0\n", capture.stdout.written());
        try std.testing.expectEqualStrings(case.stderr, capture.stderr.written());
    }

    const refused = [_]struct { arg: [:0]const u8, message: []const u8 }{
        .{ .arg = "shell", .message = "fx: --tool-placement takes <tool>=always or <tool>=on_demand\n" },
        .{ .arg = "shell=hidden", .message = "fx: --tool-placement takes always or on_demand after the tool's name\n" },
    };
    for (refused) |case| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();
        const result = try runIfRequestedWithDeps(std.testing.allocator, &.{ @constCast("--tool-placement"), @constCast(case.arg), @constCast("--version") }, testConfig(), capture.deps());
        try std.testing.expectEqual(usage_failure, result);
        try std.testing.expect(std.mem.startsWith(u8, capture.stderr.written(), case.message));
    }
}

test "runIfRequested version flags write configured version" {
    const cases = [_][]const [:0]const u8{
        &.{@constCast("--version")},
        &.{@constCast("-v")},
    };

    for (cases) |args| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(std.testing.allocator, args, testConfig(), capture.deps());
        try std.testing.expectEqual(RunResult.handled_success, result);
        try std.testing.expectEqualStrings("0.0.0\n", capture.stdout.written());
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }
}

test "runIfRequested version flags write dev build label with short revision" {
    const cases = [_][]const [:0]const u8{
        &.{@constCast("--version")},
        &.{@constCast("-v")},
    };

    for (cases) |args| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        var cfg = testConfig();
        cfg.version = "0.0.17";
        cfg.build_channel = .dev;
        cfg.revision = "f1862c5061f5";

        const result = try runIfRequestedWithDeps(std.testing.allocator, args, cfg, capture.deps());
        try std.testing.expectEqual(RunResult.handled_success, result);
        try std.testing.expectEqualStrings("0.0.17-f1862c5 (dev)\n", capture.stdout.written());
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }
}

test "runIfRequested version flags omit unresolved revision on dev build" {
    const revisions = [_][]const u8{ "unknown", "", "abc123", "123456g" };
    const cases = [_][]const [:0]const u8{
        &.{@constCast("--version")},
        &.{@constCast("-v")},
    };

    for (revisions) |revision| {
        for (cases) |args| {
            var capture = CaptureOutput.init(std.testing.allocator);
            defer capture.deinit();

            var cfg = testConfig();
            cfg.version = "0.0.17";
            cfg.build_channel = .dev;
            cfg.revision = revision;

            const result = try runIfRequestedWithDeps(std.testing.allocator, args, cfg, capture.deps());
            try std.testing.expectEqual(RunResult.handled_success, result);
            try std.testing.expectEqualStrings("0.0.17 (dev)\n", capture.stdout.written());
            try std.testing.expectEqualStrings("", capture.stderr.written());
        }
    }
}

test "runIfRequested version flags reject extra args" {
    const cases = [_][]const [:0]const u8{
        &.{ @constCast("--version"), @constCast("extra") },
        &.{ @constCast("-v"), @constCast("extra") },
    };

    for (cases) |args| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(std.testing.allocator, args, testConfig(), capture.deps());
        try std.testing.expectEqual(usage_failure, result);
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expectEqualStrings("usage: fx --version\n", capture.stderr.written());
    }
}

test "login --api-key is a paste-only stored-key adapter" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    var cfg = testConfig();
    cfg.secret_store = capture.secretStore();

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("login"), @constCast("--api-key") },
        cfg,
        capture.deps(),
    );

    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expectEqual(@as(usize, 1), capture.setup_store_calls);
    try std.testing.expectEqual(@as(usize, 1), capture.setup_read_calls);
    try std.testing.expect(capture.setup_value_matched);
    try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "Paste AI Gateway API key") != null);
    try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "Vercel CLI") == null);
    try std.testing.expect(std.mem.find(u8, capture.stdout.written(), cfg.secret_store.backend_label) != null);
}

test "login --api-key delegates secure input to an interactive host store" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    capture.setup_interactive_store = true;
    var cfg = testConfig();
    cfg.secret_store = capture.secretStore();

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("login"), @constCast("--api-key") },
        cfg,
        capture.deps(),
    );

    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expectEqual(@as(usize, 1), capture.setup_store_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.setup_read_calls);
    try std.testing.expect(!capture.setup_value_matched);
}

test "login --api-key stores a pasted key without a warning" {
    for ([_][]const [:0]const u8{
        &.{"--api-key"},
        &.{ "vercel", "--api-key" },
        &.{ "--api-key", "vercel" },
    }) |rest| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();
        var cfg = testConfig();
        cfg.secret_store = capture.secretStore();
        var argv: [3][:0]const u8 = undefined;
        argv[0] = "login";
        @memcpy(argv[1 .. rest.len + 1], rest);

        const result = try runIfRequestedWithDeps(std.testing.allocator, argv[0 .. rest.len + 1], cfg, capture.deps());
        try std.testing.expectEqual(RunResult.handled_success, result);
        try std.testing.expectEqual(@as(usize, 1), capture.setup_store_calls);
        try std.testing.expect(capture.setup_value_matched);
        try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "deprecated") == null);
        try std.testing.expect(std.mem.find(u8, capture.stdout.written(), cfg.secret_store.backendLabel()) != null);
    }

    // With FX_DISABLE_KEYCHAIN=1, `fx login --api-key` saves to ~/.fx/api-key instead of Keychain.
    const native_secret_store = @import("../hosts/native_secret_store.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("HOME", home);
    try environ.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();

    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    var cfg = testConfig();
    cfg.secret_store = native_secret_store.provider;
    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{ "login", "--api-key" }, cfg, capture.deps());
    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expectEqualStrings("Saved API key to profile file.\n", capture.stdout.written());
    const stat = try tmp.dir.statFile(std.testing.io, ".fx/" ++ profile_paths.api_key_file_name, .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
}

test "login arguments take one provider and --api-key only for vercel and google" {
    try std.testing.expectEqual(LoginArgs{}, try parseLoginArgs(&.{}));
    try std.testing.expectEqual(LoginArgs{ .provider = .codex }, try parseLoginArgs(&.{"codex"}));
    try std.testing.expectEqual(LoginArgs{ .provider = .google }, try parseLoginArgs(&.{"google"}));
    try std.testing.expectEqual(LoginArgs{ .provider = .gateway, .api_key = true }, try parseLoginArgs(&.{ "--api-key", "vercel" }));
    try std.testing.expectEqual(LoginArgs{ .provider = .google, .api_key = true }, try parseLoginArgs(&.{ "google", "--api-key" }));
    try std.testing.expectEqual(LoginArgs{ .provider = .google, .api_key = true }, try parseLoginArgs(&.{ "--api-key", "google" }));
    try std.testing.expectError(error.ApiKeyNeedsVercelOrGoogle, parseLoginArgs(&.{ "codex", "--api-key" }));
    try std.testing.expectError(error.InvalidLoginProviderArgs, parseLoginArgs(&.{ "vercel", "codex" }));
    try std.testing.expectError(error.InvalidLoginProviderArgs, parseLoginArgs(&.{"--bogus"}));
}

test "fx login asks for a provider only when none is named and no key is pasted" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    const deps = capture.deps();

    capture.login_choice = .{ .chosen = .grok };
    try std.testing.expectEqual(model_provider.ProviderId.codex, (try loginProvider(std.testing.allocator, deps, .{ .provider = .codex })).?);
    try std.testing.expectEqual(model_provider.ProviderId.gateway, (try loginProvider(std.testing.allocator, deps, .{ .api_key = true })).?);
    try std.testing.expectEqual(@as(usize, 0), capture.login_pick_calls);

    try std.testing.expectEqual(model_provider.ProviderId.grok, (try loginProvider(std.testing.allocator, deps, .{})).?);
    capture.login_choice = .no_terminal;
    try std.testing.expectEqual(model_provider.ProviderId.gateway, (try loginProvider(std.testing.allocator, deps, .{})).?);
    capture.login_choice = .cancelled;
    try std.testing.expect((try loginProvider(std.testing.allocator, deps, .{})) == null);
    try std.testing.expectEqual(@as(usize, 3), capture.login_pick_calls);
}

test "fx login stops without signing in when the provider question is left" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    capture.login_choice = .cancelled;

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{"login"}, testConfig(), capture.deps());

    try std.testing.expectEqual(RunResult.handled_failure, result);
    try std.testing.expectEqual(@as(usize, 1), capture.login_pick_calls);
    try std.testing.expectEqualStrings("", capture.stdout.written());
    try std.testing.expectEqualStrings("fx login: no provider selected\n", capture.stderr.written());
}

fn putGeminiTestHome(environ: *std.process.Environ.Map, home: []const u8) !void {
    try environ.put("HOME", home);
    try environ.put("PATH", "");
    try environ.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(environ);
}

test "login google --api-key saves a pasted Gemini key with hidden input" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try putGeminiTestHome(&environ, home);
    defer io_mod.resetEnvironForTest();

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    var cfg = testConfig();
    cfg.secret_store = capture.secretStore();

    const result = try runIfRequestedWithDeps(
        alloc,
        &.{ @constCast("login"), @constCast("google"), @constCast("--api-key") },
        cfg,
        capture.deps(),
    );

    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expectEqual(@as(usize, 1), capture.gemini_interactive_calls);
    try std.testing.expectEqual(@as(usize, 1), capture.setup_read_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.setup_store_calls);
    try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "Paste Gemini API key (input hidden): ") != null);
    try std.testing.expectEqualStrings("Saved Gemini API key to profile file.\n", capture.stdout.written());
    const saved = (try gemini_api_key.load(alloc)) orelse return error.TestUnexpectedMissingGeminiKey;
    defer secret.zeroAndFree(alloc, saved);
    try std.testing.expectEqualStrings("paste-only-test-key", saved);
}

test "login google --api-key delegates secure input to the Keychain" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try putGeminiTestHome(&environ, home);
    defer io_mod.resetEnvironForTest();

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    capture.gemini_interactive = true;
    var cfg = testConfig();
    cfg.secret_store = capture.secretStore();

    const result = try runIfRequestedWithDeps(
        alloc,
        &.{ @constCast("login"), @constCast("google"), @constCast("--api-key") },
        cfg,
        capture.deps(),
    );

    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expectEqual(@as(usize, 1), capture.gemini_interactive_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.setup_read_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.setup_store_calls);
    try std.testing.expectEqualStrings("Saved Gemini API key to macOS Keychain.\n", capture.stdout.written());
    try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "Paste Gemini API key (input hidden): ") != null);
    try std.testing.expect((try gemini_api_key.load(alloc)) == null);
}

test "login google --api-key refuses without a terminal and saves nothing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try putGeminiTestHome(&environ, home);
    defer io_mod.resetEnvironForTest();

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    capture.setup_terminal = false;
    var cfg = testConfig();
    cfg.secret_store = capture.secretStore();

    const result = try runIfRequestedWithDeps(
        alloc,
        &.{ @constCast("login"), @constCast("google"), @constCast("--api-key") },
        cfg,
        capture.deps(),
    );

    try std.testing.expectEqual(RunResult.handled_failure, result);
    try std.testing.expectEqualStrings("fx login google: an interactive terminal is required to paste an API key\n", capture.stderr.written());
    try std.testing.expectEqualStrings("", capture.stdout.written());
    try std.testing.expectEqual(@as(usize, 0), capture.gemini_interactive_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.setup_read_calls);
    try std.testing.expect((try gemini_api_key.load(alloc)) == null);
}

test "login --api-key on a terminal that hung up ends quietly and saves nothing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try putGeminiTestHome(&environ, home);
    defer io_mod.resetEnvironForTest();

    for ([_][]const [:0]const u8{
        &.{ "login", "--api-key" },
        &.{ "login", "google", "--api-key" },
    }) |args| {
        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();
        capture.setup_terminal_hung_up = true;
        var cfg = testConfig();
        cfg.secret_store = capture.secretStore();

        try std.testing.expectError(error.TerminalHungUp, runIfRequestedWithDeps(alloc, args, cfg, capture.deps()));
        try std.testing.expectEqualStrings("", capture.stderr.written());
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expectEqual(@as(usize, 0), capture.setup_store_calls);
        try std.testing.expectEqual(@as(usize, 0), capture.gemini_interactive_calls);
        try std.testing.expectEqual(@as(usize, 0), capture.setup_read_calls);
    }
    try std.testing.expect((try gemini_api_key.load(alloc)) == null);
}

test "login google without --api-key exits 1 when the build has no Google client secret" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try putGeminiTestHome(&environ, home);
    defer io_mod.resetEnvironForTest();

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(
        alloc,
        &.{ @constCast("login"), @constCast("google") },
        testConfig(),
        capture.deps(),
    );

    try std.testing.expectEqual(RunResult.handled_failure, result);
    try std.testing.expectEqualStrings(
        "fx login google: this build has no Google client secret, so it cannot sign in with Google. Use fx login google --api-key.\n",
        capture.stderr.written(),
    );
    try std.testing.expectEqualStrings("", capture.stdout.written());
}

test "logout --disconnect rejects non-google providers with usage failure" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("logout"), @constCast("codex"), @constCast("--disconnect") },
        testConfig(),
        capture.deps(),
    );
    try std.testing.expectEqual(usage_failure, result);
    try std.testing.expectEqualStrings("fx logout: --disconnect works only with google\n", capture.stderr.written());
}

test "logout google deletes the saved Gemini key and reports when none is left" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try putGeminiTestHome(&environ, home);
    defer io_mod.resetEnvironForTest();
    try gemini_api_key.save(alloc, "paste-only-test-key");

    {
        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();
        const result = try runIfRequestedWithDeps(alloc, &.{ @constCast("logout"), @constCast("google") }, testConfig(), capture.deps());
        try std.testing.expectEqual(RunResult.handled_success, result);
        try std.testing.expectEqualStrings("Signed out of Google.\n", capture.stdout.written());
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }
    try std.testing.expect((try gemini_api_key.load(alloc)) == null);

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    const again = try runIfRequestedWithDeps(alloc, &.{ @constCast("logout"), @constCast("google") }, testConfig(), capture.deps());
    try std.testing.expectEqual(RunResult.handled_success, again);
    try std.testing.expectEqualStrings("No Google API key found.\n", capture.stdout.written());
}

test "logout google of the active account of two leaves no account active and says how to choose one" {
    const google_session = @import("../auth/google_session.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try putGeminiTestHome(&environ, home);
    defer io_mod.resetEnvironForTest();
    try saveTwoGoogleTestAccounts(alloc);

    {
        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();
        const result = try runIfRequestedWithDeps(alloc, &.{ @constCast("logout"), @constCast("google") }, testConfig(), capture.deps());
        try std.testing.expectEqual(RunResult.handled_success, result);
        try std.testing.expectEqualStrings("Signed out of Google AI Ultra plan on this device.\n" ++ credentials.google_others_saved_message ++ "\n", capture.stdout.written());
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }
    try std.testing.expect((try google_session.loadActiveAccount(alloc)) == null);
    {
        var saved = (try google_session.load(alloc)).?;
        defer saved.deinit(alloc);
        try std.testing.expect(saved.findAccount("sub-a") != null);
    }

    // With no account active there is nothing to sign out of, and A stays.
    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    const again = try runIfRequestedWithDeps(alloc, &.{ @constCast("logout"), @constCast("google") }, testConfig(), capture.deps());
    try std.testing.expectEqual(RunResult.handled_success, again);
    try std.testing.expectEqualStrings(credentials.google_others_saved_message ++ "\n", capture.stdout.written());
    var saved = (try google_session.load(alloc)).?;
    defer saved.deinit(alloc);
    try std.testing.expect(saved.findAccount("sub-a") != null);
}

test "fx login vercel and google --api-key explain Keychain value refusal without echoing the key" {
    const alloc = std.testing.allocator;
    const prefix = "vck_fxsentinel-k4-cli-too-long-";
    var sentinel_buf: [prefix.len + 120]u8 = @splat('x');
    @memcpy(sentinel_buf[0..prefix.len], prefix);
    const sentinel: []const u8 = &sentinel_buf;

    {
        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();
        capture.setup_key_override = sentinel;
        capture.setup_store_err = error.StoredKeyUnsupportedForKeychain;
        var cfg = testConfig();
        cfg.secret_store = capture.secretStore();

        const result = try runIfRequestedWithDeps(
            alloc,
            &.{ @constCast("login"), @constCast("vercel"), @constCast("--api-key") },
            cfg,
            capture.deps(),
        );
        try std.testing.expectEqual(RunResult.handled_failure, result);
        try std.testing.expectEqual(@as(usize, 1), capture.setup_store_calls);
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expect(std.mem.find(u8, capture.stderr.written(), credentials.keychain_gateway_key_unsupported_message) != null);
        try std.testing.expect(std.mem.find(u8, capture.stderr.written(), sentinel) == null);
        try std.testing.expect(std.mem.find(u8, capture.stdout.written(), sentinel) == null);
    }

    {
        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();
        capture.setup_key_override = sentinel;
        capture.gemini_store_err = error.StoredKeyUnsupportedForKeychain;

        const result = try runIfRequestedWithDeps(
            alloc,
            &.{ @constCast("login"), @constCast("google"), @constCast("--api-key") },
            testConfig(),
            capture.deps(),
        );
        try std.testing.expectEqual(RunResult.handled_failure, result);
        try std.testing.expectEqual(@as(usize, 1), capture.gemini_store_calls);
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expect(std.mem.find(u8, capture.stderr.written(), credentials.keychain_gemini_key_unsupported_message) != null);
        try std.testing.expect(std.mem.find(u8, capture.stderr.written(), sentinel) == null);
        try std.testing.expect(std.mem.find(u8, capture.stdout.written(), sentinel) == null);
    }
}

test "provider google without a credential names the plan sign-in first, then the API key, and fails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try putGeminiTestHome(&environ, home);
    defer io_mod.resetEnvironForTest();

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    const result = try runIfRequestedWithDeps(alloc, &.{ @constCast("provider"), @constCast("google") }, testConfig(), capture.deps());

    try std.testing.expectEqual(RunResult.handled_failure, result);
    try std.testing.expectEqualStrings(
        "fx provider: configure a Google credential first: run fx login google to use your Google AI Ultra plan, or, for a Gemini API key, run fx login google --api-key or set GEMINI_API_KEY\n",
        capture.stderr.written(),
    );
    try std.testing.expectEqualStrings("", capture.stdout.written());
}

/// Saves Google accounts sub-a, then sub-b, which is active.
fn saveTwoGoogleTestAccounts(a: std.mem.Allocator) !void {
    const dpop = @import("../auth/dpop.zig");
    const google_session = @import("../auth/google_session.zig");
    const seed: [dpop.seed_bytes]u8 = @splat(0x42);
    const encoded_key = try dpop.encodeSecretKeyAlloc(a, try dpop.keyPairFromSeed(seed));
    defer a.free(encoded_key);
    var mutation = try google_session.beginMutation(a);
    defer mutation.deinit(a);
    var record = google_session.Record{};
    defer record.deinit(a);
    for ([_][]const u8{ "sub-a", "sub-b" }) |sub| try record.upsertAccount(a, .{
        .subject = sub,
        .email = "u@example.com",
        .client_id = "cid",
        .refresh_token = "1//refresh-secret",
        .refresh_token_expires_at_s = 1_900_000_000,
        .access_token = "ya29.access",
        .access_token_expires_at_s = 1_900_000_000,
        .dpop_private_key = encoded_key,
        .dpop_nonce = null,
        .granted_scopes = &.{"openid"},
    }, true);
    try mutation.save(a, record);
}

test "provider google with Google accounts saved but none active says so and fails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try putGeminiTestHome(&environ, home);
    defer io_mod.resetEnvironForTest();
    try saveTwoGoogleTestAccounts(alloc);
    try std.testing.expect(try google_oauth.signOutOnDevice(alloc, null));

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    const result = try runIfRequestedWithDeps(alloc, &.{ @constCast("provider"), @constCast("google") }, testConfig(), capture.deps());
    try std.testing.expectEqual(RunResult.handled_failure, result);
    try std.testing.expectEqualStrings(
        "fx provider: no Google account is active. Run fx login google to choose the Google account to use\n",
        capture.stderr.written(),
    );
}

test "provider google with a saved key selects Google with its default model" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try putGeminiTestHome(&environ, home);
    defer io_mod.resetEnvironForTest();
    try gemini_api_key.save(alloc, "paste-only-test-key");

    var cfg = testConfig();
    var providers = provider_set.gateway_only(test_builtin_gateway.provider_bundle);
    providers.google = .{ .model_catalog = google_gemini_models.fixed_model_catalog_provider };
    cfg.provider_set = providers;

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    const result = try runIfRequestedWithDeps(alloc, &.{ @constCast("provider"), @constCast("google") }, cfg, capture.deps());

    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expectEqualStrings("Provider set to Google.\n", capture.stdout.written());
    try std.testing.expectEqualStrings("", capture.stderr.written());

    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    var settings = try config_runtime.loadMergedSettings(alloc, workspace_root);
    defer settings.deinit(alloc);
    try std.testing.expectEqual(model_provider.ProviderId.google, settings.provider.?);
    try std.testing.expectEqualStrings(google_gemini_models.default_model, settings.models.get(.google).?);
}

test "workspace indeterminate errors report the reconciled durable state" {
    const cases = [_]struct {
        reconciliation: workspace_commands.Reconciliation,
        expected: []const u8,
    }{
        .{
            .reconciliation = .{ .intended = .{} },
            .expected = "reloaded settings match the requested update",
        },
        .{
            .reconciliation = .{ .previous = .{} },
            .expected = "reloaded settings match the previous state",
        },
        .{
            .reconciliation = .unconfirmed,
            .expected = "reloaded settings match neither the requested nor previous state",
        },
    };

    for (cases) |case| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();
        try writeWorkspaceIndeterminateError(
            std.testing.allocator,
            capture.deps(),
            &.{@constCast("--json")},
            case.reconciliation,
        );
        try std.testing.expect(std.mem.find(u8, capture.stdout.written(), case.expected) != null);
        try std.testing.expect(std.mem.find(u8, capture.stdout.written(), "\"code\":\"SettingsCommitIndeterminate\"") != null);
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }
}

test "workspace json errors keep stable codes with shared user-facing copy" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    try writeWorkspaceCommandError(
        std.testing.allocator,
        testCommandCatalog(),
        capture.deps(),
        &.{@constCast("--json")},
        error.PrimaryDirectory,
    );
    try std.testing.expect(std.mem.find(u8, capture.stdout.written(), "\"error\":\"the primary workspace cannot be added or removed\"") != null);
    try std.testing.expect(std.mem.find(u8, capture.stdout.written(), "\"code\":\"PrimaryDirectory\"") != null);
    try std.testing.expectEqualStrings("", capture.stderr.written());
}

test "workspace unknown directory errors keep stable json codes" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    try writeWorkspaceCommandError(
        std.testing.allocator,
        testCommandCatalog(),
        capture.deps(),
        &.{@constCast("--json")},
        error.UnknownAdditionalDirectory,
    );
    try std.testing.expect(std.mem.find(u8, capture.stdout.written(), "\"error\":\"directory is not configured as an additional workspace\"") != null);
    try std.testing.expect(std.mem.find(u8, capture.stdout.written(), "\"code\":\"UnknownAdditionalDirectory\"") != null);
    try std.testing.expectEqualStrings("", capture.stderr.written());
}

test "runIfRequested rejects removed record flag as unknown input" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{@constCast("--record")},
        testConfig(),
        capture.deps(),
    );
    try std.testing.expectEqual(usage_failure, result);
    try std.testing.expect(std.mem.startsWith(u8, capture.stderr.written(), "fx: unknown flag --record\nusage: fx "));
}

test "global ultrafast launch modifier is ACP-only" {
    var acp = try parseGlobalLaunchArgs(
        std.testing.allocator,
        &.{ @constCast("--ultrafast"), @constCast("acp") },
    );
    defer acp.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?bool, true), acp.modifiers.ultrafast_override);
    try std.testing.expect(acp.modifiers.hasOnlyUltrafastOverride());
    try std.testing.expectEqualStrings("acp", acp.remaining[0]);
}

test "hasOnlyUltrafastOverride and runIfRequested reject pre-command permission flags with ultrafast" {
    const alloc = std.testing.allocator;
    const cases = [_][]const [:0]const u8{
        &.{ "--ask", "--ultrafast", "acp" },
        &.{ "--ultrafast", "--ask", "acp" },
        &.{ "--ask", "--no-ultrafast", "acp" },
        &.{ "--no-ultrafast", "--ask", "acp" },
        &.{ "--permission-mode", "ask", "--ultrafast", "acp" },
        &.{ "--permission-mode=ask", "--ultrafast", "acp" },
        &.{ "--auto", "--ultrafast", "acp" },
        &.{ "--full-access", "--ultrafast", "acp" },
        &.{ "--yolo", "--ultrafast", "acp" },
        &.{ "--ask", "--ultrafast", "acp", "--full-access" },
    };
    for (cases) |argv| {
        var parsed = try parseGlobalLaunchArgs(alloc, argv);
        defer parsed.deinit(alloc);
        try std.testing.expect(parsed.modifiers.permission_override != null);
        try std.testing.expect(!parsed.modifiers.hasOnlyUltrafastOverride());

        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();
        const result = try runIfRequestedWithDeps(alloc, argv, testConfig(), capture.deps());
        try std.testing.expectEqual(usage_failure, result);
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expectEqualStrings(
            "fx: put agent-run flags after the command, as in fx acp --permission-mode <mode>\n",
            capture.stderr.written(),
        );
    }

    const Recorder = struct {
        calls: usize = 0,
        ultrafast: ?bool = null,
        permission: ?types.PermissionMode = null,

        fn run(raw: ?*anyopaque, _: Allocator, cfg: acp_runner.Config) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.ultrafast = cfg.ultrafast_override;
            self.permission = cfg.permission_override;
        }
    };
    var cfg = testConfig();
    var rec: Recorder = .{};
    cfg.acp_runner = .{ .context = &rec, .run_fn = Recorder.run };
    var ok_capture = CaptureOutput.init(alloc);
    defer ok_capture.deinit();
    const ok = try runIfRequestedWithDeps(alloc, &.{ "--ultrafast", "acp", "--ask" }, cfg, ok_capture.deps());
    try std.testing.expectEqual(RunResult.handled_success, ok);
    try std.testing.expectEqual(@as(usize, 1), rec.calls);
    try std.testing.expectEqual(@as(?bool, true), rec.ultrafast);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), rec.permission);
}

test "runNoConfigIfRequested renders plain command help without entering the command" {
    const alloc = std.testing.allocator;
    const catalog = testCommandCatalog();
    const expected = try command_specs.renderTopLevelCommandHelp(alloc, catalog, .usage);
    defer alloc.free(expected);
    for ([_][:0]const u8{ "-h", "--help" }) |flag| {
        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();
        try std.testing.expect(try runNoConfigIfRequestedWithDeps(alloc, &.{ "usage", flag }, "0.0.0", catalog, capture.deps()));
        try std.testing.expectEqualStrings(expected, capture.stdout.written());
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }
    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    for ([_][]const [:0]const u8{ &.{ "usage", "--json" }, &.{ "mcp", "--help" }, &.{ "resume", "--help" }, &.{ "--model", "usage", "--help" } }) |args| {
        try std.testing.expect(!try runNoConfigIfRequestedWithDeps(alloc, args, "0.0.0", catalog, capture.deps()));
    }
    try std.testing.expectEqualStrings("", capture.stdout.written());
}

test "runNoConfigIfRequested handles help without config" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    try std.testing.expect(try runNoConfigIfRequestedWithDeps(
        std.testing.allocator,
        &.{@constCast("help")},
        "0.0.0",
        testCommandCatalog(),
        capture.deps(),
    ));
    try std.testing.expect(std.mem.startsWith(u8, capture.stdout.written(), "𝒇x v0.0.0\nFast, native coding agent for the terminal."));
    try std.testing.expectEqualStrings("", capture.stderr.written());

    try std.testing.expect(!try runNoConfigIfRequestedWithDeps(
        std.testing.allocator,
        &.{@constCast("status")},
        "0.0.0",
        testCommandCatalog(),
        capture.deps(),
    ));
}

test "CLI surface uses the supplied command catalog for parsing usage and help" {
    const specs = [_]command_specs.TopLevelSpec{
        .{
            .kind = .help,
            .token = "guide",
            .aliases = &.{"-?"},
            .usage = "guide",
            .summary = "Show injected help",
        },
        .{
            .kind = .status,
            .token = "start",
            .usage = "start",
            .summary = "Run injected start",
        },
    };
    const help_groups = [_]command_specs.TopLevelHelpGroup{
        .{ .entries = &.{
            .{ .kind = .status, .usage = "start" },
            .{ .kind = .help, .usage = "guide" },
        } },
    };
    const command_catalog = CommandCatalog.fromSpec(.{
        .specs = &specs,
        .description = "Injected command catalog.",
        .interactive_hint = "Injected interactive hint.",
        .help_groups = &help_groups,
    });

    try std.testing.expectEqual(Command.help, parse(command_catalog, &.{@constCast("-?")}));
    switch (parse(command_catalog, &.{@constCast("start")})) {
        .status => {},
        else => return error.TestExpectedEqual,
    }

    var help_capture = CaptureOutput.init(std.testing.allocator);
    defer help_capture.deinit();
    try std.testing.expect(try runNoConfigIfRequestedWithDeps(
        std.testing.allocator,
        &.{@constCast("guide")},
        "1.2.3",
        command_catalog,
        help_capture.deps(),
    ));
    try std.testing.expect(std.mem.find(u8, help_capture.stdout.written(), "Injected command catalog.") != null);

    var usage_capture = CaptureOutput.init(std.testing.allocator);
    defer usage_capture.deinit();
    var cfg = testConfig();
    cfg.command_catalog = command_catalog;
    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("start"), @constCast("unexpected") },
        cfg,
        usage_capture.deps(),
    );
    try std.testing.expectEqual(usage_failure, result);
    try std.testing.expectEqualStrings("usage: fx start\n", usage_capture.stderr.written());
}

test "workflow config does not carry placeholder gateway tools" {
    const skill_roots = [_]skill_contract.RootSpec{
        .{ .source = .workspace_fx, .path = "skills" },
    };
    var chat_url_probe = ChatUrlProbe{};
    var surface_cfg = testConfig();
    surface_cfg.skill_root_policy.workspace_roots = &skill_roots;
    surface_cfg.gateway_provider.chat_url = chat_url_probe.provider();
    const cfg = workflowConfig(surface_cfg);
    try std.testing.expect(!@hasField(@TypeOf(cfg), "gateway_tools_json"));
    try std.testing.expect(!@hasField(@TypeOf(cfg), "context_registry"));
    try std.testing.expectEqualStrings("test-model", cfg.default_model);
    try std.testing.expectEqualStrings("http://127.0.0.1:43123/chat", cfg.gateway_chat_url);
    try std.testing.expect(chat_url_probe.called);
    try std.testing.expectEqualStrings("surface", cfg.mode_registry.default_mode_id);
    try std.testing.expectEqualStrings("skills", cfg.skill_root_policy.workspace_roots[0].path);
}
test "runIfRequested invalid local flags write usage" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{ @constCast("status"), @constCast("--wat") }, testConfig(), capture.deps());
    try std.testing.expectEqual(usage_failure, result);
    try std.testing.expectEqualStrings("", capture.stdout.written());
    try std.testing.expectEqualStrings("fx status: unknown flag --wat\nusage: fx status [--json]\n", capture.stderr.written());
}

test "runIfRequested names the bad flag after a session id that starts with a dash" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("session"), @constCast("recover"), @constCast("-_u88j00skyI"), @constCast("--jsno") },
        testConfig(),
        capture.deps(),
    );
    try std.testing.expectEqual(usage_failure, result);
    try std.testing.expect(std.mem.startsWith(u8, capture.stderr.written(), "fx session: unknown flag --jsno (did you mean --json?)\n"));
}

test "runIfRequested invalid json local flags write json error" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{ @constCast("status"), @constCast("--json"), @constCast("--wat") }, testConfig(), capture.deps());
    try std.testing.expectEqual(usage_failure, result);
    try std.testing.expectEqualStrings("", capture.stderr.written());
    try std.testing.expect(std.mem.find(u8, capture.stdout.written(), "\"kind\":\"status\"") != null);
    try std.testing.expect(std.mem.find(u8, capture.stdout.written(), "\"code\":\"InvalidLocalSurfaceArgs\"") != null);
}

test "runIfRequested resume no args returns last target" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{ @constCast("session"), @constCast("resume") }, testConfig(), capture.deps());
    switch (result) {
        .interactive => |launch| try std.testing.expectEqual(ResumeTarget.last, launch.requested_resume.?),
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectEqualStrings("", capture.stderr.written());
}

test "runIfRequested -r and a bare --resume ask which session to resume" {
    const spellings = [_][]const [:0]const u8{
        &.{@constCast("-r")},
        &.{@constCast("--resume")},
    };
    for (spellings) |args| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(
            std.testing.allocator,
            args,
            testConfig(),
            capture.deps(),
        );
        switch (result) {
            .interactive => |launch| try std.testing.expectEqual(ResumeTarget.pick, launch.requested_resume.?),
            else => return error.TestExpectedEqual,
        }
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }

    var extra_capture = CaptureOutput.init(std.testing.allocator);
    defer extra_capture.deinit();
    const extra = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("-r"), @constCast("session.123"), @constCast("a prompt"), @constCast("extra") },
        testConfig(),
        extra_capture.deps(),
    );
    try std.testing.expectEqual(usage_failure, extra);
}

test "runIfRequested top-level resume aliases return the existing target" {
    const aliases = [_][]const [:0]const u8{
        &.{@constCast("--continue")},
        &.{@constCast("-c")},
    };
    for (aliases) |args| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(
            std.testing.allocator,
            args,
            testConfig(),
            capture.deps(),
        );
        switch (result) {
            .interactive => |launch| {
                try std.testing.expectEqual(ResumeTarget.remembered, launch.requested_resume.?);
            },
            else => return error.TestExpectedEqual,
        }
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }

    var operand_capture = CaptureOutput.init(std.testing.allocator);
    defer operand_capture.deinit();

    const operand = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("--resume"), @constCast("session.123") },
        testConfig(),
        operand_capture.deps(),
    );
    switch (operand) {
        .interactive => |launch_value| {
            var launch = launch_value;
            defer launch.deinit(std.testing.allocator);
            switch (launch.requested_resume.?) {
                .id => |id| try std.testing.expectEqualStrings("session.123", id),
                .remembered, .pick, .last, .folder => return error.TestExpectedExactResumeId,
            }
        },
        else => return error.TestExpectedEqual,
    }
}

test "runIfRequested removed resume spellings exit with the replacement" {
    const cases = [_]struct { args: []const [:0]const u8, stderr: []const u8 }{
        .{ .args = &.{"--resume-session.123"}, .stderr = "fx: --resume-<id> was removed; use fx --resume <id>\n" },
        .{ .args = &.{"--resume-"}, .stderr = "fx: --resume-<id> was removed; use fx --resume <id>\n" },
        .{ .args = &.{ "--resume-last", "unexpected" }, .stderr = "fx: --resume-last was removed; use fx --resume last\n" },
        .{ .args = &.{ "resume", "--resume", "--last" }, .stderr = "fx: fx resume was removed; use fx --resume [last|<id>] or fx session resume [last|<id>]\n" },
        .{ .args = &.{ "resume", "--resume" }, .stderr = "fx: fx resume was removed; use fx --resume [last|<id>] or fx session resume [last|<id>]\n" },
    };
    for (cases) |case| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(std.testing.allocator, case.args, testConfig(), capture.deps());
        try std.testing.expectEqual(usage_failure, result);
        try std.testing.expectEqualStrings(case.stderr, capture.stderr.written());
    }
}

test "runIfRequested rejects malformed resume aliases with canonical usage" {
    const cases = [_][]const [:0]const u8{
        &.{ @constCast("--continue"), @constCast("unexpected"), @constCast("extra") },
        &.{ @constCast("--resume"), @constCast("   ") },
        &.{ @constCast("session"), @constCast("resume"), @constCast("a"), @constCast("b") },
    };
    for (cases) |args| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(
            std.testing.allocator,
            args,
            testConfig(),
            capture.deps(),
        );
        try std.testing.expectEqual(usage_failure, result);
        try std.testing.expectEqualStrings(
            "usage: fx session resume [last|<id>|<folder>] | -r, --resume [last|<id>|<folder>] | --continue | -c\n",
            capture.stderr.written(),
        );
    }
}

test "runIfRequested resume id returns owned id" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{ @constCast("--resume"), @constCast("abc123") }, testConfig(), capture.deps());
    switch (result) {
        .interactive => |launch_value| {
            var launch = launch_value;
            defer launch.deinit(std.testing.allocator);
            switch (launch.requested_resume.?) {
                .id => |value| try std.testing.expectEqualStrings("abc123", value),
                else => return error.TestExpectedEqual,
            }
        },
        else => return error.TestExpectedEqual,
    }
}

test "runIfRequested invalid resume writes usage" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{ @constCast("--resume"), @constCast("a"), @constCast("b"), @constCast("c") }, testConfig(), capture.deps());
    try std.testing.expectEqual(usage_failure, result);
    try std.testing.expectEqualStrings(
        "usage: fx session resume [last|<id>|<folder>] | -r, --resume [last|<id>|<folder>] | --continue | -c\n",
        capture.stderr.written(),
    );
}

test "runIfRequested takes one argument that isn't a command as the first prompt" {
    const cases = [_]struct {
        args: []const [:0]const u8,
        prompt: []const u8,
        model: ?[]const u8 = null,
    }{
        .{ .args = &.{@constCast("wat")}, .prompt = "wat" },
        .{ .args = &.{@constCast("fix the login bug")}, .prompt = "fix the login bug" },
        // Short words stay prompts rather than typos of short commands.
        .{ .args = &.{@constCast("add")}, .prompt = "add" },
        .{ .args = &.{ @constCast("--model"), @constCast("a"), @constCast("fix it") }, .prompt = "fix it", .model = "a" },
        .{ .args = &.{ @constCast("fix it"), @constCast("--model=b") }, .prompt = "fix it", .model = "b" },
        .{ .args = &.{ @constCast("--model=a"), @constCast("fix it"), @constCast("--model"), @constCast("b") }, .prompt = "fix it", .model = "b" },
        .{ .args = &.{ @constCast("--"), @constCast("-p is a flag?") }, .prompt = "-p is a flag?" },
    };
    for (cases) |case| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(std.testing.allocator, case.args, testConfig(), capture.deps());
        var launch = switch (result) {
            .interactive => |value| value,
            else => return error.TestExpectedInteractiveLaunch,
        };
        defer launch.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.prompt, launch.initial_prompt.?);
        try std.testing.expect(launch.requested_resume == null);
        if (case.model) |model| {
            try std.testing.expectEqualStrings(model, launch.modifiers.model_override.?);
        } else {
            try std.testing.expect(launch.modifiers.model_override == null);
        }
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }
}

test "runIfRequested takes a first prompt after a resume target" {
    const cases = [_]struct {
        args: []const [:0]const u8,
        target: std.meta.Tag(ResumeTarget),
        id: ?[]const u8 = null,
    }{
        .{ .args = &.{ @constCast("-c"), @constCast("fix it") }, .target = .remembered },
        .{ .args = &.{ @constCast("--continue"), @constCast("fix it") }, .target = .remembered },
        .{ .args = &.{ @constCast("-r"), @constCast("last"), @constCast("fix it") }, .target = .last },
        .{ .args = &.{ @constCast("-r"), @constCast("session.123"), @constCast("fix it") }, .target = .id, .id = "session.123" },
        .{ .args = &.{ @constCast("--resume"), @constCast("session.123"), @constCast("fix it") }, .target = .id, .id = "session.123" },
        .{ .args = &.{ @constCast("--resume=last"), @constCast("fix it") }, .target = .last },
        .{ .args = &.{ @constCast("--model"), @constCast("a"), @constCast("-c"), @constCast("fix it") }, .target = .remembered },
    };
    for (cases) |case| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(std.testing.allocator, case.args, testConfig(), capture.deps());
        var launch = switch (result) {
            .interactive => |value| value,
            else => return error.TestExpectedInteractiveLaunch,
        };
        defer launch.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("fix it", launch.initial_prompt.?);
        const target = launch.requested_resume.?;
        try std.testing.expectEqual(case.target, std.meta.activeTag(target));
        if (case.id) |id| try std.testing.expectEqualStrings(id, target.id);
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }

    // A second word after the prompt is a usage error. Launch flags may
    // follow the target or the prompt; another test covers them.
    const rejected = [_][]const [:0]const u8{
        &.{ @constCast("-r"), @constCast("a"), @constCast("b"), @constCast("c") },
        &.{ @constCast("-c"), @constCast("fix it"), @constCast("again") },
    };
    for (rejected) |args| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();
        const result = try runIfRequestedWithDeps(std.testing.allocator, args, testConfig(), capture.deps());
        try std.testing.expectEqual(usage_failure, result);
    }

    var empty_capture = CaptureOutput.init(std.testing.allocator);
    defer empty_capture.deinit();
    const empty = try runIfRequestedWithDeps(std.testing.allocator, &.{ @constCast("-c"), @constCast(" ") }, testConfig(), empty_capture.deps());
    try std.testing.expectEqual(usage_failure, empty);
    try std.testing.expectEqualStrings("fx: the prompt is empty\n", empty_capture.stderr.written());
}

test "runIfRequested explains a first argument that is neither a command nor a prompt" {
    const cases = [_]struct {
        args: []const [:0]const u8,
        stderr: []const u8,
    }{
        .{
            .args = &.{ @constCast("fix"), @constCast("the"), @constCast("login"), @constCast("bug") },
            .stderr = "fx: put the prompt in quotes: fx \"fix the login bug\"\n",
        },
        .{
            .args = &.{ @constCast("--fast"), @constCast("fix"), @constCast("it") },
            .stderr = "fx: put the prompt in quotes: fx \"fix it\"\n",
        },
        .{ .args = &.{@constCast("stauts")}, .stderr = "fx: unknown command stauts (did you mean status?)\n" },
        .{ .args = &.{ @constCast("sesions"), @constCast("--json") }, .stderr = "fx: unknown command sesions (did you mean sessions?)\n" },
        .{ .args = &.{@constCast("version")}, .stderr = "fx: unknown command version (did you mean --version?)\n" },
        .{
            .args = &.{ @constCast("-p"), @constCast("fix the bug") },
            .stderr = "fx: -p isn't an fx flag; to run one request and exit, use fx ask \"fix the bug\"\n",
        },
        .{
            .args = &.{@constCast("--print")},
            .stderr = "fx: --print isn't an fx flag; to run one request and exit, use fx ask \"<prompt>\"\n",
        },
        .{
            .args = &.{@constCast("--print=fix it")},
            .stderr = "fx: --print isn't an fx flag; to run one request and exit, use fx ask \"fix it\"\n",
        },
        .{ .args = &.{@constCast(" ")}, .stderr = "fx: the prompt is empty\n" },
    };
    for (cases) |case| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(std.testing.allocator, case.args, testConfig(), capture.deps());
        try std.testing.expectEqual(usage_failure, result);
        try std.testing.expectEqualStrings(case.stderr, capture.stderr.written());
        try std.testing.expectEqualStrings("", capture.stdout.written());
    }
}

test "runIfRequested suggests the nearest flag for an unknown one, before or after a prompt" {
    const cases = [_]struct {
        args: []const [:0]const u8,
        first_line: []const u8,
    }{
        .{ .args = &.{ @constCast("--modle"), @constCast("x") }, .first_line = "fx: unknown flag --modle (did you mean --model?)\n" },
        .{ .args = &.{@constCast("--verison")}, .first_line = "fx: unknown flag --verison (did you mean --version?)\n" },
        .{ .args = &.{ @constCast("fix it"), @constCast("--modle=x") }, .first_line = "fx: unknown flag --modle (did you mean --model?)\n" },
    };
    for (cases) |case| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(std.testing.allocator, case.args, testConfig(), capture.deps());
        try std.testing.expectEqual(usage_failure, result);
        try std.testing.expect(std.mem.startsWith(u8, capture.stderr.written(), case.first_line));
    }
}

test "runIfRequested model fetch failure is handled" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    var probe = ModelFetchProbe{ .outcome = .failure };
    var cfg = testConfig();
    cfg.provider_set.gateway.cli_model_catalog = probe.provider();

    var deps = capture.deps();
    deps.load_startup_state = stubLoadStartupState;

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{@constCast("models")}, cfg, deps);
    try std.testing.expectEqual(RunResult.handled_failure, result);
    try std.testing.expectEqualStrings(
        "fx models: could not list models: Unavailable\n",
        capture.stderr.written(),
    );
}

test "runIfRequested model fetch failure preserves json output" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    var probe = ModelFetchProbe{ .outcome = .failure };
    var cfg = testConfig();
    cfg.provider_set.gateway.cli_model_catalog = probe.provider();

    var deps = capture.deps();
    deps.load_startup_state = stubLoadStartupState;

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("models"), @constCast("--json") },
        cfg,
        deps,
    );
    try std.testing.expectEqual(RunResult.handled_failure, result);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"models\",\"error\":\"could not list models: Unavailable\",\"code\":\"Unavailable\"}\n",
        capture.stdout.written(),
    );
    try std.testing.expectEqualStrings("", capture.stderr.written());
}

test "runIfRequested model provider cancellation is handled" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    var probe = ModelFetchProbe{ .outcome = .cancelled };
    var cfg = testConfig();
    cfg.provider_set.gateway.cli_model_catalog = probe.provider();

    var deps = capture.deps();
    deps.load_startup_state = stubLoadStartupState;

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{@constCast("models")}, cfg, deps);
    try std.testing.expectEqual(RunResult.handled_failure, result);
    try std.testing.expectEqualStrings(
        "fx models: could not list models: the request was cancelled\n",
        capture.stderr.written(),
    );
}

test "runIfRequested models passes startup team to fetch seam" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    var probe = ModelFetchProbe{};
    var cfg = testConfig();
    cfg.provider_set.gateway.cli_model_catalog = probe.provider();

    var deps = capture.deps();
    deps.load_startup_state = stubLoadStartupState;

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{ @constCast("models"), @constCast("--json") }, cfg, deps);
    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expect(probe.called);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"models\",\"count\":1,\"shown_count\":1,\"more_count\":0,\"private_models_hidden\":false,\"ids\":[\"private/blue-hornbill\"]}\n",
        capture.stdout.written(),
    );
}

test "runIfRequested models ls lists the same catalog as models" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    var probe = ModelFetchProbe{};
    var cfg = testConfig();
    cfg.provider_set.gateway.cli_model_catalog = probe.provider();

    var deps = capture.deps();
    deps.load_startup_state = stubLoadStartupState;

    const result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("models"), @constCast("ls"), @constCast("--json") },
        cfg,
        deps,
    );
    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expect(probe.called);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"models\",\"count\":1,\"shown_count\":1,\"more_count\":0,\"private_models_hidden\":false,\"ids\":[\"private/blue-hornbill\"]}\n",
        capture.stdout.written(),
    );
}

test "runIfRequested models json describes each model from its catalog entry" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    var probe = ModelFetchProbe{ .outcome = .described };
    var cfg = testConfig();
    cfg.provider_set.gateway.cli_model_catalog = probe.provider();

    var deps = capture.deps();
    deps.load_startup_state = stubLoadStartupState;

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{ @constCast("models"), @constCast("--json") }, cfg, deps);
    try std.testing.expectEqual(RunResult.handled_success, result);
    // The entry has the Ultrafast tier, but fx sends Ultrafast only to `openai/` models, so it is not offered.
    try std.testing.expectEqualStrings(
        "{\"kind\":\"models\",\"count\":1,\"shown_count\":1,\"more_count\":0,\"private_models_hidden\":false," ++
            "\"ids\":[\"private/blue-hornbill\"],\"models\":[{\"id\":\"private/blue-hornbill\",\"name\":\"Blue Hornbill\"," ++
            "\"efforts\":[\"low\",\"high\"],\"fast\":true,\"ultrafast\":false}]}\n",
        capture.stdout.written(),
    );
}

test "modelDetails lets the catalog entry decide and keeps Ultrafast to the Gateway" {
    const Fallback = struct {
        fn capabilities(_: []const u8) model_capabilities.Capabilities {
            return .{
                .supports_fast_mode = true,
                .reasoning_efforts = .fromSlice(&.{types.ReasoningEffort.literal("medium")}),
            };
        }
    };
    var bundle = testConfig().provider_set.gateway;
    bundle.fallback_model_capabilities_fn = Fallback.capabilities;
    const entries = [_]model_catalog.ModelCatalogEntry{.{
        .id = @constCast("openai/gpt-6-astra"),
        .name = @constCast("GPT-6 Astra"),
        .model_type = @constCast("language"),
        .supports_ultrafast_mode = true,
    }};
    const ids = [_][]const u8{ "openai/gpt-6-astra", "provider/unlisted" };

    const gateway = try modelDetails(std.testing.allocator, &ids, &entries, bundle, .gateway);
    defer std.testing.allocator.free(gateway);
    try std.testing.expectEqualStrings("GPT-6 Astra", gateway[0].name.?);
    try std.testing.expect(gateway[0].ultrafast);
    try std.testing.expect(!gateway[0].fast);
    try std.testing.expectEqual(@as(usize, 0), gateway[0].efforts.len);
    try std.testing.expectEqual(@as(?[]const u8, null), gateway[1].name);
    try std.testing.expect(gateway[1].fast);
    try std.testing.expectEqualStrings("medium", gateway[1].efforts.slice()[0].label());

    const codex = try modelDetails(std.testing.allocator, &ids, &entries, bundle, .codex);
    defer std.testing.allocator.free(codex);
    try std.testing.expect(!codex[0].ultrafast);

    // fx sends Ultrafast only to `openai/` models, so another catalog entry with the tier does not offer it.
    const off_route_entries = [_]model_catalog.ModelCatalogEntry{.{
        .id = @constCast("partner/gpt-6-astra"),
        .model_type = @constCast("language"),
        .supports_ultrafast_mode = true,
    }};
    const off_route_ids = [_][]const u8{"partner/gpt-6-astra"};
    const off_route = try modelDetails(std.testing.allocator, &off_route_ids, &off_route_entries, bundle, .gateway);
    defer std.testing.allocator.free(off_route);
    try std.testing.expect(!off_route[0].ultrafast);

    const undescribed = try modelDetails(std.testing.allocator, &ids, &.{}, bundle, .gateway);
    try std.testing.expectEqual(@as(usize, 0), undescribed.len);
}

test "runIfRequested credits renders through the configured provider" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();
    var probe = CreditsProviderProbe{ .outcome = .success };
    var cfg = testConfig();
    cfg.provider_set.gateway.credits = probe.provider();

    var deps = capture.deps();
    deps.load_startup_state = stubLoadStartupState;

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{ @constCast("credits"), @constCast("--json") }, cfg, deps);
    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.saw_expected_input);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"credits\",\"balance\":\"10\",\"used\":\"2\",\"plan\":\"pro\",\"token_pass\":null}\n",
        capture.stdout.written(),
    );
}

test "runIfRequested credits failures use nonzero text and json contracts" {
    var text_capture = CaptureOutput.init(std.testing.allocator);
    defer text_capture.deinit();
    var text_probe = CreditsProviderProbe{ .outcome = .failure };
    var text_cfg = testConfig();
    text_cfg.provider_set.gateway.credits = text_probe.provider();
    var text_deps = text_capture.deps();
    text_deps.load_startup_state = stubLoadStartupState;

    const text_result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{@constCast("credits")},
        text_cfg,
        text_deps,
    );
    try std.testing.expectEqual(RunResult.handled_failure, text_result);
    try std.testing.expectEqualStrings("", text_capture.stdout.written());
    try std.testing.expectEqualStrings(
        "[credits] error: gateway unavailable\n",
        text_capture.stderr.written(),
    );

    var json_capture = CaptureOutput.init(std.testing.allocator);
    defer json_capture.deinit();
    var json_probe = CreditsProviderProbe{ .outcome = .failure };
    var json_cfg = testConfig();
    json_cfg.provider_set.gateway.credits = json_probe.provider();
    var json_deps = json_capture.deps();
    json_deps.load_startup_state = stubLoadStartupState;

    const json_result = try runIfRequestedWithDeps(
        std.testing.allocator,
        &.{ @constCast("credits"), @constCast("--json") },
        json_cfg,
        json_deps,
    );
    try std.testing.expectEqual(RunResult.handled_failure, json_result);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"credits\",\"error\":\"gateway unavailable\"}\n",
        json_capture.stdout.written(),
    );
    try std.testing.expectEqualStrings("", json_capture.stderr.written());
}

test "runIfRequested local json success appends exactly one newline" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    var deps = capture.deps();
    deps.load_startup_status = stubLoadStartupStatus;

    const result = try runIfRequestedWithDeps(std.testing.allocator, &.{ @constCast("status"), @constCast("--json") }, testConfig(), deps);
    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"status\",\"model\":\"test-model\",\"model_origin\":\"default\",\"effort\":\"auto\",\"update_channel\":\"stable\",\"build_channel\":\"stable\",\"build_revision\":\"\",\"auth\":\"missing\",\"auth_refreshable\":false,\"auth_help\":\"fx needs access to Vercel AI Gateway. Run fx login to sign in, fx login vercel --api-key to use an API key, or set AI_GATEWAY_API_KEY.\",\"permission_mode\":\"auto\",\"commands\":[{\"name\":\"compact\",\"description\":\"Summarize context into a fresh window\"},{\"name\":\"rename\",\"description\":\"Rename the session, or name it again from recent messages\"}],\"workspace\":\"/tmp/fx\",\"history_turns\":0,\"session_permission_grants\":0,\"agent_step_limit\":42,\"ultrafast_requested\":false,\"mcp\":{\"connection_check\":\"not_checked\",\"servers\":[],\"configuration_issues\":[],\"inspection_error\":null}}\n",
        capture.stdout.written(),
    );
    try std.testing.expect(!std.mem.endsWith(u8, capture.stdout.written(), "\n\n"));
}

test "status JSON carries the hooks state the seam reports" {
    const alloc = std.testing.allocator;
    var status_capture = CaptureOutput.init(alloc);
    defer status_capture.deinit();
    var status_deps = status_capture.deps();
    status_deps.load_startup_status = stubLoadStartupStatus;
    status_deps.status_hooks = statusHooksTwoWaiting;
    const result = try runIfRequestedWithDeps(
        alloc,
        &.{ @constCast("status"), @constCast("--json") },
        testConfig(),
        status_deps,
    );
    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expect(std.mem.find(
        u8,
        status_capture.stdout.written(),
        ",\"hooks\":{\"enabled\":true,\"count\":2,\"trusted\":1,\"waiting\":1,\"changed\":0,\"disabled\":0,\"problems\":0,\"trust_refused\":false}}",
    ) != null);
}

test "status and doctor inspect MCP configuration once per command" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    try environ.put("PATH", "");
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();

    mcp_local_inspection_calls_for_test = 0;
    var cfg = testConfig();
    cfg.inspect_mcp_local_config = failingMcpLocalInspectionForTest;

    var status_capture = CaptureOutput.init(alloc);
    defer status_capture.deinit();
    var status_deps = status_capture.deps();
    status_deps.load_startup_status = stubLoadStartupStatus;
    const status_result = try runIfRequestedWithDeps(
        alloc,
        &.{ @constCast("status"), @constCast("--json") },
        cfg,
        status_deps,
    );
    try std.testing.expectEqual(RunResult.handled_success, status_result);
    try std.testing.expectEqual(@as(usize, 1), mcp_local_inspection_calls_for_test);
    try std.testing.expect(std.mem.find(
        u8,
        status_capture.stdout.written(),
        "\"mcp_config_error\":\"McpConfigInvalidJson\"",
    ) != null);

    mcp_local_inspection_calls_for_test = 0;
    var doctor_capture = CaptureOutput.init(alloc);
    defer doctor_capture.deinit();
    const doctor_result = try runIfRequestedWithDeps(
        alloc,
        &.{ @constCast("doctor"), @constCast("mcp"), @constCast("--json") },
        cfg,
        doctor_capture.deps(),
    );
    // The broken MCP config is a failed check, so doctor exits 1.
    try std.testing.expectEqual(RunResult.handled_failure, doctor_result);
    try std.testing.expectEqual(@as(usize, 1), mcp_local_inspection_calls_for_test);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(
            u8,
            doctor_capture.stdout.written(),
            "\"name\":\"mcp_config\"",
        ),
    );
    try std.testing.expect(std.mem.find(
        u8,
        doctor_capture.stdout.written(),
        "\"detail\":\"failed to load ~/.fx/mcp.json: it is not valid JSON\"",
    ) != null);

    // Doctor's text says why in words in its header and its check alike.
    var text_capture = CaptureOutput.init(alloc);
    defer text_capture.deinit();
    _ = try runIfRequestedWithDeps(alloc, &.{ @constCast("doctor"), @constCast("mcp") }, cfg, text_capture.deps());
    try std.testing.expect(std.mem.find(u8, text_capture.stdout.written(), "could not be read: it is not valid JSON") != null);
    try std.testing.expect(std.mem.find(u8, text_capture.stdout.written(), "McpConfigInvalidJson") == null);
}

test "writeRenderedJsonLine falls back to heap and appends exactly one newline" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    var tiny_buf: [8]u8 = undefined;
    const startup = startup_state.StartupStatus{
        .workspace_root = @constCast("/tmp/fx"),
        .selected_model = "test-model",
        .permission_mode = .ask,
        .agent_step_limit = 42,
        .ultrafast_mode = true,
    };

    try writeRenderedJsonLine(
        std.testing.allocator,
        capture.deps(),
        tiny_buf[0..],
        .{ .status = statusSnapshotFromStartup(startup) },
    );

    try std.testing.expectEqualStrings(
        "{\"kind\":\"status\",\"model\":\"test-model\",\"model_origin\":\"default\",\"effort\":\"auto\",\"update_channel\":\"stable\",\"build_channel\":\"stable\",\"build_revision\":\"\",\"auth\":\"missing\",\"auth_refreshable\":false,\"auth_help\":\"fx needs access to Vercel AI Gateway. Run fx login to sign in, fx login vercel --api-key to use an API key, or set AI_GATEWAY_API_KEY.\",\"permission_mode\":\"ask\",\"workspace\":\"/tmp/fx\",\"history_turns\":0,\"session_permission_grants\":0,\"agent_step_limit\":42,\"ultrafast_requested\":true}\n",
        capture.stdout.written(),
    );
}

test "writeRenderedJsonLine renders doctor json through output contract" {
    var capture = CaptureOutput.init(std.testing.allocator);
    defer capture.deinit();

    var checks = [_]doctor_runtime.Check{
        .{ .name = .auth, .status = .ok, .detail = "AI_GATEWAY_API_KEY is configured" },
        .{ .name = .gh, .status = .warn, .detail = "GitHub CLI not found in PATH" },
    };
    const snapshot = doctor_runtime.Snapshot{
        .workspace_root = @constCast("/tmp/fx"),
        .model = "test-model",
        .auth = .{ .active_source = .ai_gateway_api_key },
        .permission_mode = .auto,
        .agent_step_limit = 42,
        .checks = checks[0..],
    };

    var tiny_buf: [8]u8 = undefined;
    try writeRenderedJsonLine(
        std.testing.allocator,
        capture.deps(),
        tiny_buf[0..],
        .{ .doctor = doctorSnapshotFromRuntime(snapshot) },
    );

    try std.testing.expectEqualStrings(
        "{\"kind\":\"doctor\",\"ok_count\":1,\"warn_count\":1,\"fail_count\":0,\"workspace\":\"/tmp/fx\",\"model\":\"test-model\",\"auth\":\"AI_GATEWAY_API_KEY\",\"auth_refreshable\":false,\"permission_mode\":\"auto\",\"agent_step_limit\":42,\"areas\":[\"install\",\"config\",\"auth\",\"mcp\",\"sessions\",\"git\",\"skills\",\"themes\"],\"checks\":[{\"name\":\"auth\",\"area\":\"auth\",\"status\":\"ok\",\"detail\":\"AI_GATEWAY_API_KEY is configured\"},{\"name\":\"gh\",\"area\":\"git\",\"status\":\"warn\",\"detail\":\"GitHub CLI not found in PATH\"}]}\n",
        capture.stdout.written(),
    );
}

const CaptureOutput = struct {
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,
    setup_store_calls: usize = 0,
    setup_read_calls: usize = 0,
    setup_value_matched: bool = false,
    setup_interactive_store: bool = false,
    setup_terminal: bool = true,
    setup_terminal_hung_up: bool = false,
    setup_key_override: ?[]const u8 = null,
    setup_store_err: ?host.SecretStoreWriteError = null,
    gemini_interactive: bool = false,
    gemini_interactive_calls: usize = 0,
    gemini_store_calls: usize = 0,
    gemini_store_err: ?host.SecretStoreWriteError = null,
    login_choice: LoginProviderChoice = .no_terminal,
    login_pick_calls: usize = 0,

    fn init(alloc: Allocator) CaptureOutput {
        return .{
            .stdout = .init(alloc),
            .stderr = .init(alloc),
        };
    }

    fn deinit(self: *@This()) void {
        self.stdout.deinit();
        self.stderr.deinit();
    }

    fn deps(self: *@This()) RunDeps {
        return .{
            .stdout_ctx = self,
            .stderr_ctx = self,
            .setup_ctx = self,
            .write_stdout = captureStdout,
            .write_stderr = captureStderr,
            .read_masked_key = captureReadMaskedKey,
            .status_hooks = statusHooksNotChecked,
            .summarize_hooks = summarizeHooksNone,
            .setup_terminal_available = captureSetupTerminalAvailable,
            .pick_login_provider = capturePickLoginProvider,
            .store_gemini_interactive = captureStoreGeminiInteractive,
            .store_gemini_key = captureStoreGeminiKey,
        };
    }

    fn secretStore(self: *@This()) host.SecretStore {
        return .{
            .context = self,
            .backend_label = "test credential store",
            .load_fn = captureSecretStoreLoad,
            .store_fn = captureSecretStoreWrite,
            .store_interactive_fn = captureSecretStoreInteractiveWrite,
        };
    }
};

fn captureStdout(ctx: ?*anyopaque, text: []const u8) !void {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    try capture.stdout.writer.writeAll(text);
}

fn captureStderr(ctx: ?*anyopaque, text: []const u8) !void {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    try capture.stderr.writer.writeAll(text);
}

fn captureSetupTerminalAvailable(ctx: ?*anyopaque) error{TerminalHungUp}!bool {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    if (capture.setup_terminal_hung_up) return error.TerminalHungUp;
    return capture.setup_terminal;
}

fn capturePickLoginProvider(ctx: ?*anyopaque, _: Allocator) !LoginProviderChoice {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    capture.login_pick_calls += 1;
    return capture.login_choice;
}

fn captureStoreGeminiInteractive(ctx: ?*anyopaque) host.SecretStoreWriteError!bool {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    capture.gemini_interactive_calls += 1;
    return capture.gemini_interactive;
}

fn captureStoreGeminiKey(ctx: ?*anyopaque, alloc: Allocator, value: []const u8) host.SecretStoreWriteError!void {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    capture.gemini_store_calls += 1;
    if (capture.gemini_store_err) |err| return err;
    return gemini_api_key.save(alloc, value);
}

fn captureReadMaskedKey(
    ctx: ?*anyopaque,
    alloc: Allocator,
    _: WriteFn,
    _: ?*anyopaque,
) ![]u8 {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    capture.setup_read_calls += 1;
    return alloc.dupe(u8, capture.setup_key_override orelse "paste-only-test-key");
}

fn captureSecretStoreLoad(
    _: ?*anyopaque,
    _: Allocator,
) host.SecretStoreLoadError!?[]u8 {
    return null;
}

fn captureSecretStoreWrite(
    ctx: ?*anyopaque,
    _: Allocator,
    value: []const u8,
) host.SecretStoreWriteError!void {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    capture.setup_store_calls += 1;
    if (capture.setup_store_err) |err| return err;
    capture.setup_value_matched = std.mem.eql(u8, value, capture.setup_key_override orelse "paste-only-test-key");
}

fn captureSecretStoreInteractiveWrite(
    ctx: ?*anyopaque,
) host.SecretStoreWriteError!bool {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    if (!capture.setup_interactive_store) return false;
    capture.setup_store_calls += 1;
    return true;
}

fn gatherNoopContextForTest(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn appendNoopStaticContextForTest(_: context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) context_contract.ProviderError!void {}

fn appendNoopTransientContextForTest(_: context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) context_contract.ProviderError!void {}

const test_surface_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.surface_context",
    .gather_project_context_fn = gatherNoopContextForTest,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendNoopStaticContextForTest,
    .append_transient_fn = appendNoopTransientContextForTest,
} };

fn clearMcpConfigInspectionForTest(
    _: Allocator,
) error{OutOfMemory}!mcp_contract.ProfileConfigDiagnostic {
    return .clear;
}

var mcp_local_inspection_calls_for_test: usize = 0;

test "doctor mcp warns that configured servers were not checked when the MCP host does not load" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    try environ.put("PATH", "");
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();

    var cfg = testConfig();
    cfg.inspect_mcp_local_config = oneServerMcpLocalInspectionForTest;
    cfg.load_mcp_host = failingMcpHostLoadForTest;
    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    const result = try runIfRequestedWithDeps(alloc, &.{ @constCast("doctor"), @constCast("mcp"), @constCast("--json") }, cfg, capture.deps());
    // A warning, not a failure: the server may be fine.
    try std.testing.expectEqual(RunResult.handled_success, result);
    try std.testing.expect(std.mem.find(
        u8,
        capture.stdout.written(),
        "\"status\":\"warn\",\"detail\":\"1 MCP server was not checked: fx could not load them\",\"fix\":\"fx mcp list\"",
    ) != null);
}

test "doctor mcp still names the servers it did not check when a config issue shares the area" {
    const alloc = std.testing.allocator;
    const run = try doctorMcpJsonForTest(alloc, oneServerAndIssueMcpLocalInspectionForTest);
    defer alloc.free(run.out);
    const out = run.out;
    try std.testing.expect(std.mem.find(u8, out, "\"name\":\"mcp_config\",\"area\":\"mcp\",\"status\":\"fail\",\"detail\":\"~/.fx/mcp.json server 'bad' was skipped") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"status\":\"warn\",\"detail\":\"1 MCP server was not checked: fx could not load them\",\"fix\":\"fx mcp list\"") != null);
}

const unreadable_mcp_line_for_test = "\"name\":\"mcp_config\",\"area\":\"mcp\",\"status\":\"fail\",\"detail\":\"the MCP config could not be read: access was denied\",\"fix\":\"check that .mcp.json and ~/.fx/mcp.json can be read, then run fx doctor mcp again\"";

test "doctor mcp says the MCP config could not be read, not that no server is configured" {
    const alloc = std.testing.allocator;
    const run = try doctorMcpJsonForTest(alloc, unreadableWorkspaceMcpLocalInspectionForTest);
    defer alloc.free(run.out);
    try std.testing.expectEqual(RunResult.handled_failure, run.result);
    try std.testing.expect(std.mem.find(u8, run.out, unreadable_mcp_line_for_test) != null);
    try std.testing.expect(std.mem.find(u8, run.out, "no MCP server is configured") == null);
}

test "doctor mcp fails on a config it could not read beside a profile warning" {
    const alloc = std.testing.allocator;
    const run = try doctorMcpJsonForTest(alloc, unreadableWorkspaceBesideProfileWarningForTest);
    defer alloc.free(run.out);
    try std.testing.expectEqual(RunResult.handled_failure, run.result);
    try std.testing.expect(std.mem.find(u8, run.out, "mcp.json warning: ignored_mcp_servers_alias") != null);
    try std.testing.expect(std.mem.find(u8, run.out, unreadable_mcp_line_for_test) != null);
}

test "doctor mcp fails on a config it could not read beside servers from the other file" {
    const alloc = std.testing.allocator;
    const run = try doctorMcpJsonForTest(alloc, unreadableWorkspaceBesideOneServerForTest);
    defer alloc.free(run.out);
    try std.testing.expectEqual(RunResult.handled_failure, run.result);
    try std.testing.expect(std.mem.find(u8, run.out, unreadable_mcp_line_for_test) != null);
    try std.testing.expect(std.mem.find(u8, run.out, "\"status\":\"warn\",\"detail\":\"1 MCP server was not checked: the MCP config could not be read\",\"fix\":\"fix the MCP config, then run fx doctor mcp again\"") != null);
}

test "doctor mcp gives a profile it could not read one line, not a second read error" {
    const alloc = std.testing.allocator;
    const run = try doctorMcpJsonForTest(alloc, failingMcpLocalInspectionForTest);
    defer alloc.free(run.out);
    try std.testing.expectEqual(RunResult.handled_failure, run.result);
    try std.testing.expect(std.mem.find(u8, run.out, "failed to load") != null);
    try std.testing.expect(std.mem.find(u8, run.out, "the MCP config could not be read") == null);
    try std.testing.expect(std.mem.find(u8, run.out, "no MCP server is configured") == null);
}

/// No server listed, because the project's MCP config could not be read, and
/// a profile warning, which gives the area a line of its own.
fn unreadableWorkspaceBesideProfileWarningForTest(
    alloc: Allocator,
    workspace_root: []const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    var inspection = try unreadableWorkspaceMcpLocalInspectionForTest(alloc, workspace_root);
    inspection.profile_diagnostic = .{ .warning = .init(.ignored_mcp_servers_alias, "mcpServers", 0) };
    return inspection;
}

/// The profile's server `docs`, beside a project MCP config fx could not read.
fn unreadableWorkspaceBesideOneServerForTest(
    alloc: Allocator,
    workspace_root: []const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    var inspection = try oneServerMcpLocalInspectionForTest(alloc, workspace_root);
    inspection.inspection_error = "AccessDenied";
    return inspection;
}

/// Runs `fx doctor mcp --json` with HOME set, the inspection `inspect`, and a
/// host load that fails. The caller frees `out`, the stdout.
fn doctorMcpJsonForTest(alloc: Allocator, inspect: mcp_health.InspectLocalConfigFn) !struct { result: RunResult, out: []u8 } {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    try environ.put("PATH", "");
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();

    var cfg = testConfig();
    cfg.inspect_mcp_local_config = inspect;
    cfg.load_mcp_host = failingMcpHostLoadForTest;
    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    const result = try runIfRequestedWithDeps(alloc, &.{ @constCast("doctor"), @constCast("mcp"), @constCast("--json") }, cfg, capture.deps());
    return .{ .result = result, .out = try alloc.dupe(u8, capture.stdout.written()) };
}

/// One configured server, `docs`, and one profile entry fx skipped.
fn oneServerAndIssueMcpLocalInspectionForTest(
    alloc: Allocator,
    workspace_root: []const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    var inspection = try oneServerMcpLocalInspectionForTest(alloc, workspace_root);
    errdefer inspection.deinit(alloc);
    alloc.free(inspection.snapshot.configuration_issues);
    inspection.snapshot.configuration_issues = &.{};
    const issues = try alloc.alloc(mcp_health.ConfigurationIssue, 1);
    errdefer alloc.free(issues);
    issues[0] = .{ .message = try alloc.dupe(u8, "~/.fx/mcp.json server 'bad' was skipped: fx can't read it."), .profile = true };
    inspection.snapshot.configuration_issues = issues;
    return inspection;
}

/// No server listed, because the project's MCP config could not be read.
fn unreadableWorkspaceMcpLocalInspectionForTest(
    alloc: Allocator,
    workspace_root: []const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    var inspection = try mcp_health.inspectLocalConfigUnavailable(alloc, workspace_root);
    inspection.inspection_error = "AccessDenied";
    return inspection;
}

/// One configured server, `docs`, and nothing wrong with the config.
fn oneServerMcpLocalInspectionForTest(
    alloc: Allocator,
    _: []const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    const servers = try alloc.alloc(mcp_health.ConfiguredServerSnapshot, 1);
    errdefer alloc.free(servers);
    servers[0] = .{ .configured_name = try alloc.dupe(u8, "docs"), .source = .profile, .scope = .profile, .required = false, .transport = .stdio };
    errdefer alloc.free(servers[0].configured_name);
    return .{ .snapshot = .{ .servers = servers, .configuration_issues = try alloc.alloc(mcp_health.ConfigurationIssue, 0) } };
}

fn failingMcpHostLoadForTest(_: Allocator, _: []const u8, _: @import("../tooling/tool_dispatch.zig").Registry, _: mcp_host.Extras) anyerror!?*mcp_host.Host {
    return error.TestMcpHostLoadFailed;
}

fn failingMcpLocalInspectionForTest(
    alloc: Allocator,
    workspace_root: []const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    mcp_local_inspection_calls_for_test += 1;
    var result = try mcp_health.inspectLocalConfigUnavailable(
        alloc,
        workspace_root,
    );
    result.profile_diagnostic = .{ .failed = error.McpConfigInvalidJson };
    result.inspection_error = "McpConfigInvalidJson";
    return result;
}

fn unexpectedAcpRunForTest(_: ?*anyopaque, _: Allocator, _: acp_runner.Config) anyerror!void {
    return error.TestUnexpectedAcpRun;
}

fn testConfig() Config {
    return .{
        .version = "0.0.0",
        .command_catalog = testCommandCatalog(),
        .default_model = "test-model",
        .default_agent_step_limit = 42,
        .models_path = "/v1/models",
        .gateway_retry_count = 1,
        .gateway_chat_url = "https://example.test/chat",
        .gateway_provider = test_builtin_gateway.provider,
        .provider_set = provider_set.gateway_only(test_builtin_gateway.provider_bundle),
        .url_opener = host.unavailable_url_opener,
        .secret_store = host.unavailable_secret_store,
        .prompt_policy = .{ .system_prompt = "system" },
        .skill_root_policy = .{ .managed_root_source = .global_fx },
        .ignored_list_entries = &.{},
        .max_list_entries = 10,
        .max_read_file_lines = 100,
        .max_read_file_line_len = 200,
        .max_command_output_bytes = 4096,
        .max_tool_result_bytes = 4096,
        .max_history_turns = 8,
        .context_registry = test_surface_context_registry,
        .mode_registry = .{ .default_mode_id = "surface" },
        .inspect_mcp_profile_config = clearMcpConfigInspectionForTest,
        .acp_runner = .{ .run_fn = unexpectedAcpRunForTest },
        .tool_set = .{
            .registry = .{ .tools = &.{} },
            .order = &.{},
            .read_only_tool_names = &.{},
        },
    };
}

fn stubLoadStartupState(
    alloc: Allocator,
    _: oauth_transport.Provider,
    _: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
) !startup_state.StartupState {
    var state = startup_state.StartupState{ .agent_step_limit = default_agent_step_limit };
    errdefer state.deinit(alloc);
    state.workspace_root = try alloc.dupe(u8, "/tmp/fx");
    state.selected_model = try alloc.dupe(u8, default_model);
    state.credential = .{
        .token = try alloc.dupe(u8, "test-key"),
        .source = .ai_gateway_api_key,
    };
    state.credential.?.team_id = try alloc.dupe(u8, "team_123");
    return state;
}

/// Test stand-ins for the hook reads: the default test deps report nothing read, so no test reads a real profile.
fn statusHooksNotChecked(_: Allocator, _: bool, _: ?[]const u8, _: []const u8) output_contracts.HooksStatus {
    return .not_checked;
}

fn summarizeHooksNone(_: Allocator, enabled: bool, _: []const u8, _: []const u8) anyerror!output_contracts.HooksSummary {
    return .{ .enabled = enabled, .count = 0, .trusted = 0, .waiting = 0, .disabled = 0, .trust_refused = false, .problems = &.{} };
}

fn statusHooksTwoWaiting(_: Allocator, _: bool, _: ?[]const u8, _: []const u8) output_contracts.HooksStatus {
    return .{ .summary = .{ .enabled = true, .count = 2, .trusted = 1, .waiting = 1, .disabled = 0, .trust_refused = false, .problems = &.{} } };
}

fn failingStartupStateWithoutCredentials(
    _: Allocator,
    _: []const u8,
    _: usize,
) !startup_state.StartupState {
    return error.StartupShouldNotRun;
}

fn stubLoadStartupStatus(
    alloc: Allocator,
    _: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
) !startup_state.StartupStatus {
    const workspace_root = try alloc.dupe(u8, "/tmp/fx");
    errdefer alloc.free(workspace_root);
    const selected_model = try alloc.dupe(u8, default_model);
    errdefer alloc.free(selected_model);
    return .{
        .workspace_root = workspace_root,
        .selected_model = selected_model,
        .owned_selected_model = selected_model,
        .permission_mode = config_runtime.default_permission_mode,
        .agent_step_limit = default_agent_step_limit,
    };
}

const ModelFetchProbe = struct {
    const Outcome = enum {
        success,
        /// Succeeds with the catalog entry behind the id, as the Gateway does.
        described,
        failure,
        cancelled,
    };

    called: bool = false,
    outcome: Outcome = .success,

    fn describedEntry(alloc: Allocator) !model_catalog.ModelCatalogEntry {
        const id = try alloc.dupe(u8, "private/blue-hornbill");
        errdefer alloc.free(id);
        const name = try alloc.dupe(u8, "Blue Hornbill");
        errdefer alloc.free(name);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
        errdefer efforts.deinit(alloc);
        try efforts.appendSlice(alloc, &.{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("high") });
        return .{
            .id = id,
            .name = name,
            .model_type = model_type,
            .reasoning_efforts = efforts,
            .supports_fast_mode = true,
            .supports_ultrafast_mode = true,
        };
    }

    fn provider(self: *ModelFetchProbe) gateway_provider.CliModelCatalogProvider {
        return .{
            .context = self,
            .fetch_fn = fetch,
        };
    }

    fn failure(
        input: gateway_provider.CliModelCatalogInput,
        category: model_catalog.FailureCategory,
    ) gateway_provider.CliModelCatalogResult {
        return .{ .failure = .{
            .access = .init(input.access),
            .anonymous_fallback_used = false,
            .failure = .{ .category = category },
        } };
    }

    fn fetch(
        raw: ?*anyopaque,
        alloc: Allocator,
        input: gateway_provider.CliModelCatalogInput,
    ) gateway_provider.CliModelCatalogResult {
        const self: *ModelFetchProbe = @ptrCast(@alignCast(raw.?));
        self.called = true;
        if (!std.mem.eql(u8, input.access.authorizationCredential() orelse "", "test-key") or
            !std.mem.eql(u8, input.access.teamContext() orelse "", "team_123") or
            input.access.credentialSource() != .ai_gateway_api_key or
            !std.mem.eql(u8, input.endpoint, "/v1/models") or
            // The stdout hang-up watch's flag, unset while stdout stays.
            input.cancel_flag == null or input.cancel_flag.?.load(.seq_cst))
        {
            return failure(input, .runtime);
        }

        switch (self.outcome) {
            .failure => return failure(input, .runtime),
            .cancelled => return failure(input, .cancellation),
            .success, .described => {},
        }

        var ids: std.ArrayList([]u8) = .empty;
        const id = alloc.dupe(u8, "private/blue-hornbill") catch {
            return failure(input, .resource_exhausted);
        };
        ids.append(alloc, id) catch {
            alloc.free(id);
            return failure(input, .resource_exhausted);
        };
        var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        if (self.outcome == .described) {
            const entry = describedEntry(alloc) catch {
                collections.freeStringList(alloc, &ids);
                return failure(input, .resource_exhausted);
            };
            entries.append(alloc, entry) catch {
                model_catalog.freeModelCatalogEntry(alloc, entry);
                collections.freeStringList(alloc, &ids);
                return failure(input, .resource_exhausted);
            };
        }
        return .{ .loaded = .{
            .ids = ids,
            .entries = entries,
            .provenance = .{ .access = .init(input.access) },
        } };
    }
};

const ChatUrlProbe = struct {
    called: bool = false,

    fn provider(self: *ChatUrlProbe) gateway_provider.ChatUrlProvider {
        return .{
            .context = self,
            .resolve_fn = resolve,
        };
    }

    fn resolve(raw: ?*anyopaque, fallback: []const u8) []const u8 {
        const self: *ChatUrlProbe = @ptrCast(@alignCast(raw.?));
        self.called = std.mem.eql(u8, fallback, "https://example.test/chat");
        return "http://127.0.0.1:43123/chat";
    }
};

const CreditsProviderProbe = struct {
    outcome: enum { success, failure },
    calls: usize = 0,
    saw_expected_input: bool = false,

    fn provider(self: *CreditsProviderProbe) gateway_provider.CreditsProvider {
        return .{
            .context = self,
            .fetch_fn = fetch,
        };
    }

    fn fetch(
        raw: ?*anyopaque,
        alloc: Allocator,
        input: gateway_provider.CreditsLookupInput,
    ) output_contracts.CreditsSnapshot {
        const self: *CreditsProviderProbe = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        self.saw_expected_input =
            std.mem.eql(u8, input.credential orelse "", "test-key") and
            std.mem.eql(u8, input.tenant orelse "", "team_123");
        if (self.outcome == .failure) {
            return ownedCreditsErrorSnapshot(alloc, "gateway unavailable");
        }

        var snapshot = output_contracts.CreditsSnapshot{};
        snapshot.balance = alloc.dupe(u8, "10") catch return ownedCreditsErrorSnapshot(alloc, "invalid JSON response from gateway");
        snapshot.used = alloc.dupe(u8, "2") catch {
            snapshot.deinit(alloc);
            return ownedCreditsErrorSnapshot(alloc, "invalid JSON response from gateway");
        };
        snapshot.plan = alloc.dupe(u8, "pro") catch {
            snapshot.deinit(alloc);
            return ownedCreditsErrorSnapshot(alloc, "invalid JSON response from gateway");
        };
        return snapshot;
    }
};

fn ownedCreditsErrorSnapshot(alloc: Allocator, message: []const u8) output_contracts.CreditsSnapshot {
    return .{ .err_message = alloc.dupe(u8, message) catch null };
}

test "fx login names settings.json for a custom connection's auth" {
    try std.testing.expectEqualStrings(
        "Custom connections configure auth in ~/.fx/settings.json.\n",
        configuredLoginNotice(),
    );
    try profile_paths.useFxHome("/Users/example/fx-home", "/Users/example");
    defer profile_paths.resetFxHomeForTest();
    try std.testing.expectEqualStrings(
        "Custom connections configure auth in $FX_HOME/settings.json.\n",
        configuredLoginNotice(),
    );
}

test "formatLoginProviderSwitchNotice formats cross-provider switches and returns null when unchanged" {
    const alloc = std.testing.allocator;

    const google_notice = (try formatLoginProviderSwitchNotice(alloc, .gateway, .google, "gemini-4-hydrogen")).?;
    defer alloc.free(google_notice);
    try std.testing.expectEqualStrings(
        "New chats now use Google with gemini-4-hydrogen. To go back, run fx provider gateway.",
        google_notice,
    );

    const codex_notice = (try formatLoginProviderSwitchNotice(alloc, .gateway, .codex, "gpt-5.6-sol")).?;
    defer alloc.free(codex_notice);
    try std.testing.expectEqualStrings(
        "New chats now use Codex with gpt-5.6-sol. To go back, run fx provider gateway.",
        codex_notice,
    );

    const grok_notice = (try formatLoginProviderSwitchNotice(alloc, .codex, .grok, "grok-4.20")).?;
    defer alloc.free(grok_notice);
    try std.testing.expectEqualStrings(
        "New chats now use Grok with grok-4.20. To go back, run fx provider codex.",
        grok_notice,
    );

    const gateway_notice = (try formatLoginProviderSwitchNotice(alloc, .google, .gateway, "spacexai/grok-4.7")).?;
    defer alloc.free(gateway_notice);
    try std.testing.expectEqualStrings(
        "New chats now use Vercel AI Gateway with spacexai/grok-4.7. To go back, run fx provider google.",
        gateway_notice,
    );

    try std.testing.expectEqual(@as(?[]u8, null), try formatLoginProviderSwitchNotice(alloc, .google, .google, "gemini-4-hydrogen"));
    try std.testing.expectEqual(@as(?[]u8, null), try formatLoginProviderSwitchNotice(alloc, .gateway, .gateway, "spacexai/grok-4.7"));
}

test "formatLoginProviderSwitchNotice draws escapes in the model and provider names as text" {
    const alloc = std.testing.allocator;
    var named: model_provider.ProviderId = .{ .configured = .{ .len = 0 } };
    const name = "lab\x1b]0;t\x07";
    @memcpy(named.configured.bytes[0..name.len], name);
    named.configured.len = name.len;

    // To a configured provider: its name and the catalog's model.
    const to_named = (try formatLoginProviderSwitchNotice(alloc, .gateway, named, "acme/\x1b[31mred")).?;
    defer alloc.free(to_named);
    try std.testing.expectEqualStrings(
        "New chats now use lab\\x1b]0;t\\x07 with acme/\\x1b[31mred. To go back, run fx provider gateway.",
        to_named,
    );
    // Back from it: the name it leaves.
    const from_named = (try formatLoginProviderSwitchNotice(alloc, named, .gateway, "acme/plain")).?;
    defer alloc.free(from_named);
    try std.testing.expectEqualStrings(
        "New chats now use Vercel AI Gateway with acme/plain. To go back, run fx provider lab\\x1b]0;t\\x07.",
        from_named,
    );
}

test "activateProviderSelection reports switch notice when switching back to gateway from google and omits when unchanged" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try putGeminiTestHome(&environ, home);
    try environ.put("AI_GATEWAY_API_KEY", "test-gw-key");
    defer io_mod.resetEnvironForTest();

    try tmp.dir.createDirPath(std.testing.io, ".fx");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/settings.json",
        .data = "{\"provider\":\"google\"}\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });

    const FakeGatewayCatalog = struct {
        fn fetch(
            _: ?*anyopaque,
            a: Allocator,
            _: model_catalog.FetchInput,
        ) Allocator.Error!model_catalog.ProviderResult {
            var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
            errdefer model_catalog.freeModelCatalog(a, &entries);
            try entries.append(a, .{
                .id = try a.dupe(u8, "google/gemini-4-neon"),
                .model_type = try a.dupe(u8, "language"),
            });
            return .{ .catalog = entries };
        }
    };

    var cfg = testConfig();
    var providers = provider_set.gateway_only(test_builtin_gateway.provider_bundle);
    providers.gateway.model_catalog = .{ .fetch_fn = FakeGatewayCatalog.fetch };
    cfg.provider_set = providers;

    var capture1 = CaptureOutput.init(alloc);
    defer capture1.deinit();
    var notice1: ProviderSwitchLoginNotice = .{};
    defer notice1.deinit(alloc);
    try std.testing.expect(try activateProviderSelection(
        alloc,
        cfg,
        capture1.deps(),
        .gateway,
        .provider_login,
        null,
        null,
        &notice1,
    ));
    try std.testing.expectEqualStrings(
        "New chats now use Vercel AI Gateway with google/gemini-4-neon. To go back, run fx provider google.",
        notice1.line.?,
    );

    var capture2 = CaptureOutput.init(alloc);
    defer capture2.deinit();
    var notice2: ProviderSwitchLoginNotice = .{};
    defer notice2.deinit(alloc);
    try std.testing.expect(try activateProviderSelection(
        alloc,
        cfg,
        capture2.deps(),
        .gateway,
        .provider_login,
        null,
        null,
        &notice2,
    ));
    try std.testing.expectEqual(@as(?[]u8, null), notice2.line);
}

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]u8;

fn openTestPtyPair() !struct { master: std.posix.fd_t, slave: std.posix.fd_t } {
    const master_flags = std.posix.O{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
        .NONBLOCK = true,
    };
    const master = posix_openpt(@bitCast(master_flags));
    if (master < 0) return error.SkipZigTest;
    errdefer _ = std.c.close(master);
    if (grantpt(master) != 0 or unlockpt(master) != 0) return error.SkipZigTest;
    const slave_name = ptsname(master) orelse return error.SkipZigTest;
    const slave = std.posix.openatZ(
        std.posix.AT.FDCWD,
        slave_name,
        .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true },
        0,
    ) catch return error.SkipZigTest;
    return .{ .master = master, .slave = slave };
}

fn readMaskedKeyHangup(_: ?*anyopaque, _: Allocator, _: WriteFn, _: ?*anyopaque) ![]u8 {
    return error.TerminalHungUp;
}

test "MaskedKeyRawMode.enableFds returns TerminalHungUp when pty master closes" {
    // macOS keeps a closed pty a terminal until the read, so this pre-enable race exists only on Linux.
    if (comptime builtin.target.os.tag != .linux or !builtin.link_libc) return error.SkipZigTest;
    const pty = try openTestPtyPair();
    defer _ = std.c.close(pty.slave);
    _ = std.c.close(pty.master);

    try std.testing.expectError(error.TerminalHungUp, MaskedKeyRawMode.enableFds(pty.slave, pty.slave));
}

test "MaskedKeyRawMode.enableFds returns NotATerminal on a pipe" {
    if (comptime builtin.target.os.tag == .windows or !builtin.link_libc) return error.SkipZigTest;
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    defer _ = std.c.close(pipe[1]);

    try std.testing.expectError(error.NotATerminal, MaskedKeyRawMode.enableFds(pipe[0], pipe[0]));
}

test "runGeminiPasteSetup propagates TerminalHungUp from read_masked_key" {
    const alloc = std.testing.allocator;
    var cap = CaptureOutput.init(alloc);
    defer cap.deinit();
    cap.setup_terminal = true;
    cap.gemini_interactive = false;
    var d = cap.deps();
    d.read_masked_key = readMaskedKeyHangup;

    try std.testing.expectError(error.TerminalHungUp, runGeminiPasteSetup(alloc, d, "fx login google"));
}

fn writeOutputReaderGone(_: ?*anyopaque, _: []const u8) !void {
    return error.OutputReaderGone;
}

fn writeUnexpected(_: ?*anyopaque, _: []const u8) !void {
    return error.Unexpected;
}

test "handleGoogleLoginError propagates terminal gone errors and preserves non-gone messages" {
    const alloc = std.testing.allocator;
    var cap = CaptureOutput.init(alloc);
    defer cap.deinit();
    const d = cap.deps();

    try std.testing.expectError(error.TerminalHungUp, handleGoogleLoginError(alloc, d, error.TerminalHungUp));
    try std.testing.expectError(error.TerminalInputClosed, handleGoogleLoginError(alloc, d, error.TerminalInputClosed));
    try std.testing.expectError(error.OutputReaderGone, handleGoogleLoginError(alloc, d, error.OutputReaderGone));
    try std.testing.expectEqualStrings("", cap.stderr.written());

    try std.testing.expectEqual(RunResult{ .handled_exit = 130 }, try handleGoogleLoginError(alloc, d, error.Interrupted));
    try std.testing.expectEqual(RunResult.handled_failure, try handleGoogleLoginError(alloc, d, error.GoogleAccessDenied));
    try std.testing.expect(std.mem.find(u8, cap.stderr.written(), "sign-in was canceled.") != null);
    try std.testing.expectEqual(RunResult.handled_failure, try handleGoogleLoginError(alloc, d, error.Unexpected));
}

test "promptYesNoConsentRetry propagates OutputReaderGone on write and keeps non-gone failure false" {
    var one_shot: decision_line.OneShot = .{};
    const alloc = std.testing.allocator;
    var cap = CaptureOutput.init(alloc);
    defer cap.deinit();

    var gone_deps = cap.deps();
    gone_deps.write_stderr = writeOutputReaderGone;
    try std.testing.expectError(error.OutputReaderGone, promptYesNoConsentRetry(gone_deps, &one_shot));

    var other_deps = cap.deps();
    other_deps.write_stderr = writeUnexpected;
    try std.testing.expectEqual(false, try promptYesNoConsentRetry(other_deps, &one_shot));

    if (comptime builtin.target.os.tag != .windows and builtin.link_libc) {
        const closed_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        _ = std.c.close(closed_pipe[1]);
        defer _ = std.c.close(closed_pipe[0]);
        try std.testing.expectEqual(false, try promptYesNoConsentRetryFromFd(cap.deps(), closed_pipe[0], &one_shot));

        const yes_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        defer _ = std.c.close(yes_pipe[0]);
        const write_file: std.Io.File = .{ .handle = yes_pipe[1], .flags = .{ .nonblocking = false } };
        try write_file.writeStreamingAll(io_mod.getIo(), "yes\n");
        _ = std.c.close(yes_pipe[1]);
        try std.testing.expectEqual(true, try promptYesNoConsentRetryFromFd(cap.deps(), yes_pipe[0], &one_shot));
    }
}

fn writeBrokenPipe(_: ?*anyopaque, _: []const u8) !void {
    return error.BrokenPipe;
}

test "promptYesNoConsentRetry propagates BrokenPipe and OutputReaderGone from the stderr write" {
    var one_shot: decision_line.OneShot = .{};
    const alloc = std.testing.allocator;
    var cap = CaptureOutput.init(alloc);
    defer cap.deinit();

    var broken_deps = cap.deps();
    broken_deps.write_stderr = writeBrokenPipe;
    try std.testing.expectError(error.BrokenPipe, promptYesNoConsentRetry(broken_deps, &one_shot));

    var gone_deps = cap.deps();
    gone_deps.write_stderr = writeOutputReaderGone;
    try std.testing.expectError(error.OutputReaderGone, promptYesNoConsentRetry(gone_deps, &one_shot));
}

test "promptYesNoConsentRetryFromFd returns TerminalHungUp on a closed pty on every platform" {
    var one_shot: decision_line.OneShot = .{};
    const test_pty = @import("../shared/test_pty.zig");
    if (comptime builtin.target.os.tag == .windows or !builtin.link_libc) return error.SkipZigTest;
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    var cap = CaptureOutput.init(std.testing.allocator);
    defer cap.deinit();
    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.slave);
    _ = std.c.close(pty.master);
    try std.testing.expectError(error.TerminalHungUp, promptYesNoConsentRetryFromFd(cap.deps(), pty.slave, &one_shot));
}

const cli_acp_launch_modifiers_buffer_bytes = 512;

fn checkAcpLaunchModifierBytes(raw: []const u8) !void {
    const alloc = std.testing.allocator;
    var owned: std.ArrayList([:0]u8) = .empty;
    defer {
        for (owned.items) |word| alloc.free(word);
        owned.deinit(alloc);
    }
    var it = std.mem.tokenizeScalar(u8, raw, 0);
    while (it.next()) |tok| {
        if (owned.items.len >= 32) break;
        try owned.append(alloc, try alloc.dupeSentinel(u8, tok, 0));
    }
    const argv = try alloc.alloc([:0]const u8, owned.items.len);
    defer alloc.free(argv);
    for (owned.items, 0..) |w, i| argv[i] = w;

    var parsed = parseGlobalLaunchArgs(alloc, argv) catch return;
    defer parsed.deinit(alloc);
    if (parsed.modifiers.hasOnlyUltrafastOverride()) {
        try std.testing.expect(parsed.modifiers.ultrafast_override != null);
        try std.testing.expectEqual(@as(?types.PermissionMode, null), parsed.modifiers.permission_override);
        try std.testing.expectEqual(@as(?model_provider.ProviderId, null), parsed.modifiers.provider_override);
        try std.testing.expectEqual(@as(?[]u8, null), parsed.modifiers.model_override);
        try std.testing.expectEqual(@as(?types.ReasoningEffort, null), parsed.modifiers.effort_override);
        try std.testing.expect(parsed.modifiers.fast_override != true);
        try std.testing.expect(parsed.modifiers.provider_order_override == null);
        try std.testing.expectEqual(@as(?bool, null), parsed.modifiers.provider_strict_override);
    }
}

fn fuzzAcpLaunchModifiers(_: void, smith: *std.testing.Smith) !void {
    var input: [cli_acp_launch_modifiers_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&input));
    try checkAcpLaunchModifierBytes(input[0..len]);
}

test "cli_acp_launch_modifiers: hasOnlyUltrafastOverride never allows permission or other agent-run overrides on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzAcpLaunchModifiers, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "--ultrafast",
            "--no-ultrafast",
            "--ask\x00--ultrafast",
            "--ultrafast\x00--ask",
            "--permission-mode\x00ask\x00--no-ultrafast",
            "--full-access\x00--ultrafast",
            "--auto\x00--ultrafast",
            "--yolo\x00--ultrafast",
            "--model\x00x\x00--ultrafast",
            "--fast\x00--ultrafast",
            "--provider-strict\x00--ultrafast",
        }) ++ @import("fuzz_corpus").cli_acp_launch_modifiers.*),
    });
}

test "every saved input of the cli_acp_launch_modifiers fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").cli_acp_launch_modifiers, cli_acp_launch_modifiers_buffer_bytes);
}

test "cli_acp_launch_modifiers: fixed-seed random flag combinations never accept permission overrides with ultrafast" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x4a7c_91d3);
    const rng = prng.random();
    const tokens = [_][]const [:0]const u8{
        &.{"--ask"},
        &.{"--auto"},
        &.{"--full-access"},
        &.{"--yolo"},
        &.{ "--permission-mode", "ask" },
        &.{"--permission-mode=auto"},
        &.{"--ultrafast"},
        &.{"--no-ultrafast"},
        &.{"--fast"},
        &.{"--no-fast"},
        &.{"--no-additional-dirs"},
        &.{ "--context-limit", "skill_file_bytes=123" },
        &.{ "--model", "openai/gpt-5" },
        &.{ "--effort", "low" },
        &.{"--provider-strict"},
        &.{"--no-provider-strict"},
        &.{ "--provider-order", "gateway,codex" },
    };
    var buf: [48][:0]const u8 = undefined;
    for (0..2000) |_| {
        var n: usize = 0;
        const count = rng.intRangeAtMost(usize, 0, 10);
        for (0..count) |_| {
            const pick = tokens[rng.uintLessThan(usize, tokens.len)];
            if (n + pick.len >= buf.len) break;
            @memcpy(buf[n..][0..pick.len], pick);
            n += pick.len;
        }
        buf[n] = "acp";
        n += 1;
        var parsed = try parseGlobalLaunchArgs(alloc, buf[0..n]);
        defer parsed.deinit(alloc);
        const m = parsed.modifiers;
        if (m.permission_override != null or m.model_override != null or m.effort_override != null or
            m.provider_override != null or m.fast_override == true or
            m.provider_order_override != null or m.provider_strict_override != null)
        {
            try std.testing.expect(!m.hasOnlyUltrafastOverride());
        }
        if (m.permission_override != null) {
            try std.testing.expect(m.hasModelOverrides() and !m.hasOnlyUltrafastOverride());
        }
    }
}
