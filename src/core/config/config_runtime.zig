const std = @import("std");
const build_options = @import("build_options");
const agent_steps = @import("agent_steps.zig");
const auto_compact_percent = @import("auto_compact_percent.zig");
const command_auth = if (build_options.libfx) struct {} else @import("../auth/command_auth.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const child_env = @import("../child_env/child_env.zig");
const experiment_build = @import("experiment_build.zig");
const io_mod = @import("../shared/io.zig");
const json_depth = @import("../shared/json_depth.zig");
const host_target = @import("../hosts/target.zig");
const net_proxy = if (build_options.libfx) struct {} else @import("../shared/net_proxy.zig");
const gateway_base_url = @import("../shared/gateway_base_url.zig");
const gateway_endpoint = @import("../gateway_endpoint/gateway_endpoint.zig");
const provider_order = @import("../shared/provider_order.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const compactor = @import("../compactor/compactor.zig");
const types = @import("../shared/types.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const settings_store = @import("settings_store.zig");
const session_store_paths = @import("../session/session_store_paths.zig");
const settings_keys = @import("settings_keys.zig");
const project_config = @import("../mcp/project_config.zig");
const model_provider = @import("model_provider.zig");
const google_gemini_models = @import("../../gateway/google_gemini_models.zig");
const model_preferences = @import("model_preferences.zig");
const configured_provider = @import("configured_provider.zig");
const update_target = @import("../upgrade/update_target.zig");
pub const context_limits = @import("context_limits.zig");
const fast_talker = @import("fast_talker.zig");
pub const tool_placement = @import("tool_placement.zig");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const builtin_commands = @import("../../builtins/commands.zig");

const Allocator = std.mem.Allocator;
pub const max_settings_bytes: usize = 64 * 1024;
pub const default_permission_mode: types.PermissionMode = .auto;

pub const Paths = struct {
    home_dir: ?[]u8 = null,
    user_settings: ?[]u8 = null,
    workspace_settings: []u8,
    home_fx_dir: ?[]u8 = null,
    sessions_dir: ?[]u8 = null,
    workspace_root: []u8,

    pub fn deinit(self: *Paths, alloc: Allocator) void {
        if (self.home_dir) |path| alloc.free(path);
        if (self.user_settings) |path| alloc.free(path);
        alloc.free(self.workspace_settings);
        if (self.home_fx_dir) |path| alloc.free(path);
        if (self.sessions_dir) |path| alloc.free(path);
        alloc.free(self.workspace_root);
        self.* = undefined;
    }
};

const IgnoredFields = packed struct(u8) {
    retired_skill_match_fuzzy: bool = false,
    invalid_context_limits: bool = false,
    invalid_tool_placement: bool = false,
    invalid_skill_symlink_authorities: bool = false,
    invalid_env_allow: bool = false,
    _pad: u3 = 0,
};

pub const Settings = struct {
    providers: ?configured_provider.Registry = null,
    models: model_preferences.Preferences = .{},
    provider: ?model_provider.ProviderId = null,
    permission_mode: ?types.PermissionMode = null,
    credential_source: ?types.CredentialSource = null,
    yolo_acknowledged: ?bool = null,
    max_agent_steps: ?usize = null,
    max_tool_result_bytes: ?usize = null,
    /// Share of the usable input that the instructions and tools leave, 10
    /// to 80 percent, that the conversation fills when automatic compaction
    /// starts. Profile-only.
    auto_compact_percent: ?u8 = null,
    context_limits: context_limits.Overrides = .{},
    /// Where built-in tools are offered, by tool. Profile-only.
    tool_placement: tool_placement.Overrides = .{},
    /// Personal key shortcuts, heap-owned and freed in deinit. Profile-only;
    /// null when the profile sets none, so an unset profile costs one pointer.
    shortcuts: ?*shortcut_rules.Map = null,
    /// The Fast Talker's model and effort for each provider, for live steering
    /// v2. Profile top level only.
    fast_talker: fast_talker.Settings = .{},
    /// The `shortcuts` entry that failed to parse, such as `shortcuts.ctrl+2.model`,
    /// owned. The rest of the profile still loads; the detailed loader reports it.
    shortcut_problem: ?[]u8 = null,
    first_call_tool_choice: ?types.ToolChoice = null,
    context: ?bool = null,
    fast_mode: ?bool = null,
    ultrafast_mode: ?bool = null,
    fast_mode_model_bound: ?bool = null,
    /// Owned gateway provider slugs in preference order; null leaves routing
    /// to the gateway. Freed in deinit.
    provider_order: ?[][]const u8 = null,
    provider_strict: ?bool = null,
    slash_menu_categories: ?bool = null,
    collapse_tool_calls: ?bool = null,
    auto_upgrade: ?bool = null,
    /// Whether fx adds its resume command to Rex. Profile-only.
    rex_resume_rule: ?bool = null,
    update_channel: ?update_target.Channel = null,
    theme: ?[]const u8 = null,
    prompt_history_enabled: ?bool = null,
    experimental_hooks: ?bool = null,
    effort: ?types.ReasoningEffort = null,
    /// Optional review-model override for automatic permission review. Owned by
    /// this Settings; freed in deinit. Null keeps the provider's default.
    review_model: ?[]const u8 = null,
    /// Vercel team slug the remote runner copies a repository into, owned. Null
    /// leaves the team to the Vercel CLI. Profile-only.
    sandbox_team: ?[]const u8 = null,
    /// Vercel project name the remote runner copies a repository into, owned.
    /// Null uses `fx-sandbox`. Profile-only.
    sandbox_project: ?[]const u8 = null,
    statusline_context: ?bool = null,
    statusline_session: ?bool = null,
    statusline_workspace: ?bool = null,
    session_titles: ?bool = null,
    /// Ping a waiting Claude conversation's prompt cache so it stays alive.
    cache_warming: ?bool = null,
    /// Name the Rex session after the chat's title. Profile-only.
    rex_session_rename: ?bool = null,
    /// Fill the background behind sent messages. Profile-only.
    message_background: ?bool = null,
    notification_turn_end: ?bool = null,
    notification_attention_required: ?bool = null,
    notification_max: ?bool = null,
    /// `experimental.workspace_capture`, profile-only.
    experimental_workspace_capture: ?bool = null,
    /// `experimental.sandbox_execution`, profile-only.
    experimental_sandbox_execution: ?bool = null,
    /// `experimental.monitor`, profile-only: offer the monitor tool.
    experimental_monitor: ?bool = null,
    /// `experimental.intercom`, read only from the profile's top level, so
    /// neither `.fx.json` nor a workspace entry changes it.
    experimental_intercom: ?bool = null,
    /// `experimental.intercom` held a value that isn't true or false. fx
    /// ignores it alone and loads the rest; the detailed loader reports it.
    intercom_ignored: ?IgnoredValue = null,
    ignored_fields: IgnoredFields = .{},
    /// `experimental.respond_style_short`, profile-only: add "simple" to each request.
    experimental_respond_style_short: ?bool = null,
    permission_rules: types.PermissionRuleSet = .{},
    has_permission_rules: bool = false,
    /// Owned absolute directories whose contents symlinked skills may resolve
    /// into. Profile-only; a later layer replaces the whole list. Freed in deinit.
    skill_symlink_authorities: ?[][]u8 = null,
    /// Owned variable names that the agent's commands keep while the
    /// `remove_env_secrets` experiment removes the others. Profile and
    /// workspace only; a later layer replaces the whole list. Freed in deinit.
    env_allow: ?[][]u8 = null,

    /// Hands a parse problem to the caller, who then owns its key.
    fn takeShortcutProblem(self: *Settings) ?[]u8 {
        const key = self.shortcut_problem;
        self.shortcut_problem = null;
        return key;
    }

    pub fn deinit(self: *Settings, alloc: Allocator) void {
        if (self.shortcuts) |map| alloc.destroy(map);
        if (self.shortcut_problem) |key| alloc.free(key);
        self.fast_talker.deinit(alloc);
        if (self.skill_symlink_authorities) |paths| freeStringSlice(alloc, paths);
        if (self.env_allow) |names| freeStringSlice(alloc, names);
        self.models.deinit(alloc);
        if (self.providers) |*providers| providers.deinit(alloc);
        self.permission_rules.deinit(alloc);
        if (self.review_model) |value| alloc.free(value);
        if (self.sandbox_team) |value| alloc.free(value);
        if (self.sandbox_project) |value| alloc.free(value);
        if (self.theme) |value| alloc.free(value);
        if (self.provider_order) |order| provider_order.free(alloc, order);
        self.* = .{};
    }
};

const ProjectMcpChoiceLoad = struct {
    choices: project_config.ProjectMcpChoices = .{},
    diagnostics: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty,

    pub fn deinit(self: *ProjectMcpChoiceLoad, alloc: Allocator) void {
        self.choices.deinit(alloc);
        for (self.diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        self.diagnostics.deinit(alloc);
        self.* = undefined;
    }
};

pub const StartupStatusSettings = struct {
    model: ?[]u8 = null,
    permission_mode: ?types.PermissionMode = null,
    max_agent_steps: ?usize = null,

    pub fn deinit(self: *StartupStatusSettings, alloc: Allocator) void {
        if (self.model) |value| alloc.free(value);
        self.* = .{};
    }
};

pub const ConfigLayer = enum {
    user,
    project,
};

pub const ConfigSource = enum {
    compiled_default,
    user_global,
    project,
    user_workspace,
    process_override,
};

pub const ModelSource = ConfigSource;

pub const ConfigSources = struct {
    models: ProviderModelSources = .{},
    permission_mode: ConfigSource = .compiled_default,
    effort: ConfigSource = .compiled_default,
    fast_mode: ConfigSource = .compiled_default,
    ultrafast_mode: ConfigSource = .compiled_default,
    fast_mode_model_bound: ConfigSource = .compiled_default,
    prompt_history_enabled: ConfigSource = .compiled_default,
    statusline_context: ConfigSource = .compiled_default,
    statusline_session: ConfigSource = .compiled_default,
    notification_turn_end: ConfigSource = .compiled_default,
    notification_attention_required: ConfigSource = .compiled_default,
    notification_max: ConfigSource = .compiled_default,
    theme: ConfigSource = .compiled_default,
};

/// How the loader used one settings layer in a run, as it decided while
/// merging (`mergeDetailedSettingsLayer`).
const LayerUse = enum {
    /// Not merged: absent, unreadable, or refused with nothing salvaged.
    none,
    /// Merged whole.
    merged,
    /// Refused, but its provider routing was salvaged (`salvageProviderRouting`):
    /// only the keys in `salvaged_routing_keys` came from it.
    routing_only,
};

/// The loader's decision for each settings layer of a run.
pub const LayerUses = struct {
    user_global: LayerUse = .none,
    user_workspace: LayerUse = .none,
    project: LayerUse = .none,

    pub const all_merged: LayerUses = .{ .user_global = .merged, .user_workspace = .merged, .project = .merged };

    fn record(self: *LayerUses, source: ConfigSource, use: LayerUse) void {
        switch (source) {
            .user_global => self.user_global = use,
            .user_workspace => self.user_workspace = use,
            .project => self.project = use,
            .compiled_default, .process_override => {},
        }
    }

    /// Whether the run took `key` from layer `source`'s file text, as the
    /// loader merged it: a layer merged whole gives each key it reads, and a
    /// salvaged one only its provider routing.
    pub fn sets(self: LayerUses, source: ConfigSource, key: []const u8) bool {
        const use = switch (source) {
            .user_global => self.user_global,
            .user_workspace => self.user_workspace,
            .project => self.project,
            .compiled_default, .process_override => return true,
        };
        if (source == .user_workspace and !workspaceEntrySets(key)) return false;
        return switch (use) {
            .none => false,
            .merged => true,
            .routing_only => for (salvaged_routing_keys) |salvaged| {
                if (std.mem.eql(u8, key, salvaged)) break true;
            } else false,
        };
    }
};

const ProviderModelSources = struct {
    const Entry = struct { provider: model_provider.NameKey, source: ConfigSource };
    entries: [model_preferences.max_preferences]?Entry = @splat(null),

    pub fn get(self: *const ProviderModelSources, provider: model_provider.NameKey) ConfigSource {
        for (self.entries) |entry| if (entry) |*value| {
            if (value.provider.eqlName(provider.label())) return value.source;
        };
        return .compiled_default;
    }

    fn set(self: *ProviderModelSources, provider: model_provider.NameKey, source: ConfigSource) !void {
        for (&self.entries) |*entry| {
            if (entry.*) |*value| {
                if (!value.provider.eqlName(provider.label())) continue;
                value.source = source;
                return;
            } else {
                entry.* = .{ .provider = provider, .source = source };
                return;
            }
        }
        return error.TooManyModelPreferences;
    }
};

pub fn resolveContextLimits(settings: *const Settings, command_line: []const context_limits.Override) context_limits.Values {
    var values = context_limits.Values{};
    values.apply(settings.context_limits);
    values.applyCommandLine(command_line);
    return values;
}

pub const PermissionSourceViews = struct {
    user: types.PermissionRuleSet = .{},
    local: types.PermissionRuleSet = .{},
    user_shadowed_by_local: bool = false,

    pub fn deinit(self: *PermissionSourceViews, alloc: Allocator) void {
        self.user.deinit(alloc);
        self.local.deinit(alloc);
        self.* = .{};
    }
};

pub const ConfigDiagnosticCause = enum {
    malformed_settings,
    settings_too_large,
    durable_path_unsafe,
    private_state_permissions_unsupported,
    private_state_permissions_tightened,
    invalid_model_id,
    ignored_project_user_only_setting,
    legacy_workspace_preferences,
    manual_backup_available,
    retired_skill_match_fuzzy,
    invalid_context_limits,
    invalid_tool_placement,
    /// The profile keeps a `tool_placement` value in an older word, such as
    /// `toolbox`. fx reads it as the new word forever; `message` is the note.
    older_tool_placement_words,
    invalid_shortcuts,
    /// `experimental.intercom` isn't true or false; fx ignores it alone.
    invalid_intercom,
    invalid_additional_directories,
    invalid_skill_symlink_authorities,
    invalid_env_allow,
    /// An `FX_*` variable holds a value startup refuses, one cause for each
    /// `types.RefusedEnvOverride`, named after it (`refusedCause`).
    invalid_ultrafast_mode_override,
    invalid_provider_order_override,
    invalid_provider_strict_override,
    invalid_review_model_override,
    invalid_permission_mode_override,
    invalid_max_agent_steps_override,
    invalid_auto_compact_percent_override,
    reserved_provider_id,
    unsupported_proxy,
    refused_gateway_base_url,
    removed_review_model,
};

pub const ConfigDiagnostic = struct {
    layer: ConfigLayer,
    cause: ConfigDiagnosticCause,
    setting_key: ?[]u8 = null,
    recovery_path: ?[]u8 = null,
    message: ?[]u8 = null,

    pub fn reportAtStartup(self: ConfigDiagnostic) bool {
        return self.cause != .legacy_workspace_preferences and self.note() == null;
    }

    /// Whether startup ignores the whole settings file for this cause.
    pub fn ignoresFile(self: ConfigDiagnostic) bool {
        return switch (self.cause) {
            .malformed_settings,
            .settings_too_large,
            .durable_path_unsafe,
            .private_state_permissions_unsupported,
            .invalid_model_id,
            => true,
            .retired_skill_match_fuzzy,
            .invalid_context_limits,
            .invalid_tool_placement,
            .invalid_skill_symlink_authorities,
            .invalid_env_allow,
            .invalid_additional_directories,
            .invalid_shortcuts,
            .invalid_intercom,
            .older_tool_placement_words,
            .ignored_project_user_only_setting,
            .legacy_workspace_preferences,
            .manual_backup_available,
            .private_state_permissions_tightened,
            .reserved_provider_id,
            .unsupported_proxy,
            .refused_gateway_base_url,
            .removed_review_model,
            .invalid_ultrafast_mode_override,
            .invalid_provider_order_override,
            .invalid_provider_strict_override,
            .invalid_review_model_override,
            .invalid_permission_mode_override,
            .invalid_max_agent_steps_override,
            .invalid_auto_compact_percent_override,
            => false,
        };
    }

    /// Whether this diagnostic renders as an expanded startup warning line.
    pub fn isVisibleWarning(self: ConfigDiagnostic) bool {
        return self.ignoresFile() or switch (self.cause) {
            .retired_skill_match_fuzzy, .invalid_context_limits, .invalid_tool_placement, .invalid_skill_symlink_authorities, .invalid_env_allow => true,
            else => false,
        };
    }

    /// Whether `note()` is a warning that a setting or variable was ignored, not a plain note.
    pub fn isWarning(self: ConfigDiagnostic) bool {
        return switch (self.cause) {
            .refused_gateway_base_url, .unsupported_proxy, .removed_review_model => true,
            else => false,
        };
    }

    /// A one-line note for the user instead of a configuration issue.
    pub fn note(self: ConfigDiagnostic) ?[]const u8 {
        return switch (self.cause) {
            .private_state_permissions_tightened => profile_paths.displayText("Other users could write to ~/.fx, so fx took that access away. " ++
                "If you didn't write ~/.fx/settings.json yourself, check it."),
            .removed_review_model => removed_review_model_notice,
            else => self.message,
        };
    }

    /// The `FX_*` override this diagnostic refuses, or null when it is about
    /// something else, such as a settings file.
    pub fn refusedEnvOverride(self: ConfigDiagnostic) ?types.RefusedEnvOverride {
        inline for (comptime std.enums.values(types.RefusedEnvOverride)) |override| {
            if (self.cause == comptime refusedCause(override)) return override;
        }
        return null;
    }

    pub fn deinit(self: *ConfigDiagnostic, alloc: Allocator) void {
        if (self.setting_key) |key| alloc.free(key);
        if (self.recovery_path) |path| alloc.free(path);
        if (self.message) |msg| alloc.free(msg);
        self.* = undefined;
    }
};

/// The diagnostic cause that records a refused `FX_*` override.
fn refusedCause(override: types.RefusedEnvOverride) ConfigDiagnosticCause {
    return switch (override) {
        inline else => |known| @field(ConfigDiagnosticCause, "invalid_" ++ @tagName(known) ++ "_override"),
    };
}

/// The settings file a diagnostic of `layer` is about, as a person writes it.
pub fn diagnosticFile(layer: ConfigLayer) []const u8 {
    return switch (layer) {
        .user => profile_paths.displayText("~/.fx/settings.json"),
        .project => ".fx.json",
    };
}

/// One line that says in words what is wrong, and with which file or
/// variable, as every surface shows a configuration problem.
pub fn writeDiagnosticLine(writer: *std.Io.Writer, diagnostic: ConfigDiagnostic) !void {
    if (diagnostic.refusedEnvOverride()) |override| {
        return writer.print("{s} has a value fx can't use; it accepts {s}", .{ override.variable(), override.accepts() });
    }
    const file = diagnosticFile(diagnostic.layer);
    try writer.print("{s}{s}: ", .{ file, if (diagnostic.ignoresFile()) " is ignored" else "" });
    try writeDiagnosticProblem(writer, diagnostic);
}

/// Formats `diagnostic` via `writeDiagnosticLine`. Caller owns the returned slice.
pub fn allocDiagnosticLine(alloc: Allocator, diagnostic: ConfigDiagnostic) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeDiagnosticLine(&out.writer, diagnostic) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const ignored_setting_prefix = " is ignored, and other settings still load; ";

fn writeDiagnosticProblem(writer: *std.Io.Writer, diagnostic: ConfigDiagnostic) !void {
    const key = text_utils.terminalSafe(diagnostic.setting_key orelse "");
    switch (diagnostic.cause) {
        .malformed_settings => try writer.writeAll("fx can't read it as settings"),
        .settings_too_large => try writer.writeAll("it is too large to read"),
        .durable_path_unsafe => try writer.writeAll("it is not a regular file"),
        .private_state_permissions_unsupported => try writer.writeAll("fx can't keep it private to you on this file system"),
        .private_state_permissions_tightened => try writer.writeAll(profile_paths.displayText("other users could write to ~/.fx, so fx took that access away")),
        .invalid_model_id => try writer.writeAll("its model is not a model id fx can use"),
        .ignored_project_user_only_setting => try writer.print("{f} is ignored, since only {s} can set it", .{ key, diagnosticFile(.user) }),
        .legacy_workspace_preferences => try writer.writeAll("some preferences are under workspaces, where fx no longer reads them"),
        .manual_backup_available => try writer.print("a backup you can restore is at {f}", .{text_utils.terminalSafe(diagnostic.recovery_path orelse "")}),
        .retired_skill_match_fuzzy => try writer.writeAll("skill_match_fuzzy" ++ ignored_setting_prefix ++ "fx no longer reads it; remove it, since fx now loads a skill only when it is asked for by name"),
        .invalid_context_limits => try writer.writeAll("context_limits" ++ ignored_setting_prefix ++ "each key must be one of " ++ context_limits.name_list ++ ", with a whole number of bytes or \"off\""),
        .invalid_tool_placement => try writer.writeAll("tool_placement" ++ ignored_setting_prefix ++ "each key must be a built-in tool that can move (" ++ tool_placement.movable_list ++ "), with the value \"always\" or \"on_demand\""),
        // Its message is the startup note, which says the same with the file's name.
        .older_tool_placement_words => return writeOlderToolPlacementProblem(writer, key),
        .invalid_shortcuts => {
            try writer.writeAll("the shortcuts map" ++ ignored_setting_prefix);
            // The key names the problem, unless it names only the map.
            if (diagnostic.setting_key) |problem| if (!std.mem.eql(u8, problem, "shortcuts")) try writer.print("{f}; ", .{key});
            try writer.print("bind each key to a command or a model preset (see fx config schema), at most {d} shortcuts", .{shortcut_rules.max_entries});
        },
        .invalid_intercom => if (comptime experiment_build.included)
            try writer.print("experimental.intercom is ignored, since {f} isn't true or false, so Intercom stays off; other settings still load", .{key}),
        .invalid_additional_directories => try writer.print(
            "additional_directories is ignored: it must be a list of at most {d} different absolute folder paths for this workspace",
            .{workspace_access.max_additional_directories},
        ),
        .invalid_skill_symlink_authorities => try writer.print(
            "skill_symlink_authorities" ++ ignored_setting_prefix ++ "skill_symlink_authorities must be a list of at most {d} absolute folder paths with no .. parts",
            .{max_skill_symlink_authorities},
        ),
        .invalid_env_allow => try writer.print(
            "env_allow" ++ ignored_setting_prefix ++ "env_allow must be a list of at most {d} variable names (letters, digits, and _, not starting with a digit)",
            .{max_env_allow},
        ),
        .reserved_provider_id => try writer.print("{f}", .{key}),
        // Their message is the whole problem.
        .unsupported_proxy, .refused_gateway_base_url => return writer.writeAll(diagnostic.message orelse ""),
        .removed_review_model => return writer.writeAll(removed_review_model_notice),
        .invalid_ultrafast_mode_override,
        .invalid_provider_order_override,
        .invalid_provider_strict_override,
        .invalid_review_model_override,
        .invalid_permission_mode_override,
        .invalid_max_agent_steps_override,
        .invalid_auto_compact_percent_override,
        => try writer.writeAll(diagnostic.refusedEnvOverride().?.rule()),
    }
    if (diagnostic.message) |message| try writer.print("; {s}", .{message});
}

/// Upper bound on profile `skill_symlink_authorities` entries.
const max_skill_symlink_authorities: usize = 32;

/// Upper bound on `env_allow` entries.
const max_env_allow: usize = 64;

/// Profile safeguards that stable builds cannot enforce.
const UnsupportedIsolation = struct {
    hooks: bool = false,
    sandbox_execution: bool = false,
    remove_env_secrets: bool = false,

    pub fn any(self: UnsupportedIsolation) bool {
        return self.hooks or self.sandbox_execution or self.remove_env_secrets;
    }
};

pub const DetailedSettings = struct {
    settings: Settings,
    diagnostics: []ConfigDiagnostic = &.{},
    model_source: ?ModelSource = null,
    sources: ConfigSources = .{},
    /// How the loader used each settings layer.
    layer_uses: LayerUses = .{},
    /// The provider the settings files name, bound to its connection, before
    /// `FX_PROVIDER`; null when they name none or one that does not bind.
    profile_provider: ?model_provider.ProviderId = null,
    /// Process-only override; null leaves the profile preference in effect.
    ultrafast_mode_env_override: ?bool = null,
    permission_sources: PermissionSourceViews = .{},
    prompt_history_store_allowed: bool = true,
    additional_directories: ?[][]u8 = null,
    additional_directory_sources: ?[][]u8 = null,
    unsupported_isolation: UnsupportedIsolation = .{},

    pub fn deinit(self: *DetailedSettings, alloc: Allocator) void {
        self.settings.deinit(alloc);
        self.permission_sources.deinit(alloc);
        if (self.additional_directories) |paths| freeStringSlice(alloc, paths);
        if (self.additional_directory_sources) |paths| freeStringSlice(alloc, paths);
        if (self.diagnostics.len > 0) {
            for (self.diagnostics) |*diagnostic| diagnostic.deinit(alloc);
            alloc.free(self.diagnostics);
        }
        self.* = undefined;
    }
};

pub fn discoverPaths(alloc: Allocator, workspace_root: []const u8) !Paths {
    return discoverPathsWithOptionalHome(alloc, io_mod.homeDir(), workspace_root);
}

/// `discoverPaths` with the home `home_dir`, as a thread that must not read the
/// environment takes it; null finds no profile files.
pub fn discoverPathsFromHome(alloc: Allocator, home_dir: ?[]const u8, workspace_root: []const u8) !Paths {
    return discoverPathsWithOptionalHome(alloc, home_dir, workspace_root);
}

const envOverrideText = io_mod.envOverrideText;

/// FX_PROVIDER, by `envOverrideText`.
pub fn providerEnvOverride() ?[]const u8 {
    return envOverrideText("FX_PROVIDER");
}

/// FX_MODEL, by `envOverrideText`.
pub fn modelEnvOverride() ?[]const u8 {
    return envOverrideText("FX_MODEL");
}

pub const ModelSelectionError = error{
    CodexModelNotSelected,
    GrokModelNotSelected,
    ConfiguredModelNotSelected,
};

/// Chooses the provider and the model it persists as its preference. A saved
/// model wins. Gateway falls back to `default_model`, and Google to its fixed
/// default; `run_model` (--model or FX_MODEL) wins over the Google default for
/// this run. Codex, Grok, and custom connections have no default and accept
/// `run_model` only. The result borrows from its arguments.
pub fn selectProviderModel(
    default_model: []const u8,
    settings: *const Settings,
    provider_override: ?model_provider.ProviderId,
    run_model: ?[]const u8,
) ModelSelectionError!model_provider.ProviderSelection {
    const provider = provider_override orelse settings.provider orelse .gateway;
    return .{ .provider = provider, .model = try settingsModelFor(default_model, &settings.models, provider, run_model) };
}

/// The model a run on `provider` takes from `models`, the settings' model
/// for each provider: its entry, else fx's own default for it (`default_model`
/// for AI Gateway), else `run_model` for a provider with no default of fx's
/// own, else the not-selected error that names the provider. A new run
/// (`selectProviderModel`) and the resume of a session that saved no model
/// (`model_provider.no_model`) both choose with it, so a session keeps its
/// provider and takes the model a new run would for it.
pub fn settingsModelFor(
    default_model: []const u8,
    models: *const model_preferences.Preferences,
    provider: model_provider.ProviderId,
    run_model: ?[]const u8,
) ModelSelectionError![]const u8 {
    return models.get(provider) orelse switch (provider) {
        .gateway => default_model,
        .google => run_model orelse google_gemini_models.default_model,
        .codex, .grok, .configured => run_model orelse return modelNotSelectedError(provider).?,
    };
}

test "a run's model for a provider is its settings entry, else fx's default for it, else the run's, else the not-selected error" {
    const alloc = std.testing.allocator;
    var models: model_preferences.Preferences = .{};
    defer models.deinit(alloc);
    // fx's own default for a provider that has one, before the run's model.
    try std.testing.expectEqualStrings("gateway/default", try settingsModelFor("gateway/default", &models, .gateway, "run/model"));
    try std.testing.expectEqualStrings(google_gemini_models.default_model, try settingsModelFor("gateway/default", &models, .google, null));
    // A provider with no default of fx's own takes the run's model, or none.
    try std.testing.expectEqualStrings("run/model", try settingsModelFor("gateway/default", &models, .codex, "run/model"));
    try std.testing.expectError(error.CodexModelNotSelected, settingsModelFor("gateway/default", &models, .codex, null));
    try std.testing.expectError(error.GrokModelNotSelected, settingsModelFor("gateway/default", &models, .grok, null));
    // The settings' entry wins over both.
    try models.putCopy(alloc, .gateway, "settings/gateway");
    try models.putCopy(alloc, .codex, "settings-codex");
    try std.testing.expectEqualStrings("settings/gateway", try settingsModelFor("gateway/default", &models, .gateway, "run/model"));
    try std.testing.expectEqualStrings("settings-codex", try settingsModelFor("gateway/default", &models, .codex, "run/model"));
}

/// Why a run on `provider` has no model when nothing names one, or null when
/// fx has a model of its own for it (`model_provider.hasDefaultModel`).
fn modelNotSelectedError(provider: model_provider.ProviderId) ?ModelSelectionError {
    if (model_provider.hasDefaultModel(provider)) return null;
    return switch (provider) {
        .codex => error.CodexModelNotSelected,
        .grok => error.GrokModelNotSelected,
        .gateway, .google, .configured => error.ConfiguredModelNotSelected,
    };
}

/// What fx says about a provider name that isn't built in and isn't defined
/// under "providers". `fx provider` and `fx ask --provider` both print it.
pub fn unknownProviderMessage(alloc: Allocator, name: []const u8) ![]u8 {
    return alloc.print(
        "unknown provider {s}; expected " ++ provider_catalog.provider_name_list ++ ", or a name under \"providers\" in {s}",
        .{ name, profile_paths.displayText("~/.fx/settings.json") },
    );
}

/// User-facing guidance for a `ModelSelectionError`, or null for any other error.
pub fn modelNotSelectedMessage(err: anyerror) ?[]const u8 {
    const for_this_run = "or set a model for this run with --model or FX_MODEL";
    return switch (err) {
        error.CodexModelNotSelected => "no Codex model is selected; run `fx provider codex` to choose one, " ++ for_this_run,
        error.GrokModelNotSelected => "no Grok model is selected; run `fx provider grok` to choose one, " ++ for_this_run,
        error.ConfiguredModelNotSelected => profile_paths.displayText("no model is selected for this connection; save one under \"models\" in ~/.fx/settings.json, " ++ for_this_run),
        else => null,
    };
}

/// Whether a settings load picks the default provider, FX_PROVIDER over the
/// settings' `provider`, or leaves it to a caller that chose the provider
/// another way, such as `--provider`, or reads only the rest, such as
/// `models`. A default that fails to bind refuses only a load that picks it,
/// so a stale one never fails a run that does not use it.
pub const DefaultProvider = enum { resolve, chosen_by_caller };

fn resolve_provider_selection(settings: *Settings, default_provider: DefaultProvider) !void {
    return resolveProviderSelectionWithEnv(settings, default_provider, providerEnvOverride());
}

fn resolveProviderSelectionWithEnv(settings: *Settings, default_provider: DefaultProvider, provider_env: ?[]const u8) !void {
    if (default_provider == .chosen_by_caller) {
        settings.provider = null;
        return;
    }
    if (provider_env) |raw| {
        settings.provider = model_provider.parse(raw) orelse return error.InvalidProviderValue;
    }
    if (settings.provider) |provider| settings.provider = try provider.bind(settings.providers orelse .{});
}

/// The profile `settings.json` as it is on disk, or null when there is none.
/// The caller owns the bytes.
pub fn readProfileSettings(alloc: Allocator) !?[]u8 {
    var paths = try discoverPaths(alloc, ".");
    defer paths.deinit(alloc);
    return readOptionalUserSettingsFile(alloc, paths);
}

/// Reads profile-global connection definitions. Caller owns the registry.
pub fn loadConfiguredProviders(alloc: Allocator) !configured_provider.Registry {
    var paths = try discoverPaths(alloc, ".");
    defer paths.deinit(alloc);
    var settings_reg: ?configured_provider.Registry = null;
    errdefer if (settings_reg) |*reg| reg.deinit(alloc);
    if (try readOptionalUserSettingsFile(alloc, paths)) |bytes| {
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .duplicate_field_behavior = .@"error" });
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSettingsShape;
        if (parsed.value.object.get("providers")) |definitions| {
            settings_reg = try configured_provider.Registry.parse(alloc, definitions);
        }
    }
    return settings_reg orelse .{};
}

/// What to do when a saved session's custom connection changed or was
/// removed after the session was saved (`model_provider.ProviderId.bind`).
/// Its history may go only to that connection, so nothing is sent
/// (`tests/tla/configured_provider/ConfiguredResume.tla`).
pub fn sessionConnectionNotice(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ConfiguredProviderChanged => profile_paths.displayText("This session's custom connection changed in ~/.fx/settings.json after the session was saved: its protocol, base_url, or auth. Change it back, or start a new session."),
        error.ConfiguredProviderRemoved => profile_paths.displayText("This session's custom connection is no longer in ~/.fx/settings.json. Add it back, or start a new session."),
        else => null,
    };
}

/// fx's words when `/provider` picks a custom connection that changed or went
/// away in the settings after fx loaded them, or null for any other error.
pub fn switchConnectionNotice(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ConfiguredProviderChanged => profile_paths.displayText("This custom connection changed in ~/.fx/settings.json after fx started: its protocol, base_url, or auth. Restart fx to use it."),
        error.ConfiguredProviderRemoved => profile_paths.displayText("This custom connection is no longer in ~/.fx/settings.json. Restart fx to update the list."),
        else => null,
    };
}

threadlocal var last_profile_refusal: ?ConfigDiagnosticCause = null;

/// Records or clears the user-profile diagnostic that made startup refuse the file.
pub fn setProfileRefusal(cause: ?ConfigDiagnosticCause) void {
    if (comptime !build_options.libfx) last_profile_refusal = cause;
}

/// fx's words for an error a custom connection's settings caused: the file,
/// the setting's path, and what to do, the header whose environment variable
/// cannot be sent, or a saved session's changed or removed connection. Null
/// for any other error, and when the settings no longer show it. Reads the
/// settings again, so call it only on a failure. Caller owns the message.
pub fn configuredProviderMessage(alloc: Allocator, err: anyerror) Allocator.Error!?[]u8 {
    if (sessionConnectionNotice(err)) |notice| return try alloc.dupe(u8, notice);
    if (configured_provider.failure_advice(err)) |advice| {
        var at: configured_provider.FailurePath = .{};
        const refusal = (try refusedProviderSetting(alloc, &at)) orelse return null;
        if (refusal.err != err) return null;
        const path = at.text();
        if (path.len == 0) return try alloc.print("{s}: providers: {s}", .{ profile_paths.displayText("~/.fx/settings.json"), advice });
        return try alloc.print("{s}: providers.{s}: {s}", .{ profile_paths.displayText("~/.fx/settings.json"), path, advice });
    }
    if (err == error.MissingConfiguredProviderHeader or err == error.InvalidConfiguredProviderHeader) return headerVariableMessage(alloc);
    if (err == error.ConfiguredCommandAuthLimit) {
        return try alloc.dupe(u8, "fx hit its custom-connection limit; restart fx to clear older connections");
    }
    if (!experiment_build.included and err == error.UnsupportedIsolationSetting) {
        return try alloc.print("Stable fx cannot apply hooks, sandbox_execution, or remove_env_secrets in {s}. Use the dev build to keep these settings active.", .{profile_paths.displayText("~/.fx/settings.json")});
    }
    if (err == error.ConfiguredCommandAuthFailed) {
        if (comptime build_options.libfx) return null;
        return commandAuthFailureMessage(alloc);
    }
    if (err == error.InvalidProfileConfiguration) {
        if (comptime build_options.libfx) return null;
        const cause = last_profile_refusal orelse return null;
        last_profile_refusal = null;
        return try allocDiagnosticLine(alloc, .{ .layer = .user, .cause = cause });
    }
    return null;
}

fn detectUnsupportedIsolation(
    user_root: ?std.json.Value,
    workspace_root: []const u8,
    comptime include_experiments: bool,
) UnsupportedIsolation {
    if (comptime include_experiments) return .{};
    const root = user_root orelse return .{};
    if (root != .object) return .{};

    const workspaces: std.json.Value = root.object.get("workspaces") orelse .null;
    const local = if (workspaces == .object) workspaces.object.get(workspace_root) else null;
    return .{
        .hooks = isolationSwitch(local, "hooks") orelse isolationSwitch(root, "hooks") orelse false,
        .sandbox_execution = isolationSwitch(local, "sandbox_execution") orelse isolationSwitch(root, "sandbox_execution") orelse false,
        .remove_env_secrets = isolationSwitch(root, "remove_env_secrets") orelse false,
    };
}

fn isolationSwitch(layer: ?std.json.Value, name: []const u8) ?bool {
    const root = layer orelse return null;
    if (root != .object) return null;
    const group = root.object.get("experimental") orelse return null;
    if (group != .object) return null;
    const value = group.object.get(name) orelse return null;
    return if (value == .bool) value.bool else null;
}

const ProviderRefusal = struct { err: anyerror };

/// The error the profile's providers fail to parse with, leaving in `at` where
/// the refused setting is; null when they parse or cannot be read.
fn refusedProviderSetting(alloc: Allocator, at: *configured_provider.FailurePath) Allocator.Error!?ProviderRefusal {
    var paths = discoverPaths(alloc, ".") catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer paths.deinit(alloc);
    const bytes = (readOptionalUserSettingsFile(alloc, paths) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null) orelse return null;
    defer alloc.free(bytes);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .duplicate_field_behavior = .@"error" }) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const providers = parsed.value.object.get("providers") orelse return null;
    var registry = configured_provider.Registry.parse_located(alloc, providers, at) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = err },
    };
    registry.deinit(alloc);
    return null;
}

/// Names each header whose environment variable cannot be sent, by the rule
/// the transport applies (`configured_provider.header_value`), with its
/// connection: the error doesn't say which connection's request failed, so
/// a message about one header must not stand for another's.
fn headerVariableMessage(alloc: Allocator) Allocator.Error!?[]u8 {
    var registry = loadConfiguredProviders(alloc) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer registry.deinit(alloc);
    var listed: std.ArrayList(u8) = .empty;
    defer listed.deinit(alloc);
    var only: ?[]u8 = null;
    defer if (only) |message| alloc.free(message);
    var count: usize = 0;
    for (registry.definitions) |definition| {
        for (definition.headers) |header| {
            const state = configured_provider.header_value(io_mod.getenv(header.env));
            if (state == .usable) continue;
            count += 1;
            if (count == 1) only = try alloc.print("the header {s} of connection {s} reads {s}, {s}", .{ header.name, definition.id, header.env, headerProblem(state, true) });
            if (count > max_listed_headers) continue;
            if (count > 1) try listed.appendSlice(alloc, "; ");
            try listed.print(alloc, "{s} of connection {s} reads {s}, {s}", .{ header.name, definition.id, header.env, headerProblem(state, false) });
        }
    }
    if (count == 0) return null;
    if (count == 1) {
        defer only = null;
        return only.?;
    }
    const advice = profile_paths.displayText("Set or fix each variable, or remove its header from ~/.fx/settings.json");
    const unlisted = count -| max_listed_headers;
    if (unlisted == 0) return try alloc.print("{d} headers can't be sent: {s}. {s}", .{ count, listed.items, advice });
    return try alloc.print("{d} headers can't be sent: {s} ({d} more). {s}", .{ count, listed.items, unlisted, advice });
}

const max_listed_headers = 3;
const max_command_program_display_bytes: usize = 128;
const max_command_failure_display_bytes: usize = 300;

/// Names each `.command` connection whose last helper run failed, with its
/// program (`argv[0]` only, never later arguments) and terminal-safe message.
fn commandAuthFailureMessage(alloc: Allocator) Allocator.Error!?[]u8 {
    var registry = loadConfiguredProviders(alloc) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer registry.deinit(alloc);
    var listed: std.ArrayList(u8) = .empty;
    defer listed.deinit(alloc);
    var only: ?[]u8 = null;
    defer if (only) |message| alloc.free(message);
    var count: usize = 0;
    const settings_path = profile_paths.displayText("~/.fx/settings.json");
    for (registry.definitions) |definition| {
        const argv = switch (definition.auth) {
            .command => |value| value,
            else => continue,
        };
        const raw_reason = (try command_auth.lastFailure(alloc, definition.binding_identity())) orelse continue;
        defer alloc.free(raw_reason);
        const program = text_utils.utf8PrefixByBytes(argv[0], max_command_program_display_bytes);
        const reason = text_utils.utf8PrefixByBytes(raw_reason, max_command_failure_display_bytes);
        count += 1;
        if (count == 1) {
            only = try alloc.print(
                "the sign-in command of connection {s} ({f}) failed: {s}; run it yourself to sign in, or fix providers.{s}.auth.command in {s}",
                .{ definition.id, text_utils.terminalSafe(program), reason, definition.id, settings_path },
            );
        }
        if (count > max_listed_headers) continue;
        if (count > 1) try listed.appendSlice(alloc, "; ");
        try listed.print(alloc, "{s} ({f}): {s}", .{ definition.id, text_utils.terminalSafe(program), reason });
    }
    if (count == 0) return null;
    if (count == 1) {
        defer only = null;
        return only.?;
    }
    const unlisted = count -| max_listed_headers;
    if (unlisted == 0) {
        return try alloc.print("{d} sign-in commands failed: {s}. Run each yourself to sign in, or fix auth.command in {s}", .{ count, listed.items, settings_path });
    }
    return try alloc.print("{d} sign-in commands failed: {s} ({d} more). Run each yourself to sign in, or fix auth.command in {s}", .{ count, listed.items, unlisted, settings_path });
}

/// Why a header's variable can't be sent; with `fix`, also what to do.
fn headerProblem(state: configured_provider.HeaderValue, fix: bool) []const u8 {
    return switch (state) {
        .usable => "which can be sent",
        .unset => if (fix) profile_paths.displayText("which is not set; set it, or remove the header from ~/.fx/settings.json") else "which is not set",
        .empty => if (fix) profile_paths.displayText("which is empty; set it, or remove the header from ~/.fx/settings.json") else "which is empty",
        .too_long => if (fix)
            std.fmt.comptimePrint("whose value is longer than {d} bytes; shorten it", .{configured_provider.max_header_value_bytes})
        else
            std.fmt.comptimePrint("whose value is longer than {d} bytes", .{configured_provider.max_header_value_bytes}),
        .unsendable => if (fix) "whose value has a character a header can't carry; fix the variable" else "whose value has a character a header can't carry",
    };
}

pub fn loadMergedSettings(alloc: Allocator, workspace_root: []const u8) !Settings {
    var paths = try discoverPaths(alloc, workspace_root);
    defer paths.deinit(alloc);
    return loadMergedSettingsFromPaths(alloc, paths);
}

pub fn loadProfileSettings(alloc: Allocator, workspace_root: []const u8) !Settings {
    var paths = try discoverPathsWithOptionalHome(alloc, io_mod.homeDir(), workspace_root);
    defer paths.deinit(alloc);
    return loadProfileSettingsFromPaths(alloc, paths);
}

pub fn loadProfileSettingsFromHome(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8) !Settings {
    var paths = try discoverPathsFromHome(alloc, home_dir, workspace_root);
    defer paths.deinit(alloc);
    return loadProfileSettingsFromPaths(alloc, paths);
}

pub fn loadProfileSettingsFromFxHome(alloc: Allocator, fx_home: []const u8, workspace_root: []const u8) !Settings {
    const trimmed_workspace = session_store_paths.normalizeWorkspaceRoot(workspace_root);
    if (trimmed_workspace.len == 0) return error.InvalidWorkspaceRoot;
    const settings_path = try std.Io.Dir.path.join(alloc, &.{ fx_home, "settings.json" });
    defer alloc.free(settings_path);
    return loadProfileSettingsFromPaths(alloc, .{
        .user_settings = settings_path,
        .workspace_settings = &.{},
        .workspace_root = @constCast(trimmed_workspace),
    });
}

pub fn loadProjectMcpChoices(
    alloc: Allocator,
    workspace_root: []const u8,
) !ProjectMcpChoiceLoad {
    const home = io_mod.homeDir() orelse return .{};
    return loadProjectMcpChoicesFromHome(alloc, home, workspace_root);
}

pub fn loadProjectMcpChoicesFromHome(
    alloc: Allocator,
    home: []const u8,
    workspace_root: []const u8,
) !ProjectMcpChoiceLoad {
    var store = try settings_store.Store.initFromHome(alloc, home, .read_only);
    defer store.deinit(alloc);
    var primary = try store.loadPrimary(alloc);
    defer primary.deinit(alloc);
    const bytes = switch (primary) {
        .absent => return .{},
        .valid => |value| value,
        .invalid => return error.InvalidSettingsFormat,
        .oversized => return error.SettingsPrimaryTooLarge,
    };
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSettingsFormat;
    const workspaces = parsed.value.object.get("workspaces") orelse return .{};
    if (workspaces != .object) return error.InvalidSettingsFormat;
    const normalized_root = session_store_paths.normalizeWorkspaceRoot(workspace_root);
    const workspace = workspaces.object.get(normalized_root) orelse return .{};

    var result: ProjectMcpChoiceLoad = .{};
    errdefer result.deinit(alloc);
    result.choices = project_config.parseChoices(
        alloc,
        workspace,
        &result.diagnostics,
    ) catch return error.InvalidSettingsFormat;
    return result;
}

/// The settings for `workspace_root`, with `home_dir`'s profile when given,
/// and the default provider as `default_provider` says. Caller owns them.
pub fn loadMergedSettingsFor(alloc: Allocator, home_dir: ?[]const u8, workspace_root: []const u8, default_provider: DefaultProvider) !Settings {
    var paths = try discoverPathsWithOptionalHome(alloc, home_dir, workspace_root);
    defer paths.deinit(alloc);
    return loadMergedSettingsFromPathsFor(alloc, paths, default_provider);
}

pub fn loadMergedSettingsDetailedFromHome(
    alloc: Allocator,
    home_dir: []const u8,
    workspace_root: []const u8,
) !DetailedSettings {
    return loadMergedSettingsDetailedFor(alloc, home_dir, workspace_root, .resolve);
}

pub fn loadMergedSettingsDetailed(alloc: Allocator, workspace_root: []const u8) !DetailedSettings {
    return loadMergedSettingsDetailedFor(alloc, io_mod.homeDir(), workspace_root, .resolve);
}

/// `loadMergedSettingsDetailed` with `home_dir`'s profile when given, and the
/// default provider as `default_provider` says. Caller owns them.
pub fn loadMergedSettingsDetailedFor(
    alloc: Allocator,
    home_dir: ?[]const u8,
    workspace_root: []const u8,
    default_provider: DefaultProvider,
) !DetailedSettings {
    var settings = Settings{};
    errdefer settings.deinit(alloc);
    var diagnostics: std.ArrayList(ConfigDiagnostic) = .empty;
    errdefer {
        for (diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        diagnostics.deinit(alloc);
    }
    var sources = ConfigSources{};
    var permission_sources = PermissionSourceViews{};
    errdefer permission_sources.deinit(alloc);
    var prompt_history_store_allowed = home_dir != null;
    var additional_directories: ?[][]u8 = null;
    errdefer if (additional_directories) |paths| freeStringSlice(alloc, paths);
    var additional_directory_sources: ?[][]u8 = null;
    errdefer if (additional_directory_sources) |paths| freeStringSlice(alloc, paths);
    var layer_uses: LayerUses = .{};
    const detailed_merge_state: DetailedSettingsMergeState = .{
        .settings = &settings,
        .sources = &sources,
        .layer_uses = &layer_uses,
        .permission_sources = &permission_sources,
        .diagnostics = &diagnostics,
        .prompt_history_store_allowed = &prompt_history_store_allowed,
    };

    var user_root: ?std.json.Parsed(std.json.Value) = null;
    defer if (user_root) |*parsed| parsed.deinit();

    if (home_dir) |home| {
        var store: ?settings_store.Store = settings_store.Store.initFromHomeTighteningReadOnly(alloc, home) catch |err| blk: {
            prompt_history_store_allowed = false;
            try diagnostics.append(alloc, .{
                .layer = .user,
                .cause = diagnosticCauseForUserStoreError(err),
            });
            break :blk null;
        };
        if (store) |*usable_store| {
            defer usable_store.deinit(alloc);
            var primary = usable_store.loadPrimary(alloc) catch |err| blk: {
                prompt_history_store_allowed = false;
                try diagnostics.append(alloc, .{
                    .layer = .user,
                    .cause = diagnosticCauseForUserStoreError(err),
                });
                break :blk settings_store.PrimaryLoad.absent;
            };
            defer primary.deinit(alloc);
            const is_active_home = if (io_mod.homeDir()) |env_home| std.mem.eql(u8, env_home, home) else false;
            switch (primary) {
                .absent => {
                    if (is_active_home) gateway_endpoint.seedFromProfileValue(null);
                },
                .invalid => {
                    prompt_history_store_allowed = false;
                    try diagnostics.append(alloc, .{ .layer = .user, .cause = .malformed_settings });
                    if (usable_store.newestValidBackupPath(alloc) catch null) |recovery_path| {
                        try diagnostics.append(alloc, .{
                            .layer = .user,
                            .cause = .manual_backup_available,
                            .recovery_path = recovery_path,
                        });
                    }
                },
                .oversized => {
                    prompt_history_store_allowed = false;
                    try diagnostics.append(alloc, .{ .layer = .user, .cause = .settings_too_large });
                    if (usable_store.newestValidBackupPath(alloc) catch null) |recovery_path| {
                        try diagnostics.append(alloc, .{
                            .layer = .user,
                            .cause = .manual_backup_available,
                            .recovery_path = recovery_path,
                        });
                    }
                },
                .valid => |bytes| {
                    user_root = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .allocate = .alloc_always });
                    if (user_root.?.value != .object) {
                        prompt_history_store_allowed = false;
                        try diagnostics.append(alloc, .{ .layer = .user, .cause = .malformed_settings });
                        user_root.?.deinit();
                        user_root = null;
                    } else if (is_active_home) {
                        gateway_endpoint.seedFromProfileValue(user_root.?.value);
                    }
                },
            }
            if (usable_store.tightened.any()) {
                try diagnostics.append(alloc, .{ .layer = .user, .cause = .private_state_permissions_tightened });
            }
        }
    }

    const project_path = try std.Io.Dir.path.join(alloc, &.{ workspace_root, ".fx.json" });
    defer alloc.free(project_path);
    const project_text = readOptionalFile(alloc, project_path) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        try diagnostics.append(alloc, .{
            .layer = .project,
            .cause = switch (err) {
                error.StreamTooLong => .settings_too_large,
                error.DurablePathUnsafe => .durable_path_unsafe,
                else => .malformed_settings,
            },
        });
        break :blk null;
    };
    defer if (project_text) |text| alloc.free(text);
    if (project_text) |text| {
        if (std.json.parseFromSlice(std.json.Value, alloc, text, .{})) |parsed_value| {
            var parsed = parsed_value;
            defer parsed.deinit();
            if (parsed.value != .object) {
                try diagnostics.append(alloc, .{ .layer = .project, .cause = .malformed_settings });
            } else {
                try appendIgnoredProjectProfileSettingDiagnostics(alloc, &diagnostics, parsed.value);
                try mergeDetailedSettingsLayer(
                    alloc,
                    &detailed_merge_state,
                    parsed.value,
                    .project,
                    .project,
                    .project,
                    .none,
                );
            }
        } else |err| {
            if (err == error.OutOfMemory) return err;
            try diagnostics.append(alloc, .{ .layer = .project, .cause = .malformed_settings });
        }
    }

    if (user_root) |parsed| {
        try mergeUserProfileLayers(alloc, &detailed_merge_state, parsed.value, workspace_root, .{ .canonical = &additional_directories, .sources = &additional_directory_sources });
    }

    if (user_root) |parsed| try appendOlderToolPlacementNote(alloc, &diagnostics, parsed.value, workspace_root);

    const profile_provider = if (settings.provider) |named| named.bind(settings.providers orelse .{}) catch null else null;
    try resolve_provider_selection(&settings, default_provider);
    if (modelEnvOverride() != null) {
        const override_provider = model_provider.NameKey.fromProvider(settings.provider orelse .gateway);
        sources.models.set(override_provider, .process_override) catch |err| switch (err) {
            error.TooManyModelPreferences => debug_trace.logf(
                "config",
                "dropping process model override provenance provider={s}: provenance table holds at most {d} provider names",
                .{ override_provider.label(), model_preferences.max_preferences },
            ),
        };
    }
    var refused = try applyEnvSettingOverrides(alloc, &settings);
    const ultrafast_mode_env_override: ?bool = switch (ultrafastModeEnvOverride()) {
        .unset => null,
        .value => |enabled| enabled,
        .invalid => blk: {
            debug_trace.logf("config", "refusing invalid FX_ULTRAFAST value", .{});
            refused.insert(.ultrafast_mode);
            break :blk null;
        },
    };
    if (permissionModeEnvOverride() == .invalid) {
        debug_trace.logf("config", "refusing invalid FX_PERMISSION_MODE value", .{});
        refused.insert(.permission_mode);
    }
    // Applied where they are used (`resolveMaxAgentSteps`,
    // `resolveAutoCompactPercent`), as FX_PERMISSION_MODE is.
    if (maxAgentStepsEnvOverride() == .invalid) {
        debug_trace.logf("config", "refusing invalid FX_MAX_AGENT_STEPS value", .{});
        refused.insert(.max_agent_steps);
    }
    if (autoCompactPercentEnvOverride() == .invalid) {
        debug_trace.logf("config", "refusing invalid FX_AUTO_COMPACT_PERCENT value", .{});
        refused.insert(.auto_compact_percent);
    }
    var refused_overrides = refused.iterator();
    while (refused_overrides.next()) |override| {
        try diagnostics.append(alloc, .{ .layer = .user, .cause = refusedCause(override) });
    }
    if (comptime !build_options.libfx) {
        if (try net_proxy.ignoredProxyNote(alloc, io_mod.getenv)) |text| {
            errdefer alloc.free(text);
            try diagnostics.append(alloc, .{ .layer = .user, .cause = .unsupported_proxy, .message = text });
        }
        if (try refusedGatewayBaseUrlWarning(alloc)) |text| {
            errdefer alloc.free(text);
            try diagnostics.append(alloc, .{ .layer = .user, .cause = .refused_gateway_base_url, .message = text });
        }
    }

    return .{
        .settings = settings,
        .diagnostics = try diagnostics.toOwnedSlice(alloc),
        .model_source = sources.models.get(model_provider.NameKey.fromProvider(settings.provider orelse .gateway)),
        .sources = sources,
        .layer_uses = layer_uses,
        .profile_provider = profile_provider,
        .ultrafast_mode_env_override = ultrafast_mode_env_override,
        .permission_sources = permission_sources,
        .prompt_history_store_allowed = prompt_history_store_allowed,
        .additional_directories = additional_directories,
        .additional_directory_sources = additional_directory_sources,
        .unsupported_isolation = detectUnsupportedIsolation(
            if (user_root) |parsed| parsed.value else null,
            workspace_root,
            experiment_build.included,
        ),
    };
}

/// The startup warning for a refused `FX_GATEWAY_BASE_URL`, or null when the variable is unset or accepted.
fn refusedGatewayBaseUrlWarning(alloc: Allocator) error{OutOfMemory}!?[]u8 {
    const value = io_mod.getenv(gateway_base_url.env_name);
    return switch (gateway_base_url.decide(value)) {
        .refused => |refusal| try gateway_base_url.warningText(alloc, value.?, refusal),
        .unset, .accepted => null,
    };
}

const ParsedAdditionalDirectories = struct {
    canonical: [][]u8,
    sources: [][]u8,
};

/// A boolean `FX_*` override.
const EnvBool = union(enum) {
    /// Absent or blank.
    unset,
    value: bool,
    /// Text that is not one of `types.env_bool_words`, which startup refuses.
    invalid,
};

fn envBoolOverride(name: []const u8) EnvBool {
    const text = envOverrideText(name) orelse return .unset;
    const value = types.parseEnvBool(text) orelse return .invalid;
    return .{ .value = value };
}

/// FX_ULTRAFAST, the process-only paid lane override. A malformed value
/// cannot widen cost: startup refuses it.
pub fn ultrafastModeEnvOverride() EnvBool {
    return envBoolOverride("FX_ULTRAFAST");
}

/// FX_PROVIDER_STRICT.
pub fn providerStrictEnvOverride() EnvBool {
    return envBoolOverride("FX_PROVIDER_STRICT");
}

/// FX_PROVIDER_ORDER's text, by `envOverrideText`; `provider_order.parse`
/// reads it.
pub fn providerOrderEnvOverride() ?[]const u8 {
    return envOverrideText("FX_PROVIDER_ORDER");
}

/// FX_MAX_AGENT_STEPS, which startup refuses when it is not a whole number.
pub fn maxAgentStepsEnvOverride() agent_steps.Override {
    return agent_steps.parseOverride(envOverrideText("FX_MAX_AGENT_STEPS"));
}

/// FX_AUTO_COMPACT_PERCENT, which startup refuses outside its range.
pub fn autoCompactPercentEnvOverride() auto_compact_percent.Override {
    return auto_compact_percent.parseOverride(envOverrideText("FX_AUTO_COMPACT_PERCENT"));
}

/// The step limit a run uses: `FX_MAX_AGENT_STEPS`, else `configured`, else
/// `fallback`. Startup refuses an `FX_MAX_AGENT_STEPS` that is not a whole
/// number, so only a diagnostic command, such as `fx doctor`, goes past one.
pub fn resolveMaxAgentSteps(configured: ?usize, fallback: usize) usize {
    return switch (maxAgentStepsEnvOverride()) {
        .value => |steps| steps,
        .unset, .invalid => agent_steps.resolveMaxAgentSteps(configured, fallback),
    };
}

/// The automatic compaction percent a run uses: `FX_AUTO_COMPACT_PERCENT`,
/// else `configured`, else the default. Startup refuses a value outside the
/// range, as `resolveMaxAgentSteps` says.
pub fn resolveAutoCompactPercent(configured: ?u8) u8 {
    return switch (autoCompactPercentEnvOverride()) {
        .value => |percent| percent,
        .unset, .invalid => configured orelse auto_compact_percent.default_percent,
    };
}

const ReviewModelEnv = union(enum) {
    /// Absent or blank.
    unset,
    /// Borrows process environment storage.
    model: []const u8,
    /// Text `settings_store.validateModel` refuses, which startup refuses.
    invalid,
};

/// FX_REVIEW_MODEL, trimmed.
pub fn reviewModelEnvOverride() ReviewModelEnv {
    const text = envOverrideText("FX_REVIEW_MODEL") orelse return .unset;
    settings_store.validateModel(text) catch return .invalid;
    return .{ .model = text };
}

fn parseAdditionalDirectories(
    alloc: Allocator,
    workspace_root: []const u8,
    value: std.json.Value,
) !ParsedAdditionalDirectories {
    if (value != .array) return error.InvalidAdditionalDirectories;

    var raw_paths: std.ArrayList([]const u8) = .empty;
    defer raw_paths.deinit(alloc);
    for (value.array.items) |item| {
        if (item != .string) return error.InvalidAdditionalDirectories;
        if (raw_paths.items.len >= workspace_access.max_additional_directories) {
            return error.InvalidAdditionalDirectories;
        }
        for (raw_paths.items) |path| {
            if (std.mem.eql(u8, path, item.string)) return error.InvalidAdditionalDirectories;
        }
        try raw_paths.append(alloc, item.string);
    }

    var access = workspace_access.WorkspaceAccess.init(
        alloc,
        workspace_root,
        raw_paths.items,
        &.{},
        false,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidAdditionalDirectories,
    };
    defer access.deinit(alloc);
    const canonical = try access.savedDirectoriesAlloc(alloc);
    errdefer freeStringSlice(alloc, canonical);
    return .{
        .canonical = canonical,
        .sources = try access.savedSourcePathsAlloc(alloc),
    };
}

fn hasLegacyWorkspacePreferences(root: std.json.Value) bool {
    if (root != .object) return false;
    const workspaces = root.object.get("workspaces") orelse return false;
    if (workspaces != .object) return false;

    var iterator = workspaces.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const workspace = entry.value_ptr.object;
        inline for (&.{
            "model",
            "effort",
            "fast_mode",
            "ultrafast_mode",
            "fast_mode_model_bound",
            "slash_menu_categories",
            "collapse_tool_calls",
        }) |key| {
            if (workspace.contains(key)) return true;
        }
        if (workspace.get("prompt_history")) |value| {
            if (value == .object and value.object.contains("enabled")) return true;
        }
        for ([_][]const u8{ comptime settings_keys.olderName("status_line").?, "status_line" }) |name| {
            if (workspace.get(name)) |value| {
                if (value == .object and
                    (value.object.contains("context") or
                        value.object.contains("session")))
                {
                    return true;
                }
            }
        }
    }
    return false;
}

fn appendIgnoredProjectProfileSettingDiagnostics(
    alloc: Allocator,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    root: std.json.Value,
) !void {
    if (root != .object) return;
    var iterator = root.object.iterator();
    while (iterator.next()) |entry| {
        if (!settings_keys.ignoredInProject(entry.key_ptr.*)) continue;
        try diagnostics.append(alloc, .{
            .layer = .project,
            .cause = .ignored_project_user_only_setting,
            .setting_key = try alloc.dupe(u8, entry.key_ptr.*),
        });
    }
}

/// The profile layer parse is atomic: one malformed field discards every
/// field, including provider routing. When that happens, re-parse only the
/// provider routing triple (connections, selection, per-provider models)
/// through the same layer-scoped parser so a broken sibling (for example a
/// mistyped effort) cannot silently drop the configured connection and fall
/// back to Gateway. The layer scope is identical to normal parsing, so
/// workspace override provider definitions stay ignored here too. Returns
/// true when the layer declared routing that is now installed; errors when
/// the routing fields themselves are broken.
/// The keys `salvageProviderRouting` takes from a layer the loader refused.
const salvaged_routing_keys = [_][]const u8{ "provider", "providers", "models" };

fn salvageProviderRouting(alloc: Allocator, settings: *Settings, sources: *ConfigSources, value: std.json.Value, layer: SettingsLayer, source: ConfigSource) error{ OutOfMemory, InvalidProviderRouting }!bool {
    var routing_only: std.json.ObjectMap = .empty;
    defer routing_only.deinit(alloc);
    for (salvaged_routing_keys) |key| {
        const field = value.object.get(key) orelse continue;
        routing_only.put(alloc, key, field) catch return error.OutOfMemory;
    }
    if (routing_only.count() == 0) return false;
    var salvaged = parseSettingsValueForLayer(alloc, .{ .object = routing_only }, layer, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProviderRouting,
    };
    defer salvaged.deinit(alloc);
    if (salvaged.provider == null and salvaged.providers == null and salvaged.models.isEmpty()) return false;
    updateConfigSources(sources, salvaged, source);
    if (salvaged.providers) |registry| {
        if (settings.providers) |*old| old.deinit(alloc);
        settings.providers = registry;
        salvaged.providers = null;
    }
    if (salvaged.provider) |provider| settings.provider = provider;
    settings.models.mergeOwnedFrom(alloc, &salvaged.models) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManyModelPreferences => return error.InvalidProviderRouting,
    };
    return true;
}

fn updateConfigSources(sources: *ConfigSources, settings: Settings, source: ConfigSource) void {
    for (settings.models.entries.items) |entry| sources.models.set(entry.provider, source) catch |err| switch (err) {
        error.TooManyModelPreferences => debug_trace.logf(
            "config",
            "dropping model provenance provider={s} source={s}: provenance table holds at most {d} provider names",
            .{ entry.provider.label(), @tagName(source), model_preferences.max_preferences },
        ),
    };
    if (settings.permission_mode != null) sources.permission_mode = source;
    if (settings.effort != null) sources.effort = source;
    if (settings.fast_mode != null) sources.fast_mode = source;
    if (settings.ultrafast_mode != null) sources.ultrafast_mode = source;
    if (settings.fast_mode_model_bound != null) sources.fast_mode_model_bound = source;
    if (settings.prompt_history_enabled != null) sources.prompt_history_enabled = source;
    if (settings.statusline_context != null) sources.statusline_context = source;
    if (settings.statusline_session != null) sources.statusline_session = source;
    if (settings.notification_turn_end != null) sources.notification_turn_end = source;
    if (settings.notification_attention_required != null) sources.notification_attention_required = source;
    if (settings.notification_max != null) sources.notification_max = source;
    if (settings.theme != null) sources.theme = source;
}

const DetailedPermissionSource = enum {
    none,
    user,
    local,
};

const DetailedSettingsMergeState = struct {
    settings: *Settings,
    sources: *ConfigSources,
    layer_uses: *LayerUses,
    permission_sources: *PermissionSourceViews,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    prompt_history_store_allowed: *bool,
};

const AdditionalDirectoriesOut = struct {
    canonical: *?[][]u8,
    sources: *?[][]u8,
};

fn mergeUserProfileLayers(alloc: Allocator, state: *const DetailedSettingsMergeState, root: std.json.Value, workspace_root: []const u8, extra_dirs: ?AdditionalDirectoriesOut) !void {
    if (extra_dirs != null) {
        if (root.object.contains("additional_directories")) {
            const key = try alloc.dupe(u8, "additional_directories");
            errdefer alloc.free(key);
            try state.diagnostics.append(alloc, .{ .layer = .user, .cause = .invalid_additional_directories, .setting_key = key });
        }
        if (hasLegacyWorkspacePreferences(root)) {
            try state.diagnostics.append(alloc, .{ .layer = .user, .cause = .legacy_workspace_preferences });
        }
    }
    try mergeDetailedSettingsLayer(alloc, state, root, .profile, .user, .user_global, .user);

    const workspaces_value = root.object.get("workspaces") orelse return;
    if (workspaces_value != .object) {
        try state.diagnostics.append(alloc, .{ .layer = .user, .cause = .malformed_settings });
        return;
    }
    const workspace_value = workspaces_value.object.get(workspace_root) orelse return;
    if (workspace_value != .object) {
        try state.diagnostics.append(alloc, .{ .layer = .user, .cause = .malformed_settings });
        return;
    }
    if (extra_dirs) |out| {
        if (workspace_value.object.get("additional_directories")) |value| {
            const parsed_directories = parseAdditionalDirectories(alloc, workspace_root, value) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                const key = try alloc.dupe(u8, "additional_directories");
                errdefer alloc.free(key);
                try state.diagnostics.append(alloc, .{ .layer = .user, .cause = .invalid_additional_directories, .setting_key = key });
                break :blk null;
            };
            if (parsed_directories) |directories| {
                out.canonical.* = directories.canonical;
                out.sources.* = directories.sources;
            }
        }
    }
    try mergeDetailedSettingsLayer(alloc, state, workspace_value, .profile, .user, .user_workspace, .local);
}

/// Owned permission rules read from profile `settings.json`. Caller owns both fields.
const ProfilePermissionSnapshot = struct {
    effective: types.PermissionRuleSet = .{},
    sources: PermissionSourceViews = .{},

    pub fn deinit(self: *ProfilePermissionSnapshot, alloc: Allocator) void {
        self.effective.deinit(alloc);
        self.sources.deinit(alloc);
        self.* = .{};
    }
};

/// Outcome of reading profile permissions without modifying disk or active state.
pub const ProfilePermissionLoad = union(enum) {
    ok: ProfilePermissionSnapshot,
    rejected: ConfigDiagnosticCause,
    writable_by_others,

    pub fn deinit(self: *ProfilePermissionLoad, alloc: Allocator) void {
        switch (self.*) {
            .ok => |*snapshot| snapshot.deinit(alloc),
            .rejected, .writable_by_others => {},
        }
        self.* = undefined;
    }
};

fn reject(cause: ConfigDiagnosticCause) ProfilePermissionLoad {
    std.debug.assert((ConfigDiagnostic{ .layer = .user, .cause = cause }).ignoresFile());
    return .{ .rejected = cause };
}

fn profileStoreErrorCause(err: anyerror) ConfigDiagnosticCause {
    return if (err == error.StreamTooLong) .settings_too_large else diagnosticCauseForUserStoreError(err);
}

fn profileStoreFailure(err: anyerror) Allocator.Error!ProfilePermissionLoad {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Non-tightening .read_only opens only return this error at settings_store.zig:529,911
        // when group or other write bits are set.
        error.PrivateStatePermissionsUnsupported => .writable_by_others,
        else => reject(profileStoreErrorCause(err)),
    };
}

/// Parses profile `settings.json` bytes into owned permission rules without touching disk or `.fx.json`.
pub fn parseProfilePermissions(alloc: Allocator, bytes: []const u8, workspace_root: []const u8, default_provider: DefaultProvider, provider_env: ?[]const u8) Allocator.Error!ProfilePermissionLoad {
    if (bytes.len > max_settings_bytes) return reject(.settings_too_large);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else reject(.malformed_settings);
    };
    defer parsed.deinit();
    if (parsed.value != .object) return reject(.malformed_settings);

    var settings: Settings = .{};
    defer settings.deinit(alloc);
    var diagnostics: std.ArrayList(ConfigDiagnostic) = .empty;
    defer {
        for (diagnostics.items) |*d| d.deinit(alloc);
        diagnostics.deinit(alloc);
    }
    var sources: ConfigSources = .{};
    var layer_uses: LayerUses = .{};
    var permission_sources: PermissionSourceViews = .{};
    defer permission_sources.deinit(alloc);
    var prompt_history_store_allowed = false;
    const state: DetailedSettingsMergeState = .{
        .settings = &settings,
        .sources = &sources,
        .layer_uses = &layer_uses,
        .permission_sources = &permission_sources,
        .diagnostics = &diagnostics,
        .prompt_history_store_allowed = &prompt_history_store_allowed,
    };

    mergeUserProfileLayers(alloc, &state, parsed.value, workspace_root, null) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else reject(diagnosticCauseForParseError(err));
    };
    for (diagnostics.items) |d| switch (d.layer) {
        .user => if (d.ignoresFile()) return reject(d.cause),
        .project => return reject(.malformed_settings),
    };
    resolveProviderSelectionWithEnv(&settings, default_provider, provider_env) catch |err| return reject(diagnosticCauseForParseError(err));

    var effective: types.PermissionRuleSet = .{};
    if (settings.has_permission_rules) {
        effective = settings.permission_rules;
        settings.permission_rules = .{};
        settings.has_permission_rules = false;
    }
    const owned_sources = permission_sources;
    permission_sources = .{};
    return .{ .ok = .{ .effective = effective, .sources = owned_sources } };
}

/// Reads profile `settings.json` strictly read-only without tightening modes, creating files, or reading `.fx.json`.
pub fn loadProfilePermissionsReadOnly(alloc: Allocator, home_dir: ?[]const u8, workspace_root: []const u8, default_provider: DefaultProvider) Allocator.Error!ProfilePermissionLoad {
    const home = home_dir orelse return .{ .ok = .{} };
    var store = settings_store.Store.initFromHome(alloc, home, .read_only) catch |err| {
        return profileStoreFailure(err);
    };
    defer store.deinit(alloc);
    var primary = store.loadPrimary(alloc) catch |err| {
        return profileStoreFailure(err);
    };
    defer primary.deinit(alloc);
    return switch (primary) {
        .absent => .{ .ok = .{} },
        .invalid => reject(.malformed_settings),
        .oversized => reject(.settings_too_large),
        .valid => |bytes| parseProfilePermissions(alloc, bytes, workspace_root, default_provider, providerEnvOverride()),
    };
}

fn mergeDetailedSettingsLayer(
    alloc: Allocator,
    state: *const DetailedSettingsMergeState,
    value: std.json.Value,
    settings_layer: SettingsLayer,
    diagnostic_layer: ConfigLayer,
    source: ConfigSource,
    permission_source: DetailedPermissionSource,
) !void {
    if (parseSettingsValueForLayer(
        alloc,
        value,
        if (source == .user_workspace) .profile_workspace else settings_layer,
        source != .user_workspace,
    )) |layer_settings| {
        var incoming = layer_settings;
        defer incoming.deinit(alloc);
        incoming.context_limits.retag(switch (source) {
            .user_global => .user_global,
            .user_workspace => .user_workspace,
            else => .compiled_default,
        });
        if (source == .user_workspace) dropWorkspaceEntryUnread(&incoming);
        updateConfigSources(state.sources, incoming, source);
        if (incoming.has_permission_rules) {
            switch (permission_source) {
                .none => {},
                .user => {
                    state.permission_sources.user.deinit(alloc);
                    state.permission_sources.user = try types.dupePermissionRuleSet(alloc, incoming.permission_rules);
                },
                .local => {
                    state.permission_sources.local.deinit(alloc);
                    state.permission_sources.local = try types.dupePermissionRuleSet(alloc, incoming.permission_rules);
                    state.permission_sources.user_shadowed_by_local = hasAllowRule(state.permission_sources.user.rules);
                },
            }
        }
        if (incoming.providers) |providers| {
            try appendProviderWarnings(alloc, state.diagnostics, diagnostic_layer, providers);
        }
        if (incoming.takeShortcutProblem()) |key| {
            errdefer alloc.free(key);
            try state.diagnostics.append(alloc, .{
                .layer = diagnostic_layer,
                .cause = .invalid_shortcuts,
                .setting_key = key,
            });
        }
        if (comptime experiment_build.included) {
            if (incoming.intercom_ignored) |ignored| {
                const shown = try alloc.dupe(u8, ignored.text());
                errdefer alloc.free(shown);
                try state.diagnostics.append(alloc, .{ .layer = diagnostic_layer, .cause = .invalid_intercom, .setting_key = shown });
            }
        }
        inline for (@typeInfo(IgnoredFields).@"struct".field_names, @typeInfo(IgnoredFields).@"struct".field_types) |name, T| {
            if (T == bool and @field(incoming.ignored_fields, name)) {
                try state.diagnostics.append(alloc, .{ .layer = diagnostic_layer, .cause = @field(ConfigDiagnosticCause, name) });
            }
        }
        try mergeSettings(state.settings, &incoming, alloc);
        state.layer_uses.record(source, .merged);
    } else |err| {
        if (err == error.OutOfMemory) return err;
        if (diagnostic_layer == .user and value == .object) {
            const salvaged = salvageProviderRouting(alloc, state.settings, state.sources, value, if (source == .user_workspace) .profile_workspace else settings_layer, source) catch |salvage_err| switch (salvage_err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidProviderRouting => return err,
            };
            if (salvaged) state.layer_uses.record(source, .routing_only);
            if (salvaged) if (state.settings.providers) |providers| {
                try appendProviderWarnings(alloc, state.diagnostics, diagnostic_layer, providers);
            };
        }
        if (diagnostic_layer == .user and err == error.InvalidModelValue) state.prompt_history_store_allowed.* = false;
        try state.diagnostics.append(alloc, .{
            .layer = diagnostic_layer,
            .cause = diagnosticCauseForParseError(err),
        });
    }
}

/// One note for the profile's `tool_placement` values in an older word, at
/// its top level and in this folder's entry, unless startup ignores the file
/// and says why.
fn appendOlderToolPlacementNote(
    alloc: Allocator,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    root: std.json.Value,
    workspace_root: []const u8,
) Allocator.Error!void {
    for (diagnostics.items) |diagnostic| {
        if (diagnostic.layer == .user and (diagnostic.ignoresFile() or diagnostic.cause == .invalid_tool_placement)) return;
    }
    var entries: tool_placement.OlderEntries = .{};
    if (root.object.get("tool_placement")) |value| entries.collect(value, .top_level);
    if (root.object.get("workspaces")) |workspaces| if (workspaces == .object) {
        if (workspaces.object.get(workspace_root)) |folder| if (folder == .object) {
            if (folder.object.get("tool_placement")) |value| entries.collect(value, .folder_entry);
        };
    };
    if (entries.len == 0) return;
    const listed = try alloc.print("{f}", .{&entries});
    errdefer alloc.free(listed);
    var note: std.Io.Writer.Allocating = .init(alloc);
    errdefer note.deinit();
    note.writer.print("In {s}, ", .{diagnosticFile(.user)}) catch return error.OutOfMemory;
    writeOlderToolPlacementProblem(&note.writer, text_utils.terminalSafe(listed)) catch return error.OutOfMemory;
    const message = try note.toOwnedSlice();
    errdefer alloc.free(message);
    try diagnostics.append(alloc, .{
        .layer = .user,
        .cause = .older_tool_placement_words,
        .setting_key = listed,
        .message = message,
    });
}

/// "tool_placement uses older words: web_search is toolbox, now called
/// on_demand. ...", as startup's note and `fx doctor` say it.
fn writeOlderToolPlacementProblem(writer: *std.Io.Writer, entries: anytype) std.Io.Writer.Error!void {
    try writer.print("tool_placement uses older words: {f}. They work the same, and keep working", .{entries});
}

fn appendProviderWarnings(
    alloc: Allocator,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    layer: ConfigLayer,
    providers: configured_provider.Registry,
) Allocator.Error!void {
    for (providers.warnings) |warning| {
        const owned = try alloc.dupe(u8, warning);
        errdefer alloc.free(owned);
        try diagnostics.append(alloc, .{
            .layer = layer,
            .cause = .reserved_provider_id,
            .setting_key = owned,
        });
    }
}

fn diagnosticCauseForParseError(err: anyerror) ConfigDiagnosticCause {
    return switch (err) {
        error.InvalidModelValue => .invalid_model_id,
        else => .malformed_settings,
    };
}

fn diagnosticCauseForUserStoreError(err: anyerror) ConfigDiagnosticCause {
    return switch (err) {
        error.DurablePathUnsafe => .durable_path_unsafe,
        error.PrivateStatePermissionsUnsupported => .private_state_permissions_unsupported,
        else => .malformed_settings,
    };
}

/// A `first_call_tool_choice` text as the settings reader takes it: trimmed,
/// in any case. Null for text it ignores.
fn readFirstCallToolChoice(text: []const u8) ?types.ToolChoice {
    return types.ToolChoice.parse(trimSettingText(text));
}

const removed_review_model_notice = "Jev is no longer available. fx uses its default safety check now.";
pub fn isRemovedReviewerModel(model: []const u8) bool {
    const trimmed = trimSettingText(model);
    return std.ascii.startsWithIgnoreCase(trimmed, "typesafeai/") or
        std.ascii.startsWithIgnoreCase(trimmed, "typesafe-ai/");
}

/// A `review_model` text as the settings reader keeps it: trimmed.
fn readReviewModel(text: []const u8) []const u8 {
    return trimSettingText(text);
}

fn trimSettingText(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

/// The value that a settings layer's `raw` value gives `key`, written as
/// `fx config get` shows the value in use. It reads `raw` the way the
/// readers in this file do, so another case, spaces around a word, an older
/// word, or a null that means the default give the value they stand for.
/// `raw` itself for a key whose value is read as written; null for a value
/// the reader refuses or ignores. Strings borrow from `raw`.
pub fn valueAsRead(key: []const u8, raw: std.json.Value) ?std.json.Value {
    const eql = std.mem.eql;
    if (eql(u8, key, "effort") and raw == .null) return .{ .string = auto_effort.label() };
    if (raw != .string) return raw;
    const text = raw.string;
    if (eql(u8, key, "effort")) {
        // A named effort keeps its text; only the words for auto change.
        const effort = types.ReasoningEffort.parse(text) orelse return null;
        return .{ .string = if (effort == .auto) auto_effort.label() else text };
    }
    if (eql(u8, key, "first_call_tool_choice")) return .{ .string = (readFirstCallToolChoice(text) orelse return null).label() };
    if (eql(u8, key, "permission_mode")) return .{ .string = (parsePermissionMode(text) orelse return null).label() };
    if (eql(u8, key, "provider")) {
        const provider = model_provider.parse(text) orelse return null;
        // A configured provider is named as written.
        return .{ .string = if (provider == .configured) text else builtinProviderLabel(provider) };
    }
    if (eql(u8, key, "review_model")) {
        const model = readReviewModel(text);
        return if (model.len == 0) null else .{ .string = model };
    }
    if (eql(u8, key, "update_channel")) return .{ .string = (update_target.Channel.parse(text) orelse return null).label() };
    if (tool_placement.toolOfKey(key) != null) return .{ .string = @tagName(tool_placement.Placement.parse(text) orelse return null) };
    return raw;
}

const auto_effort: types.ReasoningEffort = .auto;

fn builtinProviderLabel(provider: model_provider.ProviderId) []const u8 {
    return switch (provider) {
        .configured => unreachable,
        else => provider.label(),
    };
}

pub fn parsePermissionMode(raw: []const u8) ?types.PermissionMode {
    return types.PermissionMode.parse(raw);
}

const PermissionModeEnv = union(enum) {
    /// Absent or blank.
    unset,
    mode: types.PermissionMode,
    /// A value that names no mode, which startup refuses
    /// (`types.RefusedEnvOverride.permission_mode`).
    invalid,
};

/// `FX_PERMISSION_MODE`, trimmed. Every reader of the variable goes through
/// it, so the loader refuses exactly the values the session would not use.
pub fn permissionModeEnvOverride() PermissionModeEnv {
    const text = envOverrideText("FX_PERMISSION_MODE") orelse return .unset;
    const mode = parsePermissionMode(text) orelse return .invalid;
    return .{ .mode = mode };
}

/// The permission mode a run uses: `FX_PERMISSION_MODE`, else `configured`,
/// the saved mode, else the default. Startup refuses an `FX_PERMISSION_MODE`
/// that names no mode, so only a diagnostic command, such as `fx status` or
/// `fx doctor`, goes past one to the saved mode.
pub fn resolvePermissionMode(configured: ?types.PermissionMode) types.PermissionMode {
    return switch (permissionModeEnvOverride()) {
        .mode => |mode| mode,
        .unset, .invalid => configured orelse default_permission_mode,
    };
}

fn parsePermissionAction(raw: []const u8) ?types.PermissionAction {
    if (std.ascii.eqlIgnoreCase(raw, "allow")) return .allow;
    if (std.ascii.eqlIgnoreCase(raw, "ask")) return .ask;
    if (std.ascii.eqlIgnoreCase(raw, "deny")) return .deny;
    return null;
}

pub fn makeAbsolutePath(path_abs: []const u8) !void {
    const zio = io_mod.getIo();
    var root = try std.Io.Dir.openDirAbsolute(zio, "/", .{});
    defer root.close(zio);

    const relative_to_root = std.mem.trimStart(u8, path_abs, "/");
    if (relative_to_root.len == 0) return;
    try root.createDirPath(zio, relative_to_root);
}

pub const AllowlistResetScope = settings_store.AllowlistResetScope;
const PermissionMutation = settings_store.PermissionMutation;
pub const PermissionScope = settings_store.PermissionScope;
pub const StatuslineItem = settings_store.StatuslineItem;
pub const UserSettingsPatch = settings_store.UserSettingsPatch;
pub const WorkspaceDirectoryMutation = settings_store.WorkspaceDirectoryMutation;
pub const CommitOutcome = settings_store.CommitOutcome;
pub const LegacyCleanup = settings_store.LegacyCleanup;

pub const CommitFailure = struct {
    err: anyerror,
    cleanup: LegacyCleanup = .{},
    /// The path that failed, when the save got as far as fx's folder.
    path: ?settings_store.SavePath = null,

    pub fn deinit(self: *CommitFailure, alloc: Allocator) void {
        self.cleanup.deinit(alloc);
        self.* = undefined;
    }
};

pub const CommitAttempt = union(enum) {
    outcome: CommitOutcome,
    failure: CommitFailure,

    pub fn deinit(self: *CommitAttempt, alloc: Allocator) void {
        switch (self.*) {
            .outcome => |*outcome| outcome.deinit(alloc),
            .failure => |*failure| failure.deinit(alloc),
        }
        self.* = undefined;
    }
};

pub fn attemptUserPreferences(
    alloc: Allocator,
    patch: UserSettingsPatch,
) CommitAttempt {
    const home = io_mod.homeDir() orelse return .{ .failure = .{ .err = error.HomeNotSet } };
    return attemptUserPreferencesInHome(alloc, home, patch);
}

/// Like attemptUserPreferences, for hosts that run with their own home.
pub fn attemptUserPreferencesInHome(
    alloc: Allocator,
    home: []const u8,
    patch: UserSettingsPatch,
) CommitAttempt {
    var store = settings_store.Store.initFromHome(alloc, home, .writable) catch |err| {
        return .{ .failure = .{ .err = err, .path = .folder } };
    };
    defer store.deinit(alloc);
    const outcome = store.applyUserPatch(alloc, patch) catch |err| {
        return .{ .failure = .{
            .err = err,
            .cleanup = store.takeFailureCleanup(),
            .path = store.failedPath(),
        } };
    };
    return .{ .outcome = outcome };
}

/// Clears saved `credential_source` equal to `"fx_login"` from top-level and
/// every `workspaces` entry matching `workspace_root` after normalization.
/// Reads in `.read_only` mode first so absent, unmatched, corrupt, or oversized
/// settings avoid creating the profile folder or `settings.lock`; returns `true`
/// only when a write commits (RULES A4, RULES D1).
pub noinline fn clearSavedGatewayFxLoginSourceForWorkspace(alloc: Allocator, workspace_root: ?[]const u8) !bool {
    if (comptime host_target.is_wasm) return false;
    const home = io_mod.homeDir() orelse return false;
    return settings_store.clearCredentialSourceInHome(alloc, home, .fx_login, workspace_root);
}

pub fn attemptProjectMcpMutation(
    alloc: Allocator,
    workspace_root: []const u8,
    action: project_config.ProjectMcpAction,
) CommitAttempt {
    const home = io_mod.homeDir() orelse return .{ .failure = .{ .err = error.HomeNotSet } };
    return attemptProjectMcpMutationInHome(alloc, home, workspace_root, action);
}

/// Like attemptProjectMcpMutation, for callers and tests with an explicit home.
pub noinline fn attemptProjectMcpMutationInHome(
    alloc: Allocator,
    home: []const u8,
    workspace_root: []const u8,
    action: project_config.ProjectMcpAction,
) CommitAttempt {
    var store = settings_store.Store.initFromHome(alloc, home, .writable) catch |err| {
        return .{ .failure = .{ .err = err, .path = .folder } };
    };
    defer store.deinit(alloc);
    const outcome = store.applyProjectMcpMutation(alloc, .{
        .workspace_root = workspace_root,
        .action = action,
    }) catch |err| return .{ .failure = .{
        .err = err,
        .cleanup = store.takeFailureCleanup(),
        .path = store.failedPath(),
    } };
    return .{ .outcome = outcome };
}

pub fn setUserPreferences(
    alloc: Allocator,
    patch: UserSettingsPatch,
) !CommitOutcome {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    return store.applyUserPatch(alloc, patch);
}

pub fn mutateWorkspaceDirectory(
    alloc: Allocator,
    mutation: WorkspaceDirectoryMutation,
) !CommitOutcome {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    return store.applyWorkspaceDirectoryPatch(alloc, mutation);
}

fn mutatePermission(
    alloc: Allocator,
    mutation: PermissionMutation,
) !CommitOutcome {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    return store.applyPermissionPatch(alloc, mutation);
}

pub fn addPermissionRule(
    alloc: Allocator,
    scope: PermissionScope,
    workspace_root: ?[]const u8,
    category: []const u8,
    pattern: []const u8,
    action: types.PermissionAction,
) !CommitOutcome {
    return mutatePermission(alloc, .{
        .scope = scope,
        .workspace_root = workspace_root,
        .patch = .{ .add = .{
            .category = category,
            .pattern = pattern,
            .action = action,
        } },
    });
}

pub fn removePermissionRule(
    alloc: Allocator,
    scope: PermissionScope,
    workspace_root: ?[]const u8,
    category: []const u8,
    pattern: []const u8,
) !CommitOutcome {
    return mutatePermission(alloc, .{
        .scope = scope,
        .workspace_root = workspace_root,
        .patch = .{ .remove = .{
            .category = category,
            .pattern = pattern,
        } },
    });
}

pub fn removeAllowlistRules(
    alloc: Allocator,
    permission_scope: PermissionScope,
    workspace_root: ?[]const u8,
    reset_scope: AllowlistResetScope,
) !CommitOutcome {
    return mutatePermission(alloc, .{
        .scope = permission_scope,
        .workspace_root = workspace_root,
        .patch = .{ .reset = reset_scope },
    });
}

fn discoverPathsWithOptionalHome(alloc: Allocator, home_dir: ?[]const u8, workspace_root: []const u8) !Paths {
    const trimmed_workspace = session_store_paths.normalizeWorkspaceRoot(workspace_root);
    if (trimmed_workspace.len == 0) return error.InvalidWorkspaceRoot;

    var paths: Paths = .{
        .workspace_settings = undefined,
        .workspace_root = try alloc.dupe(u8, trimmed_workspace),
    };
    errdefer alloc.free(paths.workspace_root);

    if (home_dir) |home| {
        paths.home_dir = try alloc.dupe(u8, home);
        errdefer alloc.free(paths.home_dir.?);

        paths.home_fx_dir = try profile_paths.rootDir(alloc, home);
        errdefer alloc.free(paths.home_fx_dir.?);

        paths.user_settings = try profile_paths.settingsPath(alloc, home);
        errdefer alloc.free(paths.user_settings.?);

        paths.sessions_dir = try profile_paths.sessionsDir(alloc, home);
        errdefer alloc.free(paths.sessions_dir.?);
    }

    paths.workspace_settings = try std.Io.Dir.path.join(alloc, &.{ trimmed_workspace, ".fx.json" });
    errdefer alloc.free(paths.workspace_settings);

    return paths;
}

fn loadMergedSettingsFromPaths(alloc: Allocator, paths: Paths) !Settings {
    return loadMergedSettingsFromPathsFor(alloc, paths, .resolve);
}

fn loadMergedSettingsFromPathsFor(alloc: Allocator, paths: Paths, default_provider: DefaultProvider) !Settings {
    var settings = Settings{};
    errdefer settings.deinit(alloc);

    const user_text = try readOptionalUserSettingsFile(alloc, paths);
    defer if (user_text) |owned| alloc.free(owned);

    if (user_text) |text| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSettingsShape;

        try mergeSettingsFile(&settings, alloc, paths.workspace_settings);
        try mergeProfileSettingsFromValue(&settings, alloc, parsed.value, paths.workspace_root);
    } else {
        try mergeSettingsFile(&settings, alloc, paths.workspace_settings);
    }

    try resolve_provider_selection(&settings, default_provider);
    return settings;
}

fn loadProfileSettingsFromPaths(alloc: Allocator, paths: Paths) !Settings {
    var settings = Settings{};
    errdefer settings.deinit(alloc);

    const user_text = try readOptionalUserSettingsFile(alloc, paths);
    defer if (user_text) |owned| alloc.free(owned);

    if (user_text) |text| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSettingsShape;

        try mergeProfileSettingsFromValue(&settings, alloc, parsed.value, paths.workspace_root);
    }
    // Callers read only the sandbox keys, so the provider is left unbound: a
    // failed bind must not refuse remote runs.
    return settings;
}

fn mergeProfileSettingsFromValue(
    settings: *Settings,
    alloc: Allocator,
    value: std.json.Value,
    workspace_root: []const u8,
) !void {
    var user_settings = try parseSettingsValueForLayer(alloc, value, .profile, true);
    defer user_settings.deinit(alloc);
    user_settings.context_limits.retag(.user_global);
    try mergeSettings(settings, &user_settings, alloc);
    try mergeWorkspaceOverridesFromValue(settings, alloc, value, workspace_root);
}

pub fn loadStartupStatusSettingsFromPaths(alloc: Allocator, paths: Paths) !StartupStatusSettings {
    return loadStartupStatusSettingsFromPathsFast(alloc, paths) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var settings = try loadMergedSettingsFromPaths(alloc, paths);
            defer settings.deinit(alloc);
            return startupStatusSettingsFromSettings(alloc, settings);
        },
    };
}

fn loadStartupStatusSettingsFromPathsFast(alloc: Allocator, paths: Paths) !StartupStatusSettings {
    var settings = StartupStatusSettings{};
    errdefer settings.deinit(alloc);

    const user_text = try readOptionalUserSettingsFile(alloc, paths);
    defer if (user_text) |owned| alloc.free(owned);

    if (try readOptionalFile(alloc, paths.workspace_settings)) |workspace_text| {
        defer alloc.free(workspace_text);
        var workspace_settings = try parseStartupStatusSettingsJson(alloc, workspace_text, null, .project);
        defer workspace_settings.deinit(alloc);
        mergeStartupStatusSettings(&settings, &workspace_settings, alloc);
    }

    if (user_text) |text| {
        var user_settings = try parseStartupStatusSettingsJson(alloc, text, null, .profile);
        defer user_settings.deinit(alloc);
        mergeStartupStatusSettings(&settings, &user_settings, alloc);
    }

    if (user_text) |text| {
        var override_settings = try parseStartupStatusSettingsJson(alloc, text, paths.workspace_root, .profile);
        defer override_settings.deinit(alloc);
        mergeStartupStatusSettings(&settings, &override_settings, alloc);
    }

    return settings;
}

fn readOptionalUserSettingsFile(alloc: Allocator, paths: Paths) !?[]u8 {
    if (paths.home_dir) |home| {
        var store = try settings_store.Store.initFromHome(alloc, home, .read_only);
        defer store.deinit(alloc);
        var primary = try store.loadPrimary(alloc);
        errdefer primary.deinit(alloc);
        return switch (primary) {
            .absent => null,
            .valid => |bytes| blk: {
                primary = .absent;
                break :blk bytes;
            },
            .invalid => error.InvalidSettingsFormat,
            .oversized => error.StreamTooLong,
        };
    }
    if (paths.user_settings) |path| return try readOptionalFile(alloc, path);
    return null;
}

fn startupStatusSettingsFromSettings(alloc: Allocator, settings: Settings) !StartupStatusSettings {
    return .{
        .model = if (settings.models.get(.gateway)) |model| try alloc.dupe(u8, model) else null,
        .permission_mode = settings.permission_mode,
        .max_agent_steps = settings.max_agent_steps,
    };
}

fn mergeStartupStatusSettings(target: *StartupStatusSettings, incoming: *StartupStatusSettings, alloc: Allocator) void {
    if (incoming.model) |value| {
        if (target.model) |current| alloc.free(current);
        target.model = value;
        incoming.model = null;
    }
    if (incoming.permission_mode) |value| target.permission_mode = value;
    if (incoming.max_agent_steps) |value| target.max_agent_steps = value;
}

/// The settings a profile's workspace entry may hold but never sets: the
/// update channel is fx's own, for every folder, the status line's
/// workspace switch says whether to show the folder at all, and Intercom
/// links sessions across folders, so one folder's entry cannot turn it on or
/// off. The merge drops them (`dropWorkspaceEntryUnread`, and the workspace
/// parse leaves out `status_line.workspace`), so `fx config` names no
/// workspace entry as their origin.
const workspace_entry_unread_keys = if (experiment_build.included)
    [_][]const u8{ "update_channel", "status_line.workspace", "experimental.intercom" }
else
    [_][]const u8{ "update_channel", "status_line.workspace" };

/// Whether a profile's workspace entry sets `key`, as the merge reads it.
fn workspaceEntrySets(key: []const u8) bool {
    for (workspace_entry_unread_keys) |unread| {
        if (std.mem.eql(u8, key, unread)) return false;
    }
    return true;
}

fn dropWorkspaceEntryUnread(settings: *Settings) void {
    settings.update_channel = null;
    settings.statusline_workspace = null;
    if (comptime experiment_build.included) {
        settings.experimental_intercom = null;
        settings.intercom_ignored = null;
    }
}

fn mergeWorkspaceOverridesFromValue(target: *Settings, alloc: Allocator, root_value: std.json.Value, workspace_root: []const u8) !void {
    if (root_value != .object) return error.InvalidSettingsShape;

    const workspaces_val = root_value.object.get("workspaces") orelse return;
    if (workspaces_val != .object) return;

    const override_val = workspaces_val.object.get(workspace_root) orelse return;
    if (override_val != .object) return;

    var override_settings = try parseSettingsValueForLayer(alloc, override_val, .profile_workspace, false);
    defer override_settings.deinit(alloc);
    dropWorkspaceEntryUnread(&override_settings);
    override_settings.context_limits.retag(.user_workspace);
    try mergeSettings(target, &override_settings, alloc);
}

fn mergeSettingsFile(target: *Settings, alloc: Allocator, path: []const u8) !void {
    const bytes = (try readOptionalFile(alloc, path)) orelse return;
    defer alloc.free(bytes);

    var parsed = try parseSettingsJsonForLayer(alloc, bytes, .project);
    defer parsed.deinit(alloc);
    try mergeSettings(target, &parsed, alloc);
}

fn readOptionalFile(alloc: Allocator, path: []const u8) !?[]u8 {
    var file = io_mod.openExistingRegularFile(
        std.Io.Dir.cwd(),
        path,
        .read_only,
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());

    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file or stat.size > max_settings_bytes) return error.StreamTooLong;
    return try io_mod.readFileToEnd(alloc, &file, max_settings_bytes + 1);
}

/// One `--config key=value` for a single run, with the value already checked
/// and in settings-file form. The key is dotted, such as `status_line.context`.
pub const SettingOverride = struct {
    key: []const u8,
    value: std.json.Value,
};

/// The `FX_*` overrides the loader applies to merged settings:
/// `FX_PROVIDER_ORDER`, `FX_PROVIDER_STRICT`, and `FX_REVIEW_MODEL`. They beat
/// every settings layer, including `fx ask --config`, so
/// `applySettingOverrides` runs them again after its merge. A value fx cannot
/// use never applies; the set it returns names each one, and the loader
/// records it for startup to refuse.
fn applyEnvSettingOverrides(alloc: Allocator, settings: *Settings) !std.EnumSet(types.RefusedEnvOverride) {
    var refused: std.EnumSet(types.RefusedEnvOverride) = .empty;
    if (providerOrderEnvOverride()) |order_override| {
        switch (try provider_order.parse(alloc, order_override)) {
            .unset => {},
            .list => |order| {
                if (settings.provider_order) |old| provider_order.free(alloc, old);
                settings.provider_order = order;
            },
            .invalid => {
                debug_trace.logf("config", "refusing invalid FX_PROVIDER_ORDER value", .{});
                refused.insert(.provider_order);
            },
        }
    }
    switch (providerStrictEnvOverride()) {
        .unset => {},
        .value => |strict| settings.provider_strict = strict,
        .invalid => {
            debug_trace.logf("config", "refusing invalid FX_PROVIDER_STRICT value", .{});
            refused.insert(.provider_strict);
        },
    }
    switch (reviewModelEnvOverride()) {
        .unset => {},
        .model => |model| try text_utils.replaceOwned(alloc, &settings.review_model, model),
        .invalid => {
            debug_trace.logf("config", "refusing invalid FX_REVIEW_MODEL value", .{});
            refused.insert(.review_model);
        },
    }
    return refused;
}

/// Applies one run's `--config` values as the top settings layer, above every
/// settings file. Flags and FX_* variables are resolved later, so they still
/// win, as they do over the files. A later override for a key replaces an
/// earlier one. Nothing is saved.
pub fn applySettingOverrides(alloc: Allocator, settings: *Settings, overrides: []const SettingOverride) !void {
    if (overrides.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();

    var root: std.json.ObjectMap = .empty;
    for (overrides) |override| {
        const dot = std.mem.findScalar(u8, override.key, '.') orelse {
            try root.put(scratch, override.key, override.value);
            continue;
        };
        const parent = try root.getOrPut(scratch, override.key[0..dot]);
        if (!parent.found_existing or parent.value_ptr.* != .object) parent.value_ptr.* = .{ .object = .empty };
        try parent.value_ptr.object.put(scratch, override.key[dot + 1 ..], override.value);
    }

    var incoming = try parseSettingsValueForLayer(alloc, .{ .object = root }, .profile, true);
    defer incoming.deinit(alloc);
    try mergeSettings(settings, &incoming, alloc);
    // Like git's GIT_* variables over -c, an FX_* override still wins. The
    // loader recorded any value it refused, which never applies.
    _ = try applyEnvSettingOverrides(alloc, settings);
}

/// Reads and parses one settings file for inspection, such as `fx doctor`'s
/// unknown-key check, with the same size limit as loading. Null when the file
/// is absent. Caller deinits the result, which owns all of its strings.
pub fn readSettingsFileJson(alloc: Allocator, path: []const u8) !?std.json.Parsed(std.json.Value) {
    const bytes = try readOptionalFile(alloc, path) orelse return null;
    defer alloc.free(bytes);
    return try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .allocate = .alloc_always });
}

/// Reads and parses one settings file like `readSettingsFileJson`, rejecting
/// nesting deeper than `json_depth.max_depth` for callers that walk or
/// stringify arbitrary values, such as `fx config`. Null when the file is
/// absent. Caller deinits the result, which owns all of its strings.
pub fn readSettingsFileJsonBounded(alloc: Allocator, path: []const u8) !?std.json.Parsed(std.json.Value) {
    const bytes = try readOptionalFile(alloc, path) orelse return null;
    defer alloc.free(bytes);
    if (json_depth.exceeds(bytes)) return error.SettingsTooDeep;
    return try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .allocate = .alloc_always });
}

fn parseSettingsJsonForLayer(alloc: Allocator, json_text: []const u8, layer: SettingsLayer) !Settings {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_text, .{});
    defer parsed.deinit();
    return parseSettingsValueForLayer(alloc, parsed.value, layer, true);
}

const JsonStringToken = struct {
    text: []const u8,
    owned: ?[]u8 = null,

    fn deinit(self: JsonStringToken, alloc: Allocator) void {
        if (self.owned) |value| alloc.free(value);
    }
};

const SettingsLayer = enum {
    profile,
    profile_workspace,
    project,
};

fn parseStartupStatusSettingsJson(
    alloc: Allocator,
    json_text: []const u8,
    target_workspace: ?[]const u8,
    layer: SettingsLayer,
) !StartupStatusSettings {
    var scanner = std.json.Scanner.initCompleteInput(alloc, json_text);
    defer scanner.deinit();

    var settings = try parseStartupStatusObject(&scanner, alloc, target_workspace, layer);
    errdefer settings.deinit(alloc);
    try expectConfigJsonToken(try scanner.next(), .end_of_document);
    return settings;
}

fn parseStartupStatusObject(
    scanner: *std.json.Scanner,
    alloc: Allocator,
    target_workspace: ?[]const u8,
    layer: SettingsLayer,
) anyerror!StartupStatusSettings {
    try expectConfigJsonToken(try scanner.next(), .object_begin);
    var settings = StartupStatusSettings{};
    errdefer settings.deinit(alloc);

    while (true) {
        const token = try scanner.nextAlloc(alloc, .alloc_if_needed);
        switch (token) {
            .object_end => return settings,
            .string, .allocated_string => {
                const key = try configJsonStringFromToken(token);
                defer key.deinit(alloc);

                if (target_workspace) |workspace| {
                    if (std.mem.eql(u8, key.text, "workspaces")) {
                        var workspace_settings = try parseStartupStatusWorkspaceOverrides(scanner, alloc, workspace);
                        defer workspace_settings.deinit(alloc);
                        mergeStartupStatusSettings(&settings, &workspace_settings, alloc);
                    } else {
                        try scanner.skipValue();
                    }
                } else if (layer == .profile and std.mem.eql(u8, key.text, "model")) {
                    try readStartupStatusModel(scanner, alloc, &settings);
                } else if (layer == .profile and std.mem.eql(u8, key.text, "permission_mode")) {
                    settings.permission_mode = try readStartupStatusPermissionMode(scanner);
                } else if (std.mem.eql(u8, key.text, "max_agent_steps")) {
                    settings.max_agent_steps = try readStartupStatusUsize(scanner);
                } else {
                    try scanner.skipValue();
                }
            },
            else => {
                freeConfigJsonToken(alloc, token);
                return error.InvalidSettingsShape;
            },
        }
    }
}

fn parseStartupStatusWorkspaceOverrides(scanner: *std.json.Scanner, alloc: Allocator, target_workspace: []const u8) anyerror!StartupStatusSettings {
    try expectConfigJsonToken(try scanner.next(), .object_begin);
    var settings = StartupStatusSettings{};
    errdefer settings.deinit(alloc);

    while (true) {
        const token = try scanner.nextAlloc(alloc, .alloc_if_needed);
        switch (token) {
            .object_end => return settings,
            .string, .allocated_string => {
                const key = try configJsonStringFromToken(token);
                defer key.deinit(alloc);

                if (std.mem.eql(u8, key.text, target_workspace)) {
                    var workspace_settings = try parseStartupStatusObject(scanner, alloc, null, .profile);
                    defer workspace_settings.deinit(alloc);
                    mergeStartupStatusSettings(&settings, &workspace_settings, alloc);
                } else {
                    try scanner.skipValue();
                }
            },
            else => {
                freeConfigJsonToken(alloc, token);
                return error.InvalidSettingsShape;
            },
        }
    }
}

fn readStartupStatusModel(scanner: *std.json.Scanner, alloc: Allocator, settings: *StartupStatusSettings) !void {
    const token = try scanner.nextAlloc(alloc, .alloc_if_needed);
    switch (token) {
        .string, .allocated_string => {
            const value = try configJsonStringFromToken(token);
            defer value.deinit(alloc);
            const trimmed = std.mem.trim(u8, value.text, " \t\r\n");
            if (trimmed.len == 0) return;
            const owned = try alloc.dupe(u8, trimmed);
            if (settings.model) |current| alloc.free(current);
            settings.model = owned;
        },
        else => {
            freeConfigJsonToken(alloc, token);
            return error.InvalidModelType;
        },
    }
}

fn readStartupStatusPermissionMode(scanner: *std.json.Scanner) !types.PermissionMode {
    const token = try scanner.next();
    switch (token) {
        .string => |value| return parsePermissionMode(value) orelse error.InvalidPermissionMode,
        else => return error.InvalidPermissionModeType,
    }
}

fn readStartupStatusUsize(scanner: *std.json.Scanner) !usize {
    const token = try scanner.next();
    switch (token) {
        .number => |raw| return std.fmt.parseUnsigned(usize, raw, 10) catch error.InvalidMaxAgentStepsValue,
        else => return error.InvalidMaxAgentStepsType,
    }
}

fn configJsonStringFromToken(token: std.json.Token) !JsonStringToken {
    return switch (token) {
        .string => |text| .{ .text = text },
        .allocated_string => |text| .{ .text = text, .owned = text },
        else => error.InvalidSettingsShape,
    };
}

fn freeConfigJsonToken(alloc: Allocator, token: std.json.Token) void {
    switch (token) {
        .allocated_string => |text| alloc.free(text),
        .allocated_number => |text| alloc.free(text),
        else => {},
    }
}

fn expectConfigJsonToken(token: std.json.Token, comptime expected: std.json.TokenType) !void {
    const actual: std.json.TokenType = switch (token) {
        .object_begin => .object_begin,
        .object_end => .object_end,
        .array_begin => .array_begin,
        .array_end => .array_end,
        .true => .true,
        .false => .false,
        .null => .null,
        .number, .partial_number, .allocated_number => .number,
        .string, .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4, .allocated_string => .string,
        .end_of_document => .end_of_document,
    };
    if (actual != expected) return error.InvalidSettingsShape;
}

fn parseSettingsValueForLayer(
    alloc: Allocator,
    root: std.json.Value,
    layer: SettingsLayer,
    parse_workspace_statusline: bool,
) !Settings {
    if (root != .object) return error.InvalidSettingsShape;

    var settings = Settings{};
    errdefer settings.deinit(alloc);

    if (layer == .profile) {
        if (root.object.get("providers")) |value| settings.providers = try configured_provider.Registry.parse(alloc, value);
        if (root.object.get("shortcuts")) |value| try parseShortcutsSetting(alloc, &settings, value);
        // libfx has no profile and never turns on live steering
        // (`experiments.on`), so it leaves the Fast Talker settings out.
        if (comptime experiment_build.native) {
            if (root.object.get(fast_talker.key)) |value| settings.fast_talker = try fast_talker.parse(alloc, value);
        }
    }
    if (layer != .project) try parseProfileOnlyFields(
        &settings,
        alloc,
        root,
        parse_workspace_statusline,
    );
    try parseProjectSafeFields(&settings, root);

    return settings;
}

/// The switch `child` of a group saved under its older name, such as
/// `context` in `statusLine`, or null when fx skips it. A child the current
/// group sets is skipped, since the current one wins, and a value that isn't
/// true or false is ignored, so an older group never makes fx refuse the file
/// (`settings_keys.badOlderSwitch`; `fx doctor` reports it).
fn olderSwitch(older: std.json.ObjectMap, current: ?std.json.Value, child: []const u8) ?bool {
    const value = older.get(child) orelse return null;
    if (current) |group| {
        if (group == .object and group.object.contains(child)) return null;
    }
    if (value != .bool) {
        debug_trace.logf("config", "ignoring an older group's {s}: not true or false", .{child});
        return null;
    }
    return value.bool;
}

fn parseProfileOnlyFields(
    settings: *Settings,
    alloc: Allocator,
    root: std.json.Value,
    parse_workspace_statusline: bool,
) !void {
    if (root.object.contains("skill_match_fuzzy")) settings.ignored_fields.retired_skill_match_fuzzy = true;
    if (root.object.get("auto_compact_percent")) |value| {
        if (value != .integer) return error.InvalidAutoCompactPercentType;
        if (value.integer < 0 or !compactor.isValidPercent(@intCast(value.integer))) return error.InvalidAutoCompactPercentValue;
        settings.auto_compact_percent = @intCast(value.integer);
    }
    if (root.object.get("model")) |model_value| {
        const value = model_value;
        if (value != .string) return error.InvalidModelType;
        settings_store.validateModel(value.string) catch return error.InvalidModelValue;
        try settings.models.putCopy(alloc, .gateway, value.string);
    }

    if (root.object.get("provider")) |provider_value| {
        if (provider_value != .string) return error.InvalidProviderType;
        settings.provider = model_provider.parse(provider_value.string) orelse
            return error.InvalidProviderValue;
    }

    if (root.object.get("provider_order")) |order_value| {
        // An empty array explicitly clears an inherited routing list.
        if (!provider_order.checkJson(order_value)) return error.InvalidProviderOrderValue;
        const items = order_value.array.items;
        const order = try alloc.alloc([]const u8, items.len);
        errdefer alloc.free(order);
        var filled: usize = 0;
        errdefer for (order[0..filled]) |slug| alloc.free(@constCast(slug));
        for (items, 0..) |item, index| {
            order[index] = try alloc.dupe(u8, item.string);
            filled += 1;
        }
        if (settings.provider_order) |old| provider_order.free(alloc, old);
        settings.provider_order = order;
    }

    if (root.object.get("provider_strict")) |strict_value| {
        if (strict_value != .bool) return error.InvalidProviderStrictType;
        settings.provider_strict = strict_value.bool;
    }

    if (root.object.get("codex_model")) |model_value| {
        if (model_value != .string) return error.InvalidCodexModelType;
        settings_store.validateModel(model_value.string) catch return error.InvalidCodexModelValue;
        try settings.models.putCopy(alloc, .codex, model_value.string);
    }

    if (root.object.get("grok_model")) |model_value| {
        if (model_value != .string) return error.InvalidGrokModelType;
        settings_store.validateModel(model_value.string) catch return error.InvalidGrokModelValue;
        try settings.models.putCopy(alloc, .grok, model_value.string);
    }

    if (root.object.get("models")) |models_value| {
        if (models_value != .object) return error.InvalidModelType;
        var iterator = models_value.object.iterator();
        while (iterator.next()) |entry| {
            const provider = model_provider.parse(entry.key_ptr.*) orelse return error.InvalidProviderValue;
            const model_value = entry.value_ptr.*;
            if (model_value != .string) return error.InvalidModelType;
            settings_store.validateModel(model_value.string) catch return error.InvalidModelValue;
            try settings.models.putCopy(alloc, provider, model_value.string);
        }
    }

    if (root.object.get("permission_mode")) |permission_mode_value| {
        const value = permission_mode_value;
        if (value != .string) return error.InvalidPermissionModeType;
        settings.permission_mode = parsePermissionMode(value.string) orelse return error.InvalidPermissionMode;
    }

    if (root.object.get("credential_source")) |credential_source_value| {
        if (credential_source_value != .string) return error.InvalidCredentialSourceType;
        settings.credential_source = types.parseCredentialSource(credential_source_value.string) orelse
            return error.InvalidCredentialSource;
    }

    if (root.object.get("yolo_acknowledged")) |acknowledged_value| {
        if (acknowledged_value != .bool) return error.InvalidYoloAcknowledgedType;
        settings.yolo_acknowledged = acknowledged_value.bool;
    }

    if (root.object.get("context_limits")) |context_limits_value| {
        if (context_limits.parseJsonObject(context_limits_value)) |v| settings.context_limits = v else |_| settings.ignored_fields.invalid_context_limits = true;
    }

    if (root.object.get("tool_placement")) |tool_placement_value| {
        if (tool_placement.parseJsonObject(tool_placement_value)) |v| settings.tool_placement = v else |_| settings.ignored_fields.invalid_tool_placement = true;
    }

    if (root.object.get("first_call_tool_choice")) |first_call_tool_choice_value| {
        const value = first_call_tool_choice_value;
        if (value != .string) return error.InvalidFirstCallToolChoiceType;
        if (readFirstCallToolChoice(value.string)) |choice| {
            settings.first_call_tool_choice = choice;
        } else if (trimSettingText(value.string).len > 0) {
            debug_trace.logf("core", "ignoring invalid first_call_tool_choice value={s}", .{trimSettingText(value.string)});
        }
    }

    if (root.object.get("review_model")) |review_model_value| {
        const value = review_model_value;
        if (value != .string) return error.InvalidReviewModelType;
        const trimmed = readReviewModel(value.string);
        if (trimmed.len > 0) {
            settings_store.validateModel(trimmed) catch {
                debug_trace.logf("core", "ignoring invalid review_model value", .{});
                return error.InvalidReviewModelValue;
            };
            settings.review_model = try alloc.dupe(u8, trimmed);
        }
    }

    if (comptime experiment_build.included) {
        if (root.object.get("sandbox_team")) |value| {
            if (value != .string) return error.InvalidSandboxTeamType;
            if (!settings_keys.fitsText(.resource_name, value.string)) return error.InvalidSandboxTeamValue;
            settings.sandbox_team = try alloc.dupe(u8, value.string);
        }

        if (root.object.get("sandbox_project")) |value| {
            if (value != .string) return error.InvalidSandboxProjectType;
            if (!settings_keys.fitsText(.resource_name, value.string)) return error.InvalidSandboxProjectValue;
            settings.sandbox_project = try alloc.dupe(u8, value.string);
        }
    }

    if (root.object.get("fast_mode")) |fast_mode_value| {
        const value = fast_mode_value;
        if (value != .bool) return error.InvalidFastModeType;
        settings.fast_mode = value.bool;
    }

    if (root.object.get("ultrafast_mode")) |ultrafast_mode_value| {
        const value = ultrafast_mode_value;
        if (value != .bool) return error.InvalidUltrafastModeType;
        settings.ultrafast_mode = value.bool;
    }

    if (root.object.get("fast_mode_model_bound")) |bound_value| {
        if (bound_value != .bool) return error.InvalidFastModeBindingType;
        settings.fast_mode_model_bound = bound_value.bool;
    }

    if (root.object.get("slash_menu_categories")) |slash_menu_categories_value| {
        const value = slash_menu_categories_value;
        if (value != .bool) return error.InvalidSlashMenuCategoriesType;
        settings.slash_menu_categories = value.bool;
    }

    if (root.object.get("collapse_tool_calls")) |collapse_tool_calls_value| {
        const value = collapse_tool_calls_value;
        if (value != .bool) return error.InvalidCollapseToolCallsType;
        settings.collapse_tool_calls = value.bool;
    }

    if (root.object.get("session_titles")) |session_titles_value| {
        const value = session_titles_value;
        if (value != .bool) return error.InvalidSessionTitlesType;
        settings.session_titles = value.bool;
    }

    if (root.object.get("cache_warming")) |value| {
        if (value != .bool) return error.InvalidCacheWarmingType;
        settings.cache_warming = value.bool;
    }

    if (root.object.get("rex_session_rename")) |value| {
        if (value != .bool) return error.InvalidRexSessionRenameType;
        settings.rex_session_rename = value.bool;
    }

    if (root.object.get("message_background")) |value| {
        if (value != .bool) return error.InvalidMessageBackgroundType;
        settings.message_background = value.bool;
    }

    if (root.object.get("auto_upgrade")) |auto_upgrade_value| {
        const value = auto_upgrade_value;
        if (value != .bool) return error.InvalidAutoUpgradeType;
        settings.auto_upgrade = value.bool;
    }

    if (root.object.get("rex_resume_rule")) |value| {
        if (value != .bool) return error.InvalidRexResumeRuleType;
        settings.rex_resume_rule = value.bool;
    }

    if (root.object.get("update_channel")) |update_channel_value| {
        const value = update_channel_value;
        if (value != .string) return error.InvalidUpdateChannelType;
        settings.update_channel = update_target.Channel.parse(value.string) orelse
            return error.InvalidUpdateChannelValue;
    }

    if (root.object.get("theme")) |theme_value| {
        const value = theme_value;
        if (value != .string) return error.InvalidThemeType;
        if (value.string.len > 0) settings.theme = try alloc.dupe(u8, value.string);
    }

    if (root.object.get("skill_symlink_authorities")) |value| {
        if (parseSkillSymlinkAuthorities(alloc, value)) |paths| {
            if (settings.skill_symlink_authorities) |old| freeStringSlice(alloc, old);
            settings.skill_symlink_authorities = paths;
        } else |err| if (err == error.OutOfMemory) return err else settings.ignored_fields.invalid_skill_symlink_authorities = true;
    }

    if (comptime experiment_build.included) {
        if (root.object.get("env_allow")) |value| {
            if (parseEnvAllow(alloc, value)) |names| {
                if (settings.env_allow) |old| freeStringSlice(alloc, old);
                settings.env_allow = names;
            } else |err| if (err == error.OutOfMemory) return err else settings.ignored_fields.invalid_env_allow = true;
        }
    }

    if (root.object.get("prompt_history")) |prompt_history_value| {
        if (prompt_history_value != .object) return error.InvalidPromptHistoryType;
        if (prompt_history_value.object.get("enabled")) |enabled| {
            if (enabled != .bool) return error.InvalidPromptHistoryEnabledType;
            settings.prompt_history_enabled = enabled.bool;
        }
    }

    if (comptime experiment_build.included) {
        if (root.object.get("experimental")) |experimental_value| {
            if (experimental_value != .object) return error.InvalidExperimentalType;
            if (experimental_value.object.get("hooks")) |hooks_value| {
                if (hooks_value != .bool) return error.InvalidExperimentalHooksType;
                settings.experimental_hooks = hooks_value.bool;
            }
        }
    }

    if (root.object.get("effort")) |effort_value| {
        const value = effort_value;
        switch (value) {
            .string => |raw| settings.effort = types.ReasoningEffort.parse(raw) orelse return error.InvalidEffortValue,
            .null => settings.effort = .auto,
            else => return error.InvalidEffortType,
        }
    }

    // `status_line` and `sound` were `statusLine` and `notifications`, and fx
    // reads the older names forever. An older group never makes fx refuse the
    // file: see `olderSwitch`. A group that isn't an object is ignored, as fx
    // ignores any key it doesn't use.
    const status_line = root.object.get("status_line");
    const older_status_line = comptime settings_keys.olderName("status_line").?;
    if (root.object.get(older_status_line)) |value| {
        if (value != .object) {
            debug_trace.logf("config", "ignoring " ++ older_status_line ++ ": not an object", .{});
        } else {
            if (olderSwitch(value.object, status_line, "context")) |on| settings.statusline_context = on;
            if (olderSwitch(value.object, status_line, "session")) |on| settings.statusline_session = on;
            if (parse_workspace_statusline) {
                if (olderSwitch(value.object, status_line, "workspace")) |on| settings.statusline_workspace = on;
            }
        }
    }
    if (status_line) |value| {
        if (value != .object) {
            debug_trace.logf("config", "ignoring status_line: not an object", .{});
        } else {
            if (value.object.get("context")) |v| {
                if (v != .bool) return error.InvalidStatusLineContextType;
                settings.statusline_context = v.bool;
            }
            if (value.object.get("session")) |v| {
                if (v != .bool) return error.InvalidStatusLineSessionType;
                settings.statusline_session = v.bool;
            }
            if (parse_workspace_statusline) {
                if (value.object.get("workspace")) |v| {
                    if (v != .bool) return error.InvalidStatusLineWorkspaceType;
                    settings.statusline_workspace = v.bool;
                }
            }
        }
    }

    const sound = root.object.get("sound");
    const older_sound = comptime settings_keys.olderName("sound").?;
    if (root.object.get(older_sound)) |value| {
        if (value != .object) {
            debug_trace.logf("config", "ignoring " ++ older_sound ++ ": not an object", .{});
        } else {
            if (olderSwitch(value.object, sound, "turn_end")) |on| settings.notification_turn_end = on;
            if (olderSwitch(value.object, sound, "attention_required")) |on| settings.notification_attention_required = on;
            if (olderSwitch(value.object, sound, "max")) |on| settings.notification_max = on;
        }
    }
    if (sound) |sound_value| {
        if (sound_value != .object) {
            debug_trace.logf("config", "ignoring sound: not an object", .{});
        } else {
            if (sound_value.object.get("turn_end")) |value| {
                if (value != .bool) return error.InvalidNotificationTurnEndType;
                settings.notification_turn_end = value.bool;
            }
            if (sound_value.object.get("attention_required")) |value| {
                if (value != .bool) return error.InvalidNotificationAttentionRequiredType;
                settings.notification_attention_required = value.bool;
            }
            if (sound_value.object.get("max")) |value| {
                if (value != .bool) return error.InvalidNotificationMaxType;
                settings.notification_max = value.bool;
            }
        }
    }

    if (comptime experiment_build.included) {
        if (root.object.get("experimental")) |experimental_value| {
            if (experimental_value != .object) {
                debug_trace.logf("config", "ignoring experimental: not an object", .{});
            } else {
                if (experimental_value.object.get("workspace_capture")) |value| {
                    if (value != .bool) return error.InvalidExperimentalWorkspaceCaptureType;
                    settings.experimental_workspace_capture = value.bool;
                }
                if (experimental_value.object.get("sandbox_execution")) |value| {
                    if (value != .bool) return error.InvalidExperimentalSandboxExecutionType;
                    settings.experimental_sandbox_execution = value.bool;
                }
                if (experimental_value.object.get("intercom")) |value| switch (value) {
                    .bool => |enabled| settings.experimental_intercom = enabled,
                    // Ignored alone, so fx still starts, with Intercom off
                    // (`tests/tla/intercom/IntercomSwitch.tla` InvalidValueStillStarts).
                    else => settings.intercom_ignored = .of(value),
                };
                if (experimental_value.object.get("respond_style_short")) |value| {
                    if (value != .bool) return error.InvalidExperimentalRespondStyleShortType;
                    settings.experimental_respond_style_short = value.bool;
                }
                // The browser build has no monitor tool, so it reads no such setting.
                if (comptime !host_target.is_wasm) {
                    if (experimental_value.object.get("monitor")) |value| {
                        if (value != .bool) return error.InvalidExperimentalMonitorType;
                        settings.experimental_monitor = value.bool;
                    }
                }
            }
        }
    }

    if (root.object.get("permission")) |permission_value| {
        const value = permission_value;
        settings.permission_rules.deinit(alloc);
        settings.permission_rules = try parsePermissionConfig(alloc, value);
        settings.has_permission_rules = true;
    }
}

/// Parses `skill_symlink_authorities` into caller-owned path copies. Every
/// entry must be an absolute path without `..` components so a typo cannot
/// silently widen or narrow the directories skills may resolve into.
fn parseSkillSymlinkAuthorities(alloc: Allocator, value: std.json.Value) ![][]u8 {
    if (value != .array) return error.InvalidSkillSymlinkAuthorities;
    const items = value.array.items;
    if (items.len > max_skill_symlink_authorities) return error.InvalidSkillSymlinkAuthorities;
    for (items) |item| {
        if (item != .string or
            !std.Io.Dir.path.isAbsolute(item.string) or
            pathHasDotDotComponent(item.string))
        {
            return error.InvalidSkillSymlinkAuthorities;
        }
    }
    const paths = try alloc.alloc([]u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (paths[0..filled]) |path| alloc.free(path);
        alloc.free(paths);
    }
    for (items) |item| {
        paths[filled] = try alloc.dupe(u8, item.string);
        filled += 1;
    }
    return paths;
}

/// Parses `env_allow` into caller-owned name copies. A bad entry refuses the
/// whole list, so a typo cannot silently keep or drop a secret.
fn parseEnvAllow(alloc: Allocator, value: std.json.Value) ![][]u8 {
    if (value != .array) return error.InvalidEnvAllow;
    const items = value.array.items;
    if (items.len > max_env_allow) return error.InvalidEnvAllow;
    for (items) |item| {
        if (item != .string or !child_env.isKeepableName(item.string)) return error.InvalidEnvAllow;
    }
    const names = try alloc.alloc([]u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (names[0..filled]) |name| alloc.free(name);
        alloc.free(names);
    }
    for (items) |item| {
        names[filled] = try alloc.dupe(u8, item.string);
        filled += 1;
    }
    return names;
}

fn pathHasDotDotComponent(path: []const u8) bool {
    var it = std.Io.Dir.path.componentIterator(path);
    while (it.next()) |component| {
        if (std.mem.eql(u8, component.name, "..")) return true;
    }
    return false;
}

const max_shortcut_problem_bytes = 48;

const max_ignored_value_bytes = 48;

/// A settings value fx ignored, as JSON text cut to
/// `max_ignored_value_bytes` and made printable, so a notice can name it
/// without writing control bytes. Held inline: parsing it allocates nothing.
const IgnoredValue = struct {
    bytes: [max_ignored_value_bytes]u8 = undefined,
    len: usize = 0,

    fn of(value: std.json.Value) IgnoredValue {
        var ignored: IgnoredValue = .{};
        var writer: std.Io.Writer = .fixed(&ignored.bytes);
        const cut = if (text_utils.writeJsonCompact(value, &writer)) |_| false else |_| true;
        ignored.len = writer.end;
        if (cut) {
            const tail = "...";
            ignored.len = max_ignored_value_bytes - tail.len;
            @memcpy(ignored.bytes[ignored.len..][0..tail.len], tail);
            ignored.len += tail.len;
        }
        for (ignored.bytes[0..ignored.len]) |*byte| {
            if (!std.ascii.isPrint(byte.*)) byte.* = '?';
        }
        return ignored;
    }

    fn text(self: *const IgnoredValue) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Parses the profile's `shortcuts`. A bad entry leaves the map unset and
/// records the field that failed; the rest of the profile still loads.
fn parseShortcutsSetting(alloc: Allocator, settings: *Settings, value: std.json.Value) !void {
    var problem: shortcut_rules.Problem = .{};
    shortcut_rules.validateJsonObjectChecked(value, &problem, builtin_commands.shortcutMayBind) catch {
        settings.shortcut_problem = try shortcutProblemKey(alloc, problem);
        return;
    };
    const stored = try alloc.create(shortcut_rules.Map);
    errdefer alloc.destroy(stored);
    try shortcut_rules.parseJsonObjectInto(value, builtin_commands.shortcutMayBind, stored);
    settings.shortcuts = stored;
}

/// `shortcuts`, `shortcuts.<chord>`, or `shortcuts.<chord>.<field>`, with the
/// user's text bounded and made printable so it can't write control bytes. A
/// reserved chord or a refused command adds its reason after `; `.
fn shortcutProblemKey(alloc: Allocator, problem: shortcut_rules.Problem) ![]u8 {
    var chord_buffer: [max_shortcut_problem_bytes]u8 = undefined;
    var field_buffer: [max_shortcut_problem_bytes]u8 = undefined;
    const chord = printableInto(&chord_buffer, problem.chord);
    const field = printableInto(&field_buffer, problem.field);
    if (chord.len == 0) return alloc.dupe(u8, "shortcuts");
    var reason_buffer: [shortcut_rules.max_reason_bytes]u8 = undefined;
    if (shortcut_rules.problemReason(problem, &reason_buffer)) |reason| {
        return alloc.print("shortcuts.{s}: {s}", .{ chord, reason });
    }
    if (field.len == 0) return alloc.print("shortcuts.{s}", .{chord});
    return alloc.print("shortcuts.{s}.{s}", .{ chord, field });
}

fn printableInto(buffer: []u8, text: []const u8) []u8 {
    const len = @min(buffer.len, text.len);
    for (text[0..len], buffer[0..len]) |byte, *out| out.* = if (std.ascii.isPrint(byte)) byte else '?';
    return buffer[0..len];
}

fn parseProjectSafeFields(settings: *Settings, root: std.json.Value) !void {
    if (root.object.get("max_agent_steps")) |max_agent_steps_value| {
        const value = max_agent_steps_value;
        if (value != .integer) return error.InvalidMaxAgentStepsType;
        if (value.integer < 0) return error.InvalidMaxAgentStepsValue;
        settings.max_agent_steps = std.math.cast(usize, value.integer) orelse return error.InvalidMaxAgentStepsValue;
    }

    if (root.object.get("max_tool_result_bytes")) |max_tool_result_bytes_value| {
        const value = max_tool_result_bytes_value;
        if (value != .integer) return error.InvalidMaxToolResultBytesType;
        if (value.integer < @as(i64, @intCast(tool_result_limits.min_configured_tool_result_bytes))) return error.InvalidMaxToolResultBytesValue;
        settings.max_tool_result_bytes = std.math.cast(usize, value.integer) orelse return error.InvalidMaxToolResultBytesValue;
    }

    if (root.object.get("context")) |context_value| {
        const value = context_value;
        if (value != .bool) return error.InvalidContextType;
        settings.context = value.bool;
    }
}

fn mergeSettings(target: *Settings, incoming: *Settings, alloc: Allocator) !void {
    try target.models.mergeOwnedFrom(alloc, &incoming.models);
    if (incoming.providers) |providers| {
        if (target.providers) |*old| old.deinit(alloc);
        target.providers = providers;
        incoming.providers = null;
    }
    if (incoming.provider) |value| target.provider = value;
    if (incoming.permission_mode) |value| target.permission_mode = value;
    if (incoming.credential_source) |value| target.credential_source = value;
    if (incoming.yolo_acknowledged) |value| target.yolo_acknowledged = value;
    if (incoming.max_agent_steps) |value| target.max_agent_steps = value;
    if (incoming.max_tool_result_bytes) |value| target.max_tool_result_bytes = value;
    if (incoming.auto_compact_percent) |value| target.auto_compact_percent = value;
    target.context_limits.merge(incoming.context_limits);
    target.tool_placement.merge(incoming.tool_placement);
    if (incoming.shortcuts) |value| {
        if (target.shortcuts) |old| alloc.destroy(old);
        target.shortcuts = value;
        incoming.shortcuts = null;
    }
    // Only the profile's top level parses the map, so a layer without one
    // leaves it alone.
    if (experiment_build.native and (incoming.fast_talker.entries.items.len > 0 or incoming.fast_talker.problems.items.len > 0)) {
        target.fast_talker.deinit(alloc);
        target.fast_talker = incoming.fast_talker;
        incoming.fast_talker = .{};
    }
    if (incoming.first_call_tool_choice) |value| target.first_call_tool_choice = value;
    if (incoming.context) |value| target.context = value;
    if (incoming.fast_mode) |value| target.fast_mode = value;
    if (incoming.ultrafast_mode) |value| target.ultrafast_mode = value;
    if (incoming.fast_mode_model_bound) |value| target.fast_mode_model_bound = value;
    if (incoming.provider_order) |value| {
        if (target.provider_order) |old| provider_order.free(alloc, old);
        target.provider_order = value;
        incoming.provider_order = null;
    }
    if (incoming.provider_strict) |value| target.provider_strict = value;
    if (incoming.slash_menu_categories) |value| target.slash_menu_categories = value;
    if (incoming.collapse_tool_calls) |value| target.collapse_tool_calls = value;
    if (incoming.session_titles) |value| target.session_titles = value;
    if (incoming.cache_warming) |value| target.cache_warming = value;
    if (incoming.rex_session_rename) |value| target.rex_session_rename = value;
    if (incoming.message_background) |value| target.message_background = value;
    if (incoming.auto_upgrade) |value| target.auto_upgrade = value;
    if (incoming.rex_resume_rule) |value| target.rex_resume_rule = value;
    if (incoming.update_channel) |value| target.update_channel = value;
    if (incoming.theme) |value| {
        if (target.theme) |old| alloc.free(old);
        target.theme = value;
        incoming.theme = null;
    }
    if (incoming.skill_symlink_authorities) |value| {
        if (target.skill_symlink_authorities) |old| freeStringSlice(alloc, old);
        target.skill_symlink_authorities = value;
        incoming.skill_symlink_authorities = null;
    }
    if (comptime experiment_build.included) {
        if (incoming.env_allow) |value| {
            if (target.env_allow) |old| freeStringSlice(alloc, old);
            target.env_allow = value;
            incoming.env_allow = null;
        }
    }
    if (incoming.prompt_history_enabled) |value| target.prompt_history_enabled = value;
    if (comptime experiment_build.included) {
        if (incoming.experimental_hooks) |value| target.experimental_hooks = value;
    }
    if (incoming.effort) |value| target.effort = value;
    if (incoming.review_model) |value| {
        if (target.review_model) |old| alloc.free(old);
        target.review_model = value;
        incoming.review_model = null;
    }
    if (comptime experiment_build.included) {
        if (incoming.sandbox_team) |value| {
            if (target.sandbox_team) |old| alloc.free(old);
            target.sandbox_team = value;
            incoming.sandbox_team = null;
        }
        if (incoming.sandbox_project) |value| {
            if (target.sandbox_project) |old| alloc.free(old);
            target.sandbox_project = value;
            incoming.sandbox_project = null;
        }
    }

    if (incoming.statusline_context) |value| target.statusline_context = value;
    if (incoming.statusline_session) |value| target.statusline_session = value;
    if (incoming.statusline_workspace) |value| target.statusline_workspace = value;
    if (incoming.notification_turn_end) |value| target.notification_turn_end = value;
    if (incoming.notification_attention_required) |value| target.notification_attention_required = value;
    if (incoming.notification_max) |value| target.notification_max = value;
    if (comptime experiment_build.included) {
        if (incoming.experimental_workspace_capture) |value| target.experimental_workspace_capture = value;
        if (incoming.experimental_sandbox_execution) |value| target.experimental_sandbox_execution = value;
        if (incoming.experimental_monitor) |value| target.experimental_monitor = value;
        if (incoming.experimental_intercom) |value| target.experimental_intercom = value;
        if (incoming.experimental_respond_style_short) |value| target.experimental_respond_style_short = value;
    }

    if (incoming.has_permission_rules) {
        try mergePermissionRules(&target.permission_rules, &incoming.permission_rules, alloc);
        target.has_permission_rules = true;
        incoming.has_permission_rules = false;
    }
}

fn hasAllowRule(rules: []const types.PermissionRule) bool {
    for (rules) |rule| if (rule.action == .allow) return true;
    return false;
}

/// Replaces `target`'s allow rules with `incoming`, while keeping `target`'s
/// `deny` and `ask` rules in the trailing inherited segment.
fn mergePermissionRules(target: *types.PermissionRuleSet, incoming: *types.PermissionRuleSet, alloc: Allocator) Allocator.Error!void {
    std.debug.assert(target.inheritedStart() == target.rules.len);
    std.debug.assert(incoming.inheritedStart() == incoming.rules.len);
    var kept: usize = 0;
    for (target.rules) |rule| if (rule.action != .allow) {
        kept += 1;
    };
    if (kept == 0) {
        target.deinit(alloc);
        target.* = incoming.*;
        incoming.* = .{};
        return;
    }
    const merged = try alloc.alloc(types.PermissionRule, incoming.rules.len + kept);
    @memcpy(merged[0..incoming.rules.len], incoming.rules);
    var dst = incoming.rules.len;
    for (target.rules) |rule| {
        if (rule.action != .allow) {
            merged[dst] = .{ .permission = rule.permission, .pattern = rule.pattern, .action = rule.action, .inherited = true };
            dst += 1;
        } else {
            alloc.free(rule.permission);
            alloc.free(rule.pattern);
        }
    }
    alloc.free(target.rules);
    if (incoming.rules.len > 0) alloc.free(incoming.rules);
    target.* = .{ .rules = merged };
    incoming.* = .{};
}

fn parsePermissionConfig(alloc: Allocator, value: std.json.Value) !types.PermissionRuleSet {
    var rules: std.ArrayList(types.PermissionRule) = .empty;
    errdefer {
        for (rules.items) |rule| {
            alloc.free(rule.permission);
            alloc.free(rule.pattern);
        }
        rules.deinit(alloc);
    }

    switch (value) {
        .string => |action| {
            const parsed = parsePermissionAction(action) orelse return error.InvalidPermissionAction;
            try rules.ensureUnusedCapacity(alloc, 1);
            rules.appendAssumeCapacity(try parsePermissionRuleFromParts(alloc, "*", "*", parsed));
        },
        .object => |permission_map| {
            var it = permission_map.iterator();
            while (it.next()) |entry| {
                const permission = std.mem.trim(u8, entry.key_ptr.*, " \t\r\n");
                if (permission.len == 0) return error.InvalidPermissionRuleTool;

                switch (entry.value_ptr.*) {
                    .string => |action| {
                        const parsed = parsePermissionAction(action) orelse return error.InvalidPermissionAction;
                        try rules.ensureUnusedCapacity(alloc, 1);
                        rules.appendAssumeCapacity(try parsePermissionRuleFromParts(alloc, permission, "*", parsed));
                    },
                    .object => |pattern_map| {
                        var pattern_it = pattern_map.iterator();
                        while (pattern_it.next()) |pattern_entry| {
                            if (pattern_entry.value_ptr.* != .string) return error.InvalidPermissionAction;
                            const pattern = std.mem.trim(u8, pattern_entry.key_ptr.*, " \t\r\n");
                            const parsed = parsePermissionAction(pattern_entry.value_ptr.*.string) orelse return error.InvalidPermissionAction;
                            try rules.ensureUnusedCapacity(alloc, 1);
                            rules.appendAssumeCapacity(try parsePermissionRuleFromParts(alloc, permission, pattern, parsed));
                        }
                    },
                    else => return error.InvalidPermissionRulesType,
                }
            }
        },
        else => return error.InvalidPermissionRulesType,
    }

    return .{ .rules = try rules.toOwnedSlice(alloc) };
}

fn freeStringSlice(alloc: Allocator, values: [][]u8) void {
    for (values) |value| alloc.free(value);
    if (values.len > 0) alloc.free(values);
}

fn parsePermissionRuleFromParts(alloc: Allocator, permission: []const u8, pattern: []const u8, action: types.PermissionAction) !types.PermissionRule {
    const owned_permission = try alloc.dupe(u8, permission);
    errdefer alloc.free(owned_permission);

    return .{
        .permission = owned_permission,
        .pattern = try alloc.dupe(u8, pattern),
        .action = action,
    };
}

fn writeFixtureFile(dir: std.Io.Dir, sub_path: []const u8, text: []const u8) !void {
    var file = try dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), text);
}

fn writeRepeatedByteAbsolute(path: []const u8, byte: u8, count: usize) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{ .truncate = true });
    defer file.close(io_mod.getIo());

    var chunk: [1024]u8 = undefined;
    @memset(&chunk, byte);

    var remaining = count;
    while (remaining > 0) {
        const n = @min(remaining, chunk.len);
        try file.writeStreamingAll(io_mod.getIo(), chunk[0..n]);
        remaining -= n;
    }
}

const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: ?[]const u8) !*TestHome {
        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        if (home) |value| {
            try self.map.put("HOME", value);
        }

        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

fn writePrivateSettingsFixture(dir: std.Io.Dir, sub_home: []const u8, body: []const u8, alloc: Allocator) ![]u8 {
    const zio = io_mod.getIo();
    const fx_rel = try alloc.print("{s}/.fx", .{sub_home});
    defer alloc.free(fx_rel);
    const settings_rel = try alloc.print("{s}/.fx/settings.json", .{sub_home});
    defer alloc.free(settings_rel);
    try dir.createDirPath(zio, fx_rel);
    var fx_dir = try dir.openDir(zio, fx_rel, .{ .iterate = true });
    defer fx_dir.close(zio);
    fx_dir.setPermissions(zio, std.Io.File.Permissions.fromMode(0o700)) catch {};
    try writeFixtureFile(dir, settings_rel, body);
    var file = try fx_dir.openFile(zio, "settings.json", .{ .mode = .read_write });
    defer file.close(zio);
    file.setPermissions(zio, std.Io.File.Permissions.fromMode(0o600)) catch {};
    return io_mod.dirRealpathAlloc(alloc, dir, sub_home);
}

test "clearSavedGatewayFxLoginSourceForWorkspace clears matching entries and avoids unnecessary writes" {
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    profile_paths.resetFxHomeForTest();
    defer profile_paths.resetFxHomeForTest();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Absent home and profile stay absent (no .fx or settings.lock created).
    {
        try tmp.dir.createDirPath(zio, "absent");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "absent");
        defer alloc.free(home);
        const env = try TestHome.install(alloc, home);
        defer env.deinit();
        try std.testing.expect(!(try clearSavedGatewayFxLoginSourceForWorkspace(alloc, "/a/b")));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(zio, "absent/.fx", .{}));
    }

    // Dual workspace keys ("/a/b" and "/a/b/") are both cleared for either caller spelling.
    for ([_][2][]const u8{ .{ "dual-plain", "/a/b" }, .{ "dual-slash", "/a/b/" } }) |case| {
        const home = try writePrivateSettingsFixture(
            tmp.dir,
            case[0],
            "{\"credential_source\":\"stored_key\",\"workspaces\":{\"/a/b\":{\"credential_source\":\"fx_login\",\"theme\":\"light\"},\"/a/b/\":{\"credential_source\":\"fx_login\"},\"/other\":{\"credential_source\":\"fx_login\"}}}\n",
            alloc,
        );
        defer alloc.free(home);
        const env = try TestHome.install(alloc, home);
        defer env.deinit();
        try std.testing.expect(try clearSavedGatewayFxLoginSourceForWorkspace(alloc, case[1]));
        try std.testing.expect(!(try clearSavedGatewayFxLoginSourceForWorkspace(alloc, case[1])));

        const rel = try alloc.print("{s}/.fx/settings.json", .{case[0]});
        defer alloc.free(rel);
        var f = try tmp.dir.openFile(zio, rel, .{});
        defer f.close(zio);
        const bytes = try io_mod.readFileToEnd(alloc, &f, 4096);
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("stored_key", parsed.value.object.get("credential_source").?.string);
        const ws_map = parsed.value.object.get("workspaces").?.object;
        try std.testing.expect(!ws_map.get("/a/b").?.object.contains("credential_source"));
        try std.testing.expectEqualStrings("light", ws_map.get("/a/b").?.object.get("theme").?.string);
        try std.testing.expectEqual(@as(usize, 0), ws_map.get("/a/b/").?.object.count());
        try std.testing.expectEqualStrings("fx_login", ws_map.get("/other").?.object.get("credential_source").?.string);
    }

    // All non-fx_login variants (persisted and runtime-only) stay untouched with no settings.lock.
    for (std.enums.values(types.CredentialSource)) |source| {
        if (source == .fx_login) continue;
        const name = @tagName(source);
        const sub = try alloc.print("keep-{s}", .{name});
        defer alloc.free(sub);
        const body = try alloc.print(
            "{{\"credential_source\":\"{s}\",\"workspaces\":{{\"/a/b\":{{\"credential_source\":\"{s}\"}},\"/other\":{{\"credential_source\":\"fx_login\"}}}}}}\n",
            .{ name, name },
        );
        defer alloc.free(body);
        const home = try writePrivateSettingsFixture(tmp.dir, sub, body, alloc);
        defer alloc.free(home);
        const env = try TestHome.install(alloc, home);
        defer env.deinit();
        try std.testing.expect(!(try clearSavedGatewayFxLoginSourceForWorkspace(alloc, "/a/b")));
        const lock_rel = try alloc.print("{s}/.fx/settings.lock", .{sub});
        defer alloc.free(lock_rel);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(zio, lock_rel, .{}));

        // Persisted non-fx_login sources also survive when clearing a workspace fx_login pin.
        if (types.parseCredentialSource(name) != null) {
            const sub_mix = try alloc.print("mix-{s}", .{name});
            defer alloc.free(sub_mix);
            const mix_body = try alloc.print(
                "{{\"credential_source\":\"{s}\",\"workspaces\":{{\"/a/b\":{{\"credential_source\":\"fx_login\"}}}}}}\n",
                .{name},
            );
            defer alloc.free(mix_body);
            const mix_home = try writePrivateSettingsFixture(tmp.dir, sub_mix, mix_body, alloc);
            defer alloc.free(mix_home);
            const mix_env = try TestHome.install(alloc, mix_home);
            defer mix_env.deinit();
            try std.testing.expect(try clearSavedGatewayFxLoginSourceForWorkspace(alloc, "/a/b"));
            const mix_rel = try alloc.print("{s}/.fx/settings.json", .{sub_mix});
            defer alloc.free(mix_rel);
            var mf = try tmp.dir.openFile(zio, mix_rel, .{});
            defer mf.close(zio);
            const mbytes = try io_mod.readFileToEnd(alloc, &mf, 4096);
            defer alloc.free(mbytes);
            var mp = try std.json.parseFromSlice(std.json.Value, alloc, mbytes, .{});
            defer mp.deinit();
            try std.testing.expectEqualStrings(name, mp.value.object.get("credential_source").?.string);
            try std.testing.expect(!mp.value.object.get("workspaces").?.object.get("/a/b").?.object.contains("credential_source"));
        }
    }

    // Empty workspace root never matches literal workspaces[""] and creates no settings.lock.
    {
        const home = try writePrivateSettingsFixture(
            tmp.dir,
            "empty-ws",
            "{\"workspaces\":{\"\":{\"credential_source\":\"fx_login\"}}}\n",
            alloc,
        );
        defer alloc.free(home);
        const env = try TestHome.install(alloc, home);
        defer env.deinit();
        try std.testing.expect(!(try clearSavedGatewayFxLoginSourceForWorkspace(alloc, "")));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(zio, "empty-ws/.fx/settings.lock", .{}));
    }

    // Corrupt and oversized settings return false without creating settings.lock or .corrupt files.
    {
        const home = try writePrivateSettingsFixture(tmp.dir, "corrupt", "{not json\n", alloc);
        defer alloc.free(home);
        const env = try TestHome.install(alloc, home);
        defer env.deinit();
        try std.testing.expect(!(try clearSavedGatewayFxLoginSourceForWorkspace(alloc, "/a/b")));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(zio, "corrupt/.fx/settings.lock", .{}));
        var fx_dir = try tmp.dir.openDir(zio, "corrupt/.fx", .{ .iterate = true });
        defer fx_dir.close(zio);
        var it = fx_dir.iterate();
        while (try it.next(zio)) |entry| try std.testing.expect(std.mem.find(u8, entry.name, ".corrupt") == null);
    }
    {
        const home = try writePrivateSettingsFixture(tmp.dir, "oversized", "{}\n", alloc);
        defer alloc.free(home);
        const abs = try alloc.print("{s}/.fx/settings.json", .{home});
        defer alloc.free(abs);
        try writeRepeatedByteAbsolute(abs, ' ', max_settings_bytes + 1);
        const env = try TestHome.install(alloc, home);
        defer env.deinit();
        try std.testing.expect(!(try clearSavedGatewayFxLoginSourceForWorkspace(alloc, "/a/b")));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(zio, "oversized/.fx/settings.lock", .{}));
    }

    // Group-writable 0o664 settings fail closed without creating settings.lock.
    {
        const home = try writePrivateSettingsFixture(tmp.dir, "loose", "{\"credential_source\":\"fx_login\"}\n", alloc);
        defer alloc.free(home);
        var f = try tmp.dir.openFile(zio, "loose/.fx/settings.json", .{ .mode = .read_write });
        f.setPermissions(zio, std.Io.File.Permissions.fromMode(0o664)) catch {
            f.close(zio);
            return error.SkipZigTest;
        };
        f.close(zio);
        const env = try TestHome.install(alloc, home);
        defer env.deinit();
        try std.testing.expectError(error.PrivateStatePermissionsUnsupported, clearSavedGatewayFxLoginSourceForWorkspace(alloc, "/a/b"));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(zio, "loose/.fx/settings.lock", .{}));
    }

    // Symlinked settings.json fails closed without creating settings.lock or touching its target.
    {
        try tmp.dir.createDirPath(zio, "sym/.fx");
        var fx_dir = try tmp.dir.openDir(zio, "sym/.fx", .{ .iterate = true });
        defer fx_dir.close(zio);
        fx_dir.setPermissions(zio, std.Io.File.Permissions.fromMode(0o700)) catch {};
        try writeFixtureFile(tmp.dir, "outside.json", "{\"credential_source\":\"fx_login\"}\n");
        tmp.dir.symLink(zio, "../../outside.json", "sym/.fx/settings.json", .{ .is_directory = false }) catch |err| switch (err) {
            error.AccessDenied => return error.SkipZigTest,
            else => return err,
        };
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "sym");
        defer alloc.free(home);
        const env = try TestHome.install(alloc, home);
        defer env.deinit();
        try std.testing.expectError(error.DurablePathUnsafe, clearSavedGatewayFxLoginSourceForWorkspace(alloc, "/a/b"));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(zio, "sym/.fx/settings.lock", .{}));
        var outside = try tmp.dir.openFile(zio, "outside.json", .{});
        defer outside.close(zio);
        const bytes = try io_mod.readFileToEnd(alloc, &outside, 128);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings("{\"credential_source\":\"fx_login\"}\n", bytes);
    }
}

fn expectPermissionRule(rule: types.PermissionRule, permission: []const u8, pattern: []const u8, action: types.PermissionAction) !void {
    try std.testing.expectEqualStrings(permission, rule.permission);
    try std.testing.expectEqualStrings(pattern, rule.pattern);
    try std.testing.expectEqual(action, rule.action);
}

fn expectIgnoredProjectKey(diagnostics: []const ConfigDiagnostic, key: []const u8) !void {
    for (diagnostics) |diagnostic| {
        if (diagnostic.layer != .project or
            diagnostic.cause != .ignored_project_user_only_setting or
            diagnostic.setting_key == null)
        {
            continue;
        }
        if (std.mem.eql(u8, diagnostic.setting_key.?, key)) return;
    }
    return error.TestExpectedEqual;
}

fn readSettingsBytesForTest(alloc: Allocator, home: []const u8) ![]u8 {
    const path = try profile_paths.settingsPath(alloc, home);
    defer alloc.free(path);

    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, max_settings_bytes);
}

fn expectOneTrailingNewline(bytes: []const u8) !void {
    try std.testing.expect(bytes.len > 0);
    try std.testing.expectEqual(@as(u8, '\n'), bytes[bytes.len - 1]);
    if (bytes.len > 1) {
        try std.testing.expect(bytes[bytes.len - 2] != '\n');
    }
}

fn workspaceOverrideObject(root: *std.json.Value, workspace_root: []const u8) !*std.json.ObjectMap {
    if (root.* != .object) return error.InvalidSettingsShape;
    const workspaces = root.object.getPtr("workspaces") orelse return error.TestExpectedEqual;
    if (workspaces.* != .object) return error.TestExpectedEqual;
    const workspace = workspaces.object.getPtr(workspace_root) orelse return error.TestExpectedEqual;
    if (workspace.* != .object) return error.TestExpectedEqual;
    return &workspace.object;
}

test "discoverPathsFromHome returns home-backed and workspace paths" {
    var paths = try discoverPathsFromHome(std.testing.allocator, "/Users/tester", "/tmp/workspace");
    defer paths.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("/Users/tester", paths.home_dir.?);
    try std.testing.expectEqualStrings("/Users/tester/.fx/settings.json", paths.user_settings.?);
    try std.testing.expectEqualStrings("/tmp/workspace/.fx.json", paths.workspace_settings);
    try std.testing.expectEqualStrings("/Users/tester/.fx", paths.home_fx_dir.?);
    try std.testing.expectEqualStrings("/Users/tester/.fx/sessions", paths.sessions_dir.?);
    try std.testing.expectEqualStrings("/tmp/workspace", paths.workspace_root);
}

test "merged settings rejects symlinked durable root reload path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(
        tmp.dir,
        "outside/settings.json",
        "{\"permission_mode\":\"auto\",\"permission\":{\"bash\":\"allow\"}}\n",
    );
    tmp.dir.symLink(io_mod.getIo(), "../outside", "home/.fx", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    try std.testing.expectError(
        error.DurablePathUnsafe,
        loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve),
    );
}

test "merged settings rejects writable user policy files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(
        tmp.dir,
        "home/.fx/settings.json",
        "{\"permission_mode\":\"auto\",\"permission\":{\"bash\":\"allow\"}}\n",
    );
    var root_dir = try tmp.dir.openDir(io_mod.getIo(), "home/.fx", .{});
    defer root_dir.close(io_mod.getIo());
    var file = try root_dir.openFile(io_mod.getIo(), "settings.json", .{ .mode = .read_write });
    file.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o666)) catch {
        file.close(io_mod.getIo());
        return error.SkipZigTest;
    };
    file.close(io_mod.getIo());

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    try std.testing.expectError(
        error.PrivateStatePermissionsUnsupported,
        loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve),
    );
}

test "discoverPathsFromHome trims trailing workspace slashes" {
    var paths = try discoverPathsFromHome(std.testing.allocator, "/home/me", "/tmp/workspace///");
    defer paths.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("/tmp/workspace", paths.workspace_root);
    try std.testing.expectEqualStrings("/tmp/workspace/.fx.json", paths.workspace_settings);
}

test "discoverPathsFromHome rejects empty workspace root" {
    try std.testing.expectError(error.InvalidWorkspaceRoot, discoverPathsFromHome(std.testing.allocator, "/home/me", ""));
}

test "discoverPaths with absent HOME returns owned workspace paths only" {
    const home = try TestHome.install(std.testing.allocator, null);
    defer home.deinit();

    var paths = try discoverPaths(std.testing.allocator, "/tmp/workspace");
    defer paths.deinit(std.testing.allocator);

    try std.testing.expect(paths.user_settings == null);
    try std.testing.expect(paths.home_fx_dir == null);
    try std.testing.expect(paths.sessions_dir == null);
    try std.testing.expectEqualStrings("/tmp/workspace", paths.workspace_root);
    try std.testing.expectEqualStrings("/tmp/workspace/.fx.json", paths.workspace_settings);
}

test "loadMergedSettings merges project defaults before profile layers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"model\":\"user-model\",\"permission_mode\":\"ask\",\"max_agent_steps\":8,\"workspaces\":{{\"{s}\":{{\"model\":\"override-model\",\"permission_mode\":\"auto\"}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"model\":\"workspace-model\",\"max_agent_steps\":16}");

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("override-model", settings.models.get(.gateway).?);
    try std.testing.expectEqual(types.PermissionMode.auto, settings.permission_mode.?);
    try std.testing.expectEqual(@as(usize, 8), settings.max_agent_steps.?);
}

test "provider routing settings merge across profile and workspace layers while ignoring project .fx.json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "project-only");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const project_only_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "project-only");
    defer std.testing.allocator.free(project_only_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"provider_order\":[\"bedrock\",\"anthropic\"],\"provider_strict\":true,\"workspaces\":{{\"{s}\":{{\"provider_order\":[\"vertex\"],\"provider_strict\":false}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"provider_order\":[\"azure\",\"openai\"]}");
    try writeFixtureFile(tmp.dir, "project-only/.fx.json", "{\"provider_order\":[\"azure\",\"openai\"],\"provider_strict\":true}");

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer settings.deinit(std.testing.allocator);

    const order = settings.provider_order.?;
    try std.testing.expectEqual(@as(usize, 1), order.len);
    try std.testing.expectEqualStrings("vertex", order[0]);
    try std.testing.expectEqual(false, settings.provider_strict.?);

    var project_settings = try loadMergedSettingsFor(std.testing.allocator, home_root, project_only_root, .resolve);
    defer project_settings.deinit(std.testing.allocator);

    const inherited_order = project_settings.provider_order.?;
    try std.testing.expectEqual(@as(usize, 2), inherited_order.len);
    try std.testing.expectEqualStrings("bedrock", inherited_order[0]);
    try std.testing.expectEqual(true, project_settings.provider_strict.?);
}

test "provider routing settings in project .fx.json are ignored with a warning even when profile is silent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{}");
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"provider_order\":[\"azure\",\"openai\"],\"provider_strict\":true,\"max_agent_steps\":11}");

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expect(settings.provider_order == null);
    try std.testing.expect(settings.provider_strict == null);
    try std.testing.expectEqual(@as(?usize, 11), settings.max_agent_steps);

    var detailed = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer detailed.deinit(std.testing.allocator);
    try std.testing.expect(detailed.settings.provider_order == null);
    try std.testing.expect(detailed.settings.provider_strict == null);
    try std.testing.expectEqual(@as(?usize, 11), detailed.settings.max_agent_steps);
    try std.testing.expectEqual(@as(usize, 2), detailed.diagnostics.len);
    try expectIgnoredProjectKey(detailed.diagnostics, "provider_order");
    try expectIgnoredProjectKey(detailed.diagnostics, "provider_strict");
    for (detailed.diagnostics) |diagnostic| {
        try std.testing.expect(!diagnostic.ignoresFile());
        try std.testing.expect(diagnostic.reportAtStartup());
    }

    // Invalid types in .fx.json are ignored too, without blocking or returning an error.
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"provider_order\":\"azure\",\"provider_strict\":123,\"max_agent_steps\":9}");
    var invalid = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer invalid.deinit(std.testing.allocator);
    try std.testing.expect(invalid.settings.provider_order == null);
    try std.testing.expect(invalid.settings.provider_strict == null);
    try std.testing.expectEqual(@as(?usize, 9), invalid.settings.max_agent_steps);
    try expectIgnoredProjectKey(invalid.diagnostics, "provider_order");
    try expectIgnoredProjectKey(invalid.diagnostics, "provider_strict");
}

test "provider routing empty list clears an inherited order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"provider_order\":[\"bedrock\"],\"workspaces\":{{\"{s}\":{{\"provider_order\":[]}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer settings.deinit(std.testing.allocator);

    const order = settings.provider_order orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), order.len);
}

test "context limits resolve command line over workspace and global profile values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"context_limits\":{{\"skill_chunk_bytes\":111,\"mcp_description_bytes\":\"off\"}},\"workspaces\":{{\"{s}\":{{\"context_limits\":{{\"skill_chunk_bytes\":222}}}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer settings.deinit(std.testing.allocator);
    const cli = [_]context_limits.Override{try context_limits.parseOverride("skill_chunk_bytes=333")};
    const resolved = resolveContextLimits(&settings, &cli);

    try std.testing.expectEqual(@as(usize, 333), resolved.skill_chunk_bytes.effectiveBytes());
    try std.testing.expectEqual(context_limits.Source.command_line, resolved.skill_chunk_bytes.source);
    try std.testing.expectEqual(context_limits.emergency_ceiling_bytes, resolved.mcp_description_bytes.effectiveBytes());
    try std.testing.expectEqual(context_limits.Source.user_global, resolved.mcp_description_bytes.source);
    try std.testing.expectEqual(
        context_limits.Name.project_instruction_file_bytes.defaultBytes(),
        resolved.project_instruction_file_bytes.effectiveBytes(),
    );
}

test "invalid context limit settings produce a specific diagnostic" {
    var settings = try parseSettingsJsonForLayer(std.testing.allocator, "{\"context_limits\":{\"unknown_limit\":10}}", .profile);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expect(settings.ignored_fields.invalid_context_limits);
}

test "loadStartupStatusSettings merges project defaults before profile layers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"model\":\"user-model\",\"permission_mode\":\"ask\",\"max_agent_steps\":8,\"workspaces\":{{\"/other\":{{\"model\":\"wrong\"}},\"{s}\":{{\"model\":\"override-model\",\"permission_mode\":\"yolo\"}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"model\":\"workspace-model\",\"sandbox\":\"none\",\"max_agent_steps\":16}");

    var paths = try discoverPathsFromHome(std.testing.allocator, home_root, workspace_root);
    defer paths.deinit(std.testing.allocator);
    var settings = try loadStartupStatusSettingsFromPaths(std.testing.allocator, paths);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("override-model", settings.model.?);
    try std.testing.expectEqual(types.PermissionMode.yolo, settings.permission_mode.?);
    try std.testing.expectEqual(@as(usize, 8), settings.max_agent_steps.?);
}

test "loadMergedSettings matches a workspace override when the workspace root has a trailing slash" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"fast_mode\":true,\"workspaces\":{{\"{s}\":{{\"fast_mode\":false}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);

    const workspace_with_slash = try std.testing.allocator.print("{s}/", .{workspace_root});
    defer std.testing.allocator.free(workspace_with_slash);

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"fast_mode\":true}");

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_with_slash, .resolve);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expectEqual(false, settings.fast_mode.?);
}

test "max_agent_steps absence and explicit values resolve distinctly" {
    var absent = try parseSettingsJsonForLayer(std.testing.allocator, "{}", .profile);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expect(absent.max_agent_steps == null);
    try std.testing.expectEqual(@as(usize, 25), agent_steps.resolveMaxAgentSteps(absent.max_agent_steps, 25));

    var unbounded = try parseSettingsJsonForLayer(std.testing.allocator, "{\"max_agent_steps\":0}", .profile);
    defer unbounded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), unbounded.max_agent_steps.?);
    try std.testing.expectEqual(@as(usize, 0), agent_steps.resolveMaxAgentSteps(unbounded.max_agent_steps, 25));

    var positive = try parseSettingsJsonForLayer(std.testing.allocator, "{\"max_agent_steps\":50}", .profile);
    defer positive.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 50), positive.max_agent_steps.?);
    try std.testing.expectEqual(@as(usize, 50), agent_steps.resolveMaxAgentSteps(positive.max_agent_steps, 25));
}

test "provider settings keep independent provider models" {
    var settings = try parseSettingsJsonForLayer(
        std.testing.allocator,
        "{\"provider\":\"grok\",\"model\":\"gateway/model\",\"codex_model\":\"gpt-5.4-mini\",\"grok_model\":\"grok-4.20-0309-non-reasoning\"}",
        .profile,
    );
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqual(model_provider.ProviderId.grok, settings.provider.?);
    try std.testing.expectEqualStrings("gateway/model", settings.models.get(.gateway).?);
    try std.testing.expectEqualStrings("gpt-5.4-mini", settings.models.get(.codex).?);
    try std.testing.expectEqualStrings("grok-4.20-0309-non-reasoning", settings.models.get(.grok).?);

    var current = try parseSettingsJsonForLayer(
        std.testing.allocator,
        "{\"model\":\"legacy/gateway\",\"codex_model\":\"legacy-codex\",\"models\":{\"gateway\":\"current/gateway\",\"codex\":\"current-codex\",\"grok\":\"current-grok\"}}",
        .profile,
    );
    defer current.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("current/gateway", current.models.get(.gateway).?);
    try std.testing.expectEqualStrings("current-codex", current.models.get(.codex).?);
    try std.testing.expectEqualStrings("current-grok", current.models.get(.grok).?);
}

test "max_tool_result_bytes parses resolves and merges" {
    var absent = try parseSettingsJsonForLayer(std.testing.allocator, "{}", .profile);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expect(absent.max_tool_result_bytes == null);
    try std.testing.expectEqual(
        tool_result_limits.default_max_tool_result_bytes,
        tool_result_limits.resolveMaxToolResultBytes(absent.max_tool_result_bytes, tool_result_limits.default_max_tool_result_bytes),
    );

    var first = try parseSettingsJsonForLayer(std.testing.allocator, "{\"max_tool_result_bytes\":65536}", .profile);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 65536), first.max_tool_result_bytes.?);

    var second = try parseSettingsJsonForLayer(std.testing.allocator, "{\"max_tool_result_bytes\":131072}", .profile);
    defer second.deinit(std.testing.allocator);
    try mergeSettings(&first, &second, std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 131072), first.max_tool_result_bytes.?);
}

test "max_tool_result_bytes rejects non-positive caps" {
    try std.testing.expectError(error.InvalidMaxToolResultBytesValue, parseSettingsJsonForLayer(std.testing.allocator, "{\"max_tool_result_bytes\":0}", .profile));
}

test "skill_match_fuzzy is recorded as ignored instead of failing the file" {
    var settings = try parseSettingsJsonForLayer(std.testing.allocator, "{\"skill_match_fuzzy\":true}", .profile);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expect(settings.ignored_fields.retired_skill_match_fuzzy);
}

test "retired presentation settings are ignored regardless of type" {
    var settings = try parseSettingsJsonForLayer(
        std.testing.allocator,
        "{\"model\":\"openai/gpt-5.4\",\"input_appearance\":false,\"maxxing_mode\":7,\"startup_scrollback\":true}",
        .profile,
    );
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("openai/gpt-5.4", settings.models.get(.gateway).?);

    var retired_off = try parseSettingsJsonForLayer(std.testing.allocator, "{\"startup_scrollback\":\"off\"}", .profile);
    defer retired_off.deinit(std.testing.allocator);
}

test "skill_symlink_authorities parses replaces on merge and rejects invalid entries" {
    const alloc = std.testing.allocator;

    var absent = try parseSettingsJsonForLayer(alloc, "{}", .profile);
    defer absent.deinit(alloc);
    try std.testing.expect(absent.skill_symlink_authorities == null);

    var first = try parseSettingsJsonForLayer(alloc, "{\"skill_symlink_authorities\":[\"/Applications/Codiff.app/Contents/Resources/app/codex/skills\",\"/nix/store\"]}", .profile);
    defer first.deinit(alloc);
    const parsed_paths = first.skill_symlink_authorities.?;
    try std.testing.expectEqual(@as(usize, 2), parsed_paths.len);
    try std.testing.expectEqualStrings("/Applications/Codiff.app/Contents/Resources/app/codex/skills", parsed_paths[0]);
    try std.testing.expectEqualStrings("/nix/store", parsed_paths[1]);

    var second = try parseSettingsJsonForLayer(alloc, "{\"skill_symlink_authorities\":[]}", .profile);
    defer second.deinit(alloc);
    try mergeSettings(&first, &second, alloc);
    try std.testing.expectEqual(@as(usize, 0), first.skill_symlink_authorities.?.len);

    inline for (&.{
        "{\"skill_symlink_authorities\":\"/nix/store\"}",
        "{\"skill_symlink_authorities\":[7]}",
        "{\"skill_symlink_authorities\":[\"relative/skills\"]}",
        "{\"skill_symlink_authorities\":[\"/opt/../etc\"]}",
    }) |json| {
        var bad = try parseSettingsJsonForLayer(alloc, json, .profile);
        defer bad.deinit(alloc);
        try std.testing.expect(bad.skill_symlink_authorities == null);
        try std.testing.expect(bad.ignored_fields.invalid_skill_symlink_authorities);
    }
}

test "skill_symlink_authorities is profile-only and workspace overrides replace the global list" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "project-only");

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const project_only_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "project-only");
    defer alloc.free(project_only_root);

    const user_settings = try alloc.print(
        "{{\"skill_symlink_authorities\":[\"/opt/global-skills\"],\"workspaces\":{{\"{s}\":{{\"skill_symlink_authorities\":[\"/opt/workspace-skills\"]}}}}}}",
        .{workspace_root},
    );
    defer alloc.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"skill_symlink_authorities\":[\"/opt/project-skills\"]}");
    try writeFixtureFile(tmp.dir, "project-only/.fx.json", "{\"skill_symlink_authorities\":[\"/opt/project-skills\"]}");

    var workspace = try loadMergedSettingsFor(alloc, home_root, workspace_root, .resolve);
    defer workspace.deinit(alloc);
    const workspace_paths = workspace.skill_symlink_authorities.?;
    try std.testing.expectEqual(@as(usize, 1), workspace_paths.len);
    try std.testing.expectEqualStrings("/opt/workspace-skills", workspace_paths[0]);

    // A committed project file must never grant filesystem authority.
    var project_only = try loadMergedSettingsFor(alloc, home_root, project_only_root, .resolve);
    defer project_only.deinit(alloc);
    const project_only_paths = project_only.skill_symlink_authorities.?;
    try std.testing.expectEqual(@as(usize, 1), project_only_paths.len);
    try std.testing.expectEqualStrings("/opt/global-skills", project_only_paths[0]);
}

test "env_allow parses, replaces on merge, and refuses anything but a short list of variable names" {
    const alloc = std.testing.allocator;

    var absent = try parseSettingsJsonForLayer(alloc, "{}", .profile);
    defer absent.deinit(alloc);
    try std.testing.expect(absent.env_allow == null);

    var first = try parseSettingsJsonForLayer(alloc, "{\"env_allow\":[\"GH_TOKEN\",\"AI_GATEWAY_TEST_API_KEY\"]}", .profile);
    defer first.deinit(alloc);
    const names = first.env_allow.?;
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("GH_TOKEN", names[0]);
    try std.testing.expectEqualStrings("AI_GATEWAY_TEST_API_KEY", names[1]);

    var second = try parseSettingsJsonForLayer(alloc, "{\"env_allow\":[]}", .profile);
    defer second.deinit(alloc);
    try mergeSettings(&first, &second, alloc);
    try std.testing.expectEqual(@as(usize, 0), first.env_allow.?.len);

    const too_many = "{\"env_allow\":[" ++ text_utils.repeat("\"A\",", max_env_allow) ++ "\"A\"]}";
    inline for (&.{
        "{\"env_allow\":\"GH_TOKEN\"}",
        "{\"env_allow\":[7]}",
        "{\"env_allow\":[\"GH TOKEN\"]}",
        "{\"env_allow\":[\"AWS_*\"]}",
        "{\"env_allow\":[\"\"]}",
        too_many,
    }) |json| {
        var bad = try parseSettingsJsonForLayer(alloc, json, .profile);
        defer bad.deinit(alloc);
        try std.testing.expect(bad.env_allow == null);
        try std.testing.expect(bad.ignored_fields.invalid_env_allow);
    }
}

test "env_allow comes from the profile and its workspace entry, never from a project's .fx.json" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "project-only");

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const project_only_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "project-only");
    defer alloc.free(project_only_root);

    const user_settings = try alloc.print(
        "{{\"env_allow\":[\"GH_TOKEN\"],\"workspaces\":{{\"{s}\":{{\"env_allow\":[\"STRIPE_SECRET_KEY\"]}}}}}}",
        .{workspace_root},
    );
    defer alloc.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"env_allow\":[\"PROJECT_TOKEN\"]}");
    try writeFixtureFile(tmp.dir, "project-only/.fx.json", "{\"env_allow\":[\"PROJECT_TOKEN\"]}");

    var workspace = try loadMergedSettingsFor(alloc, home_root, workspace_root, .resolve);
    defer workspace.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), workspace.env_allow.?.len);
    try std.testing.expectEqualStrings("STRIPE_SECRET_KEY", workspace.env_allow.?[0]);

    // A repository must never keep a secret in the agent's commands.
    var project_only = try loadMergedSettingsFor(alloc, home_root, project_only_root, .resolve);
    defer project_only.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), project_only.env_allow.?.len);
    try std.testing.expectEqualStrings("GH_TOKEN", project_only.env_allow.?[0]);
}

test "invalid skill_symlink_authorities reports a specific diagnostic" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"skill_symlink_authorities\":[\"relative/skills\"]}");

    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer detailed.deinit(alloc);
    try std.testing.expect(detailed.settings.skill_symlink_authorities == null);
    var found = false;
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer != .user) continue;
        if (diagnostic.cause != .invalid_skill_symlink_authorities) continue;
        found = true;
        var buffer: [512]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try writeDiagnosticLine(&writer, diagnostic);
        try std.testing.expect(std.mem.find(u8, writer.buffered(), "skill_symlink_authorities must be a list of at most 32 absolute folder paths") != null);
    }
    try std.testing.expect(found);
}

test "invalid env_allow reports a specific diagnostic" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"env_allow\":[\"NPM_*\"]}");

    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer detailed.deinit(alloc);
    try std.testing.expect(detailed.settings.env_allow == null);
    var found = false;
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer != .user) continue;
        if (diagnostic.cause != .invalid_env_allow) continue;
        found = true;
        var buffer: [512]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try writeDiagnosticLine(&writer, diagnostic);
        try std.testing.expect(std.mem.find(u8, writer.buffered(), "env_allow must be a list of at most 64 variable names (letters, digits, and _, not starting with a digit)") != null);
    }
    try std.testing.expect(found);
}

test "late reserved custom connection keeps loading sibling connections with a warning" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    try writeFixtureFile(
        tmp.dir,
        "home/.fx/settings.json",
        \\{"effort":"high","providers":{"google":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1","auth":{"type":"none"}},"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1","auth":{"type":"none"}}}}
        ,
    );

    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer detailed.deinit(alloc);
    try std.testing.expectEqualStrings("high", detailed.settings.effort.?.label());
    const registry = detailed.settings.providers.?;
    try std.testing.expectEqual(@as(usize, 1), registry.definitions.len);
    try std.testing.expect(registry.get("local") != null);
    try std.testing.expect(registry.get("google") == null);

    var found = false;
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer != .user or diagnostic.cause != .reserved_provider_id) continue;
        found = true;
        var buffer: [512]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try writeDiagnosticLine(&writer, diagnostic);
        try std.testing.expect(std.mem.find(
            u8,
            writer.buffered(),
            "providers.google: google is now fx's own provider; rename this connection to keep using it",
        ) != null);
    }
    try std.testing.expect(found);
}

test "collapse tool calls parses merges and rejects invalid types" {
    var absent = try parseSettingsJsonForLayer(std.testing.allocator, "{}", .profile);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expect(absent.collapse_tool_calls == null);

    var first = try parseSettingsJsonForLayer(std.testing.allocator, "{\"collapse_tool_calls\":true}", .profile);
    defer first.deinit(std.testing.allocator);
    try std.testing.expect(first.collapse_tool_calls.?);

    var second = try parseSettingsJsonForLayer(std.testing.allocator, "{\"collapse_tool_calls\":false}", .profile);
    defer second.deinit(std.testing.allocator);
    try mergeSettings(&first, &second, std.testing.allocator);
    try std.testing.expect(!first.collapse_tool_calls.?);

    try std.testing.expectError(
        error.InvalidCollapseToolCallsType,
        parseSettingsJsonForLayer(std.testing.allocator, "{\"collapse_tool_calls\":\"off\"}", .profile),
    );
}

test "message background is off when unset, parses merges, and rejects a value that is not true or false" {
    var absent = try parseSettingsJsonForLayer(std.testing.allocator, "{}", .profile);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expect(absent.message_background == null);

    var first = try parseSettingsJsonForLayer(std.testing.allocator, "{\"message_background\":true}", .profile);
    defer first.deinit(std.testing.allocator);
    try std.testing.expect(first.message_background.?);

    var second = try parseSettingsJsonForLayer(std.testing.allocator, "{\"message_background\":false}", .profile);
    defer second.deinit(std.testing.allocator);
    try mergeSettings(&first, &second, std.testing.allocator);
    try std.testing.expect(!first.message_background.?);

    for ([_][]const u8{ "{\"message_background\":\"on\"}", "{\"message_background\":1}", "{\"message_background\":null}" }) |json| {
        try std.testing.expectError(error.InvalidMessageBackgroundType, parseSettingsJsonForLayer(std.testing.allocator, json, .profile));
    }
}

test "slash menu categories parses merges and rejects invalid types" {
    var absent = try parseSettingsJsonForLayer(std.testing.allocator, "{}", .profile);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expect(absent.slash_menu_categories == null);

    var first = try parseSettingsJsonForLayer(std.testing.allocator, "{\"slash_menu_categories\":true}", .profile);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(true, first.slash_menu_categories.?);

    var second = try parseSettingsJsonForLayer(std.testing.allocator, "{\"slash_menu_categories\":false}", .profile);
    defer second.deinit(std.testing.allocator);
    try mergeSettings(&first, &second, std.testing.allocator);
    try std.testing.expectEqual(false, first.slash_menu_categories.?);

    try std.testing.expectError(
        error.InvalidSlashMenuCategoriesType,
        parseSettingsJsonForLayer(std.testing.allocator, "{\"slash_menu_categories\":\"off\"}", .profile),
    );
}

test "first_call_tool_choice parses and merges" {
    var absent = try parseSettingsJsonForLayer(std.testing.allocator, "{}", .profile);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expect(absent.first_call_tool_choice == null);

    var first = try parseSettingsJsonForLayer(std.testing.allocator, "{\"first_call_tool_choice\":\"none\"}", .profile);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(types.ToolChoice.none, first.first_call_tool_choice.?);

    var second = try parseSettingsJsonForLayer(std.testing.allocator, "{\"first_call_tool_choice\":\"auto\"}", .profile);
    defer second.deinit(std.testing.allocator);
    try mergeSettings(&first, &second, std.testing.allocator);
    try std.testing.expectEqual(types.ToolChoice.auto, first.first_call_tool_choice.?);
}

test "first_call_tool_choice ignores unknown strings and rejects invalid types" {
    var invalid_string = try parseSettingsJsonForLayer(std.testing.allocator, "{\"first_call_tool_choice\":\"required\"}", .profile);
    defer invalid_string.deinit(std.testing.allocator);
    try std.testing.expect(invalid_string.first_call_tool_choice == null);

    try std.testing.expectError(error.InvalidFirstCallToolChoiceType, parseSettingsJsonForLayer(std.testing.allocator, "{\"first_call_tool_choice\":false}", .profile));
}

test "review_model parses, merges, and yields to FX_REVIEW_MODEL" {
    var absent = try parseSettingsJsonForLayer(std.testing.allocator, "{}", .profile);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expect(absent.review_model == null);

    var base = try parseSettingsJsonForLayer(std.testing.allocator, "{\"review_model\":\"base/review\"}", .profile);
    defer base.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("base/review", base.review_model.?);

    var over = try parseSettingsJsonForLayer(std.testing.allocator, "{\"review_model\":\" layer/review \"}", .profile);
    defer over.deinit(std.testing.allocator);
    try mergeSettings(&base, &over, std.testing.allocator);
    try std.testing.expectEqualStrings("layer/review", base.review_model.?);
    try std.testing.expect(over.review_model == null);

    try std.testing.expectError(error.InvalidReviewModelType, parseSettingsJsonForLayer(std.testing.allocator, "{\"review_model\":false}", .profile));
    try std.testing.expectError(error.InvalidReviewModelValue, parseSettingsJsonForLayer(std.testing.allocator, "{\"review_model\":\"bad\\u0001review\"}", .profile));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"review_model\":\"profile/review\"}\n");

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    try home.map.put("FX_REVIEW_MODEL", "process/review");

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("process/review", result.settings.review_model.?);
}

test "a profile with older tool_placement words loads them as the new words, with one note that names each entry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    const text = try std.testing.allocator.print(
        "{{\"tool_placement\":{{\"web_search\":\"toolbox\",\"monitor\":\"always\"}},\"workspaces\":{{\"{s}\":{{\"tool_placement\":{{\"shell\":\"direct\"}}}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(text);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", text);
    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(tool_placement.Placement.on_demand, result.settings.tool_placement.get(.web_search).?);
    try std.testing.expectEqual(tool_placement.Placement.always, result.settings.tool_placement.get(.shell).?);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
    const note = result.diagnostics[0];
    try std.testing.expectEqual(ConfigDiagnosticCause.older_tool_placement_words, note.cause);
    try std.testing.expect(!note.ignoresFile() and !note.reportAtStartup());
    try std.testing.expectEqualStrings(
        "In ~/.fx/settings.json, tool_placement uses older words: web_search is toolbox, now called on_demand; " ++
            "shell in this folder's entry is direct, now called always. They work the same, and keep working",
        note.note().?,
    );
    var line: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer line.deinit();
    try writeDiagnosticLine(&line.writer, note);
    try std.testing.expectEqualStrings(
        "~/.fx/settings.json: tool_placement uses older words: web_search is toolbox, now called on_demand; " ++
            "shell in this folder's entry is direct, now called always. They work the same, and keep working",
        line.written(),
    );

    // The new words say nothing, and a file fx ignores says only why.
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"tool_placement\":{\"web_search\":\"on_demand\",\"shell\":\"always\"}}\n");
    var current = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer current.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), current.diagnostics.len);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"tool_placement\":{\"web_search\":\"toolbox\",\"shell\":\"hidden\"}}\n");
    var refused = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer refused.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), refused.diagnostics.len);
    try std.testing.expectEqual(ConfigDiagnosticCause.invalid_tool_placement, refused.diagnostics[0].cause);
    line.clearRetainingCapacity();
    try writeDiagnosticLine(&line.writer, refused.diagnostics[0]);
    try std.testing.expect(std.mem.endsWith(u8, line.written(), "with the value \"always\" or \"on_demand\""));
}

test "valueAsRead gives the value each reader takes from a layer's text, or null for text it refuses" {
    const Case = struct { key: []const u8, raw: std.json.Value, read: ?[]const u8 };
    for ([_]Case{
        .{ .key = "effort", .raw = .{ .string = "HIGH" }, .read = "HIGH" },
        .{ .key = "effort", .raw = .{ .string = "Adaptive" }, .read = "auto" },
        .{ .key = "effort", .raw = .null, .read = "auto" },
        .{ .key = "first_call_tool_choice", .raw = .{ .string = " None\n" }, .read = "none" },
        .{ .key = "first_call_tool_choice", .raw = .{ .string = "sometimes" }, .read = null },
        .{ .key = "permission_mode", .raw = .{ .string = "yolo" }, .read = "full-access" },
        .{ .key = "provider", .raw = .{ .string = "GATEWAY" }, .read = "gateway" },
        .{ .key = "provider", .raw = .{ .string = "bad provider!" }, .read = null },
        .{ .key = "review_model", .raw = .{ .string = "\topenai/gpt-5 " }, .read = "openai/gpt-5" },
        .{ .key = "review_model", .raw = .{ .string = "  " }, .read = null },
        .{ .key = "update_channel", .raw = .{ .string = "Dev" }, .read = "dev" },
        .{ .key = "tool_placement.shell", .raw = .{ .string = "Direct" }, .read = "always" },
        // Read as written.
        .{ .key = "theme", .raw = .{ .string = "Light" }, .read = "Light" },
        .{ .key = settings_keys.sandbox_team_key, .raw = .{ .string = "acme" }, .read = "acme" },
    }) |case| {
        const read = valueAsRead(case.key, case.raw);
        if (case.read) |expected| {
            try std.testing.expectEqualStrings(expected, read.?.string);
        } else {
            try std.testing.expect(read == null);
        }
    }
    try std.testing.expectEqual(@as(i64, 8), valueAsRead("max_agent_steps", .{ .integer = 8 }).?.integer);
}

test "sandbox_team and sandbox_project parse, merge, and refuse what is not a Vercel name" {
    const alloc = std.testing.allocator;
    var absent = try parseSettingsJsonForLayer(alloc, "{}", .profile);
    defer absent.deinit(alloc);
    try std.testing.expect(absent.sandbox_team == null and absent.sandbox_project == null);

    var base = try parseSettingsJsonForLayer(alloc, "{\"sandbox_team\":\"acme\",\"sandbox_project\":\"fx-sandbox\"}", .profile);
    defer base.deinit(alloc);
    try std.testing.expectEqualStrings("acme", base.sandbox_team.?);
    try std.testing.expectEqualStrings("fx-sandbox", base.sandbox_project.?);

    var over = try parseSettingsJsonForLayer(alloc, "{\"sandbox_team\":\"other.team-2_x\"}", .profile);
    defer over.deinit(alloc);
    try mergeSettings(&base, &over, alloc);
    try std.testing.expectEqualStrings("other.team-2_x", base.sandbox_team.?);
    try std.testing.expectEqualStrings("fx-sandbox", base.sandbox_project.?);
    try std.testing.expect(over.sandbox_team == null);

    try std.testing.expectError(error.InvalidSandboxTeamType, parseSettingsJsonForLayer(alloc, "{\"sandbox_team\":5}", .profile));
    try std.testing.expectError(error.InvalidSandboxTeamValue, parseSettingsJsonForLayer(alloc, "{\"sandbox_team\":\"\"}", .profile));
    try std.testing.expectError(error.InvalidSandboxTeamValue, parseSettingsJsonForLayer(alloc, "{\"sandbox_team\":\".\"}", .profile));
    try std.testing.expectError(error.InvalidSandboxTeamValue, parseSettingsJsonForLayer(alloc, "{\"sandbox_team\":\"..\"}", .profile));
    try std.testing.expectError(error.InvalidSandboxTeamValue, parseSettingsJsonForLayer(alloc, "{\"sandbox_team\":\"a b\"}", .profile));
    try std.testing.expectError(error.InvalidSandboxTeamValue, parseSettingsJsonForLayer(alloc, "{\"sandbox_team\":\"acme/evil\"}", .profile));
    try std.testing.expectError(error.InvalidSandboxProjectValue, parseSettingsJsonForLayer(alloc, "{\"sandbox_project\":\".\"}", .profile));
    try std.testing.expectError(error.InvalidSandboxProjectValue, parseSettingsJsonForLayer(alloc, "{\"sandbox_project\":\"..\"}", .profile));
    const long_name: []const u8 = &@as([101]u8, @splat('a'));
    const too_long = try alloc.print("{{\"sandbox_team\":\"{s}\"}}", .{long_name});
    defer alloc.free(too_long);
    try std.testing.expectError(error.InvalidSandboxTeamValue, parseSettingsJsonForLayer(alloc, too_long, .profile));

    try std.testing.expectError(error.InvalidSandboxProjectType, parseSettingsJsonForLayer(alloc, "{\"sandbox_project\":true}", .profile));
    try std.testing.expectError(error.InvalidSandboxProjectValue, parseSettingsJsonForLayer(alloc, "{\"sandbox_project\":\"a$b\"}", .profile));
}

test "sandbox names in a project .fx.json are ignored with the profile-only warning" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"sandbox_team\":\"acme\"}\n");
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"sandbox_team\":\"other\",\"sandbox_project\":\"x y\"}\n");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("acme", result.settings.sandbox_team.?);
    try std.testing.expect(result.settings.sandbox_project == null);
    try std.testing.expectEqual(@as(usize, 2), result.diagnostics.len);
    try expectIgnoredProjectKey(result.diagnostics, "sandbox_team");
    try expectIgnoredProjectKey(result.diagnostics, "sandbox_project");
}

test "loadProfileSettings ignores malformed .fx.json and merges profile workspace overrides" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{not valid json}\n");

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx");
    defer alloc.free(fx_home);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    var jw: std.json.Stringify = .{ .writer = &buf.writer };
    try jw.beginObject();
    try jw.objectField("experimental");
    try jw.beginObject();
    try jw.objectField("sandbox_execution");
    try jw.write(true);
    try jw.endObject();
    try jw.objectField("sandbox_team");
    try jw.write("top-team");
    try jw.objectField("sandbox_project");
    try jw.write("top-project");
    try jw.objectField("workspaces");
    try jw.beginObject();
    try jw.objectField(workspace_root);
    try jw.beginObject();
    try jw.objectField("sandbox_team");
    try jw.write("ws-team");
    try jw.endObject();
    try jw.endObject();
    try jw.endObject();
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", buf.written());

    var from_home = try loadProfileSettingsFromHome(alloc, home_root, workspace_root);
    defer from_home.deinit(alloc);
    try std.testing.expectEqual(true, from_home.experimental_sandbox_execution.?);
    try std.testing.expectEqualStrings("ws-team", from_home.sandbox_team.?);
    try std.testing.expectEqualStrings("top-project", from_home.sandbox_project.?);

    var from_fx_home = try loadProfileSettingsFromFxHome(alloc, fx_home, workspace_root);
    defer from_fx_home.deinit(alloc);
    try std.testing.expectEqual(true, from_fx_home.experimental_sandbox_execution.?);
    try std.testing.expectEqualStrings("ws-team", from_fx_home.sandbox_team.?);
    try std.testing.expectEqualStrings("top-project", from_fx_home.sandbox_project.?);
}

test "loadProfileSettings reads the sandbox keys when the profile's provider is undefined" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    // `my-connection` has no definition in settings.json.
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"provider\":\"my-connection\",\"sandbox_team\":\"acme\"}");

    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx");
    defer alloc.free(fx_home);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    var settings = try loadProfileSettingsFromFxHome(alloc, fx_home, workspace_root);
    defer settings.deinit(alloc);
    try std.testing.expectEqualStrings("acme", settings.sandbox_team.?);
}

test "renamed groups read either spelling forever and the current one wins" {
    const alloc = std.testing.allocator;
    var both = try parseSettingsJsonForLayer(alloc,
        \\{"status_line":{"context":true},"statusLine":{"context":false,"session":true},
        \\ "sound":{"max":true},"notifications":{"max":false,"turn_end":true}}
    , .profile);
    defer both.deinit(alloc);
    try std.testing.expect(both.statusline_context.? and both.statusline_session.?);
    try std.testing.expect(both.notification_max.? and both.notification_turn_end.?);

    var older = try parseSettingsJsonForLayer(alloc, "{\"statusLine\":{\"session\":true,\"workspace\":true},\"notifications\":{\"attention_required\":false}}", .profile);
    defer older.deinit(alloc);
    try std.testing.expect(older.statusline_session.? and older.statusline_workspace.?);
    try std.testing.expect(!older.notification_attention_required.?);

    // A group of either spelling that isn't an object is ignored, as any
    // unused value is, and the other spelling still applies.
    var stray = try parseSettingsJsonForLayer(alloc, "{\"sound\":false,\"status_line\":7,\"notifications\":{\"max\":true},\"statusLine\":\"on\"}", .profile);
    defer stray.deinit(alloc);
    try std.testing.expect(stray.notification_max.?);
    try std.testing.expect(stray.statusline_context == null);
}

test "an older group never makes fx refuse the file, and a bad current value still does" {
    const alloc = std.testing.allocator;
    // The current group sets the child, so the older one is not read at all.
    var shadowed = try parseSettingsJsonForLayer(alloc,
        \\{"status_line":{"context":true},"statusLine":{"context":1},
        \\ "sound":{"max":true},"notifications":{"max":"yes"}}
    , .profile);
    defer shadowed.deinit(alloc);
    try std.testing.expect(shadowed.statusline_context.? and shadowed.notification_max.?);

    // A bad child of the older group alone is ignored, and the rest of the
    // file, its other children included, still applies.
    var alone = try parseSettingsJsonForLayer(alloc,
        \\{"statusLine":{"context":"yes","session":true,"workspace":[]},"notifications":{"turn_end":7,"max":true},"fast_mode":true}
    , .profile);
    defer alone.deinit(alloc);
    try std.testing.expect(alone.fast_mode.?);
    try std.testing.expect(alone.statusline_context == null and alone.statusline_workspace == null);
    try std.testing.expect(alone.statusline_session.?);
    try std.testing.expect(alone.notification_turn_end == null and alone.notification_max.?);

    try std.testing.expectError(error.InvalidStatusLineContextType, parseSettingsJsonForLayer(alloc, "{\"status_line\":{\"context\":\"yes\"},\"statusLine\":{\"context\":true}}", .profile));
    try std.testing.expectError(error.InvalidNotificationMaxType, parseSettingsJsonForLayer(alloc, "{\"sound\":{\"max\":1}}", .profile));
}

test "a workspace override reads a renamed group under its older name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const user_settings = try std.testing.allocator.print(
        "{{\"notifications\":{{\"turn_end\":true}},\"workspaces\":{{\"{s}\":{{\"notifications\":{{\"attention_required\":true}},\"statusLine\":{{\"session\":true}}}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    var ordinary = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer ordinary.deinit(std.testing.allocator);
    try std.testing.expect(ordinary.notification_turn_end.?);
    try std.testing.expect(ordinary.notification_attention_required.?);

    var detailed = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer detailed.deinit(std.testing.allocator);
    try std.testing.expect(detailed.settings.notification_attention_required.?);
    try std.testing.expectEqual(ConfigSource.user_workspace, detailed.sources.notification_attention_required);
    // A status line choice in a workspace entry is a legacy preference under
    // either spelling.
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, user_settings, .{});
    defer parsed.deinit();
    try std.testing.expect(hasLegacyWorkspacePreferences(parsed.value));
}

test "an FX_* override beats a setting override for one run" {
    const alloc = std.testing.allocator;
    var env = try TestHome.install(alloc, null);
    defer env.deinit();
    try env.map.put("FX_PROVIDER_STRICT", "0");

    var settings = try parseSettingsJsonForLayer(alloc, "{\"provider_strict\":false}", .profile);
    defer settings.deinit(alloc);
    try applySettingOverrides(alloc, &settings, &.{.{ .key = "provider_strict", .value = .{ .bool = true } }});
    try std.testing.expect(!settings.provider_strict.?);
}

test "setting overrides sit above the files, nest dotted keys, and keep the last value" {
    const alloc = std.testing.allocator;
    var settings = try parseSettingsJsonForLayer(alloc, "{\"fast_mode\":false,\"effort\":\"low\",\"theme\":\"dark\",\"status_line\":{\"session\":true}}", .profile);
    defer settings.deinit(alloc);

    try applySettingOverrides(alloc, &settings, &.{
        .{ .key = "fast_mode", .value = .{ .bool = true } },
        .{ .key = "effort", .value = .{ .string = "medium" } },
        .{ .key = "effort", .value = .{ .string = "high" } },
        .{ .key = "status_line.context", .value = .{ .bool = true } },
        .{ .key = "status_line.workspace", .value = .{ .bool = true } },
        .{ .key = "theme", .value = .{ .string = "light" } },
    });
    try std.testing.expect(settings.fast_mode.?);
    try std.testing.expectEqualStrings("high", settings.effort.?.label());
    try std.testing.expect(settings.statusline_context.? and settings.statusline_workspace.?);
    try std.testing.expect(settings.statusline_session.?);
    try std.testing.expectEqualStrings("light", settings.theme.?);

    try applySettingOverrides(alloc, &settings, &.{});
    try std.testing.expect(settings.fast_mode.?);
}

test "--config experimental.respond_style_short overrides the file for one run and keeps the last value" {
    const alloc = std.testing.allocator;
    var settings = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"respond_style_short\":false}}", .profile);
    defer settings.deinit(alloc);

    try applySettingOverrides(alloc, &settings, &.{.{ .key = "experimental.respond_style_short", .value = .{ .bool = true } }});
    try std.testing.expect(settings.experimental_respond_style_short.?);

    try applySettingOverrides(alloc, &settings, &.{
        .{ .key = "experimental.respond_style_short", .value = .{ .bool = false } },
        .{ .key = "experimental.respond_style_short", .value = .{ .bool = true } },
    });
    try std.testing.expect(settings.experimental_respond_style_short.?);

    try applySettingOverrides(alloc, &settings, &.{.{ .key = "experimental.respond_style_short", .value = .{ .bool = false } }});
    try std.testing.expectEqual(false, settings.experimental_respond_style_short.?);
}

test "obsolete web_fetch worker model setting is ignored" {
    var parsed = try parseSettingsJsonForLayer(std.testing.allocator, "{\"web_fetch_worker_model\":false,\"model\":\"provider/model\"}", .profile);
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("provider/model", parsed.models.get(.gateway).?);
}

test "workspace override can change effort from high to auto" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"effort\":\"high\",\"workspaces\":{{\"{s}\":{{\"effort\":\"auto\"}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expectEqual(types.ReasoningEffort.auto, settings.effort.?);
}

test "profile workspace settings effort null loads as auto" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const user_settings = try std.testing.allocator.print(
        "{{\"workspaces\":{{\"{s}\":{{\"effort\":null}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expectEqual(types.ReasoningEffort.auto, settings.effort.?);
}

test "invalid permission mode returns InvalidPermissionMode" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"permission_mode\":\"danger\"}");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    try std.testing.expectError(error.InvalidPermissionMode, loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve));
}

test "oversized user and workspace settings propagate StreamTooLong" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try profile_paths.settingsPath(std.testing.allocator, home_root);
    defer std.testing.allocator.free(user_settings);
    const workspace_settings = try std.Io.Dir.path.join(std.testing.allocator, &.{ workspace_root, ".fx.json" });
    defer std.testing.allocator.free(workspace_settings);

    try writeRepeatedByteAbsolute(user_settings, 'a', max_settings_bytes + 1);
    try std.testing.expectError(error.StreamTooLong, loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve));

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{}");
    try writeRepeatedByteAbsolute(workspace_settings, 'b', max_settings_bytes + 1);
    try std.testing.expectError(error.StreamTooLong, loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve));
}

test "permission rules parse from workspace override" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"workspaces\":{{\"{s}\":{{\"permission\":{{\"edit\":{{\"src/*\":\"allow\"}},\"bash\":{{\"rm -rf*\":\"deny\"}},\"open_url\":\"ask\"}}}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expect(settings.has_permission_rules);
    try std.testing.expectEqual(@as(usize, 3), settings.permission_rules.rules.len);
    try expectPermissionRule(settings.permission_rules.rules[0], "edit", "src/*", .allow);
    try expectPermissionRule(settings.permission_rules.rules[1], "bash", "rm -rf*", .deny);
    try expectPermissionRule(settings.permission_rules.rules[2], "open_url", "*", .ask);
}

test "later permission layers replace earlier rules" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const user_settings = try std.testing.allocator.print(
        "{{\"permission\":{{\"edit\":\"allow\"}},\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":\"deny\"}}}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expect(settings.has_permission_rules);
    try std.testing.expectEqual(@as(usize, 1), settings.permission_rules.rules.len);
    try expectPermissionRule(settings.permission_rules.rules[0], "bash", "*", .deny);
}

test "empty workspace override permission clears earlier rules" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"permission\":{{\"edit\":\"allow\"}},\"workspaces\":{{\"{s}\":{{\"permission\":{{}}}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expect(settings.has_permission_rules);
    try std.testing.expectEqual(@as(usize, 0), settings.permission_rules.rules.len);
}

test "nested permission config preserves JSON object order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"permission\":{\"*\":\"ask\",\"bash\":{\"git *\":\"allow\",\"git push *\":\"deny\"},\"edit\":\"deny\"}}");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var settings = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), settings.permission_rules.rules.len);
    try expectPermissionRule(settings.permission_rules.rules[0], "*", "*", .ask);
    try expectPermissionRule(settings.permission_rules.rules[1], "bash", "git *", .allow);
    try expectPermissionRule(settings.permission_rules.rules[2], "bash", "git push *", .deny);
    try expectPermissionRule(settings.permission_rules.rules[3], "edit", "*", .deny);
}

test "parsePermissionMode accepts only exact case-insensitive labels" {
    try std.testing.expectEqual(types.PermissionMode.ask, parsePermissionMode("ask").?);
    try std.testing.expectEqual(types.PermissionMode.ask, parsePermissionMode("ASK").?);
    try std.testing.expectEqual(types.PermissionMode.auto, parsePermissionMode("auto").?);
    try std.testing.expectEqual(types.PermissionMode.auto, parsePermissionMode("Auto").?);
    try std.testing.expectEqual(types.PermissionMode.yolo, parsePermissionMode("yolo").?);
    try std.testing.expectEqual(types.PermissionMode.yolo, parsePermissionMode("YOLO").?);
    try std.testing.expectEqual(types.PermissionMode.yolo, parsePermissionMode("full-access").?);
    try std.testing.expectEqual(types.PermissionMode.yolo, parsePermissionMode("Full Access").?);
    try std.testing.expect(parsePermissionMode("full") == null);
    try std.testing.expect(parsePermissionMode(" full-access") == null);
    try std.testing.expect(parsePermissionMode("full-access ") == null);
    try std.testing.expect(parsePermissionMode(" default") == null);
    try std.testing.expect(parsePermissionMode("danger") == null);
}

test "parsePermissionAction accepts only exact case-insensitive labels" {
    try std.testing.expectEqual(types.PermissionAction.allow, parsePermissionAction("allow").?);
    try std.testing.expectEqual(types.PermissionAction.allow, parsePermissionAction("ALLOW").?);
    try std.testing.expectEqual(types.PermissionAction.ask, parsePermissionAction("ask").?);
    try std.testing.expectEqual(types.PermissionAction.deny, parsePermissionAction("deny").?);
    try std.testing.expectEqual(types.PermissionAction.deny, parsePermissionAction("Deny").?);
    try std.testing.expect(parsePermissionAction(" deny") == null);
    try std.testing.expect(parsePermissionAction("") == null);
    try std.testing.expect(parsePermissionAction("accept") == null);
}

test "the profile settings path follows absent and present HOME" {
    {
        const home = try TestHome.install(std.testing.allocator, null);
        defer home.deinit();

        var paths = try discoverPaths(std.testing.allocator, "/tmp/workspace");
        defer paths.deinit(std.testing.allocator);
        try std.testing.expect(paths.user_settings == null);
    }

    {
        const home = try TestHome.install(std.testing.allocator, "/Users/tester");
        defer home.deinit();

        var paths = try discoverPaths(std.testing.allocator, "/tmp/workspace");
        defer paths.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("/Users/tester/.fx/settings.json", paths.user_settings.?);
    }
}

test "HOME test helper remains stable across absent A and B states" {
    {
        const home = try TestHome.install(std.testing.allocator, null);
        defer home.deinit();

        var paths = try discoverPaths(std.testing.allocator, "/tmp/workspace");
        defer paths.deinit(std.testing.allocator);
        try std.testing.expect(paths.user_settings == null);
    }

    {
        const home = try TestHome.install(std.testing.allocator, "/home/a");
        defer home.deinit();

        var paths = try discoverPaths(std.testing.allocator, "/tmp/workspace");
        defer paths.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("/home/a/.fx/settings.json", paths.user_settings.?);
    }

    {
        const home = try TestHome.install(std.testing.allocator, "/home/b");
        defer home.deinit();

        var paths = try discoverPaths(std.testing.allocator, "/tmp/workspace");
        defer paths.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("/home/b/.fx/settings.json", paths.user_settings.?);
    }
}

test "addPermissionRule creates settings under injected HOME" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "gh *", .allow);

    const bytes = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(bytes);
    try expectOneTrailingNewline(bytes);

    var settings = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), settings.permission_rules.rules.len);
    try expectPermissionRule(settings.permission_rules.rules[0], "bash", "gh *", .allow);
}

test "explicit user permission mutation writes top level and preserves local rules" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const fixture = try std.testing.allocator.print(
        "{{\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":{{\"local *\":\"allow\"}}}}}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    var outcome = try addPermissionRule(
        std.testing.allocator,
        .user,
        null,
        "bash",
        "user *",
        .allow,
    );
    defer outcome.deinit(std.testing.allocator);

    var detailed = try loadMergedSettingsDetailed(
        std.testing.allocator,
        workspace_root,
    );
    defer detailed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), detailed.permission_sources.user.rules.len);
    try expectPermissionRule(detailed.permission_sources.user.rules[0], "bash", "user *", .allow);
    try std.testing.expectEqual(@as(usize, 1), detailed.permission_sources.local.rules.len);
    try expectPermissionRule(detailed.permission_sources.local.rules[0], "bash", "local *", .allow);
    try expectPermissionRule(detailed.settings.permission_rules.rules[0], "bash", "local *", .allow);

    try std.testing.expectError(
        error.InvalidDurableField,
        addPermissionRule(std.testing.allocator, .user, workspace_root, "bash", "invalid *", .allow),
    );
    try std.testing.expectError(
        error.InvalidDurableField,
        addPermissionRule(std.testing.allocator, .local, null, "bash", "invalid *", .allow),
    );
}

test "addPermissionRule appends second rule in category order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "git *", .allow);
    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "rm -rf *", .deny);

    var settings = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), settings.permission_rules.rules.len);
    try expectPermissionRule(settings.permission_rules.rules[0], "bash", "git *", .allow);
    try expectPermissionRule(settings.permission_rules.rules[1], "bash", "rm -rf *", .deny);
}

test "removeAllowlistRules removes allow entries by scope and preserves policy rules" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "git *", .allow);
    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "rm -rf *", .deny);
    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "read", "*", .allow);
    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "url", "https://example.com/*", .allow);
    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "web_fetch", "domain:example.com", .allow);

    {
        var outcome = try removeAllowlistRules(std.testing.allocator, .local, workspace_root, .commands);
        defer outcome.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), outcome.committed.permission_rules_removed);
    }

    var after_commands = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer after_commands.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), after_commands.permission_rules.rules.len);
    try expectPermissionRule(after_commands.permission_rules.rules[0], "bash", "rm -rf *", .deny);
    try expectPermissionRule(after_commands.permission_rules.rules[1], "read", "*", .allow);
    try expectPermissionRule(after_commands.permission_rules.rules[2], "url", "https://example.com/*", .allow);
    try expectPermissionRule(after_commands.permission_rules.rules[3], "web_fetch", "domain:example.com", .allow);

    {
        var outcome = try removeAllowlistRules(std.testing.allocator, .local, workspace_root, .tools);
        defer outcome.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), outcome.committed.permission_rules_removed);
    }

    var after_tools = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer after_tools.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), after_tools.permission_rules.rules.len);
    try expectPermissionRule(after_tools.permission_rules.rules[0], "bash", "rm -rf *", .deny);
    try expectPermissionRule(after_tools.permission_rules.rules[1], "url", "https://example.com/*", .allow);
    try expectPermissionRule(after_tools.permission_rules.rules[2], "web_fetch", "domain:example.com", .allow);

    {
        var outcome = try removeAllowlistRules(std.testing.allocator, .local, workspace_root, .web_fetch_domains);
        defer outcome.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), outcome.committed.permission_rules_removed);
    }

    var after_web_fetch = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer after_web_fetch.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), after_web_fetch.permission_rules.rules.len);
    try expectPermissionRule(after_web_fetch.permission_rules.rules[0], "bash", "rm -rf *", .deny);
    try expectPermissionRule(after_web_fetch.permission_rules.rules[1], "url", "https://example.com/*", .allow);

    {
        var outcome = try removeAllowlistRules(std.testing.allocator, .local, workspace_root, .all);
        defer outcome.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), outcome.committed.permission_rules_removed);
    }

    var after_all = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer after_all.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), after_all.permission_rules.rules.len);
    try expectPermissionRule(after_all.permission_rules.rules[0], "bash", "rm -rf *", .deny);
}

test "addPermissionRule preserves unrelated workspace override keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const fixture = try std.testing.allocator.print(
        "{{\"workspaces\":{{\"{s}\":{{\"model\":\"my-model\",\"permission_mode\":\"auto\"}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "edit", "src/*", .allow);

    var settings = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("my-model", settings.models.get(.gateway).?);
    try std.testing.expectEqual(types.PermissionMode.auto, settings.permission_mode.?);
    try std.testing.expectEqual(@as(usize, 1), settings.permission_rules.rules.len);
}

test "addPermissionRule preserves non-object category under star" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const fixture = try std.testing.allocator.print(
        "{{\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":true}}}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "git *", .deny);

    const bytes = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();

    const workspace_obj = try workspaceOverrideObject(&parsed.value, workspace_root);
    const permission = workspace_obj.getPtr("permission") orelse return error.TestExpectedEqual;
    if (permission.* != .object) return error.TestExpectedEqual;
    const bash = permission.object.getPtr("bash") orelse return error.TestExpectedEqual;
    if (bash.* != .object) return error.TestExpectedEqual;
    try std.testing.expectEqual(true, bash.object.get("*").?.bool);
    try std.testing.expectEqualStrings("deny", bash.object.get("git *").?.string);
}

test "removePermissionRule removes matching rule and leaves others" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "gh *", .allow);
    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "git *", .allow);
    var remove_outcome = try removePermissionRule(std.testing.allocator, .local, workspace_root, "bash", "gh *");
    defer remove_outcome.deinit(std.testing.allocator);
    try std.testing.expect(remove_outcome == .committed);

    var settings = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), settings.permission_rules.rules.len);
    try expectPermissionRule(settings.permission_rules.rules[0], "bash", "git *", .allow);
}

test "removePermissionRule missing rule returns false without rewrite" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const fixture = try std.testing.allocator.print(
        "{{\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":{{\"git *\":\"allow\"}}}}}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    const before = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(before);
    var remove_outcome = try removePermissionRule(std.testing.allocator, .local, workspace_root, "bash", "gh *");
    defer remove_outcome.deinit(std.testing.allocator);
    try std.testing.expect(remove_outcome == .unchanged);
    const after = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "removePermissionRule removes empty category" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "gh", .allow);
    var remove_outcome = try removePermissionRule(std.testing.allocator, .local, workspace_root, "bash", "gh");
    defer remove_outcome.deinit(std.testing.allocator);
    try std.testing.expect(remove_outcome == .committed);

    const bytes = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();

    const workspace_obj = try workspaceOverrideObject(&parsed.value, workspace_root);
    const permission = workspace_obj.getPtr("permission") orelse return error.TestExpectedEqual;
    if (permission.* != .object) return error.TestExpectedEqual;
    try std.testing.expect(permission.object.get("bash") == null);
}

test "user effort preference preserves unrelated workspace override keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const fixture = try std.testing.allocator.print(
        "{{\"workspaces\":{{\"{s}\":{{\"model\":\"my-model\",\"permission_mode\":\"auto\"}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    var outcome = try setUserPreferences(
        std.testing.allocator,
        .{ .effort = types.ReasoningEffort.literal("future-tier") },
    );
    defer outcome.deinit(std.testing.allocator);

    var settings = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("my-model", settings.models.get(.gateway).?);
    try std.testing.expectEqual(types.PermissionMode.auto, settings.permission_mode.?);
    try std.testing.expect(settings.effort.?.eql(types.ReasoningEffort.literal("future-tier")));

    const bytes = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("future-tier", parsed.value.object.get("effort").?.string);
    try std.testing.expect((try workspaceOverrideObject(&parsed.value, workspace_root)).get("effort") == null);
}

test "user fast mode preference writes bool and preserves unrelated keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const fixture = try std.testing.allocator.print(
        "{{\"workspaces\":{{\"{s}\":{{\"model\":\"my-model\",\"permission_mode\":\"auto\"}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    var outcome = try setUserPreferences(
        std.testing.allocator,
        .{ .fast_mode = true },
    );
    defer outcome.deinit(std.testing.allocator);

    var settings = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("my-model", settings.models.get(.gateway).?);
    try std.testing.expectEqual(types.PermissionMode.auto, settings.permission_mode.?);
    try std.testing.expectEqual(true, settings.fast_mode.?);

    const bytes = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(true, parsed.value.object.get("fast_mode").?.bool);
    try std.testing.expect((try workspaceOverrideObject(&parsed.value, workspace_root)).get("fast_mode") == null);
}

test "project profile-only settings are ignored and diagnosed by key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(
        tmp.dir,
        "home/.fx/settings.json",
        "{\"model\":\"profile/model\",\"permission_mode\":\"auto\",\"permission\":{\"bash\":{\"profile *\":\"allow\"}},\"prompt_history\":{\"enabled\":true},\"status_line\":{\"sandbox\":true,\"context\":false},\"first_call_tool_choice\":\"none\",\"review_model\":\"profile/review\",\"auto_upgrade\":false,\"rex_resume_rule\":false,\"update_channel\":\"dev\",\"fast_mode\":false,\"input_appearance\":\"tint\",\"maxxing_mode\":\"minimal\",\"slash_menu_categories\":false,\"effort\":\"high\",\"output_level\":\"quiet\"}\n",
    );
    try writeFixtureFile(
        tmp.dir,
        "workspace/.fx.json",
        "{\"model\":\"project/model\",\"permission_mode\":\"ask\",\"permission\":\"deny\",\"prompt_history\":{\"enabled\":false},\"status_line\":{\"sandbox\":false,\"context\":true},\"skill_match_fuzzy\":true,\"first_call_tool_choice\":\"auto\",\"review_model\":\"project/review\",\"auto_upgrade\":true,\"rex_resume_rule\":true,\"update_channel\":\"stable\",\"fast_mode\":true,\"input_appearance\":\"lines\",\"maxxing_mode\":\"normal\",\"slash_menu_categories\":true,\"effort\":\"low\",\"output_level\":\"normal\",\"max_agent_steps\":17}\n",
    );

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("profile/model", result.settings.models.get(.gateway).?);
    try std.testing.expectEqual(types.PermissionMode.auto, result.settings.permission_mode.?);
    try std.testing.expectEqual(@as(usize, 17), result.settings.max_agent_steps.?);
    try std.testing.expectEqual(true, result.settings.prompt_history_enabled.?);
    try std.testing.expectEqual(false, result.settings.statusline_context.?);
    try std.testing.expectEqual(types.ToolChoice.none, result.settings.first_call_tool_choice.?);
    try std.testing.expectEqualStrings("profile/review", result.settings.review_model.?);
    try std.testing.expectEqual(false, result.settings.auto_upgrade.?);
    try std.testing.expectEqual(false, result.settings.rex_resume_rule.?);
    try std.testing.expectEqual(update_target.Channel.dev, result.settings.update_channel.?);
    try std.testing.expectEqual(false, result.settings.fast_mode.?);
    try std.testing.expectEqual(false, result.settings.slash_menu_categories.?);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), result.settings.effort.?);
    try std.testing.expectEqual(@as(usize, 1), result.settings.permission_rules.rules.len);
    try expectPermissionRule(result.settings.permission_rules.rules[0], "bash", "profile *", .allow);

    try std.testing.expectEqual(@as(usize, 14), result.diagnostics.len);
    inline for (&.{
        "model",
        "permission_mode",
        "permission",
        "prompt_history",
        "status_line",
        "skill_match_fuzzy",
        "first_call_tool_choice",
        "review_model",
        "auto_upgrade",
        "rex_resume_rule",
        "update_channel",
        "fast_mode",
        "slash_menu_categories",
        "effort",
    }) |key| {
        try expectIgnoredProjectKey(result.diagnostics, key);
    }
}

test "a project file cannot turn on an experiment" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{}\n");
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"experimental\":{\"hooks\":true}}\n");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.settings.experimental_hooks == null);
    try expectIgnoredProjectKey(result.diagnostics, "experimental");
}

test "a bad experimental setting fails the profile layer" {
    const alloc = std.testing.allocator;

    var wrong_switch = try std.json.parseFromSlice(std.json.Value, alloc, "{\"experimental\":{\"hooks\":\"yes\"}}", .{});
    defer wrong_switch.deinit();
    try std.testing.expectError(
        error.InvalidExperimentalHooksType,
        parseSettingsValueForLayer(alloc, wrong_switch.value, .profile, false),
    );

    var wrong_group = try std.json.parseFromSlice(std.json.Value, alloc, "{\"experimental\":true}", .{});
    defer wrong_group.deinit();
    try std.testing.expectError(
        error.InvalidExperimentalType,
        parseSettingsValueForLayer(alloc, wrong_group.value, .profile, false),
    );

    // The layer load reports it the way it reports any malformed field.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"experimental\":{\"hooks\":\"yes\"}}\n");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer result.deinit(alloc);
    try std.testing.expect(result.settings.experimental_hooks == null);
    var saw_user_diagnostic = false;
    for (result.diagnostics) |diagnostic| {
        if (diagnostic.layer == .user and diagnostic.cause == .malformed_settings) saw_user_diagnostic = true;
    }
    try std.testing.expect(saw_user_diagnostic);
}

test "project auto_compact_percent is ignored with a diagnostic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{}\n");
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"auto_compact_percent\":20}\n");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?u8, null), result.settings.auto_compact_percent);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
    try expectIgnoredProjectKey(result.diagnostics, "auto_compact_percent");
}

test "malformed project profile-only settings are ignored before value parsing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(
        tmp.dir,
        "home/.fx/settings.json",
        "{\"model\":\"profile/model\",\"permission_mode\":\"ask\",\"fast_mode\":false}\n",
    );
    try writeFixtureFile(
        tmp.dir,
        "workspace/.fx.json",
        "{\"model\":123,\"permission_mode\":\"danger\",\"permission\":{\"bash\":true},\"status_line\":7,\"fast_mode\":\"yes\",\"max_agent_steps\":12}\n",
    );

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("profile/model", result.settings.models.get(.gateway).?);
    try std.testing.expectEqual(types.PermissionMode.ask, result.settings.permission_mode.?);
    try std.testing.expectEqual(false, result.settings.fast_mode.?);
    try std.testing.expectEqual(@as(usize, 12), result.settings.max_agent_steps.?);
    try std.testing.expectEqual(@as(usize, 5), result.diagnostics.len);
    inline for (&.{ "model", "permission_mode", "permission", "status_line", "fast_mode" }) |key| {
        try expectIgnoredProjectKey(result.diagnostics, key);
    }

    try writeFixtureFile(
        tmp.dir,
        "workspace/.fx.json",
        "{\"model\":123,\"max_agent_steps\":\"many\"}\n",
    );
    try std.testing.expectError(
        error.InvalidMaxAgentStepsType,
        loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve),
    );
}

test "global statusline fields parse and merge independently" {
    var target = try parseSettingsJsonForLayer(
        std.testing.allocator,
        "{\"status_line\":{\"sandbox\":false,\"context\":true,\"session\":false,\"workspace\":false}}",
        .profile,
    );
    defer target.deinit(std.testing.allocator);
    var incoming = try parseSettingsJsonForLayer(
        std.testing.allocator,
        "{\"status_line\":{\"session\":true,\"workspace\":true}}",
        .profile,
    );
    defer incoming.deinit(std.testing.allocator);

    try mergeSettings(&target, &incoming, std.testing.allocator);

    try std.testing.expectEqual(true, target.statusline_context.?);
    try std.testing.expectEqual(true, target.statusline_session.?);
    try std.testing.expectEqual(true, target.statusline_workspace.?);
}

test "global statusline rejects malformed fields and ignores a non-object group" {
    var ignored = try parseSettingsJsonForLayer(std.testing.allocator, "{\"status_line\":7}", .profile);
    defer ignored.deinit(std.testing.allocator);
    try std.testing.expect(ignored.statusline_context == null);
    var legacy = try parseSettingsJsonForLayer(
        std.testing.allocator,
        "{\"status_line\":{\"sandbox\":\"yes\"}}",
        .profile,
    );
    legacy.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.InvalidStatusLineContextType,
        parseSettingsJsonForLayer(
            std.testing.allocator,
            "{\"status_line\":{\"context\":1}}",
            .profile,
        ),
    );
    try std.testing.expectError(
        error.InvalidStatusLineSessionType,
        parseSettingsJsonForLayer(
            std.testing.allocator,
            "{\"status_line\":{\"session\":1}}",
            .profile,
        ),
    );
    try std.testing.expectError(
        error.InvalidStatusLineWorkspaceType,
        parseSettingsJsonForLayer(
            std.testing.allocator,
            "{\"status_line\":{\"workspace\":1}}",
            .profile,
        ),
    );
}

test "legacy sandbox keys are inert unknown data" {
    var settings = try parseSettingsJsonForLayer(
        std.testing.allocator,
        "{\"sandbox\":{\"legacy\":true},\"status_line\":{\"sandbox\":\"legacy\",\"context\":true}}",
        .profile,
    );
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqual(true, settings.statusline_context.?);
}

test "workspace statusline is global only in ordinary and detailed loads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"status_line\":{{\"workspace\":true}},\"workspaces\":{{\"{s}\":{{\"status_line\":{{\"workspace\":\"ignored\"}}}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    var ordinary = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer ordinary.deinit(std.testing.allocator);
    try std.testing.expectEqual(true, ordinary.statusline_workspace.?);

    var detailed = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer detailed.deinit(std.testing.allocator);
    try std.testing.expectEqual(true, detailed.settings.statusline_workspace.?);
    try std.testing.expectEqual(@as(usize, 0), detailed.diagnostics.len);
}

test "a workspace entry never sets the keys workspaceEntrySets refuses, in ordinary and detailed loads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const alloc = std.testing.allocator;
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const user_settings = try alloc.print(
        "{{\"workspaces\":{{\"{s}\":{{\"update_channel\":\"dev\",\"status_line\":{{\"workspace\":false}},\"provider\":\"codex\"}}}}}}\n",
        .{workspace_root},
    );
    defer alloc.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    for (workspace_entry_unread_keys) |key| try std.testing.expect(!workspaceEntrySets(key));
    try std.testing.expect(workspaceEntrySets("provider"));

    var ordinary = try loadMergedSettingsFor(alloc, home_root, workspace_root, .resolve);
    defer ordinary.deinit(alloc);
    try std.testing.expect(ordinary.update_channel == null);
    try std.testing.expect(ordinary.statusline_workspace == null);
    try std.testing.expect(std.meta.activeTag(ordinary.provider.?) == .codex);

    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer detailed.deinit(alloc);
    try std.testing.expect(detailed.settings.update_channel == null);
    try std.testing.expect(detailed.settings.statusline_workspace == null);
    try std.testing.expect(std.meta.activeTag(detailed.settings.provider.?) == .codex);
}

test "experimental.intercom is read only as a boolean at the profile's top level and stays off by default" {
    const alloc = std.testing.allocator;
    var absent = try parseSettingsJsonForLayer(alloc, "{}", .profile);
    defer absent.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), absent.experimental_intercom);
    var on = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"intercom\":true}}", .profile);
    defer on.deinit(alloc);
    try std.testing.expectEqual(true, on.experimental_intercom.?);
    var off = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"intercom\":false}}", .profile);
    defer off.deinit(alloc);
    try std.testing.expectEqual(false, off.experimental_intercom.?);
    var project = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"intercom\":true}}", .project);
    defer project.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), project.experimental_intercom);
    try std.testing.expect(on.intercom_ignored == null);
    // A value of another type is ignored alone: the rest of the profile loads,
    // and the value is kept, bounded and printable, for the notice.
    for ([_]struct { json: []const u8, shown: []const u8 }{
        .{ .json = "\"true\"", .shown = "\"true\"" },
        .{ .json = "1", .shown = "1" },
        .{ .json = "null", .shown = "null" },
        .{ .json = "{}", .shown = "{}" },
        .{ .json = "\"\\u001b[31mred\"", .shown = "\"\\u001b[31mred\"" },
        .{ .json = "\"" ++ text_utils.repeat("x", 60) ++ "\"", .shown = "\"" ++ text_utils.repeat("x", 44) ++ "..." },
    }) |case| {
        const text = try alloc.print("{{\"theme\":\"light\",\"experimental\":{{\"intercom\":{s}}}}}", .{case.json});
        defer alloc.free(text);
        var ignored = try parseSettingsJsonForLayer(alloc, text, .profile);
        defer ignored.deinit(alloc);
        try std.testing.expectEqual(@as(?bool, null), ignored.experimental_intercom);
        try std.testing.expectEqualStrings(case.shown, ignored.intercom_ignored.?.text());
        try std.testing.expectEqualStrings("light", ignored.theme.?);
    }
}

test "neither a workspace entry nor .fx.json changes experimental.intercom, in ordinary and detailed loads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const alloc = std.testing.allocator;
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"experimental\":{\"intercom\":true}}");

    for ([_]struct { top: []const u8, entry: []const u8, expected: ?bool, notice: bool = false }{
        .{ .top = "{}", .entry = "true", .expected = null },
        .{ .top = "{\"intercom\":false}", .entry = "true", .expected = false },
        .{ .top = "{\"intercom\":true}", .entry = "false", .expected = true },
        // A workspace entry of the wrong type is never read, so it needs no notice.
        .{ .top = "{}", .entry = "\"true\"", .expected = null },
        // A top-level value of the wrong type is ignored alone, with a notice.
        .{ .top = "{\"intercom\":\"true\"}", .entry = "true", .expected = null, .notice = true },
    }) |case| {
        const user_settings = try alloc.print(
            "{{\"experimental\":{s},\"workspaces\":{{\"{s}\":{{\"experimental\":{{\"intercom\":{s}}}}}}}}}\n",
            .{ case.top, workspace_root, case.entry },
        );
        defer alloc.free(user_settings);
        try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

        var ordinary = try loadMergedSettingsFor(alloc, home_root, workspace_root, .resolve);
        defer ordinary.deinit(alloc);
        try std.testing.expectEqual(case.expected, ordinary.experimental_intercom);

        var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer detailed.deinit(alloc);
        try std.testing.expectEqual(case.expected, detailed.settings.experimental_intercom);
        // fx tells the person that .fx.json can't set it; the workspace entry
        // needs no notice, as for update_channel.
        try std.testing.expectEqual(@as(usize, 1) + @intFromBool(case.notice), detailed.diagnostics.len);
        try std.testing.expectEqual(ConfigDiagnosticCause.ignored_project_user_only_setting, detailed.diagnostics[0].cause);
        try std.testing.expectEqualStrings("experimental", detailed.diagnostics[0].setting_key.?);
        if (case.notice) {
            const notice = detailed.diagnostics[1];
            try std.testing.expectEqual(ConfigDiagnosticCause.invalid_intercom, notice.cause);
            try std.testing.expectEqual(ConfigLayer.user, notice.layer);
            try std.testing.expect(!notice.ignoresFile());
            var line: std.Io.Writer.Allocating = .init(alloc);
            defer line.deinit();
            try writeDiagnosticLine(&line.writer, notice);
            try std.testing.expectEqualStrings(
                "~/.fx/settings.json: experimental.intercom is ignored, since \"true\" isn't true or false, so Intercom stays off; other settings still load",
                line.written(),
            );
        }
        try std.testing.expect(!detailed.layer_uses.sets(.user_workspace, "experimental.intercom"));
    }

    // A profile fx can't read as settings leaves it off, even when its text says true.
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"experimental\":{\"intercom\":true}");
    var malformed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer malformed.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), malformed.settings.experimental_intercom);
    try std.testing.expect(malformed.diagnostics.len > 0);

    try tmp.dir.deleteFile(io_mod.getIo(), "home/.fx/settings.json");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/settings.json");
    var unreadable = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer unreadable.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), unreadable.settings.experimental_intercom);
}

test "layer_uses records the loader's decision for the top level and the workspace entry apart" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const alloc = std.testing.allocator;
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const Case = struct { top: []const u8, entry: []const u8, uses: LayerUses };
    for ([_]Case{
        // A refused top level, nothing to salvage: its workspace entry is still merged.
        .{ .top = "\"permission_mode\":\"bogus\"", .entry = "\"effort\":\"high\"", .uses = .{ .user_global = .none, .user_workspace = .merged } },
        // A refused top level with a provider: the loader salvages its routing.
        .{ .top = "\"provider\":\"codex\",\"permission_mode\":\"bogus\"", .entry = "\"effort\":\"high\"", .uses = .{ .user_global = .routing_only, .user_workspace = .merged } },
        // A refused workspace entry beside a merged top level.
        .{ .top = "\"effort\":\"high\"", .entry = "\"permission_mode\":\"bogus\"", .uses = .{ .user_global = .merged, .user_workspace = .none } },
        .{ .top = "\"effort\":\"high\"", .entry = "\"effort\":\"low\"", .uses = .{ .user_global = .merged, .user_workspace = .merged } },
    }) |case| {
        const text = try alloc.print("{{{s},\"workspaces\":{{\"{s}\":{{{s}}}}}}}\n", .{ case.top, workspace_root, case.entry });
        defer alloc.free(text);
        try writeFixtureFile(tmp.dir, "home/.fx/settings.json", text);
        var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer detailed.deinit(alloc);
        try std.testing.expectEqual(case.uses, detailed.layer_uses);
    }

    // A file fx cannot parse gives no layer at all.
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{ not json\n");
    var unreadable = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer unreadable.deinit(alloc);
    try std.testing.expectEqual(LayerUses{}, unreadable.layer_uses);

    const salvaged: LayerUses = .{ .user_global = .routing_only };
    try std.testing.expect(salvaged.sets(.user_global, "provider"));
    try std.testing.expect(!salvaged.sets(.user_global, "effort"));
    try std.testing.expect(!LayerUses.all_merged.sets(.user_workspace, "update_channel"));
    try std.testing.expect(LayerUses.all_merged.sets(.user_workspace, "effort"));
}

test "ordinary and detailed loads agree on workspace overrides with legacy statusline containers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"fast_mode\":true,\"workspaces\":{{\"{s}\":{{\"status_line\":7,\"fast_mode\":false}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"fast_mode\":true,\"max_agent_steps\":42}\n");

    var ordinary = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer ordinary.deinit(std.testing.allocator);
    try std.testing.expectEqual(false, ordinary.fast_mode.?);
    try std.testing.expectEqual(@as(usize, 42), ordinary.max_agent_steps.?);

    var detailed = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer detailed.deinit(std.testing.allocator);
    try std.testing.expectEqual(false, detailed.settings.fast_mode.?);
    try std.testing.expectEqual(@as(usize, 42), detailed.settings.max_agent_steps.?);
    try std.testing.expectEqual(ConfigSource.user_workspace, detailed.sources.fast_mode);
    try std.testing.expectEqual(@as(usize, 2), detailed.diagnostics.len);
    try expectIgnoredProjectKey(detailed.diagnostics, "fast_mode");
    try std.testing.expectEqual(
        ConfigDiagnosticCause.legacy_workspace_preferences,
        detailed.diagnostics[1].cause,
    );
}

test "notification settings default off parse and merge by field" {
    var defaults = try parseSettingsJsonForLayer(std.testing.allocator, "{}", .profile);
    defer defaults.deinit(std.testing.allocator);
    try std.testing.expectEqual(false, defaults.notification_turn_end orelse false);
    try std.testing.expectEqual(false, defaults.notification_attention_required orelse false);
    try std.testing.expectEqual(false, defaults.notification_max orelse false);

    var global = try parseSettingsJsonForLayer(
        std.testing.allocator,
        "{\"sound\":{\"turn_end\":true,\"attention_required\":false}}",
        .profile,
    );
    defer global.deinit(std.testing.allocator);
    var workspace = try parseSettingsJsonForLayer(
        std.testing.allocator,
        "{\"sound\":{\"attention_required\":true,\"max\":true}}",
        .profile,
    );
    defer workspace.deinit(std.testing.allocator);
    try mergeSettings(&global, &workspace, std.testing.allocator);

    try std.testing.expectEqual(true, global.notification_turn_end.?);
    try std.testing.expectEqual(true, global.notification_attention_required.?);
    try std.testing.expectEqual(true, global.notification_max.?);
    try std.testing.expectError(
        error.InvalidNotificationTurnEndType,
        parseSettingsJsonForLayer(std.testing.allocator, "{\"sound\":{\"turn_end\":1}}", .profile),
    );
    try std.testing.expectError(
        error.InvalidNotificationAttentionRequiredType,
        parseSettingsJsonForLayer(std.testing.allocator, "{\"sound\":{\"attention_required\":\"yes\"}}", .profile),
    );
    try std.testing.expectError(
        error.InvalidNotificationMaxType,
        parseSettingsJsonForLayer(std.testing.allocator, "{\"sound\":{\"max\":\"yes\"}}", .profile),
    );
}

test "notification settings merge global and workspace while project values are ignored" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"sound\":{{\"turn_end\":true,\"attention_required\":false}},\"workspaces\":{{\"{s}\":{{\"sound\":{{\"attention_required\":true}}}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);
    try writeFixtureFile(
        tmp.dir,
        "workspace/.fx.json",
        "{\"sound\":{\"turn_end\":false,\"attention_required\":false}}",
    );

    var ordinary = try loadMergedSettingsFor(std.testing.allocator, home_root, workspace_root, .resolve);
    defer ordinary.deinit(std.testing.allocator);
    try std.testing.expectEqual(true, ordinary.notification_turn_end.?);
    try std.testing.expectEqual(true, ordinary.notification_attention_required.?);

    var detailed = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer detailed.deinit(std.testing.allocator);
    try std.testing.expectEqual(true, detailed.settings.notification_turn_end.?);
    try std.testing.expectEqual(true, detailed.settings.notification_attention_required.?);
    try std.testing.expectEqual(ConfigSource.user_global, detailed.sources.notification_turn_end);
    try std.testing.expectEqual(ConfigSource.user_workspace, detailed.sources.notification_attention_required);
    try expectIgnoredProjectKey(detailed.diagnostics, "sound");
}

test "detailed settings diagnose legacy workspace preferences" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(
        std.testing.allocator,
        tmp.dir,
        "home",
    );
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(
        std.testing.allocator,
        tmp.dir,
        "workspace",
    );
    defer std.testing.allocator.free(workspace_root);
    const fixture = try std.testing.allocator.print(
        "{{\"model\":\"user/model\",\"workspaces\":{{\"{s}\":{{\"model\":\"legacy/model\",\"status_line\":{{\"session\":true}}}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);

    var result = try loadMergedSettingsDetailedFromHome(
        std.testing.allocator,
        home_root,
        workspace_root,
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("legacy/model", result.settings.models.get(.gateway).?);
    try std.testing.expectEqual(true, result.settings.statusline_session.?);
    try std.testing.expectEqual(ConfigSource.user_workspace, result.sources.statusline_session);
    try std.testing.expectEqual(
        ConfigDiagnosticCause.legacy_workspace_preferences,
        result.diagnostics[0].cause,
    );
}

test "detailed settings preserve model precedence and source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const user_fixture = try std.testing.allocator.print(
        "{{\"model\":\"user/model\",\"workspaces\":{{\"{s}\":{{\"model\":\"workspace/model\"}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_fixture);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"model\":\"project/model\"}\n");

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("workspace/model", result.settings.models.get(.gateway).?);
    try std.testing.expectEqual(ModelSource.user_workspace, result.model_source.?);
}

test "detailed settings expose target sources and permission views" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.testing.allocator.print(
        "{{\"model\":\"user/model\",\"permission_mode\":\"ask\",\"fast_mode\":true,\"input_appearance\":\"tint\"," ++
            "\"prompt_history\":{{\"enabled\":false}},\"experimental\":{{\"hooks\":true}},\"status_line\":{{\"sandbox\":true,\"context\":false,\"session\":true}}," ++
            "\"permission\":{{\"bash\":{{\"user *\":\"allow\"}}}},\"workspaces\":{{\"{s}\":{{" ++
            "\"model\":\"workspace/model\",\"permission_mode\":\"auto\",\"input_appearance\":\"lines\",\"sandbox\":\"none\",\"permission\":{{\"bash\":{{\"local *\":\"allow\"}}}}" ++
            "}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);
    try writeFixtureFile(
        tmp.dir,
        "workspace/.fx.json",
        "{\"effort\":\"high\",\"output_level\":\"quiet\",\"permission\":{\"bash\":{\"project *\":\"deny\"}},\"max_agent_steps\":33}\n",
    );

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(ConfigSource.user_workspace, result.sources.models.get(model_provider.NameKey.fromProvider(.gateway)));
    try std.testing.expectEqual(ConfigSource.user_workspace, result.sources.permission_mode);
    try std.testing.expectEqual(ConfigSource.compiled_default, result.sources.effort);
    try std.testing.expectEqual(ConfigSource.user_global, result.sources.fast_mode);
    try std.testing.expectEqual(ConfigSource.user_global, result.sources.prompt_history_enabled);
    try std.testing.expectEqual(true, result.settings.experimental_hooks.?);
    try std.testing.expectEqual(ConfigSource.user_global, result.sources.statusline_context);
    try std.testing.expectEqual(ConfigSource.user_global, result.sources.statusline_session);
    try std.testing.expectEqual(true, result.settings.statusline_session.?);
    try std.testing.expectEqual(@as(usize, 33), result.settings.max_agent_steps.?);

    try std.testing.expectEqual(@as(usize, 1), result.permission_sources.user.rules.len);
    try expectPermissionRule(result.permission_sources.user.rules[0], "bash", "user *", .allow);
    try std.testing.expectEqual(@as(usize, 1), result.permission_sources.local.rules.len);
    try expectPermissionRule(result.permission_sources.local.rules[0], "bash", "local *", .allow);
    try std.testing.expect(result.permission_sources.user_shadowed_by_local);

    try std.testing.expectEqual(@as(usize, 1), result.settings.permission_rules.rules.len);
    try expectPermissionRule(result.settings.permission_rules.rules[0], "bash", "local *", .allow);
    try expectIgnoredProjectKey(result.diagnostics, "permission");
    try expectIgnoredProjectKey(result.diagnostics, "effort");
}

test "detailed settings report non-empty process model override as winning source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"model\":\"user/model\"}\n");

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    try home.map.put("FX_MODEL", "process/model");

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(ConfigSource.process_override, result.sources.models.get(model_provider.NameKey.fromProvider(.gateway)));
    try std.testing.expectEqual(ModelSource.process_override, result.model_source.?);
    try std.testing.expectEqualStrings("user/model", result.settings.models.get(.gateway).?);
}

test "full model provenance table drops process override bookkeeping without failing the load" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    try json.writer.writeAll("{\"models\":{");
    for (0..model_preferences.max_preferences) |i| {
        if (i > 0) try json.writer.writeByte(',');
        try json.writer.print("\"p{d}\":\"m{d}\"", .{ i, i });
    }
    try json.writer.writeAll("}}\n");
    const user_settings = try json.toOwnedSlice();
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    try home.map.put("FX_MODEL", "process/model");

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("m0", result.settings.models.get(model_provider.parse("p0").?).?);
    // The 36th provenance entry was dropped, so the diagnostic reads as the
    // default rather than failing the whole settings load.
    try std.testing.expectEqual(ConfigSource.compiled_default, result.model_source.?);
}

test "provider routing stays fail-closed only when provider fields are broken" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    try writeFixtureFile(
        tmp.dir,
        "home/.fx/settings.json",
        "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1/\",\"auth\":{\"type\":\"none\"}}},\"provider\":\"local\",\"models\":{\"local\":\"local-model\"},\"effort\":42}\n",
    );

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    // Unrelated malformed fields downgrade to diagnostics; the valid provider
    // routing triple (connection, selection, model) survives.
    try std.testing.expect(result.settings.provider.? == .configured);
    try std.testing.expectEqualStrings("local", result.settings.provider.?.label());
    try std.testing.expectEqualStrings("local-model", result.settings.models.get(model_provider.parse("local").?).?);
    var saw_user_diagnostic = false;
    for (result.diagnostics) |diagnostic| {
        if (diagnostic.layer == .user and diagnostic.cause == .malformed_settings) saw_user_diagnostic = true;
    }
    try std.testing.expect(saw_user_diagnostic);
}

test "broken provider definitions in the profile still fail the load" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    try writeFixtureFile(
        tmp.dir,
        "home/.fx/settings.json",
        "{\"providers\":{\"local\":{\"protocol\":\"bogus\",\"base_url\":\"http://localhost:11434/v1/\",\"auth\":{\"type\":\"none\"}}},\"provider\":\"local\"}\n",
    );

    try std.testing.expectError(error.InvalidProtocol, loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root));
}

test "workspace provider definitions stay ignored when a sibling workspace field fails to parse" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    try json.writer.print(
        "{{\"providers\":{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1/\",\"auth\":{{\"type\":\"none\"}}}}}},\"provider\":\"local\",\"models\":{{\"local\":\"local-model\"}},\"workspaces\":{{\"{s}\":{{\"providers\":{{\"shadow\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11435/v1/\",\"auth\":{{\"type\":\"none\"}}}}}},\"effort\":42}}}}}}\n",
        .{workspace_root},
    );
    const user_settings = try json.toOwnedSlice();
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    // Recovery follows the same layer scope as normal parsing: workspace
    // override provider definitions are ignored, so the global connection
    // survives the malformed sibling field.
    try std.testing.expect(result.settings.provider.? == .configured);
    try std.testing.expectEqualStrings("local", result.settings.provider.?.label());
    try std.testing.expectEqualStrings("http://localhost:11434/v1", result.settings.providers.?.get("local").?.base_url);
    try std.testing.expect(result.settings.providers.?.get("shadow") == null);
    var saw_user_diagnostic = false;
    for (result.diagnostics) |diagnostic| {
        if (diagnostic.layer == .user and diagnostic.cause == .malformed_settings) saw_user_diagnostic = true;
    }
    try std.testing.expect(saw_user_diagnostic);
}

test "ignored workspace provider definitions with broken protocols stay inert during recovery" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    try json.writer.print(
        "{{\"providers\":{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1/\",\"auth\":{{\"type\":\"none\"}}}}}},\"provider\":\"local\",\"models\":{{\"local\":\"local-model\"}},\"workspaces\":{{\"{s}\":{{\"providers\":{{\"shadow\":{{\"protocol\":\"bogus\",\"base_url\":\"http://localhost:11435/v1/\",\"auth\":{{\"type\":\"none\"}}}}}},\"effort\":42}}}}}}\n",
        .{workspace_root},
    );
    const user_settings = try json.toOwnedSlice();
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("http://localhost:11434/v1", result.settings.providers.?.get("local").?.base_url);
    try std.testing.expect(result.settings.providers.?.get("shadow") == null);
}

test "empty FX_PROVIDER is ignored like an empty FX_MODEL" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{}\n");

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    try home.map.put("FX_PROVIDER", "");

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.settings.provider == null);
}

test "invalid user model emits typed diagnostic and project model is ignored" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"model\":\" invalid/model \"}\n");
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"model\":\"project/model\"}\n");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.settings.models.get(.gateway) == null);
    try std.testing.expectEqual(ModelSource.compiled_default, result.model_source.?);
    try expectIgnoredProjectKey(result.diagnostics, "model");
    try std.testing.expectEqual(ConfigDiagnosticCause.invalid_model_id, result.diagnostics[1].cause);
    try std.testing.expect(!result.prompt_history_store_allowed);
}

test "detailed settings remove loose write access, load, and note it once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"permission_mode\":\"auto\"}\n");
    var root_dir = try tmp.dir.openDir(io_mod.getIo(), "home/.fx", .{});
    defer root_dir.close(io_mod.getIo());
    var file = try root_dir.openFile(io_mod.getIo(), "settings.json", .{ .mode = .read_write });
    file.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o666)) catch {
        file.close(io_mod.getIo());
        return error.SkipZigTest;
    };
    file.close(io_mod.getIo());
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    {
        var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.settings.permission_mode == .auto);
        try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
        const diagnostic = result.diagnostics[0];
        try std.testing.expectEqual(ConfigDiagnosticCause.private_state_permissions_tightened, diagnostic.cause);
        try std.testing.expect(!diagnostic.reportAtStartup());
        try std.testing.expect(std.mem.find(u8, diagnostic.note().?, "~/.fx/settings.json") != null);
        try std.testing.expect(result.prompt_history_store_allowed);
    }
    const tightened = try root_dir.statFile(io_mod.getIo(), "settings.json", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), tightened.permissions.toMode() & 0o777);

    // Nothing is loose any more, so the next start says nothing.
    var again = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer again.deinit(std.testing.allocator);
    try std.testing.expect(again.settings.permission_mode == .auto);
    try std.testing.expectEqual(@as(usize, 0), again.diagnostics.len);
}

test "detailed settings treat a missing home as read-only absence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const home_root = try std.Io.Dir.path.join(alloc, &.{ root, "missing-home" });
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "missing-home", .{}));
}

test "invalid user settings report newest valid manual recovery backup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/backups");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{broken");
    try writeFixtureFile(
        tmp.dir,
        "home/.fx/backups/settings.json.backup.100-0000000000000001-00000000000000000000000000000000",
        "{\"model\":\"backup/model\"}\n",
    );
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(ConfigDiagnosticCause.malformed_settings, result.diagnostics[0].cause);
    try std.testing.expectEqual(ConfigDiagnosticCause.manual_backup_available, result.diagnostics[1].cause);
    try std.testing.expect(std.mem.endsWith(
        u8,
        result.diagnostics[1].recovery_path.?,
        "settings.json.backup.100-0000000000000001-00000000000000000000000000000000",
    ));
    try std.testing.expect(result.settings.models.get(.gateway) == null);
}

test "update channel resolves only from the global user profile" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const user_settings = try alloc.print(
        "{{\"update_channel\":\"dev\",\"workspaces\":{{\"{s}\":{{\"update_channel\":\"stable\"}}}}}}",
        .{workspace_root},
    );
    defer alloc.free(user_settings);

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"update_channel\":\"stable\"}");

    var settings = try loadMergedSettingsFor(alloc, home_root, workspace_root, .resolve);
    defer settings.deinit(alloc);
    try std.testing.expectEqual(update_target.Channel.dev, settings.update_channel.?);
}

test "all currently parsed read-only settings survive detailed loading" {
    var parsed = try parseSettingsJsonForLayer(
        std.testing.allocator,
        "{\"permission_mode\":\"yolo\",\"yolo_acknowledged\":true,\"max_agent_steps\":0,\"max_tool_result_bytes\":65536,\"first_call_tool_choice\":\"none\",\"context\":false,\"auto_upgrade\":false,\"update_channel\":\"dev\"}",
        .profile,
    );
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(types.PermissionMode.yolo, parsed.permission_mode.?);
    try std.testing.expectEqual(true, parsed.yolo_acknowledged.?);
    try std.testing.expectEqual(@as(usize, 0), parsed.max_agent_steps.?);
    try std.testing.expectEqual(@as(usize, 65536), parsed.max_tool_result_bytes.?);
    try std.testing.expectEqual(types.ToolChoice.none, parsed.first_call_tool_choice.?);
    try std.testing.expectEqual(false, parsed.context.?);
    try std.testing.expectEqual(false, parsed.auto_upgrade.?);
    try std.testing.expectEqual(update_target.Channel.dev, parsed.update_channel.?);
}

test "rex_resume_rule reads true and false from the profile" {
    var on = try parseSettingsJsonForLayer(std.testing.allocator, "{\"rex_resume_rule\":true}", .profile);
    defer on.deinit(std.testing.allocator);
    try std.testing.expectEqual(true, on.rex_resume_rule.?);

    var off = try parseSettingsJsonForLayer(std.testing.allocator, "{\"rex_resume_rule\":false}", .profile);
    defer off.deinit(std.testing.allocator);
    try std.testing.expectEqual(false, off.rex_resume_rule.?);
}

test "rex_resume_rule rejects a value that is not a bool" {
    try std.testing.expectError(
        error.InvalidRexResumeRuleType,
        parseSettingsJsonForLayer(std.testing.allocator, "{\"rex_resume_rule\":\"no\"}", .profile),
    );
}

test "additional directories load only from the current profile workspace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.fx");
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    try tmp.dir.createDir(std.testing.io, "shared", .default_dir);
    try tmp.dir.createDir(std.testing.io, "global", .default_dir);
    try tmp.dir.createDir(std.testing.io, "project", .default_dir);

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const shared_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared_root);
    const global_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "global");
    defer alloc.free(global_root);
    const project_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "project");
    defer alloc.free(project_root);

    const settings_fixture = try alloc.print(
        "{{\"additional_directories\":[\"{s}\"],\"workspaces\":{{\"{s}\":{{\"additional_directories\":[\"{s}\"]}}}}}}\n",
        .{ global_root, workspace_root, shared_root },
    );
    defer alloc.free(settings_fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", settings_fixture);

    const project_fixture = try alloc.print(
        "{{\"additional_directories\":[\"{s}\"],\"max_agent_steps\":17}}\n",
        .{project_root},
    );
    defer alloc.free(project_fixture);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", project_fixture);

    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer detailed.deinit(alloc);

    const additional = detailed.additional_directories orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), additional.len);
    try std.testing.expectEqualStrings(shared_root, additional[0]);
    try std.testing.expectEqual(@as(?usize, 17), detailed.settings.max_agent_steps);
    try expectIgnoredProjectKey(detailed.diagnostics, "additional_directories");
    var found_global_diagnostic = false;
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer == .user and diagnostic.cause == .invalid_additional_directories) {
            found_global_diagnostic = true;
        }
    }
    try std.testing.expect(found_global_diagnostic);
}

test "detailed settings retain raw additional directory sources beside canonical entries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.fx");
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    try tmp.dir.createDir(std.testing.io, "shared", .default_dir);
    tmp.dir.symLink(std.testing.io, "shared", "shared-link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const shared_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared_root);
    const shared_source = try std.Io.Dir.path.resolveAlloc(alloc, &.{ workspace_root, "../shared-link" });
    defer alloc.free(shared_source);
    const fixture = try alloc.print(
        "{{\"workspaces\":{{\"{s}\":{{\"additional_directories\":[\"{s}\"]}}}}}}\n",
        .{ workspace_root, shared_source },
    );
    defer alloc.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);

    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer detailed.deinit(alloc);
    try std.testing.expectEqualStrings(shared_root, detailed.additional_directories.?[0]);
    try std.testing.expectEqualStrings(shared_source, detailed.additional_directory_sources.?[0]);
}

test "malformed or duplicate additional directories do not discard sibling settings" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.fx");
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const invalid_values = [_][]const u8{ "\"invalid\"", "[\"/duplicate\",\"/duplicate\"]" };
    for (invalid_values) |value| {
        const fixture = try alloc.print(
            "{{\"workspaces\":{{\"{s}\":{{\"model\":\"workspace/model\",\"additional_directories\":{s}}}}}}}\n",
            .{ workspace_root, value },
        );
        defer alloc.free(fixture);
        try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);

        var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer detailed.deinit(alloc);

        try std.testing.expectEqualStrings("workspace/model", detailed.settings.models.get(.gateway).?);
        try std.testing.expect(detailed.additional_directories == null);
        var found_diagnostic = false;
        for (detailed.diagnostics) |diagnostic| {
            if (diagnostic.layer == .user and diagnostic.cause == .invalid_additional_directories) {
                found_diagnostic = true;
            }
        }
        try std.testing.expect(found_diagnostic);
    }
}

test "theme setting parses from profile settings and project theme is ignored" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"theme\":\"cursor-dark\"}\n");
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"theme\":\"project-theme\"}\n");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("cursor-dark", result.settings.theme.?);
    try expectIgnoredProjectKey(result.diagnostics, "theme");
}

test "theme setting rejects non-string values" {
    try std.testing.expectError(
        error.InvalidThemeType,
        parseSettingsJsonForLayer(std.testing.allocator, "{\"theme\":3}", .profile),
    );
    var parsed = try parseSettingsJsonForLayer(std.testing.allocator, "{\"theme\":\"cursor-light\"}", .profile);
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("cursor-light", parsed.theme.?);
}

test "auto compaction percent is a profile setting between 10 and 80" {
    var global = try parseSettingsJsonForLayer(std.testing.allocator, "{\"auto_compact_percent\":50}", .profile);
    defer global.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u8, 50), global.auto_compact_percent);
    try std.testing.expectError(error.InvalidAutoCompactPercentValue, parseSettingsJsonForLayer(std.testing.allocator, "{\"auto_compact_percent\":90}", .profile));
    try std.testing.expectError(error.InvalidAutoCompactPercentValue, parseSettingsJsonForLayer(std.testing.allocator, "{\"auto_compact_percent\":5}", .profile));
    try std.testing.expectError(error.InvalidAutoCompactPercentValue, parseSettingsJsonForLayer(std.testing.allocator, "{\"auto_compact_percent\":-1}", .profile));
    try std.testing.expectError(error.InvalidAutoCompactPercentType, parseSettingsJsonForLayer(std.testing.allocator, "{\"auto_compact_percent\":\"50\"}", .profile));
    var project = try parseSettingsJsonForLayer(std.testing.allocator, "{\"auto_compact_percent\":50}", .project);
    defer project.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u8, null), project.auto_compact_percent);
}

test "selectProviderModel chooses only its provider-scoped model" {
    var gateway_settings = Settings{ .provider = .gateway };
    defer gateway_settings.deinit(std.testing.allocator);
    try gateway_settings.models.putCopy(std.testing.allocator, .gateway, "gateway/model");
    try gateway_settings.models.putCopy(std.testing.allocator, .codex, "gpt-model");
    const gateway = try selectProviderModel("default/model", &gateway_settings, null, null);
    try std.testing.expectEqual(model_provider.ProviderId.gateway, gateway.provider);
    try std.testing.expectEqualStrings("gateway/model", gateway.model);

    var codex_settings = Settings{ .provider = .codex };
    defer codex_settings.deinit(std.testing.allocator);
    try codex_settings.models.putCopy(std.testing.allocator, .gateway, "gateway/model");
    try codex_settings.models.putCopy(std.testing.allocator, .codex, "gpt-model");
    const codex = try selectProviderModel("default/model", &codex_settings, null, null);
    try std.testing.expectEqual(model_provider.ProviderId.codex, codex.provider);
    try std.testing.expectEqualStrings("gpt-model", codex.model);

    const missing_codex = Settings{ .provider = .codex };
    try std.testing.expectError(
        error.CodexModelNotSelected,
        selectProviderModel("default/model", &missing_codex, null, null),
    );

    var grok_settings = Settings{ .provider = .grok };
    defer grok_settings.deinit(std.testing.allocator);
    try grok_settings.models.putCopy(std.testing.allocator, .grok, "grok-model");
    const grok = try selectProviderModel("default/model", &grok_settings, null, null);
    try std.testing.expectEqual(model_provider.ProviderId.grok, grok.provider);
    try std.testing.expectEqualStrings("grok-model", grok.model);

    // A launch --provider override selects that provider and its saved model.
    try gateway_settings.models.putCopy(std.testing.allocator, .grok, "grok-model");
    const overridden = try selectProviderModel("default/model", &gateway_settings, .grok, null);
    try std.testing.expectEqual(model_provider.ProviderId.grok, overridden.provider);
    try std.testing.expectEqualStrings("grok-model", overridden.model);
    try std.testing.expectError(
        error.CodexModelNotSelected,
        selectProviderModel("default/model", &grok_settings, .codex, null),
    );
    const overridden_gateway = try selectProviderModel("default/model", &codex_settings, .gateway, null);
    try std.testing.expectEqualStrings("gateway/model", overridden_gateway.model);
}

test "selectProviderModel accepts the run model when the provider has none saved" {
    // FX_PROVIDER=codex FX_MODEL=... in a profile that never saved a Codex model.
    const missing_codex = Settings{ .provider = .codex };
    const env_codex = try selectProviderModel("default/model", &missing_codex, null, "gpt-env");
    try std.testing.expectEqual(model_provider.ProviderId.codex, env_codex.provider);
    try std.testing.expectEqualStrings("gpt-env", env_codex.model);

    const missing_grok = Settings{ .provider = .grok };
    const env_grok = try selectProviderModel("default/model", &missing_grok, null, "grok-env");
    try std.testing.expectEqualStrings("grok-env", env_grok.model);

    // FX_PROVIDER=local names a custom connection, which has no default either.
    const missing_local = Settings{ .provider = model_provider.parse("local").? };
    try std.testing.expectError(error.ConfiguredModelNotSelected, selectProviderModel("default/model", &missing_local, null, null));
    const env_local = try selectProviderModel("default/model", &missing_local, null, "local-env");
    try std.testing.expectEqualStrings("local-env", env_local.model);

    // --provider codex with FX_MODEL from a Gateway-only profile.
    const gateway_only = Settings{ .provider = .gateway };
    const launched = try selectProviderModel("default/model", &gateway_only, .codex, "gpt-env");
    try std.testing.expectEqual(model_provider.ProviderId.codex, launched.provider);
    try std.testing.expectEqualStrings("gpt-env", launched.model);

    // A saved model remains the persisted preference; FX_MODEL applies on top of it later.
    var saved_codex = Settings{ .provider = .codex };
    defer saved_codex.deinit(std.testing.allocator);
    try saved_codex.models.putCopy(std.testing.allocator, .codex, "gpt-saved");
    const saved = try selectProviderModel("default/model", &saved_codex, null, "gpt-env");
    try std.testing.expectEqualStrings("gpt-saved", saved.model);

    // Gateway keeps its compiled default as the persisted preference.
    const gateway = try selectProviderModel("default/model", &gateway_only, null, "gpt-env");
    try std.testing.expectEqualStrings("default/model", gateway.model);
}

test "selectProviderModel picks the Google default model when none is saved" {
    const missing_google = Settings{ .provider = .google };
    const selection = try selectProviderModel("default/model", &missing_google, null, null);
    try std.testing.expectEqual(model_provider.ProviderId.google, selection.provider);
    try std.testing.expectEqualStrings("gemini-helium", selection.model);
}

test "modelNotSelectedMessage names the provider and both ways to recover" {
    const codex = modelNotSelectedMessage(error.CodexModelNotSelected).?;
    try std.testing.expect(std.mem.find(u8, codex, "`fx provider codex`") != null);
    try std.testing.expect(std.mem.find(u8, codex, "--model or FX_MODEL") != null);
    try std.testing.expect(std.mem.find(u8, modelNotSelectedMessage(error.GrokModelNotSelected).?, "`fx provider grok`") != null);
    const configured = modelNotSelectedMessage(error.ConfiguredModelNotSelected).?;
    try std.testing.expect(std.mem.find(u8, configured, "\"models\" in ~/.fx/settings.json") != null);
    try std.testing.expect(std.mem.find(u8, configured, "/model") == null);
    try std.testing.expect(modelNotSelectedMessage(error.OutOfMemory) == null);
}

test "two failed sign-in commands in settings name settings.json in the fix" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home_root);
    const settings_json =
        \\{"providers":{"glm":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1","auth":{"type":"command","command":["/bin/sh","-c","exit 3"]}},"glm2":{"protocol":"openai-chat-completions","base_url":"https://example.com/v2","auth":{"type":"command","command":["/bin/sh","-c","exit 3"]}}}}
    ;
    try writeFixtureFile(tmp.dir, ".fx/settings.json", settings_json);
    const home = try TestHome.install(alloc, home_root);
    defer home.deinit();

    var registry = try loadConfiguredProviders(alloc);
    defer registry.deinit(alloc);
    command_auth.resetForTest();
    defer command_auth.resetForTest();
    const cancel = std.atomic.Value(bool).init(false);
    for ([_][]const u8{ "glm", "glm2" }) |id| {
        const definition = registry.get(id).?;
        try std.testing.expectError(error.HelperFailed, command_auth.token(alloc, .{
            .identity = definition.binding_identity(),
            .argv = definition.auth.command,
        }, &cancel, null));
    }

    const msg = (try configuredProviderMessage(alloc, error.ConfiguredCommandAuthFailed)).?;
    defer alloc.free(msg);
    try std.testing.expect(std.mem.find(u8, msg, "2 sign-in commands failed") != null);
    try std.testing.expect(std.mem.find(u8, msg, "Run each yourself to sign in, or fix auth.command in ~/.fx/settings.json") != null);
}

test "unknown provider names settings.json, and FX_HOME moves the name" {
    const alloc = std.testing.allocator;
    const msg = try unknownProviderMessage(alloc, "remte");
    defer alloc.free(msg);
    try std.testing.expectEqualStrings(
        "unknown provider remte; expected gateway, google, codex, grok, or a name under \"providers\" in ~/.fx/settings.json",
        msg,
    );
    try profile_paths.useFxHome("/Users/example/fx-home", "/Users/example");
    defer profile_paths.resetFxHomeForTest();
    const moved = try unknownProviderMessage(alloc, "remte");
    defer alloc.free(moved);
    try std.testing.expectEqualStrings(
        "unknown provider remte; expected gateway, google, codex, grok, or a name under \"providers\" in $FX_HOME/settings.json",
        moved,
    );
}

test "configuredProviderMessage names failed sign-in command without arguments and explains limit" {
    const alloc = std.testing.allocator;
    const limit_msg = (try configuredProviderMessage(alloc, error.ConfiguredCommandAuthLimit)).?;
    defer alloc.free(limit_msg);
    try std.testing.expect(std.mem.find(u8, limit_msg, "restart fx") != null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home_root);
    const settings_json =
        \\{"providers":{"glm":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1","auth":{"type":"command","command":["/bin/sh","-c","printf 'no session\\n' >&2; exit 3","--secret-arg"]}}}}
    ;
    try writeFixtureFile(tmp.dir, ".fx/settings.json", settings_json);

    const home = try TestHome.install(alloc, home_root);
    defer home.deinit();

    var registry = try loadConfiguredProviders(alloc);
    defer registry.deinit(alloc);
    const glm = registry.get("glm").?;

    command_auth.resetForTest();
    defer command_auth.resetForTest();
    const cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.HelperFailed, command_auth.token(alloc, .{
        .identity = glm.binding_identity(),
        .argv = glm.auth.command,
    }, &cancel, null));

    const msg = (try configuredProviderMessage(alloc, error.ConfiguredCommandAuthFailed)).?;
    defer alloc.free(msg);
    try std.testing.expect(std.mem.find(u8, msg, "connection glm (/bin/sh) failed: the helper exited with status 3;") != null);
    try std.testing.expect(std.mem.find(u8, msg, "no session") == null);
    try std.testing.expect(std.mem.find(u8, msg, "providers.glm.auth.command") != null);
    try std.testing.expect(std.mem.find(u8, msg, "~/.fx/settings.json") != null);
    try std.testing.expect(std.mem.find(u8, msg, "--secret-arg") == null);

    command_auth.resetForTest();
    const esc_json =
        \\{"providers":{"esc":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1","auth":{"type":"command","command":["/nonexistent/bad\u001b[31mprog","--secret-arg"]}}}}
    ;
    try writeFixtureFile(tmp.dir, ".fx/settings.json", esc_json);
    var esc_registry = try loadConfiguredProviders(alloc);
    defer esc_registry.deinit(alloc);
    const esc = esc_registry.get("esc").?;
    try std.testing.expectError(error.HelperFailed, command_auth.token(alloc, .{
        .identity = esc.binding_identity(),
        .argv = esc.auth.command,
    }, &cancel, null));

    const esc_msg = (try configuredProviderMessage(alloc, error.ConfiguredCommandAuthFailed)).?;
    defer alloc.free(esc_msg);
    try std.testing.expect(std.mem.findScalar(u8, esc_msg, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, esc_msg, "bad\\x1b[31mprog") != null);
    try std.testing.expect(std.mem.find(u8, esc_msg, "--secret-arg") == null);
}

test "FX_ULTRAFAST overrides the profile and diagnoses malformed values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"ultrafast_mode\":true}\n");

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    try home.map.put("FX_ULTRAFAST", "true");
    var enabled = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer enabled.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?bool, true), enabled.ultrafast_mode_env_override);

    try home.map.put("FX_ULTRAFAST", "1");
    var numeric_enabled = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer numeric_enabled.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?bool, true), numeric_enabled.ultrafast_mode_env_override);

    try home.map.put("FX_ULTRAFAST", "0");
    var disabled = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer disabled.deinit(std.testing.allocator);
    try std.testing.expect(disabled.settings.ultrafast_mode.?);
    try std.testing.expectEqual(@as(?bool, false), disabled.ultrafast_mode_env_override);

    try home.map.put("FX_ULTRAFAST", "paid");
    var malformed = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer malformed.deinit(std.testing.allocator);
    try std.testing.expect(malformed.ultrafast_mode_env_override == null);
    var diagnosed = false;
    for (malformed.diagnostics) |diagnostic| {
        if (diagnostic.cause == .invalid_ultrafast_mode_override) diagnosed = true;
    }
    try std.testing.expect(diagnosed);
}

test "every FX_* override reads blank text as unset, and trims what it reads" {
    const alloc = std.testing.allocator;
    const home = try TestHome.install(alloc, null);
    defer home.deinit();
    const names = [_][]const u8{ "FX_PROVIDER", "FX_MODEL", "FX_ULTRAFAST", "FX_PROVIDER_STRICT", "FX_REVIEW_MODEL", "FX_PERMISSION_MODE", "FX_PROVIDER_ORDER", "FX_MAX_AGENT_STEPS", "FX_AUTO_COMPACT_PERCENT" };
    for ([_][]const u8{ "", " \t\r\n" }) |blank| {
        for (names) |name| try home.map.put(name, blank);
        try std.testing.expect(providerEnvOverride() == null);
        try std.testing.expect(modelEnvOverride() == null);
        try std.testing.expect(ultrafastModeEnvOverride() == .unset);
        try std.testing.expect(providerStrictEnvOverride() == .unset);
        try std.testing.expect(reviewModelEnvOverride() == .unset);
        try std.testing.expect(permissionModeEnvOverride() == .unset);
        try std.testing.expect(providerOrderEnvOverride() == null);
        try std.testing.expect(maxAgentStepsEnvOverride() == .unset);
        try std.testing.expect(autoCompactPercentEnvOverride() == .unset);
        try std.testing.expectEqual(@as(usize, 7), resolveMaxAgentSteps(7, 0));
        try std.testing.expectEqual(@as(u8, 40), resolveAutoCompactPercent(40));
        var settings = Settings{};
        defer settings.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), (try applyEnvSettingOverrides(alloc, &settings)).count());
    }
    try home.map.put("FX_PROVIDER", " codex\t");
    try std.testing.expectEqualStrings("codex", providerEnvOverride().?);
    try home.map.put("FX_ULTRAFAST", " yes ");
    try std.testing.expectEqual(EnvBool{ .value = true }, ultrafastModeEnvOverride());
    try home.map.put("FX_REVIEW_MODEL", " openai/reviewer\n");
    try std.testing.expectEqualStrings("openai/reviewer", reviewModelEnvOverride().model);
    try home.map.put("FX_PROVIDER_ORDER", " azure,anthropic\n");
    try std.testing.expectEqualStrings("azure,anthropic", providerOrderEnvOverride().?);
    try home.map.put("FX_MAX_AGENT_STEPS", " 0\t");
    try std.testing.expectEqual(@as(usize, 0), resolveMaxAgentSteps(7, 25));
    try home.map.put("FX_AUTO_COMPACT_PERCENT", "\n25 ");
    try std.testing.expectEqual(@as(u8, 25), resolveAutoCompactPercent(40));
}

test "an FX_MAX_AGENT_STEPS or FX_AUTO_COMPACT_PERCENT fx cannot read is refused, and the saved setting is not used in its place" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"max_agent_steps\":7,\"auto_compact_percent\":40}\n");

    const home = try TestHome.install(alloc, home_root);
    defer home.deinit();
    for ([_][2][]const u8{ .{ "many", "5" }, .{ "-1", "half" }, .{ "2.5", "81" } }) |values| {
        try home.map.put("FX_MAX_AGENT_STEPS", values[0]);
        try home.map.put("FX_AUTO_COMPACT_PERCENT", values[1]);
        var refused = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer refused.deinit(alloc);
        const named = refusedOverridesForTest(refused.diagnostics);
        try std.testing.expect(named.contains(.max_agent_steps) and named.contains(.auto_compact_percent));
        try std.testing.expectEqual(@as(usize, 2), named.count());
    }

    try home.map.put("FX_MAX_AGENT_STEPS", " 12 ");
    try home.map.put("FX_AUTO_COMPACT_PERCENT", "  ");
    var accepted = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer accepted.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), refusedOverridesForTest(accepted.diagnostics).count());
    try std.testing.expectEqual(@as(usize, 12), resolveMaxAgentSteps(accepted.settings.max_agent_steps, 0));
    try std.testing.expectEqual(@as(u8, 40), resolveAutoCompactPercent(accepted.settings.auto_compact_percent));
}

fn applyReviewModelOverrideForAllocationFailures(alloc: Allocator) !void {
    var settings = Settings{};
    defer settings.deinit(alloc);
    settings.review_model = try alloc.dupe(u8, "saved/reviewer");
    _ = try applyEnvSettingOverrides(alloc, &settings);
    try std.testing.expectEqualStrings("env/reviewer", settings.review_model.?);
}

test "FX_REVIEW_MODEL keeps the saved review model, freed once, when its copy fails" {
    const home = try TestHome.install(std.testing.allocator, null);
    defer home.deinit();
    try home.map.put("FX_REVIEW_MODEL", "env/reviewer");
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, applyReviewModelOverrideForAllocationFailures, .{});
}

/// The refused overrides a load's diagnostics name, in order.
fn refusedOverridesForTest(diagnostics: []const ConfigDiagnostic) std.EnumSet(types.RefusedEnvOverride) {
    var refused: std.EnumSet(types.RefusedEnvOverride) = .empty;
    for (diagnostics) |diagnostic| if (diagnostic.refusedEnvOverride()) |override| refused.insert(override);
    return refused;
}

test "FX_PROVIDER_ORDER with commas and no slug, and a mistyped FX_PERMISSION_MODE, are refused; blank or padded values are not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"provider_order\":[\"azure\"],\"permission_mode\":\"full-access\"}\n");

    const home = try TestHome.install(alloc, home_root);
    defer home.deinit();
    for ([_][]const u8{ ",", ",,,", " , , " }) |order| {
        try home.map.put("FX_PROVIDER_ORDER", order);
        try home.map.put("FX_PERMISSION_MODE", "ful-access");
        var refused = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer refused.deinit(alloc);
        try std.testing.expectEqualStrings("azure", refused.settings.provider_order.?[0]);
        const named = refusedOverridesForTest(refused.diagnostics);
        try std.testing.expect(named.contains(.provider_order) and named.contains(.permission_mode));
        try std.testing.expectEqual(@as(usize, 2), named.count());
    }

    try home.map.put("FX_PROVIDER_ORDER", "  ");
    try home.map.put("FX_PERMISSION_MODE", " ask \t");
    var accepted = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer accepted.deinit(alloc);
    try std.testing.expectEqualStrings("azure", accepted.settings.provider_order.?[0]);
    try std.testing.expectEqual(@as(usize, 0), refusedOverridesForTest(accepted.diagnostics).count());
    try std.testing.expectEqual(PermissionModeEnv{ .mode = .ask }, permissionModeEnvOverride());
}

test "a refused FX_PROVIDER_ORDER, FX_PROVIDER_STRICT or FX_REVIEW_MODEL never applies and is diagnosed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"provider_order\":[\"azure\"],\"provider_strict\":true,\"review_model\":\"saved/reviewer\"}\n");

    const home = try TestHome.install(alloc, home_root);
    defer home.deinit();
    try home.map.put("FX_PROVIDER_ORDER", "a,b,c,d,e,f,g,h,i");
    try home.map.put("FX_PROVIDER_STRICT", "maybe");
    try home.map.put("FX_REVIEW_MODEL", "bad\x07model");
    var refused = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer refused.deinit(alloc);
    // The settings file's values stay, and each refused variable is named.
    try std.testing.expectEqual(@as(usize, 1), refused.settings.provider_order.?.len);
    try std.testing.expect(refused.settings.provider_strict.?);
    try std.testing.expectEqualStrings("saved/reviewer", refused.settings.review_model.?);
    var causes: [3]bool = @splat(false);
    for (refused.diagnostics) |diagnostic| switch (diagnostic.cause) {
        .invalid_provider_order_override => causes[0] = true,
        .invalid_provider_strict_override => causes[1] = true,
        .invalid_review_model_override => causes[2] = true,
        else => {},
    };
    try std.testing.expectEqualSlices(bool, &.{ true, true, true }, &causes);

    var detail: std.Io.Writer.Allocating = .init(alloc);
    defer detail.deinit();
    try writeDiagnosticLine(&detail.writer, .{ .layer = .user, .cause = .invalid_provider_order_override });
    try std.testing.expectEqualStrings("FX_PROVIDER_ORDER has a value fx can't use; it accepts " ++ comptime types.RefusedEnvOverride.provider_order.accepts(), detail.written());
}

test "FX_REVIEW_MODEL takes a model id with spaces around it, and its rule does not say spaces are refused" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const home = try TestHome.install(alloc, home_root);
    defer home.deinit();
    try home.map.put("FX_REVIEW_MODEL", "  openai/review \t");
    var loaded = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("openai/review", loaded.settings.review_model.?);
    for (loaded.diagnostics) |diagnostic| try std.testing.expect(diagnostic.cause != .invalid_review_model_override);
    // fx shows the rule when it refuses a value, so it names only what fx refuses.
    try std.testing.expect(std.mem.find(u8, types.RefusedEnvOverride.review_model.rule(), "space") == null);
}

/// Whether `parseSettingsValueForLayer` accepts `json` as a whole file.
fn settingsTextAcceptedForTest(layer: SettingsLayer, json: []const u8) !bool {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    var settings = parseSettingsValueForLayer(alloc, parsed.value, layer, false) catch |err| {
        if (err == error.OutOfMemory) return err;
        return false;
    };
    settings.deinit(alloc);
    return true;
}

fn expectSettingForTest(layer: SettingsLayer, name: []const u8, value_json: []const u8, accepted: bool) !void {
    const json = try std.testing.allocator.print("{{\"{s}\": {s}}}", .{ name, value_json });
    defer std.testing.allocator.free(json);
    errdefer std.debug.print("settings {s} in layer {t}\n", .{ json, layer });
    try std.testing.expectEqual(accepted, try settingsTextAcceptedForTest(layer, json));
}

test "the settings list gives the types, values, and bounds the settings parser accepts" {
    const alloc = std.testing.allocator;
    for (settings_keys.keys) |key| {
        // fx reads these elsewhere or not at all: one workspace's own keys,
        // the workspace map, retired keys, and `$schema`, which editors read.
        if (key.workspace_only or key.kind == .workspaces or key.where == .retired or key.where == .editor) continue;
        // These keys are reported and skipped individually instead of refusing the whole file.
        if (key.kind == .shortcuts or
            std.mem.eql(u8, key.name, "skill_match_fuzzy") or
            std.mem.eql(u8, key.name, "context_limits") or
            std.mem.eql(u8, key.name, "tool_placement") or
            std.mem.eql(u8, key.name, "skill_symlink_authorities") or
            std.mem.eql(u8, key.name, "env_allow")) continue;
        const layer: SettingsLayer = if (key.where == .project_safe) .project else .profile;
        // A bad `gateway_endpoint` fails only itself: the Gateway credential
        // says why, and the rest of the profile still loads.
        if (std.mem.eql(u8, key.name, "gateway_endpoint")) {
            try expectSettingForTest(layer, key.name, "\"wrong\"", true);
            try expectSettingForTest(layer, key.name, "{}", true);
            continue;
        }
        // A bad `fast_talker` value fails only itself: `fast_talker.parse`
        // keeps it as a problem for fx doctor, and the rest still loads.
        if (std.mem.eql(u8, key.name, fast_talker.key)) {
            try expectSettingForTest(layer, key.name, "\"wrong\"", true);
            try expectSettingForTest(layer, key.name, "{\"codex\":{\"effort\":7}}", true);
            try expectSettingForTest(layer, key.name, "{}", true);
            try expectSettingForTest(.project, key.name, "\"wrong\"", true);
            continue;
        }
        const wrong = switch (key.kind) {
            .string, .string_or_null => try alloc.dupe(u8, "5"),
            .switches => try alloc.print("{{\"{s}\": \"wrong\"}}", .{key.children()[0]}),
            .refused => try alloc.dupe(u8, "true"),
            else => try alloc.dupe(u8, "\"wrong\""),
        };
        defer alloc.free(wrong);
        // A group saved under its older name never makes fx refuse the file:
        // fx ignores its bad switch, and fx doctor reports it.
        try expectSettingForTest(layer, key.name, wrong, key.renamedTo() != null);
        // And a value of the listed kind is accepted, so a key listed as the
        // wrong kind fails one of the two.
        if (key.kind != .refused) {
            const right = switch (key.kind) {
                .boolean => try alloc.dupe(u8, "true"),
                .integer => try alloc.print("{d}", .{key.minimum() orelse 0}),
                .string => try alloc.print("\"{s}\"", .{if (key.values().len > 0) key.values()[0] else "dark"}),
                .string_or_null => try alloc.dupe(u8, "\"auto\""),
                .strings => try alloc.dupe(u8, "[]"),
                .switches => try alloc.print("{{\"{s}\": true}}", .{key.children()[0]}),
                else => try alloc.dupe(u8, "{}"),
            };
            defer alloc.free(right);
            try expectSettingForTest(layer, key.name, right, true);
        }
        // A project file that sets a profile key is ignored, not refused.
        if (key.where == .profile) try expectSettingForTest(.project, key.name, wrong, true);

        // A map's values are checked by its own tests; a plain string key
        // takes each listed value as its whole value.
        if (key.kind == .string) for (key.values()) |value| {
            const json = try alloc.print("\"{s}\"", .{value});
            defer alloc.free(json);
            try expectSettingForTest(layer, key.name, json, true);
        };
        if (key.minimum()) |minimum| {
            const at = try alloc.print("{d}", .{minimum});
            defer alloc.free(at);
            const below = try alloc.print("{d}", .{minimum - 1});
            defer alloc.free(below);
            try expectSettingForTest(layer, key.name, at, true);
            try expectSettingForTest(layer, key.name, below, false);
        }
        if (key.maximum()) |maximum| {
            const at = try alloc.print("{d}", .{maximum});
            defer alloc.free(at);
            const above = try alloc.print("{d}", .{maximum + 1});
            defer alloc.free(above);
            try expectSettingForTest(layer, key.name, at, true);
            try expectSettingForTest(layer, key.name, above, false);
        }
        if (key.maxItems()) |max_items| {
            var items: std.Io.Writer.Allocating = .init(alloc);
            defer items.deinit();
            try items.writer.writeAll("[\"slug-0\"");
            for (1..max_items) |index| try items.writer.print(", \"slug-{d}\"", .{index});
            const full = try alloc.print("{s}]", .{items.written()});
            defer alloc.free(full);
            const over = try alloc.print("{s}, \"slug-{d}\"]", .{ items.written(), max_items });
            defer alloc.free(over);
            try expectSettingForTest(layer, key.name, full, true);
            try expectSettingForTest(layer, key.name, over, false);
        }
    }
    try expectSettingForTest(.profile, "effort", "null", true);
}

test "the settings list names every value the settings enums accept" {
    const listed = struct {
        fn has(name: []const u8, value: []const u8) bool {
            for (settings_keys.find(name).?.values()) |listed_value| {
                if (std.mem.eql(u8, listed_value, value)) return true;
            }
            return false;
        }
    };
    for (std.meta.tags(types.PermissionMode)) |mode| try std.testing.expect(listed.has("permission_mode", mode.label()));
    for (std.meta.tags(update_target.Channel)) |channel| try std.testing.expect(listed.has("update_channel", channel.label()));
    for (std.meta.tags(types.ToolChoice)) |choice| {
        if (types.ToolChoice.parse(@tagName(choice)) != null) try std.testing.expect(listed.has("first_call_tool_choice", @tagName(choice)));
    }
    for (std.meta.tags(types.CredentialSource)) |source| {
        if (types.parseCredentialSource(@tagName(source)) != null) try std.testing.expect(listed.has("credential_source", @tagName(source)));
    }
    // Each placement is listed in its new word and its older one, which a
    // settings file may keep forever.
    for (std.meta.tags(tool_placement.Placement)) |placement| {
        try std.testing.expect(listed.has("tool_placement", @tagName(placement)));
        try std.testing.expect(listed.has("tool_placement", placement.olderWord()));
    }
    try std.testing.expectEqual(2 * std.meta.tags(tool_placement.Placement).len, settings_keys.find("tool_placement").?.values().len);
}

test "experimental.monitor is read from the profile only and stays off by default" {
    const alloc = std.testing.allocator;
    var absent = try parseSettingsJsonForLayer(alloc, "{}", .profile);
    defer absent.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), absent.experimental_monitor);
    var on = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"monitor\":true}}", .profile);
    defer on.deinit(alloc);
    try std.testing.expect(on.experimental_monitor.?);
    // A repository's committed .fx.json can never turn it on.
    var project = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"monitor\":true}}", .project);
    defer project.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), project.experimental_monitor);
    // A value of another type is refused, as for every other switch.
    try std.testing.expectError(error.InvalidExperimentalMonitorType, parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"monitor\":\"yes\"}}", .profile));
}

test "experimental.respond_style_short is read from the profile only and stays off by default" {
    const alloc = std.testing.allocator;
    var absent = try parseSettingsJsonForLayer(alloc, "{}", .profile);
    defer absent.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), absent.experimental_respond_style_short);
    var on = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"respond_style_short\":true}}", .profile);
    defer on.deinit(alloc);
    try std.testing.expect(on.experimental_respond_style_short.?);
    var off = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"respond_style_short\":false}}", .profile);
    defer off.deinit(alloc);
    try std.testing.expectEqual(false, off.experimental_respond_style_short.?);
    // A repository's committed .fx.json can never turn it on.
    var project = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"respond_style_short\":true}}", .project);
    defer project.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), project.experimental_respond_style_short);
    // Only a JSON boolean counts: a string or a number is refused, never read as on.
    try std.testing.expectError(error.InvalidExperimentalRespondStyleShortType, parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"respond_style_short\":\"true\"}}", .profile));
    try std.testing.expectError(error.InvalidExperimentalRespondStyleShortType, parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"respond_style_short\":1}}", .profile));
}

test "experimental.sandbox_execution is read from the profile only and stays off by default" {
    const alloc = std.testing.allocator;
    var absent = try parseSettingsJsonForLayer(alloc, "{}", .profile);
    defer absent.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), absent.experimental_sandbox_execution);
    var on = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"sandbox_execution\":true}}", .profile);
    defer on.deinit(alloc);
    try std.testing.expect(on.experimental_sandbox_execution.?);
    // A repository's committed .fx.json can never turn it on.
    var project = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"sandbox_execution\":true}}", .project);
    defer project.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), project.experimental_sandbox_execution);
    // A value of another type is refused, as for every other switch.
    try std.testing.expectError(error.InvalidExperimentalSandboxExecutionType, parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"sandbox_execution\":\"yes\"}}", .profile));
}

test "experimental.workspace_capture is read from the profile only and stays off by default" {
    const alloc = std.testing.allocator;
    var absent = try parseSettingsJsonForLayer(alloc, "{}", .profile);
    defer absent.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), absent.experimental_workspace_capture);
    var on = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"workspace_capture\":true}}", .profile);
    defer on.deinit(alloc);
    try std.testing.expect(on.experimental_workspace_capture.?);
    // A repository's committed .fx.json can never turn it on.
    var project = try parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"workspace_capture\":true}}", .project);
    defer project.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, null), project.experimental_workspace_capture);
    // A value of another type is refused, as for every other switch.
    try std.testing.expectError(error.InvalidExperimentalWorkspaceCaptureType, parseSettingsJsonForLayer(alloc, "{\"experimental\":{\"workspace_capture\":\"yes\"}}", .profile));
}

test "attemptProjectMcpMutationInHome approve_all saves enableAllProjectMcpServers for the workspace root" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var rejected = attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .reject = "blocked" });
    defer rejected.deinit(alloc);
    try std.testing.expect(rejected == .outcome);

    var approved = attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .approve_all = &.{ "docs\t0123456789abcdef", "blocked\tfedcba9876543211" } });
    defer approved.deinit(alloc);
    try std.testing.expect(approved == .outcome);

    var loaded = try loadProjectMcpChoicesFromHome(alloc, home, workspace);
    defer loaded.deinit(alloc);
    try std.testing.expect(!loaded.choices.enable_all);
    try std.testing.expectEqual(@as(usize, 1), loaded.choices.approved.len);
    try std.testing.expectEqualStrings("docs\t0123456789abcdef", loaded.choices.approved[0]);
    try std.testing.expectEqual(@as(usize, 1), loaded.choices.rejected.len);
    try std.testing.expectEqualStrings("blocked", loaded.choices.rejected[0]);

    const settings_path = try profile_paths.settingsPath(alloc, home);
    defer alloc.free(settings_path);
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), settings_path, .{});
    defer file.close(io_mod.getIo());
    const raw = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(raw);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    const workspaces = parsed.value.object.get("workspaces").?.object;
    const entry = workspaces.get(workspace).?.object;
    try std.testing.expect(entry.get(project_config.enable_all_key) == null);
}

test "a failed project MCP save says which path failed: fx's folder, the save's lock, or the settings file" {
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(zio, "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    try tmp.dir.createDirPath(zio, "lock/.fx/settings.lock");
    try expectProjectMcpSaveFails(alloc, tmp.dir, "lock", workspace, .lock);

    try tmp.dir.createDirPath(zio, "file/.fx/settings.json");
    try expectProjectMcpSaveFails(alloc, tmp.dir, "file", workspace, .file);

    try tmp.dir.createDirPath(zio, "folder");
    try tmp.dir.writeFile(zio, .{ .sub_path = "folder/.fx", .data = "" });
    try expectProjectMcpSaveFails(alloc, tmp.dir, "folder", workspace, .folder);
}

fn expectProjectMcpSaveFails(alloc: Allocator, dir: std.Io.Dir, home_name: []const u8, workspace: []const u8, path: settings_store.SavePath) !void {
    const home = try io_mod.dirRealpathAlloc(alloc, dir, home_name);
    defer alloc.free(home);
    var attempt = attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .approve_all = &.{"docs\t0123456789abcdef"} });
    defer attempt.deinit(alloc);
    try std.testing.expect(attempt == .failure);
    try std.testing.expectEqual(@as(?settings_store.SavePath, path), attempt.failure.path);
}

test "attemptProjectMcpMutationInHome revoke_all takes back approve_all, and an entry it leaves empty goes away" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    // `fx hook trust` with no per-server choice leaves the folder's entry as the flag alone.
    var approved = attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .approve_all = &.{"docs\t0123456789abcdef"} });
    defer approved.deinit(alloc);
    try std.testing.expect(approved == .outcome);

    var revoked = attemptProjectMcpMutationInHome(alloc, home, workspace, .revoke_all);
    defer revoked.deinit(alloc);
    try std.testing.expect(revoked == .outcome);
    try std.testing.expect(revoked.outcome != .unchanged);

    var loaded = try loadProjectMcpChoicesFromHome(alloc, home, workspace);
    defer loaded.deinit(alloc);
    try std.testing.expect(!loaded.choices.enable_all);

    // The empty entry is gone, and the file stays one the store reads and writes.
    const settings_path = try profile_paths.settingsPath(alloc, home);
    defer alloc.free(settings_path);
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), settings_path, .{});
    defer file.close(io_mod.getIo());
    const raw = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(raw);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("workspaces") == null);

    var again = attemptProjectMcpMutationInHome(alloc, home, workspace, .revoke_all);
    defer again.deinit(alloc);
    try std.testing.expect(again == .outcome);
    try std.testing.expect(again.outcome == .unchanged);
    var trusted_again = attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .approve_all = &.{"docs\t0123456789abcdef"} });
    defer trusted_again.deinit(alloc);
    try std.testing.expect(trusted_again == .outcome);
}

test "fast_talker is read from the profile top level only, and a bad entry keeps the rest" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const user_settings = try alloc.print(
        \\{{"theme":"light","fast_talker":{{"codex":{{"model":"gpt-5.4-mini","effort":"low"}},"grok":3}},
        \\ "workspaces":{{"{s}":{{"fast_talker":{{"gateway":{{"model":"workspace/model"}}}}}}}}}}
    , .{workspace_root});
    defer alloc.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", user_settings);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"fast_talker\":{\"gateway\":{\"effort\":\"high\"}}}");

    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer detailed.deinit(alloc);
    const talker = &detailed.settings.fast_talker;
    try std.testing.expectEqualStrings("gpt-5.4-mini", talker.entryFor(.codex).model.id);
    try std.testing.expectEqualStrings("low", talker.entryFor(.codex).effort.named.label());
    try std.testing.expect(talker.entryFor(.grok).model == .invalid);
    try std.testing.expectEqualStrings("fast_talker.grok", talker.problems.items[0].path);
    // Neither the workspace entry nor the project file reaches the map.
    const gateway = talker.entryFor(.gateway);
    try std.testing.expect(gateway.model == .main and gateway.effort == .lowest);
    try std.testing.expectEqualStrings("light", detailed.settings.theme.?);
    try expectIgnoredProjectKey(detailed.diagnostics, "fast_talker");
}

test "shortcuts are read from the profile top level only" {
    const alloc = std.testing.allocator;
    const valid = "{\"shortcuts\":{\"alt+m\":\"/model\"}}";
    var profile = try parseSettingsJsonForLayer(alloc, valid, .profile);
    defer profile.deinit(alloc);
    try std.testing.expect(profile.shortcuts != null);
    try std.testing.expect(profile.shortcut_problem == null);

    var project = try parseSettingsJsonForLayer(alloc, valid, .project);
    defer project.deinit(alloc);
    try std.testing.expect(project.shortcuts == null);

    var workspace = try parseSettingsJsonForLayer(alloc, valid, .profile_workspace);
    defer workspace.deinit(alloc);
    try std.testing.expect(workspace.shortcuts == null);
}

test "a bad shortcut is named by its field and leaves theme and permission_mode loaded" {
    const alloc = std.testing.allocator;
    var settings = try parseSettingsJsonForLayer(alloc,
        \\{"theme":"light","permission_mode":"ask","shortcuts":{"ctrl+1":{"provider":"gateway","model":"openai/gpt-5","effort":"high"}}}
    , .profile);
    defer settings.deinit(alloc);
    try std.testing.expectEqualStrings("light", settings.theme.?);
    try std.testing.expect(settings.permission_mode != null);
    try std.testing.expect(settings.shortcuts == null);
    try std.testing.expectEqualStrings("shortcuts.ctrl+1.fast_mode", settings.shortcut_problem.?);
}

test "a shortcuts value that is not an object is named as the whole key" {
    const alloc = std.testing.allocator;
    var settings = try parseSettingsJsonForLayer(alloc, "{\"theme\":\"dark\",\"shortcuts\":[]}", .profile);
    defer settings.deinit(alloc);
    try std.testing.expectEqualStrings("dark", settings.theme.?);
    try std.testing.expect(settings.shortcuts == null);
    try std.testing.expectEqualStrings("shortcuts", settings.shortcut_problem.?);
}

test "a reserved shortcut names its reason, and only the map is dropped" {
    const alloc = std.testing.allocator;
    var settings = try parseSettingsJsonForLayer(alloc,
        \\{"theme":"light","shortcuts":{"alt+m":"/model","ctrl+c":"/fast"}}
    , .profile);
    defer settings.deinit(alloc);
    try std.testing.expectEqualStrings("light", settings.theme.?);
    try std.testing.expect(settings.shortcuts == null);
    try std.testing.expectEqualStrings(
        "shortcuts.ctrl+c: ctrl+c is reserved for fx: interrupts a running turn and exits",
        settings.shortcut_problem.?,
    );
}

test "a hand-written refused command is named at load, and only the map is dropped" {
    const alloc = std.testing.allocator;
    var settings = try parseSettingsJsonForLayer(alloc,
        \\{"theme":"light","shortcuts":{"alt+m":"/model","ctrl+u":"/permissions ask"}}
    , .profile);
    defer settings.deinit(alloc);
    try std.testing.expectEqualStrings("light", settings.theme.?);
    try std.testing.expect(settings.shortcuts == null);
    try std.testing.expectEqualStrings(
        "shortcuts.ctrl+u: /permissions ask is not available from shortcuts",
        settings.shortcut_problem.?,
    );
}

test "a shortcut problem key stays printable and bounded" {
    const alloc = std.testing.allocator;
    const escaped = try shortcutProblemKey(alloc, .{ .chord = "ctrl+\x1b[31m", .field = "model" });
    defer alloc.free(escaped);
    try std.testing.expectEqualStrings("shortcuts.ctrl+?[31m.model", escaped);

    const long = try alloc.alloc(u8, 100);
    defer alloc.free(long);
    @memset(long, 'x');
    const bounded = try shortcutProblemKey(alloc, .{ .chord = long });
    defer alloc.free(bounded);
    try std.testing.expectEqual("shortcuts.".len + max_shortcut_problem_bytes, bounded.len);
}

test "a refused gateway base URL and an ignored proxy are warning diagnostics" {
    const warning: ConfigDiagnostic = .{ .layer = .user, .cause = .refused_gateway_base_url };
    const proxy: ConfigDiagnostic = .{ .layer = .user, .cause = .unsupported_proxy };
    const tightened: ConfigDiagnostic = .{ .layer = .user, .cause = .private_state_permissions_tightened };
    try std.testing.expect(warning.isWarning());
    try std.testing.expect(proxy.isWarning());
    try std.testing.expect(!tightened.isWarning());
}

test "changed connection notices name settings.json" {
    const session_notice = sessionConnectionNotice(error.ConfiguredProviderChanged).?;
    try std.testing.expect(std.mem.find(u8, session_notice, "changed in ~/.fx/settings.json after the session was saved") != null);
    const switch_notice = switchConnectionNotice(error.ConfiguredProviderChanged).?;
    try std.testing.expect(std.mem.find(u8, switch_notice, "changed in ~/.fx/settings.json after fx started") != null);
}

test "too many settings connections name the providers setting with no trailing dot" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home_root);
    var json: std.Io.Writer.Allocating = .init(alloc);
    defer json.deinit();
    try json.writer.writeAll("{\"providers\":{");
    for (0..configured_provider.max_providers + 1) |i| {
        if (i > 0) try json.writer.writeByte(',');
        try json.writer.print("\"c{d}\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{{\"type\":\"none\"}}}}", .{i});
    }
    try json.writer.writeAll("}}");
    try writeFixtureFile(tmp.dir, ".fx/settings.json", json.written());

    const home = try TestHome.install(alloc, home_root);
    defer home.deinit();
    const msg = (try configuredProviderMessage(alloc, error.LimitExceeded)).?;
    defer alloc.free(msg);
    try std.testing.expectEqualStrings("~/.fx/settings.json: providers: this is over fx's limit; make it shorter, or use fewer entries", msg);
}

test "sessionConnectionNotice names settings.json for removed connections" {
    const notice = sessionConnectionNotice(error.ConfiguredProviderRemoved).?;
    try std.testing.expect(std.mem.find(u8, notice, "no longer in ~/.fx/settings.json.") != null);
}

test "stable refuses isolation loss and respects the workspace sandbox override" {
    const alloc = std.testing.allocator;
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"experimental\":{\"sandbox_execution\":true}}", .{});
        defer parsed.deinit();
        const found = detectUnsupportedIsolation(parsed.value, "/w", false);
        try std.testing.expect(found.any() and found.sandbox_execution and !found.remove_env_secrets);
    }
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"experimental\":{\"remove_env_secrets\":true}}", .{});
        defer parsed.deinit();
        const found = detectUnsupportedIsolation(parsed.value, "/w", false);
        try std.testing.expect(found.any() and !found.sandbox_execution and found.remove_env_secrets);
    }
    {
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            alloc,
            "{\"experimental\":{\"sandbox_execution\":true,\"remove_env_secrets\":false},\"workspaces\":{\"/w\":{\"experimental\":{\"sandbox_execution\":false,\"remove_env_secrets\":true}}}}",
            .{},
        );
        defer parsed.deinit();
        // Workspace override can turn sandbox_execution off for `/w`, while remove_env_secrets is top-level only.
        try std.testing.expect(!detectUnsupportedIsolation(parsed.value, "/w", false).any());
        try std.testing.expect(detectUnsupportedIsolation(parsed.value, "/other", false).sandbox_execution);
    }
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"experimental\":{\"hooks\":false,\"monitor\":true,\"sandbox_execution\":false}}", .{});
        defer parsed.deinit();
        try std.testing.expect(!detectUnsupportedIsolation(parsed.value, "/w", false).any());
    }
}

test "stable refuses enabled profile hooks but dev can run them" {
    const alloc = std.testing.allocator;
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
            \\{"experimental":{"hooks":true},"workspaces":{"/w":{"experimental":{"hooks":false}}}}
        , .{});
        defer parsed.deinit();
        try std.testing.expect(detectUnsupportedIsolation(parsed.value, "/other", false).any());
        try std.testing.expect(!detectUnsupportedIsolation(parsed.value, "/other", true).any());
        try std.testing.expect(!detectUnsupportedIsolation(parsed.value, "/w", false).any());
    }
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
            \\{"workspaces":{"/w":{"experimental":{"hooks":true}}}}
        , .{});
        defer parsed.deinit();
        try std.testing.expect(detectUnsupportedIsolation(parsed.value, "/w", false).any());
        try std.testing.expect(!detectUnsupportedIsolation(parsed.value, "/other", false).any());
    }
}

test "readSettingsFileJsonBounded caps nesting while startup loading and readSettingsFileJson stay permissive" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const at_limit_user = "{\"fast_mode\":true,\"extra\":" ++ text_utils.repeat("[", json_depth.max_depth - 1) ++ text_utils.repeat("]", json_depth.max_depth - 1) ++ "}";
    const at_limit_project = "{\"extra\":" ++ text_utils.repeat("[", json_depth.max_depth - 1) ++ text_utils.repeat("]", json_depth.max_depth - 1) ++ "}";
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", at_limit_user);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", at_limit_project);

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx");
    defer alloc.free(fx_home);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const user_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/settings.json");
    defer alloc.free(user_path);
    const project_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/.fx.json");
    defer alloc.free(project_path);

    {
        var inspected = (try readSettingsFileJson(alloc, user_path)) orelse return error.TestUnexpectedResult;
        defer inspected.deinit();
        var bounded = (try readSettingsFileJsonBounded(alloc, user_path)) orelse return error.TestUnexpectedResult;
        defer bounded.deinit();
        var parsed = try parseSettingsJsonForLayer(alloc, at_limit_user, .profile);
        defer parsed.deinit(alloc);
        var profile = try loadProfileSettingsFromFxHome(alloc, fx_home, workspace_root);
        defer profile.deinit(alloc);
        var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer detailed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), detailed.diagnostics.len);
        try std.testing.expectEqual(@as(?bool, true), detailed.settings.fast_mode);
    }

    inline for (.{ json_depth.max_depth, 256, 257, 300 }) |brackets| {
        const deep_project = "{\"extra\":" ++ text_utils.repeat("[", brackets) ++ text_utils.repeat("]", brackets) ++ "}";
        try writeFixtureFile(tmp.dir, "workspace/.fx.json", deep_project);
        try std.testing.expectError(error.SettingsTooDeep, readSettingsFileJsonBounded(alloc, project_path));

        var inspected = (try readSettingsFileJson(alloc, project_path)) orelse return error.TestUnexpectedResult;
        defer inspected.deinit();
        try std.testing.expect(inspected.value == .object);

        var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer detailed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), detailed.diagnostics.len);
    }

    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{}");
    inline for (.{ json_depth.max_depth, 256, 257, 300 }) |brackets| {
        const deep_user = "{\"fast_mode\":true,\"experimental\":{\"remove_env_secrets\":true},\"hooks\":" ++ text_utils.repeat("[", brackets) ++ text_utils.repeat("]", brackets) ++ "}";
        try writeFixtureFile(tmp.dir, "home/.fx/settings.json", deep_user);
        try std.testing.expectError(error.SettingsTooDeep, readSettingsFileJsonBounded(alloc, user_path));

        var inspected = (try readSettingsFileJson(alloc, user_path)) orelse return error.TestUnexpectedResult;
        defer inspected.deinit();
        const experimental = inspected.value.object.get("experimental").?.object;
        try std.testing.expectEqual(true, experimental.get("remove_env_secrets").?.bool);

        var status = try parseStartupStatusSettingsJson(alloc, deep_user, null, .profile);
        defer status.deinit(alloc);
        try std.testing.expectEqual(@as(?usize, null), status.max_agent_steps);

        var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer detailed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), detailed.diagnostics.len);
        try std.testing.expectEqual(@as(?bool, true), detailed.settings.fast_mode);
    }
}

test "parseProfilePermissions checks size cap, provider selection, and store error mapping" {
    const alloc = std.testing.allocator;
    const prefix = "{\"permission\":{\"bash\":{\"echo ok\":\"allow\"}}}";
    const exact = try alloc.alloc(u8, max_settings_bytes);
    defer alloc.free(exact);
    @memcpy(exact[0..prefix.len], prefix);
    @memset(exact[prefix.len..], ' ');

    var at_cap = try parseProfilePermissions(alloc, exact, "/w", .resolve, null);
    defer at_cap.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), at_cap.ok.effective.rules.len);

    const over = try alloc.alloc(u8, max_settings_bytes + 1);
    defer alloc.free(over);
    @memcpy(over[0..exact.len], exact);
    over[max_settings_bytes] = '\n';
    var past_cap = try parseProfilePermissions(alloc, over, "/w", .resolve, null);
    defer past_cap.deinit(alloc);
    try std.testing.expectEqual(ConfigDiagnosticCause.settings_too_large, past_cap.rejected);

    const stale = "{\"provider\":\"no-such-provider\",\"permission\":{\"edit\":\"deny\"}}";
    var rejected_stale = try parseProfilePermissions(alloc, stale, "/w", .resolve, null);
    defer rejected_stale.deinit(alloc);
    try std.testing.expectEqual(ConfigDiagnosticCause.malformed_settings, rejected_stale.rejected);

    var chosen = try parseProfilePermissions(alloc, stale, "/w", .chosen_by_caller, "no-such-env");
    defer chosen.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), chosen.ok.effective.rules.len);

    var env_override = try parseProfilePermissions(alloc, stale, "/w", .resolve, "gateway");
    defer env_override.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), env_override.ok.effective.rules.len);

    var bad_env = try parseProfilePermissions(alloc, "{\"permission\":{}}", "/w", .resolve, "no-such-env");
    defer bad_env.deinit(alloc);
    try std.testing.expectEqual(ConfigDiagnosticCause.malformed_settings, bad_env.rejected);

    try std.testing.expectEqual(ConfigDiagnosticCause.settings_too_large, profileStoreErrorCause(error.StreamTooLong));
}

test "parseProfilePermissions frees allocations on failure and propagates OutOfMemory" {
    const sample =
        \\{"permission":{"edit":"deny"},"workspaces":{"/w":{"permission":{"bash":{"echo ok":"allow"}}}}}
    ;
    const Check = struct {
        fn run(alloc: Allocator, bytes: []const u8) !void {
            var loaded = try parseProfilePermissions(alloc, bytes, "/w", .resolve, null);
            defer loaded.deinit(alloc);
            try std.testing.expect(loaded == .ok);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Check.run, .{sample});
}

test "loadProfilePermissionsReadOnly refuses loose permissions while loadMergedSettingsDetailedFromHome still tightens" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var no_home = try loadProfilePermissionsReadOnly(alloc, null, "/w", .resolve);
    defer no_home.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), no_home.ok.effective.rules.len);

    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o700), .{});
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"permission\":{\"bash\":{\"echo ok\":\"allow\"}}}");
    try tmp.dir.setFilePermissions(io, "home/.fx/settings.json", .fromMode(0o664), .{});
    const mode_before = (try tmp.dir.statFile(io, "home/.fx/settings.json", .{})).permissions.toMode() & 0o777;
    if (mode_before & 0o022 == 0) return error.SkipZigTest;

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    var ro = try loadProfilePermissionsReadOnly(alloc, home_root, workspace_root, .resolve);
    defer ro.deinit(alloc);
    try std.testing.expect(ro == .writable_by_others);
    try std.testing.expectEqual(mode_before, (try tmp.dir.statFile(io, "home/.fx/settings.json", .{})).permissions.toMode() & 0o777);

    try tmp.dir.setFilePermissions(io, "home/.fx/settings.json", .fromMode(0o600), .{});
    try tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o775), .{});
    const dir_mode_before = (try tmp.dir.statFile(io, "home/.fx", .{})).permissions.toMode() & 0o777;
    if (dir_mode_before & 0o022 == 0) return error.SkipZigTest;
    var ro_dir = try loadProfilePermissionsReadOnly(alloc, home_root, workspace_root, .resolve);
    defer ro_dir.deinit(alloc);
    try std.testing.expect(ro_dir == .writable_by_others);
    try std.testing.expectEqual(dir_mode_before, (try tmp.dir.statFile(io, "home/.fx", .{})).permissions.toMode() & 0o777);

    try std.testing.expectEqual(
        ConfigDiagnosticCause.private_state_permissions_unsupported,
        profileStoreErrorCause(error.PrivateStatePermissionsUnsupported),
    );
    var diag_line: std.Io.Writer.Allocating = .init(alloc);
    defer diag_line.deinit();
    try writeDiagnosticLine(&diag_line.writer, .{ .layer = .user, .cause = .private_state_permissions_unsupported });
    try std.testing.expectEqualStrings(
        "~/.fx/settings.json is ignored: fx can't keep it private to you on this file system",
        diag_line.written(),
    );

    try tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o700), .{});
    try tmp.dir.setFilePermissions(io, "home/.fx/settings.json", .fromMode(0o664), .{});
    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer detailed.deinit(alloc);
    const mode_after = (try tmp.dir.statFile(io, "home/.fx/settings.json", .{})).permissions.toMode() & 0o777;
    try std.testing.expect(mode_after & 0o022 == 0);
    var saw_tightened = false;
    for (detailed.diagnostics) |d| {
        if (d.layer == .user and d.cause == .private_state_permissions_tightened) saw_tightened = true;
    }
    try std.testing.expect(saw_tightened);
}

test "skipped settings preserve global fallback, workspace deny, and profile refusal messages" {
    const alloc = std.testing.allocator;
    defer setProfileRefusal(null);

    // Profile refusal message is recorded and popped once.
    setProfileRefusal(.private_state_permissions_unsupported);
    const msg = (try configuredProviderMessage(alloc, error.InvalidProfileConfiguration)).?;
    defer alloc.free(msg);
    try std.testing.expectEqualStrings(
        "~/.fx/settings.json is ignored: fx can't keep it private to you on this file system",
        msg,
    );
    try std.testing.expect((try configuredProviderMessage(alloc, error.InvalidProfileConfiguration)) == null);

    // Bad workspace skill_symlink_authorities (and env_allow in dev) keeps global list and workspace deny.
    const raw =
        "{\"permission\":{\"edit\":\"allow\"},\"skill_symlink_authorities\":[\"/nix/store\"]," ++
        "\"env_allow\":[\"KEEP_ME\"],\"workspaces\":{\"/workspace\":{\"permission\":{\"edit\":\"deny\"}," ++
        "\"skill_symlink_authorities\":\"bad\",\"env_allow\":\"bad\"}}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    var settings: Settings = .{};
    defer settings.deinit(alloc);
    var sources: ConfigSources = .{};
    var layer_uses: LayerUses = .{};
    var perm_sources: PermissionSourceViews = .{};
    defer perm_sources.deinit(alloc);
    var diagnostics: std.ArrayList(ConfigDiagnostic) = .empty;
    defer {
        for (diagnostics.items) |*d| d.deinit(alloc);
        diagnostics.deinit(alloc);
    }
    var prompt_history_allowed = false;
    const state: DetailedSettingsMergeState = .{
        .settings = &settings,
        .sources = &sources,
        .layer_uses = &layer_uses,
        .permission_sources = &perm_sources,
        .diagnostics = &diagnostics,
        .prompt_history_store_allowed = &prompt_history_allowed,
    };
    try mergeUserProfileLayers(alloc, &state, parsed.value, "/workspace", null);
    try std.testing.expectEqual(@as(usize, 1), settings.skill_symlink_authorities.?.len);
    try std.testing.expectEqualStrings("/nix/store", settings.skill_symlink_authorities.?[0]);
    if (comptime experiment_build.included) {
        try std.testing.expectEqual(@as(usize, 1), settings.env_allow.?.len);
        try std.testing.expectEqualStrings("KEEP_ME", settings.env_allow.?[0]);
    }
    try std.testing.expectEqual(@as(usize, if (experiment_build.included) 2 else 1), diagnostics.items.len);
    for (diagnostics.items) |d| {
        try std.testing.expect(!d.ignoresFile());
        try std.testing.expect(d.isVisibleWarning());
    }
    try std.testing.expect(!(ConfigDiagnostic{ .layer = .user, .cause = .invalid_shortcuts }).isVisibleWarning());
}

const startup_settings_fuzz_max_bytes = max_settings_bytes + 1;

fn fuzzStartupSettings(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    const buf = try alloc.alloc(u8, startup_settings_fuzz_max_bytes);
    defer alloc.free(buf);
    const input = buf[0..smith.slice(buf)];

    var loaded = try parseProfilePermissions(alloc, input, "/workspace", .resolve, null);
    defer loaded.deinit(alloc);
    if (loaded == .rejected) try std.testing.expect((ConfigDiagnostic{ .layer = .user, .cause = loaded.rejected }).ignoresFile());

    if (input.len > max_settings_bytes) return;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, input, .{}) catch |err| {
        return if (err == error.OutOfMemory) err else {};
    };
    defer parsed.deinit();

    if (parsed.value == .object) {
        var settings: Settings = .{};
        defer settings.deinit(alloc);
        var sources: ConfigSources = .{};
        var layer_uses: LayerUses = .{};
        var perm_sources: PermissionSourceViews = .{};
        defer perm_sources.deinit(alloc);
        var diagnostics: std.ArrayList(ConfigDiagnostic) = .empty;
        defer {
            for (diagnostics.items) |*d| d.deinit(alloc);
            diagnostics.deinit(alloc);
        }
        var prompt_history_allowed = false;
        const state: DetailedSettingsMergeState = .{
            .settings = &settings,
            .sources = &sources,
            .layer_uses = &layer_uses,
            .permission_sources = &perm_sources,
            .diagnostics = &diagnostics,
            .prompt_history_store_allowed = &prompt_history_allowed,
        };
        mergeUserProfileLayers(alloc, &state, parsed.value, "/workspace", null) catch |err| {
            if (err == error.OutOfMemory) return err;
        };
        for (diagnostics.items) |d| {
            switch (d.cause) {
                .retired_skill_match_fuzzy,
                .invalid_context_limits,
                .invalid_tool_placement,
                .invalid_skill_symlink_authorities,
                .invalid_env_allow,
                => try std.testing.expect(!d.ignoresFile()),
                else => {},
            }
            const line = try allocDiagnosticLine(alloc, d);
            alloc.free(line);
        }
    }

    const keys = [_][]const u8{
        "skill_match_fuzzy",
        "context_limits",
        "tool_placement",
        "skill_symlink_authorities",
        "env_allow",
    };
    for (keys) |key| {
        for ([_]bool{ false, true }) |in_workspace| {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const perm = try std.json.ObjectMap.init(a, &.{"edit"}, &.{.{ .string = "deny" }});
            const root = if (in_workspace) blk: {
                const global_perm = try std.json.ObjectMap.init(a, &.{"edit"}, &.{.{ .string = "allow" }});
                const ws = try std.json.ObjectMap.init(a, &.{ "permission", key }, &.{ .{ .object = perm }, parsed.value });
                const workspaces = try std.json.ObjectMap.init(a, &.{"/workspace"}, &.{.{ .object = ws }});
                break :blk try std.json.ObjectMap.init(a, &.{ "permission", "workspaces" }, &.{ .{ .object = global_perm }, .{ .object = workspaces } });
            } else try std.json.ObjectMap.init(a, &.{ "permission", key }, &.{ .{ .object = perm }, parsed.value });
            var settings: Settings = .{};
            defer settings.deinit(alloc);
            var sources: ConfigSources = .{};
            var layer_uses: LayerUses = .{};
            var perm_sources: PermissionSourceViews = .{};
            defer perm_sources.deinit(alloc);
            var diagnostics: std.ArrayList(ConfigDiagnostic) = .empty;
            defer {
                for (diagnostics.items) |*d| d.deinit(alloc);
                diagnostics.deinit(alloc);
            }
            var prompt_history_allowed = false;
            const state: DetailedSettingsMergeState = .{
                .settings = &settings,
                .sources = &sources,
                .layer_uses = &layer_uses,
                .permission_sources = &perm_sources,
                .diagnostics = &diagnostics,
                .prompt_history_store_allowed = &prompt_history_allowed,
            };
            try mergeUserProfileLayers(alloc, &state, .{ .object = root }, "/workspace", null);
            var kept_deny = false;
            for (settings.permission_rules.rules) |rule| {
                if (std.mem.eql(u8, rule.permission, "edit") and rule.action == .deny) kept_deny = true;
            }
            try std.testing.expect(kept_deny);
        }
    }
}

test "fuzz startup settings preservation" {
    try std.testing.fuzz({}, fuzzStartupSettings, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{}",
            "{\"permission\":{\"edit\":\"deny\"},\"tool_placement\":123}",
            "{\"permission\":{\"edit\":\"allow\"},\"workspaces\":{\"/workspace\":{\"permission\":{\"edit\":\"deny\"},\"context_limits\":\"bad\"}}}",
            "{broken",
        }) ++ @import("fuzz_corpus").startup_settings.*),
    });
}

test "every saved input of the startup_settings fuzz target fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").startup_settings, startup_settings_fuzz_max_bytes);
}

const project_settings_profile_only_buffer_bytes = 2048;

fn fuzzProjectSettingsProfileOnly(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var buf: [project_settings_profile_only_buffer_bytes]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    try std.testing.expect(settings_keys.ignoredInProject("provider_order"));
    try std.testing.expect(settings_keys.ignoredInProject("provider_strict"));

    if (parseSettingsJsonForLayer(alloc, input, .project)) |parsed_settings| {
        var owned = parsed_settings;
        defer owned.deinit(alloc);
        try std.testing.expect(owned.provider_order == null);
        try std.testing.expect(owned.provider_strict == null);
    } else |err| if (err == error.OutOfMemory) return err;

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, input, .{}) catch |err| {
        return if (err == error.OutOfMemory) err else {};
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;

    var settings: Settings = .{};
    defer settings.deinit(alloc);
    var sources: ConfigSources = .{};
    var layer_uses: LayerUses = .{};
    var perm_sources: PermissionSourceViews = .{};
    defer perm_sources.deinit(alloc);
    var diagnostics: std.ArrayList(ConfigDiagnostic) = .empty;
    defer {
        for (diagnostics.items) |*d| d.deinit(alloc);
        diagnostics.deinit(alloc);
    }
    var prompt_history_allowed = false;
    const state: DetailedSettingsMergeState = .{
        .settings = &settings,
        .sources = &sources,
        .layer_uses = &layer_uses,
        .permission_sources = &perm_sources,
        .diagnostics = &diagnostics,
        .prompt_history_store_allowed = &prompt_history_allowed,
    };
    try appendIgnoredProjectProfileSettingDiagnostics(alloc, &diagnostics, parsed.value);
    try mergeDetailedSettingsLayer(alloc, &state, parsed.value, .project, .project, .project, .none);
    try std.testing.expect(settings.provider_order == null);
    try std.testing.expect(settings.provider_strict == null);
    if (parsed.value.object.contains("provider_order")) try expectIgnoredProjectKey(diagnostics.items, "provider_order");
    if (parsed.value.object.contains("provider_strict")) try expectIgnoredProjectKey(diagnostics.items, "provider_strict");
}

test "project settings never populate provider_order or provider_strict on fuzzed JSON" {
    try std.testing.fuzz({}, fuzzProjectSettingsProfileOnly, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{}",
            "{\"provider_order\":[\"anthropic\"],\"provider_strict\":true}",
            "{\"provider_order\":\"bad\",\"provider_strict\":123,\"max_agent_steps\":5}",
            "{broken",
        }) ++ @import("fuzz_corpus").project_settings_profile_only.*),
    });
}

test "every saved input of the project_settings_profile_only fuzz target fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").project_settings_profile_only, project_settings_profile_only_buffer_bytes);
}

test "workspace permission rules retain global deny and ask rules" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    // Mixed global rules (deny, ask, allow) + workspace allow rule.
    {
        const raw = try alloc.print(
            "{{\"permission\":{{\"bash\":{{\"rm *\":\"deny\",\"curl *\":\"ask\",\"user *\":\"allow\"}}}},\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":{{\"git *\":\"allow\"}}}}}}}}}}\n",
            .{workspace_root},
        );
        defer alloc.free(raw);
        try writeFixtureFile(tmp.dir, "home/.fx/settings.json", raw);

        var merged = try loadMergedSettingsFor(alloc, home_root, workspace_root, .resolve);
        defer merged.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 3), merged.permission_rules.rules.len);
        try std.testing.expectEqual(@as(usize, 1), merged.permission_rules.inheritedStart());
        try expectPermissionRule(merged.permission_rules.rules[0], "bash", "git *", .allow);
        try std.testing.expect(!merged.permission_rules.rules[0].inherited);
        try expectPermissionRule(merged.permission_rules.rules[1], "bash", "rm *", .deny);
        try std.testing.expect(merged.permission_rules.rules[1].inherited);
        try expectPermissionRule(merged.permission_rules.rules[2], "bash", "curl *", .ask);
        try std.testing.expect(merged.permission_rules.rules[2].inherited);

        var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer detailed.deinit(alloc);
        try std.testing.expect(detailed.permission_sources.user_shadowed_by_local);
        try std.testing.expectEqual(@as(usize, 3), detailed.settings.permission_rules.rules.len);

        var parsed = try parseProfilePermissions(alloc, raw, workspace_root, .resolve, null);
        defer parsed.deinit(alloc);
        try std.testing.expect(parsed.ok.effective.eql(detailed.settings.permission_rules));
    }

    // Global deny/ask only (no allow) is not reported as shadowed.
    {
        const raw = try alloc.print(
            "{{\"permission\":{{\"bash\":{{\"rm *\":\"deny\"}},\"edit\":\"ask\"}},\"workspaces\":{{\"{s}\":{{\"permission\":{{}}}}}}}}\n",
            .{workspace_root},
        );
        defer alloc.free(raw);
        try writeFixtureFile(tmp.dir, "home/.fx/settings.json", raw);

        var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer detailed.deinit(alloc);
        try std.testing.expect(!detailed.permission_sources.user_shadowed_by_local);
        try std.testing.expectEqual(@as(usize, 2), detailed.settings.permission_rules.rules.len);
        try expectPermissionRule(detailed.settings.permission_rules.rules[0], "bash", "rm *", .deny);
        try expectPermissionRule(detailed.settings.permission_rules.rules[1], "edit", "*", .ask);
    }
}

test "fixed-seed permission merge preserves global deny and ask rules across random layers" {
    const alloc = std.testing.allocator;
    const tools = [_][]const u8{ "bash", "edit", "read", "*" };
    const patterns = [_][]const u8{ "a*", "b*", "*", "a/sub" };
    const actions = [_]types.PermissionAction{ .allow, .ask, .deny };
    var prng: std.Random.DefaultPrng = .init(0x7A14_0701);
    const rng = prng.random();

    for (0..1_000) |_| {
        var global_rules: std.ArrayList(types.PermissionRule) = .empty;
        errdefer {
            for (global_rules.items) |r| {
                alloc.free(r.permission);
                alloc.free(r.pattern);
            }
            global_rules.deinit(alloc);
        }
        var local_rules: std.ArrayList(types.PermissionRule) = .empty;
        errdefer {
            for (local_rules.items) |r| {
                alloc.free(r.permission);
                alloc.free(r.pattern);
            }
            local_rules.deinit(alloc);
        }
        var expected_non_allow: usize = 0;
        const g_len = rng.uintLessThan(usize, 6);
        for (0..g_len) |_| {
            const act = actions[rng.uintLessThan(usize, actions.len)];
            if (act != .allow) expected_non_allow += 1;
            const perm = try alloc.dupe(u8, tools[rng.uintLessThan(usize, tools.len)]);
            errdefer alloc.free(perm);
            const pat = try alloc.dupe(u8, patterns[rng.uintLessThan(usize, patterns.len)]);
            errdefer alloc.free(pat);
            try global_rules.append(alloc, .{ .permission = perm, .pattern = pat, .action = act });
        }
        const w_len = rng.uintLessThan(usize, 6);
        var expected_allows: usize = 0;
        for (0..w_len) |_| {
            const act = actions[rng.uintLessThan(usize, actions.len)];
            if (act == .allow) expected_allows += 1;
            const perm = try alloc.dupe(u8, tools[rng.uintLessThan(usize, tools.len)]);
            errdefer alloc.free(perm);
            const pat = try alloc.dupe(u8, patterns[rng.uintLessThan(usize, patterns.len)]);
            errdefer alloc.free(pat);
            try local_rules.append(alloc, .{ .permission = perm, .pattern = pat, .action = act });
        }
        var target: Settings = .{ .has_permission_rules = true, .permission_rules = .{ .rules = try global_rules.toOwnedSlice(alloc) } };
        defer target.deinit(alloc);
        var snapshot = try types.dupePermissionRuleSet(alloc, target.permission_rules);
        defer snapshot.deinit(alloc);
        var incoming: Settings = .{ .has_permission_rules = true, .permission_rules = .{ .rules = try local_rules.toOwnedSlice(alloc) } };
        defer incoming.deinit(alloc);

        try mergeSettings(&target, &incoming, alloc);
        try std.testing.expectEqual(w_len + expected_non_allow, target.permission_rules.rules.len);
        try std.testing.expectEqual(w_len, target.permission_rules.inheritedStart());
        for (target.permission_rules.rules, 0..) |r, idx| {
            try std.testing.expectEqual(idx >= w_len, r.inherited);
        }
        var seen_allows: usize = 0;
        for (target.permission_rules.rules) |r| {
            if (r.action == .allow) seen_allows += 1;
        }
        try std.testing.expectEqual(expected_allows, seen_allows);
        var tail_idx = w_len;
        for (snapshot.rules) |r| {
            if (r.action == .allow) continue;
            try expectPermissionRule(target.permission_rules.rules[tail_idx], r.permission, r.pattern, r.action);
            tail_idx += 1;
        }
    }
}

const permission_merge_rules_buffer_bytes = max_settings_bytes + 1;

fn fuzzPermissionMergeRules(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    const buf = try alloc.alloc(u8, permission_merge_rules_buffer_bytes);
    defer alloc.free(buf);
    const input = buf[0..smith.slice(buf)];
    var loaded = try parseProfilePermissions(alloc, input, "/workspace", .resolve, null);
    defer loaded.deinit(alloc);
    if (loaded != .ok) return;
    const snap = loaded.ok;
    const split = snap.effective.inheritedStart();
    for (snap.effective.rules, 0..) |eff, idx| {
        try std.testing.expectEqual(idx >= split, eff.inherited);
        if (eff.inherited) try std.testing.expect(eff.action != .allow);
    }
    for (snap.sources.user.rules) |rule| {
        if (rule.action == .allow) continue;
        var found = false;
        for (snap.effective.rules) |eff| {
            if (eff.action == rule.action and std.mem.eql(u8, eff.permission, rule.permission) and std.mem.eql(u8, eff.pattern, rule.pattern)) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
    }
}

test "permission_merge_rules keeps global deny and ask rules across fuzzed settings" {
    try std.testing.fuzz({}, fuzzPermissionMergeRules, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{}",
            "{\"permission\":{\"bash\":{\"rm *\":\"deny\"}},\"workspaces\":{\"/workspace\":{\"permission\":{\"bash\":{\"git *\":\"allow\"}}}}}",
            "{\"permission\":{\"edit\":\"ask\"},\"workspaces\":{\"/workspace\":{\"permission\":{}}}}",
            "{\"permission\":{\"*\":\"deny\",\"read\":\"allow\"},\"workspaces\":{\"/workspace\":{\"permission\":{\"*\":\"allow\"}}}}",
        }) ++ @import("fuzz_corpus").permission_merge_rules.*),
    });
}

test "every saved input of the permission_merge_rules fuzz target fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").permission_merge_rules, permission_merge_rules_buffer_bytes);
}
