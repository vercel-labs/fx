const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const experiments = @import("../config/experiments.zig");
const build_options = @import("build_options");
const profile_paths = @import("../shared/profile_paths.zig");
const profiles = @import("../profiles/profiles.zig");
const themes = @import("../themes/themes.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const auth_service = @import("../auth/auth_service.zig");
const credentials = @import("../auth/credentials.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const self_exe = @import("../shared/self_exe.zig");
const gateway_endpoint = @import("../gateway_endpoint/gateway_endpoint.zig");
const config_runtime = @import("../config/config_runtime.zig");
const settings_keys = @import("../config/settings_keys.zig");
const env_secrets = @import("../config/env_secrets.zig");
const fast_talker = @import("../config/fast_talker.zig");
const text_utils = @import("../shared/text_utils.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const error_words = @import("../shared/error_words.zig");
const settings_messages = @import("settings_messages.zig");
const host = @import("../hosts/host.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_health = @import("../mcp/health.zig");
const config_file = @import("../mcp_host/config_file.zig");
const project_config = @import("../mcp/project_config.zig");
const mods_mod = if (build_options.libfx or !experiment_build.included) struct {} else @import("../mods/mods.zig");
const session_adapter = @import("../session/session_adapter.zig");
const types = @import("../shared/types.zig");
const control_names = @import("../tooling/control_names.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const configured_provider = @import("../config/configured_provider.zig");
const model_provider = @import("../config/model_provider.zig");
const safe_git = @import("../shell_command/safe_git.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const skill_loading = @import("../skills/skill_loading.zig");
const hook_verbs = @import("hook_verbs.zig");
const output_contracts = @import("../output/output_contracts.zig");
const doctor_areas = @import("doctor_areas.zig");

const Allocator = std.mem.Allocator;

pub const CheckStatus = enum {
    ok,
    warn,
    fail,
};

pub const Area = doctor_areas.Area;
pub const Selection = doctor_areas.Selection;
pub const default_deadline_ms = doctor_areas.default_deadline_ms;
pub const deadlineSeconds = doctor_areas.deadlineSeconds;

/// The name each check line shows, which also places it in its area.
const CheckName = enum {
    workspace,
    install,
    config,
    env,
    hooks,
    env_secrets,
    fast_talker,
    startup,
    profiles,
    auth,
    provider,
    model,
    mcp_config,
    mcp,
    state,
    session,
    sessions,
    git,
    gh,
    skills,
    themes,

    pub fn area(name: CheckName) Area {
        return switch (name) {
            .workspace, .install => .install,
            .config, .env, .hooks, .env_secrets, .fast_talker, .startup, .profiles => .config,
            .auth, .provider, .model => .auth,
            .mcp_config, .mcp => .mcp,
            .state, .session, .sessions => .sessions,
            .git, .gh => .git,
            .skills => .skills,
            .themes => .themes,
        };
    }
};

pub const Check = struct {
    name: CheckName,
    status: CheckStatus,
    detail: []const u8,
    owned_detail: ?[]u8 = null,
    /// What to run or change, for a check that found a problem.
    fix: ?[]const u8 = null,
    owned_fix: ?[]u8 = null,

    pub fn deinit(self: *Check, alloc: Allocator) void {
        if (self.owned_detail) |detail| alloc.free(detail);
        if (self.owned_fix) |fix| alloc.free(fix);
        self.* = undefined;
    }
};

test "every area has a check, and every check has an area" {
    var reached: std.EnumSet(Area) = .empty;
    for (std.enums.values(CheckName)) |name| reached.insert(name.area());
    try std.testing.expect(reached.eql(.full));
}

pub const Snapshot = struct {
    workspace_root: []u8,
    model: []const u8,
    provider: model_provider.ProviderId = .gateway,
    owned_model: ?[]u8 = null,
    auth: auth_runtime.StatusSnapshot = .{},
    permission_mode: types.PermissionMode,
    agent_step_limit: usize,
    checks: []Check,
    /// The workspace is in a git repository, where fx pr and fx issue work.
    in_git_repository: bool = false,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        alloc.free(self.workspace_root);
        if (self.owned_model) |model| alloc.free(model);
        self.auth.deinit(alloc);
        for (self.checks) |*entry| entry.deinit(alloc);
        alloc.free(self.checks);
        self.* = undefined;
    }
};

/// Reads the hooks of a workspace for doctor's hooks check. Tests stand in for it, so they never read a real profile.
pub const HookSummaryFn = *const fn (Allocator, bool, []const u8, []const u8) anyerror!output_contracts.HooksSummary;

const CollectOptions = struct {
    version: []const u8 = "",
    channel: []const u8 = "",
    skill_root_policy: skill_contract.RootPolicy = .{ .managed_root_source = null },
    summarize_hooks: HookSummaryFn = hook_verbs.loadSummary,
    /// The areas whose checks run. The header's fields load either way.
    areas: Selection = .full,
    /// fx's tools, so a rule or a profile that names none of them gets a
    /// warning; null leaves out only the warnings that need that list: a name
    /// that is none of fx's tools.
    tools: ?tool_dispatch.Registry = null,
    /// The configured MCP servers' names, for the advice of a rule warning
    /// (`control_names.Known`).
    mcp_servers: []const []const u8 = &.{},
    /// Whether authentication is supplied by the embedding host rather than local credentials.
    auth_mode: credentials.AuthMode = .local,
};

fn hostManagedAuthSnapshot() auth_runtime.StatusSnapshot {
    return .{
        .active_source = .host_managed,
        .gateway_connected = true,
        .chatgpt_connected = true,
        .grok_connected = true,
        .google_connected = true,
    };
}

/// The checks of `options.areas` that read only this machine, except the
/// saved sessions, which `appendStateChecks` checks. The network and process
/// checks live in `doctor_probes.zig`.
pub fn collect(
    alloc: Allocator,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    mcp_config_diagnostic: mcp_contract.ProfileConfigDiagnostic,
    mcp_issues: []const mcp_health.ConfigurationIssue,
    options: CollectOptions,
) !Snapshot {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    debug_trace.configureFromEnv(alloc, workspace_root);

    var checks: std.ArrayList(Check) = .empty;
    errdefer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }

    var snapshot = Snapshot{
        .workspace_root = workspace_root,
        .model = default_model,
        .permission_mode = config_runtime.default_permission_mode,
        .agent_step_limit = default_agent_step_limit,
        .checks = &.{},
    };
    errdefer {
        alloc.free(snapshot.workspace_root);
        if (snapshot.owned_model) |model| alloc.free(model);
        snapshot.auth.deinit(alloc);
    }

    const areas = options.areas;
    if (areas.contains(.install)) {
        const workspace_detail = try fmt_rt.allocPrint(alloc, "using workspace {s}", .{snapshot.workspace_root});
        try appendCheckOwned(&checks, alloc, .workspace, .ok, workspace_detail);
        try appendInstallCheck(&checks, alloc, options.version, options.channel);
    }

    const paths = try config_runtime.discoverPaths(alloc, snapshot.workspace_root);
    defer {
        var mutable_paths = paths;
        mutable_paths.deinit(alloc);
    }

    const host_managed = options.auth_mode == .host_managed or auth_service.hostManagedFromEnv();
    var detailed = config_runtime.loadMergedSettingsDetailed(alloc, snapshot.workspace_root) catch |err| {
        // Settings are unreadable, so no remembered choice is available to honour.
        snapshot.auth = if (host_managed)
            hostManagedAuthSnapshot()
        else
            try auth_runtime.loadStatusSnapshot(alloc, secret_store, null);
        if (areas.contains(.config)) try appendConfigLoadFailureCheck(&checks, alloc, .config, "failed to load config", err);
        if (areas.contains(.mcp)) {
            try appendMcpConfigCheck(&checks, alloc, mcp_config_diagnostic);
            try appendMcpIssueChecks(&checks, alloc, mcp_issues);
        }
        if (areas.contains(.auth)) try appendAuthCheck(&checks, alloc, snapshot.auth, snapshot.provider, null);
        if (areas.contains(.config)) {
            if (comptime experiment_build.included) {
                try appendCheckOwnedStaticFix(
                    &checks,
                    alloc,
                    .hooks,
                    .warn,
                    try alloc.dupe(u8, "not checked: the settings could not be read, so whether hooks run is unknown"),
                    profile_paths.displayText("fix ~/.fx/settings.json, then " ++ Area.again(.config)),
                );
            }
            try appendConfigLoadFailureCheck(&checks, alloc, .startup, "failed to resolve startup settings", err);
        }
        try appendWorkspaceChecks(&snapshot, &checks, alloc, paths.home_fx_dir, options);

        snapshot.checks = try checks.toOwnedSlice(alloc);
        return snapshot;
    };
    defer detailed.deinit(alloc);
    snapshot.provider = detailed.settings.provider orelse .gateway;

    snapshot.auth = if (host_managed)
        hostManagedAuthSnapshot()
    else
        try auth_runtime.loadStatusSnapshotForProvider(
            alloc,
            secret_store,
            snapshot.provider,
            detailed.settings.credential_source,
        );

    if (areas.contains(.config)) {
        try appendConfigCheck(&checks, alloc, paths, detailed.diagnostics);
        try appendConfigDiagnosticChecks(&checks, alloc, detailed.diagnostics);
        try appendUnknownSettingChecks(&checks, alloc, paths);
        try appendPermissionRuleChecks(&checks, alloc, detailed.settings.permission_rules, .{ .tools = options.tools, .mcp_servers = options.mcp_servers });
        try appendProfileToolChecks(&checks, alloc, snapshot.workspace_root, options.tools);
    }
    if (areas.contains(.mcp)) {
        try appendMcpConfigCheck(&checks, alloc, mcp_config_diagnostic);
        try appendMcpIssueChecks(&checks, alloc, mcp_issues);
    }
    if (areas.contains(.auth)) {
        try appendAuthCheck(&checks, alloc, snapshot.auth, snapshot.provider, if (detailed.settings.providers) |*providers| providers else null);
        if (!areas.contains(.config)) {
            for (detailed.diagnostics) |diagnostic| {
                if (diagnostic.layer != .user) continue;
                if (diagnostic.cause == .unsupported_proxy or diagnostic.cause == .refused_gateway_base_url or diagnostic.refusedEnvOverride() != null) continue;
                if (comptime experiment_build.included) {
                    if (diagnostic.cause == .mod_provider_problem) continue;
                }
                const single = [_]config_runtime.ConfigDiagnostic{diagnostic};
                try appendConfigDiagnosticChecks(&checks, alloc, &single);
            }
        }
    }
    if (comptime experiment_build.included) {
        if (areas.contains(.config)) try appendHooksCheck(&checks, alloc, detailed.settings.experimental_hooks orelse false, snapshot.workspace_root, options.summarize_hooks);
        if (areas.contains(.config) and experiments.on(.remove_env_secrets)) try appendEnvSecretsCheck(&checks, alloc, detailed.settings.env_allow orelse &.{});
    }
    const selection = config_runtime.selectProviderModel(
        default_model,
        &detailed.settings,
        null,
        config_runtime.modelEnvOverride(),
    );
    const blocked = !experiment_build.included and detailed.unsupported_isolation.any();
    if (areas.contains(.config) and blocked) {
        const detail = try formatConfigLoadFailure(alloc, "cannot start fx", error.UnsupportedIsolationSetting);
        try appendCheckOwned(&checks, alloc, .startup, .fail, detail);
    }
    try appendResolvedStartupCheck(&snapshot, if (areas.contains(.config) and !blocked) &checks else null, alloc, selection, .{
        .permission_mode = detailed.settings.permission_mode,
        .max_agent_steps = detailed.settings.max_agent_steps,
    }, default_agent_step_limit);
    if (experiment_build.included and areas.contains(.config) and experiments.on(.live_steering) and snapshot.model.len > 0) {
        try appendFastTalkerCheck(&checks, alloc, &detailed.settings.fast_talker, snapshot.provider, snapshot.model);
    }
    try appendWorkspaceChecks(&snapshot, &checks, alloc, paths.home_fx_dir, options);

    snapshot.checks = try checks.toOwnedSlice(alloc);
    return snapshot;
}

/// The checks that do not depend on the settings: git, skills, themes, and
/// the names two mods define, for the areas in `options.areas`.
fn appendWorkspaceChecks(snapshot: *Snapshot, checks: *std.ArrayList(Check), alloc: Allocator, home_fx_dir: ?[]const u8, options: CollectOptions) !void {
    const areas = options.areas;
    if (areas.contains(.git)) snapshot.in_git_repository = try appendGitCheck(checks, alloc, snapshot.workspace_root);
    if (areas.contains(.skills)) try appendSkillChecks(checks, alloc, snapshot.workspace_root, options.skill_root_policy);
    try appendModAssetChecks(checks, alloc, home_fx_dir, areas);
}

/// One warning for each configured permission rule written with a name fx
/// no longer uses, or naming no tool of fx (`control_names.writeRuleWarning`).
fn appendPermissionRuleChecks(checks: *std.ArrayList(Check), alloc: Allocator, rules: types.PermissionRuleSet, known: control_names.Known) !void {
    for (rules.rules, 0..) |rule, index| {
        var text: std.Io.Writer.Allocating = .init(alloc);
        errdefer text.deinit();
        const warned = control_names.writeRuleWarning(&text.writer, "The", rule, rules.rules[0..index], known) catch return error.OutOfMemory;
        if (!warned) {
            text.deinit();
            continue;
        }
        try appendCheckOwnedStaticFix(checks, alloc, .config, .warn, try text.toOwnedSlice(), profile_paths.displayText("change the rule under \"permission\" in ~/.fx/settings.json"));
    }
}

/// One warning for each entry of a profile's `tools` that names a tool fx no
/// longer uses, or no tool of fx (`control_names.writeProfileWarning`), for
/// every profile `fx --profile` and a subagent could start.
fn appendProfileToolChecks(checks: *std.ArrayList(Check), alloc: Allocator, workspace_root: []const u8, tools: ?tool_dispatch.Registry) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const roots = try profiles.Roots.init(arena, io_mod.homeDir(), workspace_root);
    const entries = try profiles.list(arena, roots);
    for (entries) |entry| {
        const listed = entry.tools orelse continue;
        for (listed) |name| {
            var text: std.Io.Writer.Allocating = .init(alloc);
            errdefer text.deinit();
            const warned = control_names.writeProfileWarning(&text.writer, entry.name, name, tools) catch return error.OutOfMemory;
            if (!warned) {
                text.deinit();
                continue;
            }
            try appendCheckOwnedStaticFix(checks, alloc, .profiles, .warn, try text.toOwnedSlice(), "change tools in that profile's profile.json");
        }
    }
}

fn appendConfigDiagnosticChecks(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    diagnostics: []const config_runtime.ConfigDiagnostic,
) !void {
    for (diagnostics) |diagnostic| {
        if (comptime experiment_build.included) {
            if (diagnostic.cause == .mod_provider_problem) {
                const detail = try alloc.dupe(u8, diagnostic.message orelse "mod provider problem");
                try appendCheckOwnedStaticFix(checks, alloc, .config, .warn, detail, "fix, disable, or remove that mod, then " ++ Area.again(.config));
                continue;
            }
        }
        // The cause is an environment variable, not a settings file.
        if (diagnostic.cause == .unsupported_proxy) {
            const detail = try alloc.dupe(u8, diagnostic.message orelse "a proxy variable is not used");
            try appendCheckOwnedStaticFix(checks, alloc, .env, .warn, detail, "set the proxy variable to an http:// URL, or unset it");
            continue;
        }
        if (diagnostic.cause == .refused_gateway_base_url) {
            const detail = try alloc.dupe(u8, diagnostic.message orelse "FX_GATEWAY_BASE_URL is ignored");
            try appendCheckOwnedStaticFix(checks, alloc, .env, .warn, detail, "set FX_GATEWAY_BASE_URL to a loopback http:// address with a port, or unset it");
            continue;
        }
        // fx refuses to start with such a value, so it fails the check.
        if (diagnostic.refusedEnvOverride()) |override| {
            const detail = try alloc.dupe(u8, override.rule());
            try appendCheckPrintedFix(checks, alloc, .env, .fail, detail, "fix or unset {s}, then " ++ Area.again(.config), .{override.variable()});
            continue;
        }
        const file = config_runtime.diagnosticFile(diagnostic.layer);
        const rejected = diagnostic.ignoresFile();
        var detail_writer: std.Io.Writer.Allocating = .init(alloc);
        defer detail_writer.deinit();
        try config_runtime.writeDiagnosticLine(&detail_writer.writer, diagnostic);
        const detail = try detail_writer.toOwnedSlice();
        if (rejected) {
            try appendCheckPrintedFix(checks, alloc, .config, .fail, detail, "fix or remove {s}, then " ++ Area.again(.config), .{file});
        } else {
            const fix = blk: {
                errdefer alloc.free(detail);
                break :blk try configWarningFix(alloc, diagnostic, file);
            };
            try appendCheckOwnedFix(checks, alloc, .config, .warn, detail, fix);
        }
    }
}

/// What to change for a diagnostic that leaves its settings file in use.
fn configWarningFix(alloc: Allocator, diagnostic: config_runtime.ConfigDiagnostic, file: []const u8) ![]u8 {
    return switch (diagnostic.cause) {
        .invalid_additional_directories => fmt_rt.allocPrint(alloc, "fix additional_directories in {s}", .{file}),
        .ignored_project_user_only_setting => fmt_rt.allocPrint(alloc, "move {s} from .fx.json to {s}", .{ diagnostic.setting_key orelse "that setting", profile_paths.displayText("~/.fx/settings.json") }),
        .legacy_workspace_preferences => fmt_rt.allocPrint(alloc, "move these preferences out of workspaces in {s}", .{file}),
        .manual_backup_available => if (diagnostic.recovery_path) |path| blk: {
            const quoted = try command_lex.quoteWord(alloc, path);
            defer alloc.free(quoted);
            break :blk fmt_rt.allocPrint(alloc, "to go back to the last good settings, copy {s} to {s}", .{ quoted, file });
        } else fmt_rt.allocPrint(alloc, "fix or remove {s}, then " ++ Area.again(.config), .{file}),
        .private_state_permissions_tightened => fmt_rt.allocPrint(alloc, "check {s} if you did not write it yourself", .{file}),
        .reserved_provider_id => fmt_rt.allocPrint(alloc, "rename or remove the reserved connection in {s}", .{file}),
        .older_tool_placement_words => fmt_rt.allocPrint(alloc, "change toolbox to on_demand and direct to always in {s}, or run fx config set tool_placement.<tool> <word>", .{file}),
        else => fmt_rt.allocPrint(alloc, "fix or remove {s}, then " ++ Area.again(.config), .{file}),
    };
}

/// Warns about each key fx doesn't know in the profile and project settings
/// files, with the closest known key. Startup ignores these keys silently.
fn appendUnknownSettingChecks(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    paths: config_runtime.Paths,
) !void {
    if (paths.user_settings) |path| try appendUnknownSettingChecksFor(checks, alloc, path, profile_paths.displayText("~/.fx/settings.json"), .profile);
    try appendUnknownSettingChecksFor(checks, alloc, paths.workspace_settings, ".fx.json", .project);
}

fn appendUnknownSettingChecksFor(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    path: []const u8,
    display_path: []const u8,
    file: settings_keys.File,
) !void {
    // An unreadable or malformed file is already reported by the config check.
    const loaded = config_runtime.readSettingsFileJson(alloc, path) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    var parsed = loaded orelse return;
    defer parsed.deinit();
    const unknown = try settings_keys.findUnknown(alloc, parsed.value, file);
    defer alloc.free(unknown);
    for (unknown) |key| {
        try appendCheckPrintedFix(checks, alloc, .config, .warn, try settings_messages.formatUnknownSetting(alloc, key, display_path), "rename or remove that key in {s}", .{display_path});
    }
    // An older name keeps working forever, so it is a note, not a warning.
    const older = try settings_keys.findOlderNames(alloc, parsed.value, file);
    defer alloc.free(older);
    for (older) |entry| {
        try appendCheckOwned(checks, alloc, .config, .ok, try settings_messages.formatOlderName(alloc, entry, display_path));
        try appendBadOlderSwitches(checks, alloc, entry, display_path);
    }
    if (parsed.value != .object) return;
    try appendOldYolo(checks, alloc, parsed.value.object, null, display_path);
    if (file != .profile) return;
    const workspaces = parsed.value.object.get("workspaces") orelse return;
    if (workspaces != .object) return;
    var iterator = workspaces.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* == .object) try appendOldYolo(checks, alloc, entry.value_ptr.object, entry.key_ptr.*, display_path);
    }
}

/// Warns about each switch of a group saved under its older name that fx
/// ignores because it isn't true or false. A child the current group sets is
/// not reported: the current value wins, and the next save drops the older one.
fn appendBadOlderSwitches(checks: *std.ArrayList(Check), alloc: Allocator, entry: settings_keys.OlderName, display_path: []const u8) !void {
    if (entry.value != .object) return;
    const key = settings_keys.find(entry.older).?;
    var children = entry.value.object.iterator();
    while (children.next()) |child| {
        const name = child.key_ptr.*;
        if (entry.shadow) |shadow| {
            if (shadow.contains(name)) continue;
        }
        if (!settings_keys.badOlderSwitch(key, name, child.value_ptr.*)) continue;
        // The name is one of the key's listed children, so it is safe to print.
        try appendCheckPrintedFix(checks, alloc, .config, .warn, try settings_messages.formatBadOlderSwitch(alloc, entry, name, child.value_ptr.*, display_path), "set {s}.{s} to true or false in {s}", .{ entry.current, name, display_path });
    }
}

/// Warns about a saved `permission_mode: "yolo"`, the older name for
/// `full-access`.
fn appendOldYolo(checks: *std.ArrayList(Check), alloc: Allocator, object: std.json.ObjectMap, workspace: ?[]const u8, display_path: []const u8) !void {
    const mode = object.get("permission_mode") orelse return;
    if (mode != .string or !std.mem.eql(u8, mode.string, "yolo")) return;
    try appendCheckPrintedFix(checks, alloc, .config, .warn, try settings_messages.formatOldYolo(alloc, workspace, display_path), "set permission_mode to full-access in {s}", .{display_path});
}

fn appendConfigCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    paths: config_runtime.Paths,
    diagnostics: []const config_runtime.ConfigDiagnostic,
) !void {
    const user_present = if (paths.user_settings) |path| try fileExists(path) else false;
    const repo_present = try fileExists(paths.workspace_settings);
    if (!user_present and !repo_present) {
        try appendCheck(checks, alloc, .config, .ok, "no config files; fx uses its defaults and env overrides");
        return;
    }
    const user_exists = user_present and !configLayerRejected(diagnostics, .user);
    const repo_exists = repo_present and !configLayerRejected(diagnostics, .project);
    // A file that exists but is ignored gets its own fail line.
    if (!user_exists and !repo_exists) return;

    const detail = try formatConfigPresence(alloc, user_exists, repo_exists);
    try appendCheckOwned(checks, alloc, .config, .ok, detail);
}

fn configLayerRejected(
    diagnostics: []const config_runtime.ConfigDiagnostic,
    layer: config_runtime.ConfigLayer,
) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.layer == layer and diagnostic.ignoresFile()) return true;
    }
    return false;
}

/// The command that signs in to `provider`.
pub fn loginCommand(provider: model_provider.ProviderId) []const u8 {
    return switch (provider) {
        .gateway => "fx login",
        .codex => "fx login codex",
        .grok => "fx login grok",
        .google => credentials.google_login_options,
        .configured => profile_paths.displayText(if (comptime experiment_build.included)
            "check the connection's auth in ~/.fx/settings.json or its mod"
        else
            "check the connection's auth in ~/.fx/settings.json"),
    };
}

/// The fix for a connection whose definition is known: its mod when a mod
/// provides it, else settings.json. Caller owns the text.
fn connectionAuthFix(alloc: Allocator, definition: *const configured_provider.Definition) ![]u8 {
    if (comptime experiment_build.included) {
        if (definition.mod_name) |mod| return fmt_rt.allocPrint(alloc, "check the connection's auth in mod {s}", .{mod});
    }
    return alloc.dupe(u8, profile_paths.displayText("check the connection's auth in ~/.fx/settings.json"));
}

fn appendAuthCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    auth: auth_runtime.StatusSnapshot,
    provider: model_provider.ProviderId,
    providers: ?*const configured_provider.Registry,
) !void {
    if (auth.active_source == .host_managed) {
        try checks.append(alloc, .{
            .name = .auth,
            .status = .ok,
            .detail = auth_service.diagnosticsAuthLabel(true, auth.activeSourceLabel()),
        });
        return;
    }
    if (provider == .configured) {
        if (providers) |registry| {
            if (registry.get(provider.label())) |definition| {
                try appendConfiguredAuthCheck(checks, alloc, auth, definition);
                return;
            }
        }
    }
    if (auth.missingHelp(.cli)) |help| {
        const fix = if (provider == .gateway and gateway_endpoint.isSet())
            profile_paths.displayText("check gateway_endpoint in ~/.fx/settings.json and its key file")
        else
            loginCommand(provider);
        try checks.append(alloc, .{ .name = .auth, .status = .fail, .detail = help, .fix = fix });
        return;
    }

    const detail = try auth.formatDoctorDetail(alloc);
    if (auth.expired) {
        errdefer alloc.free(detail);
        try checks.append(alloc, .{ .name = .auth, .status = .warn, .detail = detail, .owned_detail = detail, .fix = loginCommand(provider) });
        return;
    }
    try appendCheckOwned(checks, alloc, .auth, .ok, detail);
}

fn appendConfiguredAuthCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    auth: auth_runtime.StatusSnapshot,
    definition: *const configured_provider.Definition,
) !void {
    switch (definition.auth) {
        .none => {
            const detail = try fmt_rt.allocPrint(alloc, "connection {s} uses auth type none", .{definition.id});
            try appendCheckOwned(checks, alloc, .auth, .ok, detail);
        },
        .bearer, .bearer_file => |env| {
            if (try auth.missingHelpFor(alloc, .cli, definition)) |help| {
                errdefer alloc.free(help);
                const fix = try connectionAuthFix(alloc, definition);
                errdefer alloc.free(fix);
                try checks.append(alloc, .{ .name = .auth, .status = .fail, .detail = help, .owned_detail = help, .fix = fix, .owned_fix = fix });
                return;
            }
            const detail = try fmt_rt.allocPrint(alloc, "connection {s} uses auth type bearer ({s})", .{ definition.id, env });
            try appendCheckOwned(checks, alloc, .auth, .ok, detail);
        },
        .command => |argv| {
            const max_program_display_bytes: usize = 128;
            const max_resolved_display_bytes: usize = 256;
            const program = argv[0];
            const safe_program = text_utils.utf8PrefixByBytes(program, max_program_display_bytes);
            const shown_program = (try text_utils.encodeTerminalSafe(alloc, safe_program, std.math.maxInt(usize))).bytes;
            defer alloc.free(shown_program);
            if (try resolveCommandProgram(alloc, program)) |resolved| {
                defer alloc.free(resolved);
                const safe_resolved = text_utils.utf8PrefixByBytes(resolved, max_resolved_display_bytes);
                const detail = if (std.Io.Dir.path.isAbsolute(program))
                    try fmt_rt.allocPrint(alloc, "connection {s} uses auth type command ({s}, executable)", .{ definition.id, shown_program })
                else blk: {
                    const shown_resolved = (try text_utils.encodeTerminalSafe(alloc, safe_resolved, std.math.maxInt(usize))).bytes;
                    defer alloc.free(shown_resolved);
                    break :blk try fmt_rt.allocPrint(alloc, "connection {s} uses auth type command ({s}, resolved to {s})", .{ definition.id, shown_program, shown_resolved });
                };
                try appendCheckOwned(checks, alloc, .auth, .ok, detail);
            } else {
                const detail = try fmt_rt.allocPrint(alloc, "connection {s} uses auth type command ({s}, not found or not executable)", .{ definition.id, shown_program });
                if (comptime experiment_build.included) {
                    if (definition.mod_name) |mod| {
                        try appendCheckPrintedFix(checks, alloc, .auth, .fail, detail, "check providers.{s}.auth.command in mod {s} or PATH", .{ definition.id, mod });
                        return;
                    }
                }
                try appendCheckPrintedFix(checks, alloc, .auth, .fail, detail, "check providers.{s}.auth.command in {s} or PATH", .{
                    definition.id,
                    profile_paths.displayText("~/.fx/settings.json"),
                });
            }
        },
    }
}

fn resolveCommandProgram(alloc: Allocator, program: []const u8) !?[]u8 {
    if (program.len == 0) return null;
    if (std.Io.Dir.path.isAbsolute(program)) {
        if (executableFile(program)) return try alloc.dupe(u8, program);
        return null;
    }
    const path_env = io_mod.getenv("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path_env, std.Io.Dir.path.delimiter);
    while (it.next()) |dir| {
        if (dir.len == 0 or !std.Io.Dir.path.isAbsolute(dir)) continue;
        const candidate = try std.Io.Dir.path.join(alloc, &.{ dir, program });
        if (executableFile(candidate)) return candidate;
        alloc.free(candidate);
    }
    return null;
}

fn executableFile(path: []const u8) bool {
    if (!std.Io.Dir.path.isAbsolute(path)) return false;
    const stat = io_mod.statFile(std.Io.Dir.cwd(), path, .{}) catch return false;
    if (stat.kind != .file) return false;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{ .execute = true }) catch return false;
    return true;
}

/// Fills the header's model, permission mode, and step limit, which every
/// report shows, and adds the startup line to `checks` when it is given.
fn appendResolvedStartupCheck(
    snapshot: *Snapshot,
    checks_or_null: ?*std.ArrayList(Check),
    alloc: Allocator,
    selection: config_runtime.ModelSelectionError!model_provider.ProviderSelection,
    settings: config_runtime.StartupStatusSettings,
    default_agent_step_limit: usize,
) !void {
    snapshot.permission_mode = config_runtime.resolvePermissionMode(settings.permission_mode);
    snapshot.agent_step_limit = try resolveAgentStepLimit(default_agent_step_limit, settings.max_agent_steps);
    if (snapshot.owned_model) |model| alloc.free(model);
    snapshot.owned_model = null;
    const selected = selection catch |err| {
        // Startup refuses this provider, so no model would run.
        snapshot.model = "";
        const fix: []const u8 = switch (err) {
            error.CodexModelNotSelected => "fx provider codex",
            error.GrokModelNotSelected => "fx provider grok",
            error.ConfiguredModelNotSelected => profile_paths.displayText("save a model under \"models\" in ~/.fx/settings.json"),
        };
        const checks = checks_or_null orelse return;
        try checks.append(alloc, .{ .name = .startup, .status = .fail, .detail = config_runtime.modelNotSelectedMessage(err) orelse "no model is selected", .fix = fix });
        return;
    };
    const model = try alloc.dupe(u8, config_runtime.modelEnvOverride() orelse selected.model);
    snapshot.model = model;
    snapshot.owned_model = model;
    const checks = checks_or_null orelse return;

    const detail = if (snapshot.agent_step_limit == 0)
        try fmt_rt.allocPrint(alloc, "fx starts with model {s}, permission mode {s}, and no step limit", .{ snapshot.model, permissionModeLabel(snapshot.permission_mode) })
    else
        try fmt_rt.allocPrint(alloc, "fx starts with model {s}, permission mode {s}, and a limit of {d} step{s}", .{
            snapshot.model,
            permissionModeLabel(snapshot.permission_mode),
            snapshot.agent_step_limit,
            if (snapshot.agent_step_limit == 1) "" else "s",
        });
    try appendCheckOwned(checks, alloc, .startup, .ok, detail);
}

fn appendConfigLoadFailureCheck(checks: *std.ArrayList(Check), alloc: Allocator, name: CheckName, prefix: []const u8, err: anyerror) !void {
    const detail = try formatConfigLoadFailure(alloc, prefix, err);
    try appendCheckOwnedStaticFix(checks, alloc, name, .fail, detail, profile_paths.displayText("check that ~/.fx/settings.json and .fx.json can be read, then " ++ Area.again(.config)));
}

fn formatConfigLoadFailure(alloc: Allocator, prefix: []const u8, err: anyerror) ![]u8 {
    if (try config_runtime.configuredProviderMessage(alloc, err)) |message| {
        defer alloc.free(message);
        return fmt_rt.allocPrint(alloc, "{s}: {s}", .{ prefix, message });
    }
    return alloc.print("{s}: {f}", .{ prefix, error_words.of(err) });
}

/// How `appendStateChecks` checks the saved sessions.
pub const StateOptions = struct {
    orphans: session_adapter.OrphanSweep = .count,
    /// `fx doctor sessions` uses `exists`; with `--deep` it reads and hashes
    /// every blob.
    blobs: @FieldType(session_adapter.DoctorOptions, "blobs") = .hash,
    stop: @FieldType(session_adapter.DoctorOptions, "stop") = null,
    halt: @FieldType(session_adapter.DoctorOptions, "halt") = null,
    progress: @FieldType(session_adapter.DoctorOptions, "progress") = null,
    /// The limit `stop` enforces, in milliseconds, for the report; null when
    /// there is none.
    limit_ms: ?i64 = null,
};

/// Reports damaged sessions, and counts side folders whose session is gone
/// or removes them, as `options.orphans` says (D36). Rebuilds nothing.
/// `collect` leaves these checks out, so `fx doctor` can run them while it
/// waits on the network checks.
pub fn appendStateChecks(checks: *std.ArrayList(Check), alloc: Allocator, options: StateOptions) !void {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        const status: CheckStatus = if (err == error.HomeNotSet) .warn else .fail;
        try appendStateFailure(checks, alloc, status, err);
        return;
    };
    defer store.deinit(alloc);
    var report = session_adapter.doctorWith(&store, alloc, .{
        .limit = doctor_areas.sessions_checked_max,
        .now_ms = io_mod.milliTimestamp(),
        .orphans = options.orphans,
        .blobs = options.blobs,
        .stop = options.stop,
        .halt = options.halt,
        .progress = options.progress,
    }) catch |err| {
        try appendStateFailure(checks, alloc, .fail, err);
        return;
    };
    defer report.deinit(alloc);
    try appendCheck(checks, alloc, .state, .ok, "sessions ready");
    for (report.damaged.items) |id| try appendDamagedSessionCheck(checks, alloc, id);
    for (report.stuck.items) |stuck| try appendStuckCheck(checks, alloc, stuck);
    for (report.kept_children) |kept| {
        const detail = try fmt_rt.allocPrint(alloc, "session {s}, a subagent an older fx saved, is kept as it is: {s}", .{ kept.id, kept.reason });
        try appendCheckOwned(checks, alloc, .session, .ok, detail);
    }
    if (report.unfinished > 0) {
        const detail = if (options.limit_ms) |limit_ms|
            try fmt_rt.allocPrint(alloc, "{d} of {d} session(s) were not checked to the end in doctor's {d} s limit; " ++ Area.command(.sessions) ++ " --deep checks them all", .{ report.unfinished, report.checked + report.unfinished, @divCeil(limit_ms, 1000) })
        else
            try fmt_rt.allocPrint(alloc, "{d} session(s) were not checked to the end", .{report.unfinished});
        try appendCheckOwned(checks, alloc, .sessions, .ok, detail);
    }
    if (report.v1_incomplete) {
        const detail = if (options.limit_ms) |limit_ms|
            try fmt_rt.allocPrint(alloc, "sessions saved by an older fx were not all read in doctor's {d} s limit; " ++ Area.command(.sessions) ++ " --deep reads them all", .{@divCeil(limit_ms, 1000)})
        else
            try alloc.dupe(u8, "sessions saved by an older fx were not all read");
        try appendCheckOwned(checks, alloc, .sessions, .ok, detail);
    }
    // The limit covers v1's unconverted sessions too (D73).
    if (report.checked + report.unfinished < report.sessions + report.unconverted) try appendSessionDiagnosticsTruncatedCheck(checks, alloc, report.checked + report.unfinished);
    if (report.removable > 0) try appendRemovableFoldersCheck(checks, alloc, report.removable);
    if (report.removed > 0) {
        const detail = try fmt_rt.allocPrint(alloc, "removed {d} terminal or side folder(s) whose session is gone", .{report.removed});
        try appendCheckOwned(checks, alloc, .session, .ok, detail);
    }
    if (report.kept > 0) {
        const detail = try fmt_rt.allocPrint(alloc, "{d} terminal or side folder(s) whose session is gone could not be removed", .{report.kept});
        try appendCheckOwnedStaticFix(checks, alloc, .session, .warn, detail, profile_paths.displayText("check that you own the folders in ~/.fx/session-files and ~/.fx/terminal, then run " ++ Area.command(.sessions) ++ " --fix again"));
    }
    if (report.keeps_left_out > 0) {
        const detail = try keptFoldersDetail(alloc, report.keeps_left_out);
        try appendCheckOwned(checks, alloc, .sessions, .ok, detail);
    }
    const convertible = report.unconverted - report.stuck.items.len;
    if (convertible > 0) {
        const detail = try fmt_rt.allocPrint(alloc, "{d} session(s) saved by an older fx will be converted when first opened", .{convertible});
        try appendCheckOwned(checks, alloc, .sessions, .ok, detail);
    }
    try appendSessionsCountCheck(checks, alloc, report.sessions, report.latest orelse "", report.unconverted > 0);
}

fn keptFoldersDetail(alloc: Allocator, kept: usize) ![]u8 {
    return fmt_rt.allocPrint(alloc, "{d} earlier session folder(s) under {s}/sessions keep files their conversion left out", .{ kept, profile_paths.displayRoot() });
}

fn appendDamagedSessionCheck(checks: *std.ArrayList(Check), alloc: Allocator, id: []const u8) !void {
    const detail = try fmt_rt.allocPrint(alloc, "session {s} has a damaged log; `fx session recover {s}` copies its good turns", .{ id, id });
    try appendCheckPrintedFix(checks, alloc, .session, .warn, detail, "fx session recover {s}", .{id});
}

fn appendRemovableFoldersCheck(checks: *std.ArrayList(Check), alloc: Allocator, removable: usize) !void {
    const detail = try fmt_rt.allocPrint(alloc, "{d} old terminal or side folder(s) whose session is gone can be removed", .{removable});
    try appendCheckOwnedStaticFix(checks, alloc, .session, .warn, detail, Area.command(.sessions) ++ " --fix");
}

/// The sessions could not be inspected at all.
fn appendStateFailure(checks: *std.ArrayList(Check), alloc: Allocator, status: CheckStatus, err: anyerror) !void {
    const fix = switch (err) {
        error.HomeNotSet => "set HOME, then " ++ Area.again(.sessions),
        error.PrivateStatePermissionsUnsupported => profile_paths.displayText("make ~/.fx private with chmod -R go-rwx ~/.fx, then " ++ Area.again(.sessions)),
        else => profile_paths.displayText("check that you own ~/.fx and can read it, then " ++ Area.again(.sessions)),
    };
    try appendCheckOwnedStaticFix(checks, alloc, .state, status, try alloc.print("failed to inspect sessions: {f}", .{error_words.of(err)}), fix);
}

/// A session an older fx saved that can't be converted, with what
/// `fx session recover` copies of it (D73). Its v1 folder is kept.
fn appendStuckCheck(checks: *std.ArrayList(Check), alloc: Allocator, stuck: session_adapter.Doctor.Stuck) !void {
    if (stuck.recover == .nothing) {
        // The one problem with no fix: fx can copy nothing out of it.
        const detail = try fmt_rt.allocPrint(
            alloc,
            "session {s} saved by an older fx can't be converted: {s}; nothing in it can be copied, so it is kept as it is",
            .{ stuck.id, stuck.reason },
        );
        return appendCheckOwned(checks, alloc, .session, .warn, detail);
    }
    const detail = switch (stuck.recover) {
        .without_rules => try fmt_rt.allocPrint(
            alloc,
            "session {s} saved by an older fx can't be converted: {s}; `fx session recover {s}` copies its conversation without its saved permission rules",
            .{ stuck.id, stuck.reason, stuck.id },
        ),
        .good_turns => try fmt_rt.allocPrint(
            alloc,
            "session {s} saved by an older fx can't be converted: {s}; `fx session recover {s}` copies its good turns",
            .{ stuck.id, stuck.reason, stuck.id },
        ),
        .nothing => unreachable,
    };
    try appendCheckPrintedFix(checks, alloc, .session, .warn, detail, "fx session recover {s}", .{stuck.id});
}

fn appendSessionDiagnosticsTruncatedCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    inspected_count: usize,
) !void {
    const detail = try fmt_rt.allocPrint(
        alloc,
        "session diagnostics truncated after {d} session director{s} to keep doctor bounded",
        .{ inspected_count, if (inspected_count == 1) "y" else "ies" },
    );
    try appendCheckOwnedStaticFix(checks, alloc, .session, .warn, detail, "run fx session ID to check a session doctor did not reach");
}

fn appendSessionsCountCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    count: usize,
    latest_id: []const u8,
    older_saved: bool,
) !void {
    if (count == 0) {
        // Sessions only an older fx saved are not "no sessions" (D73).
        if (!older_saved) try appendCheck(checks, alloc, .sessions, .ok, "no saved sessions yet");
        return;
    }

    const detail = try fmt_rt.allocPrint(alloc, "{d} saved session(s); latest={s}", .{ count, latest_id });
    try appendCheckOwned(checks, alloc, .sessions, .ok, detail);
}

/// Returns whether the workspace is in a git repository.
fn appendGitCheck(checks: *std.ArrayList(Check), alloc: Allocator, workspace_root: []const u8) !bool {
    if (!try inGitRepository(alloc, workspace_root)) {
        try checks.append(alloc, .{ .name = .git, .status = .warn, .detail = "this folder is not in a git repository; fx pr and fx issue need one", .fix = "run git init here, or run fx in a repository" });
        return false;
    }
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    switch (try safe_git.prepare(arena_state.allocator(), workspace_root)) {
        .ready => try appendCheck(checks, alloc, .git, .ok, "git is installed and this folder is in a repository"),
        .refused => |reason| {
            const text: struct { []const u8, []const u8 } = switch (reason) {
                .git_missing => .{ "git was not found where fx looks for it, such as /usr/bin/git; fx pr and fx issue need it", "install git" },
                .git_version_unknown => .{ "fx could not read the version of git", "git --version" },
                .git_too_old => .{ "git is too old for fx", "update git" },
                .repo_config_unavailable => .{ "fx could not read this repository's git config", "git config --list --show-origin" },
                .unsupported_filter_name => .{ "this repository's git config names a filter fx cannot turn off, so fx does not run git here", "rename that filter in the repository's git config so its name has no =" },
                .repository_mismatch => .{ "git would use a different repository than the one fx read here", "check GIT_DIR and GIT_WORK_TREE" },
                .hook_config_unavailable => .{ "fx could not list the hooks your git config defines", "git config --get-regexp '^hook\\..*\\.command$'" },
                .unsupported_hook_name => .{ "your git config names a hook with = in its name, which fx cannot turn off", "rename that hook so its name has no =" },
                .timed_out => .{ "git did not answer fx's checks in time", Area.again(.git) },
                .cancelled => .{ "fx's git checks were cancelled", Area.again(.git) },
            };
            try checks.append(alloc, .{ .name = .git, .status = .warn, .detail = text[0], .fix = text[1] });
        },
    }
    return true;
}

/// Whether `workspace_root` or a folder above it has a `.git` file or folder.
fn inGitRepository(alloc: Allocator, workspace_root: []const u8) !bool {
    var dir: ?[]const u8 = workspace_root;
    while (dir) |current| : (dir = std.Io.Dir.path.dirname(current)) {
        if (try hasGitMetadata(alloc, current)) return true;
    }
    return false;
}

/// The running fx, and any other `fx` on PATH that a shell could run instead.
/// The running fx is named by where it is installed (`self_exe.installedPath`),
/// so an fx that an update replaced on disk is not another copy on PATH.
fn appendInstallCheck(checks: *std.ArrayList(Check), alloc: Allocator, version: []const u8, channel: []const u8) !void {
    const self_path = self_exe.installedPathAlloc(alloc) catch {
        try appendCheckOwnedStaticFix(checks, alloc, .install, .warn, try fmt_rt.allocPrint(alloc, "fx {s}; fx could not find its own binary", .{version}), "reinstall fx from https://fx.sh, then " ++ Area.again(.install));
        return;
    };
    defer alloc.free(self_path);
    try appendCheckOwned(checks, alloc, .install, .ok, try fmt_rt.allocPrint(alloc, "fx {s} at {s} ({s} channel)", .{ version, self_path, channel }));
    const self_real = io_mod.realpathAlloc(alloc, self_path) catch try alloc.dupe(u8, self_path);
    defer alloc.free(self_real);
    const path_env = io_mod.getenv("PATH") orelse return;
    var seen: std.ArrayList([]u8) = .empty;
    defer {
        for (seen.items) |item| alloc.free(item);
        seen.deinit(alloc);
    }
    var it = std.mem.splitScalar(u8, path_env, std.Io.Dir.path.delimiter);
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        const candidate = try std.Io.Dir.path.join(alloc, &.{ entry, "fx" });
        defer alloc.free(candidate);
        if (!pathExists(candidate)) continue;
        const real = io_mod.realpathAlloc(alloc, candidate) catch continue;
        try noteOtherFx(checks, alloc, &seen, self_real, candidate, real);
    }
}

/// Notes the fx at `candidate`, which resolves to `real`, unless that is the running fx (`self_real`) or one already
/// noted. Takes `real`: it is freed, or kept in `seen`, which the caller frees.
fn noteOtherFx(checks: *std.ArrayList(Check), alloc: Allocator, seen: *std.ArrayList([]u8), self_real: []const u8, candidate: []const u8, real: []u8) !void {
    var known = std.mem.eql(u8, real, self_real);
    for (seen.items) |item| known = known or std.mem.eql(u8, item, real);
    if (known) {
        alloc.free(real);
        return;
    }
    seen.append(alloc, real) catch |err| {
        alloc.free(real);
        return err;
    };
    try appendOtherFxCheck(checks, alloc, candidate);
}

fn appendOtherFxCheck(checks: *std.ArrayList(Check), alloc: Allocator, candidate: []const u8) !void {
    try appendCheckOwnedStaticFix(
        checks,
        alloc,
        .install,
        .warn,
        try fmt_rt.allocPrint(alloc, "another fx at {s} is on PATH; a shell may run it instead of this one", .{candidate}),
        "remove the copy you do not use, so one fx is on PATH",
    );
}

/// Skill files that skill discovery skips, with their paths.
fn appendSkillChecks(checks: *std.ArrayList(Check), alloc: Allocator, workspace_root: []const u8, root_policy: skill_contract.RootPolicy) !void {
    var loaded = try skill_loading.loadSkills(alloc, workspace_root, root_policy);
    defer loaded.deinit(alloc);
    for (loaded.diagnostics) |diagnostic| try appendSkillDiagnosticCheck(checks, alloc, diagnostic);
    if (loaded.diagnostics.len == 0) try appendCheck(checks, alloc, .skills, .ok, "every skill file loads");
}

/// The warning for one skill file that discovery skips. Its fix is fixed text, so only the detail is allocated.
fn appendSkillDiagnosticCheck(checks: *std.ArrayList(Check), alloc: Allocator, diagnostic: skill_runtime.SkillDiagnostic) !void {
    const why: struct { []const u8, []const u8 } = switch (diagnostic.scope) {
        .root => .{ "could not be read, so some skills may be missing", "fix access to that folder" },
        .candidate => switch (diagnostic.cause) {
            .invalid_metadata => .{ "was skipped: its SKILL.md frontmatter is invalid", "use one safe name and a short description in its frontmatter" },
            .linked_candidate_unavailable => .{ "was skipped: its link does not lead to a readable folder", "repair or remove the link" },
            .link_not_followed => .{ "was skipped: it is a link, and fx follows no links in this folder", "move the skill folder here, or link it from ~/.agents/skills instead" },
            .unreadable => .{ "was skipped: SKILL.md cannot be read", "fix the file type or permissions of SKILL.md" },
            .oversized => .{ "was skipped: its frontmatter is too large", "shorten its name and description" },
        },
    };
    const place = try skillDiagnosticPlace(alloc, diagnostic);
    defer alloc.free(place);
    try appendCheckOwnedStaticFix(checks, alloc, .skills, .warn, try fmt_rt.allocPrint(alloc, "{s} {s}", .{ place, why[0] }), why[1]);
}

/// The place a skill diagnostic names. A mod's skill names its mod, so the
/// person knows which install to fix. The caller owns the result.
fn skillDiagnosticPlace(alloc: Allocator, diagnostic: skill_runtime.SkillDiagnostic) ![]u8 {
    if (comptime experiment_build.included) {
        if (diagnostic.source == .mod) {
            if (skill_runtime.modNameOfVersionPath(diagnostic.path)) |name| {
                return fmt_rt.allocPrint(alloc, "mod {s}: {s}", .{ name, diagnostic.path });
            }
        }
    }
    return alloc.dupe(u8, diagnostic.path);
}

/// Broken theme files, and profile, theme, and MCP server names that two or
/// more enabled mods define, for the areas in `areas`.
fn appendModAssetChecks(checks: *std.ArrayList(Check), alloc: Allocator, home_fx_dir: ?[]const u8, areas: Selection) !void {
    if (comptime build_options.libfx) return;
    // While mods are off, only the user's own theme files are checked.
    const mods_on = if (comptime experiment_build.included) experiments.on(.mods) else false;
    const fx_dir = home_fx_dir orelse {
        // With no profile folder there are no theme files to read, and the
        // area the person named still gets its line.
        if (areas.contains(.themes)) try appendCheckOwnedStaticFix(checks, alloc, .themes, .warn, try alloc.dupe(u8, "not checked: " ++ io_mod.no_home_dir_reason), "set HOME, then " ++ Area.again(.themes));
        return;
    };
    const user_themes = try std.Io.Dir.path.join(alloc, &.{ fx_dir, "themes" });
    defer alloc.free(user_themes);
    if (comptime !experiment_build.included) {
        if (areas.contains(.themes)) try appendThemeChecks(checks, alloc, user_themes, null);
        return;
    }
    const mods_dir = try std.Io.Dir.path.join(alloc, &.{ fx_dir, "mods" });
    defer alloc.free(mods_dir);
    const home_agents = if (io_mod.homeDir()) |h| try profile_paths.agentsDir(alloc, h) else null;
    defer if (home_agents) |dir| alloc.free(dir);

    if (mods_on and areas.contains(.config)) {
        const profile_clashes = try profiles.findModClashesIn(alloc, home_agents, mods_dir);
        defer {
            for (profile_clashes) |*c| c.deinit(alloc);
            alloc.free(profile_clashes);
        }
        for (profile_clashes) |clash| {
            try appendModClashCheck(checks, alloc, .profiles, "profile", clash.name, clash.mods, "disable or remove one of those mods, or define the profile in ~/.fx/agents");
        }
    }

    if (areas.contains(.themes)) try appendThemeChecks(checks, alloc, user_themes, if (mods_on) mods_dir else null);

    if (!mods_on or !areas.contains(.mcp)) return;
    var profile_mcp: std.ArrayList(mcp_contract.McpServerConfig) = .empty;
    defer project_config.deinitConfigs(alloc, &profile_mcp);
    const mcp_path = try std.Io.Dir.path.join(alloc, &.{ fx_dir, "mcp.json" });
    defer alloc.free(mcp_path);
    if (config_file.read(alloc, mcp_path) catch null) |json_text| {
        defer alloc.free(json_text);
        var skipped: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
        defer {
            for (skipped.items) |*d| d.deinit(alloc);
            skipped.deinit(alloc);
        }
        profile_mcp = project_config.parseProfileServers(alloc, json_text, &skipped) catch .empty;
    }

    const mcp_clashes = try mods_mod.findModMcpClashes(alloc, mods_dir, profile_mcp.items);
    defer {
        for (mcp_clashes) |*c| c.deinit(alloc);
        alloc.free(mcp_clashes);
    }
    for (mcp_clashes) |clash| {
        try appendModClashCheck(checks, alloc, .mcp, "MCP server", clash.server, clash.mods, "disable or remove one of those mods, or define the server in ~/.fx/mcp.json");
    }
}

/// The theme files /theme cannot use, or one line that says they all load.
fn appendThemeChecks(checks: *std.ArrayList(Check), alloc: Allocator, user_themes: []const u8, mods_dir: ?[]const u8) !void {
    const found = checks.items.len;
    // The list /theme reads, so doctor names the same broken files.
    var theme_list = try themes.scanIn(alloc, .{ .user = user_themes, .mods = mods_dir });
    defer theme_list.deinit();
    for (theme_list.clashes) |clash| {
        try appendModClashCheck(checks, alloc, .themes, "theme", clash.name, clash.mods, "disable or remove one of those mods, or place the theme in ~/.fx/themes");
    }
    for (theme_list.entries) |*entry| {
        var broken = themes.brokenOf(entry) orelse {
            if (entry.kind == .file) try appendIgnoredThemeKeysCheck(checks, alloc, user_themes, entry.name);
            continue;
        };
        if (broken.problem == .in_two_mods) continue;
        var detail: std.Io.Writer.Allocating = .init(alloc);
        errdefer detail.deinit();
        try themes.writeBroken(&detail.writer, &broken);
        try detail.writer.writeAll(", so /theme can't use it");
        try appendCheckPrintedFix(checks, alloc, .themes, .warn, try detail.toOwnedSlice(), "fx theme check {s} says where; fix the file, or remove it", .{entry.name});
    }
    if (checks.items.len == found) try appendCheck(checks, alloc, .themes, .ok, "every theme file loads");
}

/// One warning for a name that two or more mods define. `kind` starts its sentence and `fix` is not allocated.
noinline fn appendModClashCheck(checks: *std.ArrayList(Check), alloc: Allocator, name: CheckName, kind: []const u8, subject: []const u8, mods: []const []const u8, fix: []const u8) !void {
    const mod_list = try joinNames(alloc, mods);
    defer alloc.free(mod_list);
    try appendCheckOwnedStaticFix(checks, alloc, name, .warn, try fmt_rt.allocPrint(alloc, "{s} '{s}' is defined by multiple mods ({s}), so neither loads", .{ kind, subject, mod_list }), fix);
}

fn joinNames(alloc: Allocator, items: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (items, 0..) |item, idx| {
        if (idx > 0) try out.writer.writeAll(", ");
        try out.writer.writeAll(item);
    }
    return try out.toOwnedSlice();
}

fn resolveAgentStepLimit(fallback: usize, configured: ?usize) !usize {
    return config_runtime.resolveMaxAgentSteps(configured, fallback);
}

fn appendCheck(checks: *std.ArrayList(Check), alloc: Allocator, name: CheckName, status: CheckStatus, detail: []const u8) !void {
    try checks.append(alloc, .{
        .name = name,
        .status = status,
        .detail = detail,
    });
}

/// Appends a check that owns its detail and its fix, if it has one. Both are
/// freed when the append fails.
pub fn appendCheckOwnedFix(checks: *std.ArrayList(Check), alloc: Allocator, name: CheckName, status: CheckStatus, detail: []u8, fix: ?[]u8) !void {
    errdefer alloc.free(detail);
    errdefer if (fix) |owned| alloc.free(owned);
    try checks.append(alloc, .{
        .name = name,
        .status = status,
        .detail = detail,
        .owned_detail = detail,
        .fix = fix,
        .owned_fix = fix,
    });
}

/// Like `appendCheckOwnedFix`, for a fix that is not allocated.
pub fn appendCheckOwnedStaticFix(checks: *std.ArrayList(Check), alloc: Allocator, name: CheckName, status: CheckStatus, detail: []u8, fix: []const u8) !void {
    errdefer alloc.free(detail);
    try checks.append(alloc, .{ .name = name, .status = status, .detail = detail, .owned_detail = detail, .fix = fix });
}

/// Like `appendCheckOwnedFix`, for a fix written from `fmt`. `detail` is freed when the fix can't be allocated either.
/// Warns about a theme file in `themes_dir` that loads but holds keys fx
/// ignores, such as a misspelled slot.
fn appendIgnoredThemeKeysCheck(checks: *std.ArrayList(Check), alloc: Allocator, themes_dir: []const u8, name: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try arena.print("{s}/{s}.json", .{ themes_dir, name });
    const checked = try themes.checkPath(arena, path);
    const ignored = checked.report.warningCount();
    if (ignored == 0) return;
    const detail = try fmt_rt.allocPrint(alloc, "{s}/themes/{s}.json has {d} {s} fx ignores", .{ profile_paths.displayRoot(), name, ignored, if (ignored == 1) "key" else "keys" });
    try appendCheckPrintedFix(checks, alloc, .themes, .warn, detail, "fx theme check {s} names them", .{name});
}

inline fn appendCheckPrintedFix(checks: *std.ArrayList(Check), alloc: Allocator, name: CheckName, status: CheckStatus, detail: []u8, comptime fmt: []const u8, args: anytype) !void {
    const fix = fmt_rt.allocPrint(alloc, fmt, args) catch |err| {
        alloc.free(detail);
        return err;
    };
    try appendCheckOwnedFix(checks, alloc, name, status, detail, fix);
}

fn appendCheckOwned(checks: *std.ArrayList(Check), alloc: Allocator, name: CheckName, status: CheckStatus, detail: []u8) !void {
    errdefer alloc.free(detail);
    try checks.append(alloc, .{
        .name = name,
        .status = status,
        .detail = detail,
        .owned_detail = detail,
    });
}

/// What `remove_env_secrets` takes from the agent's commands, by name only.
fn appendEnvSecretsCheck(checks: *std.ArrayList(Check), alloc: Allocator, allowed: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environment = try io_mod.cloneEnvironMap(arena);
    const report = try env_secrets.report(arena, true, allowed, &environment);
    try appendCheckOwned(checks, alloc, .env_secrets, .ok, try envSecretsDetail(alloc, report));
}

/// The check's text: the names the agent's commands lose and the names
/// `env_allow` keeps. Never a value. The caller owns it.
fn envSecretsDetail(alloc: Allocator, report: env_secrets.Report) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("the agent's commands lose {d} variable{s} whose names look secret", .{ report.removed.len, if (report.removed.len == 1) "" else "s" });
    try writeNames(w, "removed", report.removed);
    try writeNames(w, "kept by env_allow", report.kept_by_you);
    return out.toOwnedSlice();
}

fn writeNames(w: *std.Io.Writer, label: []const u8, names: []const []const u8) !void {
    if (names.len == 0) return;
    try w.print("; {s}: ", .{label});
    for (names, 0..) |name, index| {
        if (index > 0) try w.writeAll(", ");
        try w.writeAll(name);
    }
}

test "the env secrets check names what the agent's commands lose and keep, and no value" {
    const alloc = std.testing.allocator;
    const detail = try envSecretsDetail(alloc, .{ .on = true, .removed = &.{ "NPM_TOKEN", "OPENAI_API_KEY" }, .kept_by_you = &.{"GH_TOKEN"} });
    defer alloc.free(detail);
    try std.testing.expectEqualStrings("the agent's commands lose 2 variables whose names look secret; removed: NPM_TOKEN, OPENAI_API_KEY; kept by env_allow: GH_TOKEN", detail);
    const none = try envSecretsDetail(alloc, .{ .on = true });
    defer alloc.free(none);
    try std.testing.expectEqualStrings("the agent's commands lose 0 variables whose names look secret", none);
}

/// The model and effort rule the Fast Talker of live steering uses on the
/// provider fx starts with, and each bad `fast_talker` value. It reads no
/// catalog, so it names the rule, not the level.
fn appendFastTalkerCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    settings: *const fast_talker.Settings,
    provider: model_provider.ProviderId,
    main_model: []const u8,
) !void {
    const detail = try fastTalkerDetail(alloc, settings, provider, main_model);
    const problems = settings.problems.items.len > 0 or settings.entryFor(provider).model == .invalid;
    if (!problems) return appendCheckOwned(checks, alloc, .fast_talker, .ok, detail);
    try appendCheckOwnedStaticFix(checks, alloc, .fast_talker, .warn, detail, profile_paths.displayText("fix fast_talker in ~/.fx/settings.json, then restart fx"));
}

/// The check's text. The caller owns it.
fn fastTalkerDetail(
    alloc: Allocator,
    settings: *const fast_talker.Settings,
    provider: model_provider.ProviderId,
    main_model: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    const name = text_utils.terminalSafe(provider.label());
    const entry = settings.entryFor(provider);
    switch (entry.model) {
        .invalid => try w.print("live steering on {f} sends each steer to the main agent: fast_talker.{f} names no model id", .{ name, name }),
        .main => try w.print("live steering on {f} answers with the main model, {f}, ", .{ name, text_utils.terminalSafe(main_model) }),
        .id => |id| try w.print("live steering on {f} answers with {f}, from fast_talker.{f}.model, ", .{ name, text_utils.terminalSafe(id), name }),
    }
    if (entry.model != .invalid) switch (entry.effort) {
        .lowest, .invalid => try w.writeAll("at the lowest effort it lists"),
        .named => |named| if (named.isDefault())
            try w.print("at the provider's default effort, from fast_talker.{f}.effort", .{name})
        else
            try w.print("at effort {s} when the model lists it, from fast_talker.{f}.effort", .{ named.label(), name }),
    };
    for (settings.problems.items) |problem| {
        try w.print("; {f} is {s}", .{ text_utils.terminalSafe(problem.path), problem.what.phrase() });
    }
    if (settings.more_problems > 0) try w.print("; {d} more problems", .{settings.more_problems});
    return out.toOwnedSlice();
}

test "the fast_talker check names the model and effort rule of the provider fx starts with" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"codex":{"model":"gpt-5.4-mini","effort":"low"},"google":{"effort":"auto"},"grok":{"model":""},"local":{"effort":"lo w"}}
    , .{});
    defer parsed.deinit();
    var settings = try fast_talker.parse(alloc, parsed.value);
    defer settings.deinit(alloc);
    const Case = struct { provider: model_provider.ProviderId, want: []const u8 };
    const problems = "; fast_talker.grok.model is not a model id; fast_talker.local.effort is not an effort name";
    const cases = [_]Case{
        .{ .provider = .gateway, .want = "live steering on gateway answers with the main model, main/model, at the lowest effort it lists" ++ problems },
        .{ .provider = .codex, .want = "live steering on codex answers with gpt-5.4-mini, from fast_talker.codex.model, at effort low when the model lists it, from fast_talker.codex.effort" ++ problems },
        .{ .provider = .google, .want = "live steering on google answers with the main model, main/model, at the provider's default effort, from fast_talker.google.effort" ++ problems },
        .{ .provider = .grok, .want = "live steering on grok sends each steer to the main agent: fast_talker.grok names no model id" ++ problems },
        .{ .provider = model_provider.parse("local").?, .want = "live steering on local answers with the main model, main/model, at the lowest effort it lists" ++ problems },
    };
    for (cases) |case| {
        const detail = try fastTalkerDetail(alloc, &settings, case.provider, "main/model");
        defer alloc.free(detail);
        try std.testing.expectEqualStrings(case.want, detail);
    }
}

const hook_list_hint = "Run fx hook list for details.";

/// The `hooks` check: ok when hooks are off, or when the hook files load with no problem and the
/// trust file is not refused. Otherwise it warns and names each problem. It never fails doctor.
fn appendHooksCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    enabled: bool,
    workspace_root: []const u8,
    summarize: HookSummaryFn,
) !void {
    if (!enabled) return appendCheck(checks, alloc, .hooks, .ok, "experimental.hooks is off, so no hook runs");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = io_mod.homeDir() orelse {
        return appendCheckOwnedStaticFix(checks, alloc, .hooks, .warn, try alloc.dupe(u8, "could not read the hook files: no home folder"), hook_list_hint);
    };
    const summary = summarize(arena, enabled, home, workspace_root) catch |err| {
        debug_trace.logf("hooks", "doctor did not read the hooks: {s}", .{@errorName(err)});
        const detail = try alloc.print("could not read the hook files: {f}", .{error_words.of(err)});
        return appendCheckOwnedStaticFix(checks, alloc, .hooks, .warn, detail, hook_list_hint);
    };
    if (!summary.trust_refused and summary.problems.len == 0) {
        const detail = if (summary.count == 0)
            try alloc.dupe(u8, "no hooks for this workspace")
        else if (summary.changed == 0)
            try fmt_rt.allocPrint(alloc, "{d} hook{s}: {d} trusted, {d} waiting for trust", .{
                summary.count,
                if (summary.count == 1) "" else "s",
                summary.trusted,
                summary.waiting,
            })
        else
            try fmt_rt.allocPrint(alloc, "{d} hook{s}: {d} trusted, {d} waiting for trust, {d} changed since trusted", .{
                summary.count,
                if (summary.count == 1) "" else "s",
                summary.trusted,
                summary.waiting,
                summary.changed,
            });
        return appendCheckOwned(checks, alloc, .hooks, .ok, detail);
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    if (summary.trust_refused) try out.writer.writeAll("the trust file was refused, so no hook runs");
    for (summary.problems) |problem| {
        if (out.written().len > 0) try out.writer.writeAll("; ");
        if (problem.where.len == 0) {
            try fmt_rt.print(&out.writer, "{s}: {s}", .{ problem.file, problem.message });
        } else {
            try fmt_rt.print(&out.writer, "{s} ({s}): {s}", .{ problem.file, problem.where, problem.message });
        }
    }
    return appendCheckOwnedStaticFix(checks, alloc, .hooks, .warn, try out.toOwnedSlice(), hook_list_hint);
}

fn appendMcpConfigCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    diagnostic: mcp_contract.ProfileConfigDiagnostic,
) !void {
    switch (diagnostic) {
        .clear => return,
        .warning => |warning| {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try fmt_rt.print(
                &out.writer,
                "{s}/mcp.json warning: {s}",
                .{ profile_paths.displayRoot(), @tagName(warning.cause) },
            );
            if (warning.key()) |key| try fmt_rt.print(&out.writer, " key={s}", .{key});
            try fmt_rt.print(
                &out.writer,
                " additional_matches={d}",
                .{warning.additional_matches},
            );
            const fix = switch (warning.cause) {
                .ignored_mcp_servers_alias, .suspicious_server_key => profile_paths.displayText("put each server under \"mcp\" in ~/.fx/mcp.json"),
                .suspicious_key_scan_indeterminate => profile_paths.displayText("check the keys in ~/.fx/mcp.json"),
            };
            try appendCheckOwnedStaticFix(checks, alloc, .mcp_config, .warn, try out.toOwnedSlice(), fix);
            return;
        },
        .failed => |err| {
            const detail = try alloc.print("failed to load {s}/mcp.json: {f}", .{ profile_paths.displayRoot(), error_words.of(err) });
            try appendCheckOwnedStaticFix(checks, alloc, .mcp_config, .fail, detail, profile_paths.displayText("fix or remove ~/.fx/mcp.json, then " ++ Area.again(.mcp)));
            return;
        },
    }
}

/// One failure for each issue the MCP config inspection found: a server of
/// `~/.fx/mcp.json` or of the project's `.mcp.json` that does not load
/// (`builtin_mcp.inspectLocalConfig`), which reads the profile as the runtime
/// does, so one bad entry never fails the file (`appendMcpConfigCheck`).
fn appendMcpIssueChecks(checks: *std.ArrayList(Check), alloc: Allocator, issues: []const mcp_health.ConfigurationIssue) !void {
    for (issues) |issue| {
        if (comptime experiment_build.included) {
            if (issue.mod_name) |mod_name| {
                try appendCheckPrintedFix(checks, alloc, .mcp_config, .fail, try alloc.dupe(u8, issue.message), "fix {s}/mods/{s}/mod.json, then " ++ Area.again(.mcp), .{ profile_paths.displayRoot(), mod_name });
                continue;
            }
        }
        const fix = if (issue.profile) profile_paths.displayText("fix ~/.fx/mcp.json, then " ++ Area.again(.mcp)) else "fix .mcp.json, then " ++ Area.again(.mcp);
        try appendCheckOwnedStaticFix(checks, alloc, .mcp_config, .fail, try alloc.dupe(u8, issue.message), fix);
    }
}

fn formatConfigPresence(alloc: Allocator, user_exists: bool, repo_exists: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("loaded config from ");
    var first = true;
    if (user_exists) {
        if (!first) try out.writer.writeAll(", ");
        first = false;
        try out.writer.writeAll(profile_paths.displayText("~/.fx/settings.json"));
    }
    if (repo_exists) {
        if (!first) try out.writer.writeAll(", ");
        try out.writer.writeAll(".fx.json");
    }
    return try out.toOwnedSlice();
}

fn fileExists(path: []const u8) !bool {
    if (comptime @import("builtin").target.os.tag != .windows) {
        return accessPath(path);
    }
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn hasGitMetadata(alloc: Allocator, workspace_root: []const u8) !bool {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const git_path = fmt_rt.bufPrint(&path_buf, "{s}" ++ std.Io.Dir.path.sep_str ++ ".git", .{workspace_root}) catch {
        const owned = try std.Io.Dir.path.join(alloc, &.{ workspace_root, ".git" });
        defer alloc.free(owned);
        return try fileExists(owned);
    };
    return try fileExists(git_path);
}

fn pathExists(path: []const u8) bool {
    if (comptime @import("builtin").target.os.tag != .windows) {
        return accessPath(path) catch false;
    }

    if (std.Io.Dir.path.isAbsolute(path)) {
        std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
        return true;
    }

    std.Io.Dir.cwd().access(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

fn accessPath(path: []const u8) !bool {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&path_buf, "{s}", .{path}, 0) catch return false;
    const rc = std.c.access(path_z.ptr, std.c.F_OK);
    if (rc == 0) return true;
    return switch (std.posix.errno(rc)) {
        .NOENT, .NOTDIR => false,
        .ACCES => false,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn permissionModeLabel(mode: types.PermissionMode) []const u8 {
    return switch (mode) {
        .ask => "ask",
        .auto => "auto",
        .yolo => "full access",
    };
}

test "the earlier session folders hint names the folder FX_HOME moves" {
    const alloc = std.testing.allocator;
    profile_paths.resetFxHomeForTest();
    const plain = try keptFoldersDetail(alloc, 2);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("2 earlier session folder(s) under ~/.fx/sessions keep files their conversion left out", plain);

    try profile_paths.useFxHome("/Users/example/fx-home", "/Users/example");
    defer profile_paths.resetFxHomeForTest();
    const moved = try keptFoldersDetail(alloc, 2);
    defer alloc.free(moved);
    try std.testing.expectEqualStrings("2 earlier session folder(s) under $FX_HOME/sessions keep files their conversion left out", moved);
}

test "a connection's sign-in fix names settings.json or its mod, by where the connection came from" {
    const alloc = std.testing.allocator;

    const settings_json = "{\"cmd_settings\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"command\",\"command\":[\"demo-missing-helper\"]}}}";
    var settings_parsed = try std.json.parseFromSlice(std.json.Value, alloc, settings_json, .{});
    defer settings_parsed.deinit();
    var settings_registry = try configured_provider.Registry.parse_located(alloc, settings_parsed.value, null);
    defer settings_registry.deinit(alloc);
    const settings_fix = try connectionFix(alloc, &settings_registry, "cmd_settings", .{});
    defer alloc.free(settings_fix);
    try std.testing.expectEqualStrings("check providers.cmd_settings.auth.command in ~/.fx/settings.json or PATH", settings_fix);
    const settings_provider = try model_provider.parse("cmd_settings").?.bind(settings_registry);
    try std.testing.expectEqualStrings("check the connection's auth in ~/.fx/settings.json or its mod", loginCommand(settings_provider));

    const mod_json = "{\"cmd_mod\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v2\",\"auth\":{\"type\":\"command\",\"command\":[\"demo-missing-helper\"]}},\"bearer_mod\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v3\",\"auth\":{\"type\":\"bearer\",\"env\":\"FX_TEST_DOCTOR_BEARER_UNSET\"}}}";
    var mod_parsed = try std.json.parseFromSlice(std.json.Value, alloc, mod_json, .{});
    defer mod_parsed.deinit();
    var mod_registry = try configured_provider.Registry.parse_located_for_mod(alloc, mod_parsed.value, null, .{ .name = "demo-kit", .dir = "/Users/example/mods/demo-kit" });
    defer mod_registry.deinit(alloc);
    const mod_command_fix = try connectionFix(alloc, &mod_registry, "cmd_mod", .{});
    defer alloc.free(mod_command_fix);
    try std.testing.expectEqualStrings("check providers.cmd_mod.auth.command in mod demo-kit or PATH", mod_command_fix);
    const mod_bearer_fix = try connectionFix(alloc, &mod_registry, "bearer_mod", .{});
    defer alloc.free(mod_bearer_fix);
    try std.testing.expectEqualStrings("check the connection's auth in mod demo-kit", mod_bearer_fix);
}

/// The fix doctor prints for connection `id`'s auth check, owned by the caller.
fn connectionFix(alloc: Allocator, registry: *const configured_provider.Registry, id: []const u8, auth: auth_runtime.StatusSnapshot) ![]u8 {
    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }
    const provider = try model_provider.parse(id).?.bind(registry.*);
    try appendAuthCheck(&checks, alloc, auth, provider, registry);
    return alloc.dupe(u8, checks.items[0].fix.?);
}

test "a connection's missing credential detail names its mod, or settings.json, by where the connection came from" {
    const alloc = std.testing.allocator;
    const auth: auth_runtime.StatusSnapshot = .{ .required_source = .configured };
    var mod_parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"vault_mod\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v2\",\"auth\":{\"type\":\"bearer\",\"env\":\"VAULT_TOKEN\"}}}", .{});
    defer mod_parsed.deinit();
    var mod_registry = try configured_provider.Registry.parse_located_for_mod(alloc, mod_parsed.value, null, .{ .name = "demo-kit", .dir = "/Users/example/mods/demo-kit" });
    defer mod_registry.deinit(alloc);
    var settings_parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"vault_settings\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"bearer\",\"env\":\"VAULT_TOKEN\"}}}", .{});
    defer settings_parsed.deinit();
    var settings_registry = try configured_provider.Registry.parse_located(alloc, settings_parsed.value, null);
    defer settings_registry.deinit(alloc);

    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }
    try appendAuthCheck(&checks, alloc, auth, try model_provider.parse("vault_mod").?.bind(mod_registry), &mod_registry);
    try appendAuthCheck(&checks, alloc, auth, try model_provider.parse("vault_settings").?.bind(settings_registry), &settings_registry);
    try std.testing.expectEqualStrings("The configured provider credential is unavailable. Check the connection's auth in mod demo-kit; no other provider was selected.", checks.items[0].detail);
    try std.testing.expectEqualStrings("The configured provider credential is unavailable. Check the connection's auth in ~/.fx/settings.json; no other provider was selected.", checks.items[1].detail);

    try profile_paths.useFxHome("/Users/example/fx-home", "/Users/example");
    defer profile_paths.resetFxHomeForTest();
    try appendAuthCheck(&checks, alloc, auth, try model_provider.parse("vault_settings").?.bind(settings_registry), &settings_registry);
    try std.testing.expectEqualStrings("The configured provider credential is unavailable. Check the connection's auth in $FX_HOME/settings.json; no other provider was selected.", checks.items[2].detail);
}

test "format config presence names existing layers" {
    const detail = try formatConfigPresence(std.testing.allocator, true, false);
    defer std.testing.allocator.free(detail);

    try std.testing.expectEqualStrings("loaded config from ~/.fx/settings.json", detail);
}

test "MCP config diagnostic maps only failures to one doctor check" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }

    try appendMcpConfigCheck(&checks, alloc, .clear);
    try std.testing.expectEqual(@as(usize, 0), checks.items.len);

    try appendMcpConfigCheck(
        &checks,
        alloc,
        .{ .failed = error.McpConfigInvalidJson },
    );
    try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    try std.testing.expectEqual(CheckName.mcp_config, checks.items[0].name);
    try std.testing.expectEqual(CheckStatus.fail, checks.items[0].status);
    try std.testing.expectEqualStrings(
        "failed to load ~/.fx/mcp.json: it is not valid JSON",
        checks.items[0].detail,
    );
}

test "config check handles user and workspace config files together" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeDoctorFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"permission_mode\":\"ask\"}");
    try writeDoctorFixtureFile(tmp.dir, "workspace/.fx.json", "{\"permission_mode\":\"auto\"}");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var paths = try config_runtime.discoverPathsFromHome(std.testing.allocator, home_root, workspace_root);
    defer paths.deinit(std.testing.allocator);

    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(std.testing.allocator);
        checks.deinit(std.testing.allocator);
    }

    try appendConfigCheck(&checks, std.testing.allocator, paths, &.{});

    try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    try std.testing.expectEqual(CheckStatus.ok, checks.items[0].status);
    try std.testing.expect(std.mem.find(u8, checks.items[0].detail, "~/.fx/settings.json") != null);
    try std.testing.expect(std.mem.find(u8, checks.items[0].detail, ".fx.json") != null);
}

test "config check does not claim rejected user settings loaded" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeDoctorFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"permission_mode\":\"ask\"}");
    try writeDoctorFixtureFile(tmp.dir, "workspace/.fx.json", "{\"permission_mode\":\"auto\"}");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var paths = try config_runtime.discoverPathsFromHome(std.testing.allocator, home_root, workspace_root);
    defer paths.deinit(std.testing.allocator);

    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(std.testing.allocator);
        checks.deinit(std.testing.allocator);
    }

    const diagnostics = [_]config_runtime.ConfigDiagnostic{
        .{
            .layer = .user,
            .cause = .private_state_permissions_unsupported,
        },
    };
    try appendConfigCheck(&checks, std.testing.allocator, paths, &diagnostics);

    try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    try std.testing.expectEqual(CheckStatus.ok, checks.items[0].status);
    try std.testing.expect(std.mem.find(u8, checks.items[0].detail, "~/.fx/settings.json") == null);
    try std.testing.expect(std.mem.find(u8, checks.items[0].detail, ".fx.json") != null);
}

test "session count check preserves empty and latest details" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }

    try appendSessionsCountCheck(&checks, alloc, 0, "", false);
    try appendSessionsCountCheck(&checks, alloc, 2, "session-2", false);
    // Sessions only an older fx saved are not "no sessions" (D73).
    try appendSessionsCountCheck(&checks, alloc, 0, "", true);

    try std.testing.expectEqual(@as(usize, 2), checks.items.len);
    try std.testing.expectEqual(CheckName.sessions, checks.items[0].name);
    try std.testing.expectEqual(CheckStatus.ok, checks.items[0].status);
    try std.testing.expectEqualStrings("no saved sessions yet", checks.items[0].detail);
    try std.testing.expectEqual(CheckName.sessions, checks.items[1].name);
    try std.testing.expectEqual(CheckStatus.ok, checks.items[1].status);
    try std.testing.expectEqualStrings("2 saved session(s); latest=session-2", checks.items[1].detail);
}

/// Runs the hooks check, with hooks on, in a workspace whose `.fx/hooks.json` is `hooks_text`.
/// The HOME folder is a temporary one, with no hook file of its own.
fn runHooksCheck(alloc: Allocator, hooks_text: []const u8) !std.ArrayList(Check) {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const hooks_file = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx", "hooks.json" });
    defer alloc.free(hooks_file);
    try io_mod.writeFileAtomic(alloc, hooks_file, hooks_text);

    var checks: std.ArrayList(Check) = .empty;
    errdefer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }
    try appendHooksCheck(&checks, alloc, true, workspace, hook_verbs.loadSummary);
    return checks;
}

test "doctor's hooks check is ok with hooks that load and have no problem" {
    const alloc = std.testing.allocator;
    var checks = try runHooksCheck(
        alloc,
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"true\",\"id\":\"guard\"}]}]}}",
    );
    defer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    try std.testing.expectEqual(CheckName.hooks, checks.items[0].name);
    try std.testing.expectEqual(CheckStatus.ok, checks.items[0].status);
    try std.testing.expectEqualStrings("1 hook: 0 trusted, 1 waiting for trust", checks.items[0].detail);
}

test "doctor's hooks check warns with each problem and its file, and gives the hint" {
    const alloc = std.testing.allocator;
    var checks = try runHooksCheck(alloc, "{\"hooks\":{\"Nope\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"true\"}]}]}}");
    defer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    try std.testing.expectEqual(CheckStatus.warn, checks.items[0].status);
    try std.testing.expect(std.mem.find(u8, checks.items[0].detail, "(hooks.Nope): unknown event \"Nope\"") != null);
    try std.testing.expectEqualStrings("Run fx hook list for details.", checks.items[0].fix.?);
}

test "doctor startup check fails when the provider has no model to run" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }
    var snapshot = Snapshot{
        .workspace_root = "",
        .model = "default/model",
        .permission_mode = config_runtime.default_permission_mode,
        .agent_step_limit = 25,
        .checks = &.{},
    };

    try appendResolvedStartupCheck(&snapshot, &checks, alloc, error.CodexModelNotSelected, .{ .max_agent_steps = 7 }, 25);
    try std.testing.expectEqualStrings("", snapshot.model);
    try std.testing.expectEqual(@as(usize, 7), snapshot.agent_step_limit);
    try std.testing.expectEqual(CheckStatus.fail, checks.items[0].status);
    try std.testing.expect(std.mem.startsWith(u8, checks.items[0].detail, "no Codex model is selected;"));

    try appendResolvedStartupCheck(&snapshot, &checks, alloc, .{ .provider = .codex, .model = "gpt-saved" }, .{}, 25);
    defer if (snapshot.owned_model) |model| alloc.free(model);
    try std.testing.expectEqualStrings("gpt-saved", snapshot.model);
    try std.testing.expectEqual(CheckStatus.ok, checks.items[1].status);
}

test "bounded doctor warnings use existing check stream" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }

    try appendSessionDiagnosticsTruncatedCheck(&checks, alloc, 64);

    try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    try std.testing.expectEqual(CheckName.session, checks.items[0].name);
    try std.testing.expectEqual(CheckStatus.warn, checks.items[0].status);
    try std.testing.expect(std.mem.find(
        u8,
        checks.items[0].detail,
        "truncated after 64 session directories",
    ) != null);
}

fn writeDoctorFixtureFile(dir: std.Io.Dir, sub_path: []const u8, text: []const u8) !void {
    var file = try dir.createFile(std.testing.io, sub_path, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, text);
}

test "has git metadata detects .git file or directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.git");
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    try std.testing.expect(try hasGitMetadata(std.testing.allocator, workspace_root));
}

test "each MCP config issue is a failure with a fix" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }
    const issues = [_]mcp_health.ConfigurationIssue{
        .{ .message = @constCast(".mcp.json server 'unknown' was skipped: invalid_json.") },
        .{ .message = @constCast(".mcp.json server 'odd' was skipped: its \"type\" isn't valid.") },
    };
    try appendMcpIssueChecks(&checks, alloc, &issues);
    try std.testing.expectEqual(issues.len, checks.items.len);
    for (issues, checks.items) |issue, check| {
        try std.testing.expectEqual(CheckName.mcp_config, check.name);
        try std.testing.expectEqual(CheckStatus.fail, check.status);
        try std.testing.expectEqualStrings(issue.message, check.detail);
        try std.testing.expectEqualStrings("fix .mcp.json, then run fx doctor mcp again", check.fix.?);
    }

    var mod_checks: std.ArrayList(Check) = .empty;
    defer {
        for (mod_checks.items) |*entry| entry.deinit(alloc);
        mod_checks.deinit(alloc);
    }
    const mod_issues = [_]mcp_health.ConfigurationIssue{
        .{ .message = @constCast("~/.fx/mods/alpha/mod.json server 'web' was skipped: fx won't send its Authorization header."), .profile = true, .mod_name = @constCast("alpha") },
    };
    try appendMcpIssueChecks(&mod_checks, alloc, &mod_issues);
    try std.testing.expectEqual(@as(usize, 1), mod_checks.items.len);
    try std.testing.expectEqualStrings("fix ~/.fx/mods/alpha/mod.json, then run fx doctor mcp again", mod_checks.items[0].fix.?);
}

fn releaseChecks(alloc: Allocator, checks: *std.ArrayList(Check)) void {
    for (checks.items) |*entry| entry.deinit(alloc);
    checks.deinit(alloc);
}

/// Every check below is built under an allocator that fails at each allocation in turn, which a leak in any of
/// them shows as a leak of the test allocator. Each one runs to the end when nothing fails.
const checks_oom_allocator = @import("../shared/testing_allocator.zig").no_resize;

/// A message written through a writer that can't grow reports `WriteFailed`; it is the allocation that failed.
fn outOfMemory(err: anyerror) anyerror {
    return if (err == error.WriteFailed) error.OutOfMemory else err;
}

fn checkEveryConfigDiagnostic(alloc: Allocator) !void {
    var recovery = "/tmp/settings backup.json".*;
    var message = "a mod provider problem".*;
    var key = "some_setting".*;
    for ([_]config_runtime.ConfigLayer{ .user, .project }) |layer| {
        inline for (std.enums.values(config_runtime.ConfigDiagnosticCause)) |cause| {
            var checks: std.ArrayList(Check) = .empty;
            defer releaseChecks(alloc, &checks);
            const diagnostic: config_runtime.ConfigDiagnostic = .{ .layer = layer, .cause = cause, .setting_key = &key, .recovery_path = &recovery, .message = &message };
            appendConfigDiagnosticChecks(&checks, alloc, &.{diagnostic}) catch |err| return outOfMemory(err);
            // Without a recovery path, a backup that can't be named gets the general fix.
            var without: std.ArrayList(Check) = .empty;
            defer releaseChecks(alloc, &without);
            appendConfigDiagnosticChecks(&without, alloc, &.{.{ .layer = layer, .cause = cause }}) catch |err| return outOfMemory(err);
        }
    }
}

test "a config check that runs out of memory at any allocation leaks nothing, whatever the diagnostic" {
    try std.testing.checkAllAllocationFailures(checks_oom_allocator, checkEveryConfigDiagnostic, .{});
}

test "an ignored proxy note names the variable in doctor, not a settings file" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    var note = "HTTPS_PROXY names a socks5 proxy, which fx does not support, so fx connects directly. Use an http:// proxy URL.".*;
    try appendConfigDiagnosticChecks(&checks, alloc, &.{.{ .layer = .user, .cause = .unsupported_proxy, .message = &note }});
    try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    try std.testing.expectEqual(CheckName.env, checks.items[0].name);
    try std.testing.expectEqual(CheckStatus.warn, checks.items[0].status);
    try std.testing.expectEqualStrings(&note, checks.items[0].detail);
    try std.testing.expect(std.mem.find(u8, checks.items[0].fix.?, "settings.json") == null);
}

test "older tool_placement words warn in doctor with the new words, and the file stays in use" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    var entries = "web_search is toolbox, now called on_demand".*;
    const diagnostic: config_runtime.ConfigDiagnostic = .{ .layer = .user, .cause = .older_tool_placement_words, .setting_key = &entries };
    try appendConfigDiagnosticChecks(&checks, alloc, &.{diagnostic});
    try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    try std.testing.expectEqual(CheckName.config, checks.items[0].name);
    try std.testing.expectEqual(CheckStatus.warn, checks.items[0].status);
    try std.testing.expectEqualStrings(
        "~/.fx/settings.json: tool_placement uses older words: web_search is toolbox, now called on_demand. They work the same, and keep working",
        checks.items[0].detail,
    );
    try std.testing.expectEqualStrings(
        "change toolbox to on_demand and direct to always in ~/.fx/settings.json, or run fx config set tool_placement.<tool> <word>",
        checks.items[0].fix.?,
    );
    try std.testing.expect(!configLayerRejected(&.{diagnostic}, .user));
}

test "an ignored gateway base URL names the variable in doctor, not a settings file" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    var note = "FX_GATEWAY_BASE_URL=https://example.com/v1 is ignored: it is not an http:// address.".*;
    try appendConfigDiagnosticChecks(&checks, alloc, &.{.{ .layer = .user, .cause = .refused_gateway_base_url, .message = &note }});
    try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    try std.testing.expectEqual(CheckName.env, checks.items[0].name);
    try std.testing.expectEqual(CheckStatus.warn, checks.items[0].status);
    try std.testing.expectEqualStrings(&note, checks.items[0].detail);
    try std.testing.expect(std.mem.find(u8, checks.items[0].fix.?, "FX_GATEWAY_BASE_URL") != null);
    try std.testing.expect(std.mem.find(u8, checks.items[0].fix.?, "settings.json") == null);
}

test "a refused FX_ value fails doctor's env check and names the variable, not a settings file" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    for ([_]struct { cause: @FieldType(config_runtime.ConfigDiagnostic, "cause"), fix: []const u8 }{
        .{ .cause = .invalid_provider_order_override, .fix = "fix or unset FX_PROVIDER_ORDER, then run fx doctor config again" },
        .{ .cause = .invalid_ultrafast_mode_override, .fix = "fix or unset FX_ULTRAFAST, then run fx doctor config again" },
        .{ .cause = .invalid_permission_mode_override, .fix = "fix or unset FX_PERMISSION_MODE, then run fx doctor config again" },
        .{ .cause = .invalid_max_agent_steps_override, .fix = "fix or unset FX_MAX_AGENT_STEPS, then run fx doctor config again" },
        .{ .cause = .invalid_auto_compact_percent_override, .fix = "fix or unset FX_AUTO_COMPACT_PERCENT, then run fx doctor config again" },
    }) |case| {
        const diagnostic: config_runtime.ConfigDiagnostic = .{ .layer = .user, .cause = case.cause };
        try appendConfigDiagnosticChecks(&checks, alloc, &.{diagnostic});
        const check = checks.items[checks.items.len - 1];
        try std.testing.expectEqual(CheckName.env, check.name);
        try std.testing.expectEqual(CheckStatus.fail, check.status);
        try std.testing.expectEqualStrings(diagnostic.refusedEnvOverride().?.rule(), check.detail);
        try std.testing.expectEqualStrings(case.fix, check.fix.?);
        // The settings file still applies.
        try std.testing.expect(!configLayerRejected(&.{diagnostic}, .user));
    }
    try std.testing.expectEqual(@as(usize, 5), checks.items.len);
}

fn checkUnknownSettings(alloc: Allocator, path: []const u8) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    appendUnknownSettingChecksFor(&checks, alloc, path, "~/.fx/settings.json", .profile) catch |err| return outOfMemory(err);
    try std.testing.expectEqual(@as(usize, 3), checks.items.len);
    try std.testing.expectEqualStrings("rename or remove that key in ~/.fx/settings.json", checks.items[0].fix.?);
    try std.testing.expectEqualStrings("set permission_mode to full-access in ~/.fx/settings.json", checks.items[1].fix.?);
}

test "unknown and old settings checks that run out of memory at any allocation leak nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "settings.json",
        .data = "{\"not_a_setting\":1,\"permission_mode\":\"yolo\",\"workspaces\":{\"/work\":{\"permission_mode\":\"yolo\"}}}",
    });
    const path = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "settings.json");
    defer std.testing.allocator.free(path);
    try std.testing.checkAllAllocationFailures(checks_oom_allocator, checkUnknownSettings, .{path});
}

fn checkOldYolo(alloc: Allocator, object: std.json.ObjectMap) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    appendOldYolo(&checks, alloc, object, null, "~/.fx/settings.json") catch |err| return outOfMemory(err);
    appendOldYolo(&checks, alloc, object, "/work", "~/.fx/settings.json") catch |err| return outOfMemory(err);
    try std.testing.expectEqual(@as(usize, 2), checks.items.len);
}

test "an old yolo check that runs out of memory at any allocation leaks nothing" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"permission_mode\":\"yolo\"}", .{});
    defer parsed.deinit();
    try std.testing.checkAllAllocationFailures(checks_oom_allocator, checkOldYolo, .{parsed.value.object});
}

fn checkMissingAuthCommand(alloc: Allocator, registry: *const configured_provider.Registry) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    const provider = try model_provider.parse("missing").?.bind(registry.*);
    try appendAuthCheck(&checks, alloc, .{ .active_source = .configured }, provider, registry);
    try std.testing.expectEqual(CheckStatus.fail, checks.items[0].status);
    try std.testing.expect(std.mem.find(u8, checks.items[0].fix.?, "providers.missing.auth.command") != null);
}

test "an auth check of a command that is not found, run out of memory at any allocation, leaks nothing" {
    const json = "{\"missing\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"command\",\"command\":[\"/no/such/dir/helper\"]}}}";
    var registry = try configured_provider.Registry.parse_json(std.testing.allocator, json);
    defer registry.deinit(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(checks_oom_allocator, checkMissingAuthCommand, .{&registry});
}

fn checkSessionChecks(alloc: Allocator) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    try appendDamagedSessionCheck(&checks, alloc, "abc123");
    try appendRemovableFoldersCheck(&checks, alloc, 3);
    var id = "old123".*;
    var reason = "its log is damaged".*;
    for ([_]@FieldType(session_adapter.Doctor.Stuck, "recover"){ .without_rules, .good_turns, .nothing }) |recover| {
        try appendStuckCheck(&checks, alloc, .{ .id = &id, .reason = &reason, .recover = recover });
    }
    try std.testing.expectEqualStrings("fx session recover abc123", checks.items[0].fix.?);
    try std.testing.expectEqualStrings("fx doctor sessions --fix", checks.items[1].fix.?);
    try std.testing.expectEqualStrings("fx session recover old123", checks.items[2].fix.?);
    try std.testing.expect(checks.items[4].fix == null);
}

test "the session checks that run out of memory at any allocation leak nothing" {
    try std.testing.checkAllAllocationFailures(checks_oom_allocator, checkSessionChecks, .{});
}

fn checkOtherFxCheck(alloc: Allocator) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    try appendOtherFxCheck(&checks, alloc, "/opt/other/fx");
    try std.testing.expectEqualStrings("remove the copy you do not use, so one fx is on PATH", checks.items[0].fix.?);
}

test "the check of another fx on PATH that runs out of memory at any allocation leaks nothing" {
    try std.testing.checkAllAllocationFailures(checks_oom_allocator, checkOtherFxCheck, .{});
}

test "the install check names another fx on PATH, with the fix" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "bin");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bin/fx", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    const bin_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "bin");
    defer alloc.free(bin_dir);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", bin_dir);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    try appendInstallCheck(&checks, alloc, "1.2.3", "stable");
    try std.testing.expectEqual(@as(usize, 2), checks.items.len);
    try std.testing.expectEqualStrings("remove the copy you do not use, so one fx is on PATH", checks.items[1].fix.?);
}

fn checkOtherFxNotes(alloc: Allocator) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    var seen: std.ArrayList([]u8) = .empty;
    defer {
        for (seen.items) |item| alloc.free(item);
        seen.deinit(alloc);
    }
    // The running fx, two others, and one of those again: only the two others are noted, and every path is freed once.
    for ([_][]const u8{ "/opt/self/fx", "/opt/a/fx", "/opt/b/fx", "/opt/a/fx" }) |real| {
        const owned = try alloc.dupe(u8, real);
        try noteOtherFx(&checks, alloc, &seen, "/opt/self/fx", "/usr/local/bin/fx", owned);
    }
    try std.testing.expectEqual(@as(usize, 2), checks.items.len);
    try std.testing.expectEqual(@as(usize, 2), seen.items.len);
}

test "the install check that runs out of memory at any allocation leaks none of the paths it resolved" {
    try std.testing.checkAllAllocationFailures(checks_oom_allocator, checkOtherFxNotes, .{});
}

fn checkEverySkillDiagnostic(alloc: Allocator) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    var count: usize = 0;
    for ([_]skill_runtime.SkillDiagnosticScope{ .root, .candidate }) |scope| {
        const causes = [_]skill_runtime.SkillDiagnosticCause{ .{ .invalid_metadata = .missing_name }, .linked_candidate_unavailable, .link_not_followed, .unreadable, .oversized };
        for (causes) |cause| {
            // A mod's skill names its mod, so the place is a second allocation before the detail.
            const places = [_]struct { []const u8, skill_runtime.SkillSource }{
                .{ "/h/.fx/skills/bad", .global_fx },
                .{ "/h/.fx/mods/.store/glm-0123456789abcdef/skills/bad", .mod },
            };
            for (places) |place| {
                try appendSkillDiagnosticCheck(&checks, alloc, .{ .path = place[0], .source = place[1], .scope = scope, .cause = cause });
                count += 1;
            }
        }
    }
    try std.testing.expectEqual(count, checks.items.len);
    try std.testing.expectEqualStrings("fix access to that folder", checks.items[0].fix.?);
    try std.testing.expectEqualStrings("use one safe name and a short description in its frontmatter", checks.items[10].fix.?);
    try std.testing.expectEqualStrings("move the skill folder here, or link it from ~/.agents/skills instead", checks.items[14].fix.?);
    try std.testing.expectEqualStrings("shorten its name and description", checks.items[18].fix.?);
    try std.testing.expectEqualStrings("mod glm: /h/.fx/mods/.store/glm-0123456789abcdef/skills/bad could not be read, so some skills may be missing", checks.items[1].detail);
}

test "the skill checks that run out of memory at any allocation leak nothing, whatever the diagnostic" {
    try std.testing.checkAllAllocationFailures(checks_oom_allocator, checkEverySkillDiagnostic, .{});
}

fn checkEveryModClash(alloc: Allocator) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    var alpha = "alpha".*;
    var beta = "beta".*;
    var mods = [_][]u8{ &alpha, &beta };
    appendModClashCheck(&checks, alloc, .profiles, "profile", "dev", &mods, "disable or remove one of those mods, or define the profile in ~/.fx/agents") catch |err| return outOfMemory(err);
    appendModClashCheck(&checks, alloc, .themes, "theme", "dusk", &mods, "disable or remove one of those mods, or place the theme in ~/.fx/themes") catch |err| return outOfMemory(err);
    appendModClashCheck(&checks, alloc, .mcp, "MCP server", "web", mods[0..1], "disable or remove one of those mods, or define the server in ~/.fx/mcp.json") catch |err| return outOfMemory(err);
    try std.testing.expectEqual(@as(usize, 3), checks.items.len);
    try std.testing.expectEqualStrings("profile 'dev' is defined by multiple mods (alpha, beta), so neither loads", checks.items[0].detail);
    try std.testing.expectEqualStrings("disable or remove one of those mods, or place the theme in ~/.fx/themes", checks.items[1].fix.?);
    try std.testing.expectEqualStrings("MCP server 'web' is defined by multiple mods (alpha), so neither loads", checks.items[2].detail);
}

test "the mod clash checks that run out of memory at any allocation leak nothing, whatever the kind" {
    try std.testing.checkAllAllocationFailures(checks_oom_allocator, checkEveryModClash, .{});
}

fn checkEveryMcpIssue(alloc: Allocator) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    var plain = ".mcp.json server 'odd' was skipped: its \"type\" isn't valid.".*;
    var profile = "~/.fx/mcp.json server 'odd' was skipped: invalid_json.".*;
    var in_mod = "~/.fx/mods/alpha/mod.json server 'web' was skipped: fx won't send its Authorization header.".*;
    var mod_name = "alpha".*;
    const issues = [_]mcp_health.ConfigurationIssue{
        .{ .message = &plain },
        .{ .message = &profile, .profile = true },
        .{ .message = &in_mod, .profile = true, .mod_name = &mod_name },
    };
    try appendMcpIssueChecks(&checks, alloc, &issues);
    try std.testing.expectEqual(issues.len, checks.items.len);
    try std.testing.expectEqualStrings(&in_mod, checks.items[2].detail);
    try std.testing.expectEqualStrings("fix .mcp.json, then run fx doctor mcp again", checks.items[0].fix.?);
    try std.testing.expectEqualStrings("fix ~/.fx/mods/alpha/mod.json, then run fx doctor mcp again", checks.items[2].fix.?);
}

test "the MCP issue checks that run out of memory at any allocation leak nothing, for a mod or not" {
    try std.testing.checkAllAllocationFailures(checks_oom_allocator, checkEveryMcpIssue, .{});
}

test "an auth command whose name, or its link's target, is longer than the file system takes is no executable file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const long_name: [300]u8 = @splat('x');
    try tmp.dir.symLink(std.testing.io, &long_name, "long-link", .{ .is_directory = false });
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const long_path = try std.Io.Dir.path.join(alloc, &.{ dir, &long_name });
    defer alloc.free(long_path);
    const link_path = try std.Io.Dir.path.join(alloc, &.{ dir, "long-link" });
    defer alloc.free(link_path);

    try std.testing.expect(!executableFile(long_path));
    try std.testing.expect(!executableFile(link_path));
}

test "doctor reports command auth program resolution without running it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "bin");
    const bin_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "bin");
    defer alloc.free(bin_dir);
    const marker_path = try std.Io.Dir.path.join(alloc, &.{ bin_dir, "ran.marker" });
    defer alloc.free(marker_path);

    const script = try alloc.print("#!/bin/sh\ntouch \"{s}\"\n", .{marker_path});
    defer alloc.free(script);
    {
        var file = try tmp.dir.createFile(std.testing.io, "bin/glm-helper", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, script);
        try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o755));
    }
    {
        var file = try tmp.dir.createFile(std.testing.io, "bin/plain-file", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, script);
        try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o644));
    }

    const helper_abs = try std.Io.Dir.path.join(alloc, &.{ bin_dir, "glm-helper" });
    defer alloc.free(helper_abs);
    const plain_abs = try std.Io.Dir.path.join(alloc, &.{ bin_dir, "plain-file" });
    defer alloc.free(plain_abs);
    const missing_abs = try std.Io.Dir.path.join(alloc, &.{ bin_dir, "missing-helper" });
    defer alloc.free(missing_abs);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", bin_dir);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const json = try alloc.print(
        "{{\"abs_ok\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{{\"type\":\"command\",\"command\":[\"{s}\",\"--secret\"]}}}},\"abs_plain\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{{\"type\":\"command\",\"command\":[\"{s}\"]}}}},\"abs_missing\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{{\"type\":\"command\",\"command\":[\"{s}\"]}}}},\"path_ok\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{{\"type\":\"command\",\"command\":[\"glm-helper\"]}}}},\"path_missing\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{{\"type\":\"command\",\"command\":[\"no-such-helper\"]}}}},\"esc_name\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{{\"type\":\"command\",\"command\":[\"bad\\u001b[31mprog\"]}}}}}}",
        .{ helper_abs, plain_abs, missing_abs },
    );
    defer alloc.free(json);
    var registry = try configured_provider.Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);

    const runCase = struct {
        fn check(a: Allocator, reg: *const configured_provider.Registry, id: []const u8) !Check {
            var checks: std.ArrayList(Check) = .empty;
            errdefer {
                for (checks.items) |*entry| entry.deinit(a);
                checks.deinit(a);
            }
            const provider = (try model_provider.parse(id).?.bind(reg.*));
            try appendAuthCheck(&checks, a, .{ .active_source = .configured }, provider, reg);
            try std.testing.expectEqual(@as(usize, 1), checks.items.len);
            const result = checks.items[0];
            checks.deinit(a);
            return result;
        }
    }.check;

    var c_abs_ok = try runCase(alloc, &registry, "abs_ok");
    defer c_abs_ok.deinit(alloc);
    try std.testing.expectEqual(CheckStatus.ok, c_abs_ok.status);
    try std.testing.expect(std.mem.find(u8, c_abs_ok.detail, "auth type command") != null);
    try std.testing.expect(std.mem.find(u8, c_abs_ok.detail, helper_abs) != null);
    try std.testing.expect(std.mem.find(u8, c_abs_ok.detail, "executable") != null);
    try std.testing.expect(std.mem.find(u8, c_abs_ok.detail, "--secret") == null);

    var c_abs_plain = try runCase(alloc, &registry, "abs_plain");
    defer c_abs_plain.deinit(alloc);
    try std.testing.expectEqual(CheckStatus.fail, c_abs_plain.status);
    try std.testing.expect(std.mem.find(u8, c_abs_plain.detail, "not found or not executable") != null);

    var c_abs_missing = try runCase(alloc, &registry, "abs_missing");
    defer c_abs_missing.deinit(alloc);
    try std.testing.expectEqual(CheckStatus.fail, c_abs_missing.status);
    try std.testing.expect(std.mem.find(u8, c_abs_missing.detail, "not found or not executable") != null);
    try std.testing.expect(std.mem.find(u8, c_abs_missing.fix.?, "providers.abs_missing.auth.command") != null);

    var c_path_ok = try runCase(alloc, &registry, "path_ok");
    defer c_path_ok.deinit(alloc);
    try std.testing.expectEqual(CheckStatus.ok, c_path_ok.status);
    try std.testing.expect(std.mem.find(u8, c_path_ok.detail, "auth type command (glm-helper, resolved to ") != null);
    try std.testing.expect(std.mem.find(u8, c_path_ok.detail, helper_abs) != null);

    var c_path_missing = try runCase(alloc, &registry, "path_missing");
    defer c_path_missing.deinit(alloc);
    try std.testing.expectEqual(CheckStatus.fail, c_path_missing.status);
    try std.testing.expect(std.mem.find(u8, c_path_missing.detail, "no-such-helper, not found or not executable") != null);

    var c_esc = try runCase(alloc, &registry, "esc_name");
    defer c_esc.deinit(alloc);
    try std.testing.expectEqual(CheckStatus.fail, c_esc.status);
    try std.testing.expect(std.mem.findScalar(u8, c_esc.detail, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, c_esc.detail, "bad\\x1b[31mprog") != null);

    // Relative PATH entries must be ignored even when they contain an executable.
    const cwd_path = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(cwd_path);
    try std.testing.expect(std.mem.startsWith(u8, bin_dir, cwd_path));
    try std.testing.expect(bin_dir.len > cwd_path.len + 1 and bin_dir[cwd_path.len] == std.Io.Dir.path.sep);
    const rel_bin = bin_dir[cwd_path.len + 1 ..];
    var rel_env = std.process.Environ.Map.init(alloc);
    defer rel_env.deinit();
    try rel_env.put("PATH", rel_bin);
    io_mod.setEnvironMap(&rel_env);
    var c_rel_path = try runCase(alloc, &registry, "path_ok");
    defer c_rel_path.deinit(alloc);
    try std.testing.expectEqual(CheckStatus.fail, c_rel_path.status);
    try std.testing.expect(std.mem.find(u8, c_rel_path.detail, "not found or not executable") != null);

    // Doctor never executed the helper script.
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "bin/ran.marker", .{}));
}

test "a mod skill diagnostic names its mod in doctor" {
    const alloc = std.testing.allocator;
    const diagnostic = skill_runtime.SkillDiagnostic{
        .path = "/h/.fx/mods/.store/glm-0123456789abcdef/skills/bad",
        .source = .mod,
        .scope = .candidate,
        .cause = .unreadable,
    };
    const place = try skillDiagnosticPlace(alloc, diagnostic);
    defer alloc.free(place);
    try std.testing.expectEqualStrings("mod glm: /h/.fx/mods/.store/glm-0123456789abcdef/skills/bad", place);
}

test "appendModAssetChecks warns on mod MCP clashes and skips profile-shadowed names" {
    if (comptime build_options.libfx) return;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "fx/mods");
    try tmp.dir.createDirPath(io, "alpha");
    try tmp.dir.createDirPath(io, "beta");
    const fx_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fx");
    defer alloc.free(fx_dir);
    const mods_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fx/mods");
    defer alloc.free(mods_dir);
    const alpha_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "alpha");
    defer alloc.free(alpha_src);
    const beta_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "beta");
    defer alloc.free(beta_src);

    try tmp.dir.writeFile(io, .{
        .sub_path = "fx/mcp.json",
        .data = "{\"mcp\":{\"prof_win\":{\"command\":\"node\"}}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"clash\":{\"command\":\"bin/a\"},\"prof_win\":{\"command\":\"bin/pa\"}}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "beta/mod.json",
        .data = "{\"name\":\"beta\",\"version\":\"1.0.0\",\"mcp\":{\"clash\":{\"command\":\"bin/b\"},\"prof_win\":{\"command\":\"bin/pb\"}}}",
    });

    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "alpha", alpha_src));
    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "beta", beta_src));

    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }
    try appendModAssetChecks(&checks, alloc, fx_dir, .initOne(.mcp));
    try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    try std.testing.expectEqual(CheckName.mcp, checks.items[0].name);
    try std.testing.expectEqual(CheckStatus.warn, checks.items[0].status);
    try std.testing.expectEqualStrings("MCP server 'clash' is defined by multiple mods (alpha, beta), so neither loads", checks.items[0].detail);
    try std.testing.expectEqualStrings("disable or remove one of those mods, or define the server in ~/.fx/mcp.json", checks.items[0].fix.?);
}

test "golden byte-exact doctor_runtime check details and fixes" {
    const alloc = std.testing.allocator;
    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }

    try appendDamagedSessionCheck(&checks, alloc, "s-1");
    try appendRemovableFoldersCheck(&checks, alloc, 3);
    try appendStateFailure(&checks, alloc, .fail, error.AccessDenied);
    try appendStuckCheck(&checks, alloc, .{ .id = @constCast("old-1"), .reason = @constCast("bad json"), .recover = .nothing });
    try appendStuckCheck(&checks, alloc, .{ .id = @constCast("old-2"), .reason = @constCast("bad rules"), .recover = .without_rules });
    try appendStuckCheck(&checks, alloc, .{ .id = @constCast("old-3"), .reason = @constCast("truncated"), .recover = .good_turns });
    try appendSessionDiagnosticsTruncatedCheck(&checks, alloc, 1);
    try appendSessionDiagnosticsTruncatedCheck(&checks, alloc, 50);
    try appendSessionsCountCheck(&checks, alloc, 4, "latest-9", false);
    try appendOtherFxCheck(&checks, alloc, "/usr/local/bin/fx");
    try appendModClashCheck(&checks, alloc, .themes, "Theme", "ocean", &.{ "a", "b" }, "fix it");
    try appendMcpConfigCheck(&checks, alloc, .{ .failed = error.AccessDenied });

    const kept = try keptFoldersDetail(alloc, 2);
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("2 earlier session folder(s) under ~/.fx/sessions keep files their conversion left out", kept);

    const expected = [_]struct { name: CheckName, detail: []const u8, fix: ?[]const u8 }{
        .{ .name = .session, .detail = "session s-1 has a damaged log; `fx session recover s-1` copies its good turns", .fix = "fx session recover s-1" },
        .{ .name = .session, .detail = "3 old terminal or side folder(s) whose session is gone can be removed", .fix = "fx doctor sessions --fix" },
        .{ .name = .state, .detail = "failed to inspect sessions: access was denied", .fix = "check that you own ~/.fx and can read it, then run fx doctor sessions again" },
        .{ .name = .session, .detail = "session old-1 saved by an older fx can't be converted: bad json; nothing in it can be copied, so it is kept as it is", .fix = null },
        .{ .name = .session, .detail = "session old-2 saved by an older fx can't be converted: bad rules; `fx session recover old-2` copies its conversation without its saved permission rules", .fix = "fx session recover old-2" },
        .{ .name = .session, .detail = "session old-3 saved by an older fx can't be converted: truncated; `fx session recover old-3` copies its good turns", .fix = "fx session recover old-3" },
        .{ .name = .session, .detail = "session diagnostics truncated after 1 session directory to keep doctor bounded", .fix = "run fx session ID to check a session doctor did not reach" },
        .{ .name = .session, .detail = "session diagnostics truncated after 50 session directories to keep doctor bounded", .fix = "run fx session ID to check a session doctor did not reach" },
        .{ .name = .sessions, .detail = "4 saved session(s); latest=latest-9", .fix = null },
        .{ .name = .install, .detail = "another fx at /usr/local/bin/fx is on PATH; a shell may run it instead of this one", .fix = "remove the copy you do not use, so one fx is on PATH" },
        .{ .name = .themes, .detail = "Theme 'ocean' is defined by multiple mods (a, b), so neither loads", .fix = "fix it" },
        .{ .name = .mcp_config, .detail = "failed to load ~/.fx/mcp.json: access was denied", .fix = "fix or remove ~/.fx/mcp.json, then run fx doctor mcp again" },
    };
    try std.testing.expectEqual(expected.len, checks.items.len);
    for (expected, checks.items) |want, got| {
        try std.testing.expectEqual(want.name, got.name);
        try std.testing.expectEqualStrings(want.detail, got.detail);
        if (want.fix) |wf| {
            try std.testing.expectEqualStrings(wf, got.fix.?);
        } else {
            try std.testing.expectEqual(@as(?[]const u8, null), got.fix);
        }
    }
}

test "doctor reports host managed auth as ok in snapshot checks and JSON" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    try environ.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();

    var areas: Selection = .empty;
    areas.insert(.auth);
    var snapshot = try collect(
        alloc,
        host.unavailable_secret_store,
        "openai/gpt-5",
        10,
        .clear,
        &.{},
        .{
            .areas = areas,
            .auth_mode = .host_managed,
        },
    );
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(credentials.Source.host_managed, snapshot.auth.active_source.?);
    try std.testing.expectEqualStrings(auth_service.host_managed_auth_label, snapshot.auth.activeSourceLabel());

    var saw_auth = false;
    for (snapshot.checks) |entry| {
        if (entry.name == .auth) {
            saw_auth = true;
            try std.testing.expectEqual(CheckStatus.ok, entry.status);
            try std.testing.expectEqualStrings(auth_service.host_managed_auth_label, entry.detail);
            try std.testing.expectEqual(@as(?[]const u8, null), entry.fix);
        }
    }
    try std.testing.expect(saw_auth);

    const rendered = try (output_contracts.DoctorSnapshot{
        .workspace_root = snapshot.workspace_root,
        .model = snapshot.model,
        .provider = snapshot.provider,
        .auth = snapshot.auth,
        .permission_mode = snapshot.permission_mode,
        .agent_step_limit = snapshot.agent_step_limit,
        .checks = snapshot.checks,
        .areas = areas,
    }).renderJson(alloc);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("host managed", parsed.value.object.get("auth").?.string);
    try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("fail_count").?.integer);
    var saw_json_auth = false;
    for (parsed.value.object.get("checks").?.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("name").?.string, "auth")) {
            saw_json_auth = true;
            try std.testing.expectEqualStrings("ok", item.object.get("status").?.string);
            try std.testing.expectEqualStrings("host managed", item.object.get("detail").?.string);
        }
    }
    try std.testing.expect(saw_json_auth);
}
