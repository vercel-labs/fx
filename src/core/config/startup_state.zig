//! The state a run starts from: its workspace, model, provider,
//! credentials, permission mode, and settings, and the loaders that read
//! them. The terminal app, `fx ask`, `fx acp`, and libfx all start from it,
//! so it imports nothing from the screen.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const provider_order = @import("../shared/provider_order.zig");
const agent_steps = @import("agent_steps.zig");
const env_settings = @import("env_settings.zig");
const experiment_build = @import("experiment_build.zig");
const config_runtime = @import("config_runtime.zig");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const gateway_endpoint = @import("../gateway_endpoint/gateway_endpoint.zig");
const host = @import("../hosts/host.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const google_session = @import("../auth/google_session.zig");
const oauth_session = @import("../auth/oauth_session.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const model_provider = @import("model_provider.zig");
const model_capabilities = @import("model_capabilities.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const env_secrets = @import("env_secrets.zig");
const themes = @import("../themes/themes.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const update_target = @import("../upgrade/update_target.zig");
const notification_sound = @import("../notifications/sound.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const compactor = @import("../compactor/compactor.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;
const PermissionMode = types.PermissionMode;
const default_permission_mode = config_runtime.default_permission_mode;

pub const StartupState = struct {
    workspace_root: []u8 = &.{},
    workspace_access: workspace_access.WorkspaceAccess = .{},
    credential: ?credentials.Credential = null,
    /// Set instead of `credential` when the launch leaves a Keychain-backed
    /// credential for the caller to read beside its start: the terminal
    /// after its first frame, `fx acp` and `fx ask` while they start.
    deferred_credential: ?auth_runtime.StartupCredentialRequest = null,
    credential_load_failure: ?credentials.LoadFailure = null,
    /// What the credential read that set `credential` and its statuses was
    /// for. Null when startup read no credential.
    credential_read: ?CredentialRead = null,
    auth_mode: credentials.AuthMode = .local,
    credential_source_preference: ?credentials.Source = null,
    credential_onboarding_skipped: bool = false,
    stored_key_status: credentials.StoredKeyReadStatus = .not_attempted,
    fx_login_status: credentials.FxLoginReadStatus = .not_attempted,
    /// Static notice emitted when an unpinned env var preempted another Gateway credential (`PCQ-2`).
    env_preempted_notice: ?[]const u8 = null,
    configured_providers: @import("../config/configured_provider.zig").Registry = .{},
    model_requests_blocked: bool = false,
    provider: model_provider.ProviderId = .gateway,
    selected_model: []u8 = &.{},
    configured_model: []u8 = &.{},
    /// The model a `--provider` flag's provider resolves to from the settings
    /// files and its own default alone, without `--config`, `FX_MODEL` or
    /// `--model`. Owned; null without the flag, or when that provider has no
    /// default and the settings name no model for it. A session keeps a
    /// flagged provider with this model (`session_codec.runChoices`).
    durable_provider_model: ?[]u8 = null,
    /// The provider and model a new session starts with: the provider the
    /// settings files name, else AI Gateway, with its model from the
    /// settings files or its own default. Never a flag, an environment
    /// value or `--config`, which a session keeps only as the run's choices
    /// (`session_codec.runChoices`). A provider with neither, such as a
    /// custom connection with no saved model, gives that provider and no
    /// model (`session_codec.no_model`), never AI Gateway's default.
    seed_provider: model_provider.ProviderId = .gateway,
    seed_model: []u8 = &.{},
    /// The settings' model for each provider, with this run's `--config`
    /// values, and fx's own AI Gateway model: what a run that picks its
    /// model for a provider after startup reads, as the resume of a session
    /// that saved no model does (`settingsModelFor`). Owned.
    settings_models: @import("model_preferences.zig").Preferences = .{},
    default_model: []const u8 = "",
    /// The effort, Fast and Ultrafast a new session starts with: the
    /// settings files' alone, never this run's `--config` values, flags or
    /// environment values, which a session keeps only as the run's choices.
    seed_effort: types.ReasoningEffort = .auto,
    seed_fast_mode: bool = false,
    seed_ultrafast_mode: bool = false,
    model_source: config_runtime.ModelSource = .compiled_default,
    permission_mode: PermissionMode = default_permission_mode,
    yolo_acknowledged: bool = false,
    permission_rules: types.PermissionRuleSet = .{},
    agent_step_limit: usize,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    auto_compact_percent: u8 = compactor.default_percent,
    context_limits: config_runtime.context_limits.Values = .{},
    /// Where built-in tools are offered, from the settings files; a host
    /// applies `--tool-placement` over it.
    tool_placement: config_runtime.tool_placement.Overrides = .{},
    context_enabled: bool = true,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    configured_ultrafast_mode: bool = false,
    ultrafast_process_override: ?bool = null,
    ultrafast_mode_source: config_runtime.ConfigSource = .compiled_default,
    fast_mode_model_bound: bool = false,
    fast_mode_source: config_runtime.ConfigSource = .compiled_default,
    slash_menu_categories: bool = true,
    collapse_tool_calls: bool = false,
    auto_upgrade: bool = true,
    rex_resume_rule: bool = true,
    update_channel: update_target.Channel = .stable,
    prompt_history_enabled: bool = true,
    prompt_history_store_allowed: bool = true,
    config_diagnostics: []config_runtime.ConfigDiagnostic = &.{},
    effort: types.ReasoningEffort = .auto,
    /// The effort a turn uses instead of a launch `--effort` that the model
    /// does not list: the one the settings chose. Null without a launch
    /// effort that names a level (`AgentTurnSettings.effort_if_unlisted`).
    effort_if_unlisted: ?types.ReasoningEffort = null,
    /// Owned gateway provider slugs in preference order; empty leaves routing
    /// to the gateway.
    provider_order: [][]const u8 = &.{},
    provider_strict: bool = false,
    /// Resolved review-model override for automatic permission review. Owned;
    /// empty keeps the reviewer's compiled default.
    review_model: []u8 = &.{},
    first_call_tool_choice: types.ToolChoice = .auto,
    statusline_context: bool = false,
    statusline_session: bool = false,
    statusline_workspace: bool = false,
    session_title_generation: bool = true,
    /// Resolved `cache_warming` preference.
    cache_warming: bool = true,
    /// Resolved `rex_session_rename` preference.
    rex_session_rename: bool = true,
    /// Resolved `message_background` preference.
    message_background: bool = false,
    notification_turn_end: bool = false,
    /// `experimental.workspace_capture`: capture the repository at each
    /// turn's start and end.
    workspace_capture: bool = false,
    /// `experimental.sandbox_execution`: run the shell commands that the
    /// sandbox config places in a sandbox.
    sandbox_execution: bool = false,
    /// `experimental.monitor`: offer the monitor tool.
    monitor: bool = false,
    /// `experimental.intercom`: true only when the profile's top level holds
    /// the JSON boolean true. Read once at launch, so a change takes effect at
    /// the next launch.
    intercom: bool = false,
    /// `experimental.respond_style_short`: add "simple" to each request.
    respond_style_short: bool = false,
    /// Resolved `sandbox_team` slug from the profile; empty when unset or rejected.
    sandbox_team: []u8 = &.{},
    /// Resolved `sandbox_project` name from the profile; empty when unset or rejected.
    sandbox_project: []u8 = &.{},
    notification_attention_required: bool = false,
    notification_max: bool = false,
    experimental_hooks: bool = false,
    theme_monitor_enabled: bool = false,
    /// Interactive startup wrote `theme_background_query_with_fence` without
    /// blocking so `terminal_theme_monitor` owns its asynchronous reply.
    /// True when startup's launch theme background probe failed/partially wrote
    /// its DA1 fence query so the interactive DA1 ledger starts unknown (R4.1).
    theme_background_probe_write_uncertain: bool = false,
    theme_background_probe_asked: bool = false,
    theme: ?[]const u8 = null,
    /// Where the settings set `theme`: `user_global`, `user_workspace`, or
    /// `compiled_default` when none does.
    theme_setting_source: config_runtime.ConfigSource = .compiled_default,
    /// `shortcuts` from the profile, read by the same settings load as the rest.
    /// Heap-allocated only when the profile defines shortcuts so `StartupState`
    /// stays ~1 KiB instead of embedding a 38 KiB map. Owned by `StartupState`
    /// and freed in `deinit`.
    personal_shortcuts: ?*shortcut_rules.Map = null,
    theme_source: themes.Source = .{},
    /// Why fx shows its own colors in place of the configured theme, for the
    /// first frame's notices. Null when the theme shows.
    theme_notice: ?[]u8 = null,

    pub fn deinit(self: *StartupState, alloc: Allocator) void {
        self.theme_source.deinit(alloc);
        self.workspace_access.deinit(alloc);
        self.configured_providers.deinit(alloc);
        if (self.workspace_root.len > 0) alloc.free(self.workspace_root);
        if (self.credential) |*credential| credential.deinit(alloc);
        if (self.selected_model.len > 0) alloc.free(self.selected_model);
        if (self.configured_model.len > 0) alloc.free(self.configured_model);
        if (self.durable_provider_model) |model| alloc.free(model);
        if (self.seed_model.len > 0) alloc.free(self.seed_model);
        self.settings_models.deinit(alloc);
        if (self.review_model.len > 0) alloc.free(self.review_model);
        if (self.sandbox_team.len > 0) alloc.free(self.sandbox_team);
        if (self.sandbox_project.len > 0) alloc.free(self.sandbox_project);
        provider_order.free(alloc, self.provider_order);
        self.permission_rules.deinit(alloc);
        if (self.config_diagnostics.len > 0) {
            for (self.config_diagnostics) |*diagnostic| diagnostic.deinit(alloc);
            alloc.free(self.config_diagnostics);
        }
        if (self.theme) |value| alloc.free(value);
        if (self.theme_notice) |text| alloc.free(text);
        if (self.personal_shortcuts) |map| alloc.destroy(map);
        self.* = .{ .agent_step_limit = self.agent_step_limit };
    }

    pub fn takeWorkspaceRoot(self: *StartupState) []u8 {
        const value = self.workspace_root;
        self.workspace_root = &.{};
        return value;
    }

    pub fn takeWorkspaceAccess(self: *StartupState) workspace_access.WorkspaceAccess {
        const value = self.workspace_access;
        self.workspace_access = .{};
        return value;
    }

    /// The model this run takes for `provider` when no flag or environment
    /// value names one, as a new run does (`config_runtime.settingsModelFor`):
    /// the settings' model for it, else fx's own default, else the
    /// not-selected error. Borrows the state's lists.
    pub fn settingsModelFor(self: *const StartupState, provider: model_provider.ProviderId) config_runtime.ModelSelectionError![]const u8 {
        return config_runtime.settingsModelFor(self.default_model, &self.settings_models, provider, null);
    }

    pub fn apiKey(self: *const StartupState) ?[]const u8 {
        const credential = self.credential orelse return null;
        if (credential.needsRefreshAt(io_mod.milliTimestamp())) return null;
        return credential.token;
    }

    pub fn modelCatalogAccess(self: *const StartupState) credentials.CatalogAccess {
        if (self.auth_mode == .host_managed) return .host_managed;
        const access = credentials.catalogAccessAt(self.credential, io_mod.milliTimestamp());
        // A preference the provider reads as none chose nothing: the read took
        // the automatic precedence unless AI Gateway is pinned to `gateway_endpoint`.
        return if (credentials.effectivePreferred(self.provider, self.credential_source_preference) != null or
            (self.provider == .gateway and gateway_endpoint.isSet()))
            access.withExplicitAuthority()
        else
            access;
    }

    pub fn gatewayTeam(self: *const StartupState) ?[]const u8 {
        const credential = self.credential orelse return null;
        if (credential.needsRefreshAt(io_mod.milliTimestamp())) return null;
        return credential.gatewayTeam();
    }

    /// Moves the credential out. Startup's read no longer holds it, so
    /// `takeCredentialRead` gives nothing after this.
    pub fn takeCredential(self: *StartupState) ?credentials.Credential {
        const value = self.credential;
        self.credential = null;
        self.credential_read = null;
        return value;
    }

    /// Moves out what startup's credential read found when that read is the
    /// one the caller would make: `provider`'s credential with `preferred`,
    /// in `mode`, compared as `credentials.resolveForProvider` reads
    /// `preferred` (`credentials.effectivePreferred`). Each Keychain read starts a helper process, so the caller
    /// takes this result instead of reading the store again. Null when startup
    /// made another read or none, or when its credential has since reached
    /// its refresh deadline, so the caller's own read refreshes it.
    pub fn takeCredentialRead(
        self: *StartupState,
        provider: model_provider.ProviderId,
        preferred: ?credentials.Source,
        mode: CredentialLoadMode,
    ) ?credentials.Resolution {
        const read = self.credential_read orelse return null;
        const effective = credentials.effectivePreferred(provider, preferred);
        if (!read.provider.same_authority(provider) or !std.meta.eql(read.preferred, effective) or read.mode != mode) return null;
        if (self.credential) |credential| {
            if (credential.needsRefreshAt(io_mod.milliTimestamp())) return null;
        }
        self.credential_read = null;
        return .{
            .credential = self.takeCredential(),
            .stored_key_status = self.stored_key_status,
            .fx_login_status = self.fx_login_status,
            .failure = self.credential_load_failure,
        };
    }

    pub fn takeSelectedModel(self: *StartupState) []u8 {
        const value = self.selected_model;
        self.selected_model = &.{};
        return value;
    }

    /// Applies an interactive launch `--model` override. Like FX_MODEL, it
    /// marks a process override and drops compiled-default fast mode; an
    /// explicit --fast restores fast separately in applyLaunchTurnOverrides.
    pub fn applyLaunchModelOverride(self: *StartupState, alloc: Allocator, model: []const u8) !void {
        const owned = try alloc.dupe(u8, model);
        if (self.selected_model.len > 0) alloc.free(self.selected_model);
        self.selected_model = owned;
        self.model_source = .process_override;
        if (self.fast_mode_source == .compiled_default) {
            self.fast_mode = false;
            self.fast_mode_model_bound = false;
        }
    }

    /// Applies the launch's turn flags to this launch's runtime state. The
    /// configured preferences keep their pre-flag values; the sessions keep
    /// the flags as the person's choices (`Persistence.launch_choices`).
    pub fn applyLaunchTurnOverrides(self: *StartupState, effort: ?types.ReasoningEffort, fast: ?bool, ultrafast: ?bool) void {
        if (effort) |value| {
            // The first turn checks it against the model's levels, also when
            // it equals the saved effort, since the person named it.
            self.effort_if_unlisted = model_capabilities.launchEffortMark(value, self.effort);
            self.effort = value;
        }
        if (fast) |value| {
            self.fast_mode = value;
            // An explicit --fast is bound to the launch model selection so the
            // footer indicator reflects it; --no-fast clears the binding.
            self.fast_mode_model_bound = value;
        }
        if (ultrafast) |value| {
            self.ultrafast_process_override = value;
            self.ultrafast_mode = value;
        }
        if (self.ultrafast_mode) self.fast_mode = false;
    }

    /// Applies per-launch `--provider-order`/`--provider-strict` flags.
    /// Routing flags shape this launch only and are never saved, on every
    /// host.
    pub fn applyLaunchProviderRouting(self: *StartupState, alloc: Allocator, order: ?[]const []const u8, strict: ?bool) !void {
        if (order) |slugs| {
            const owned = try alloc.alloc([]const u8, slugs.len);
            var filled: usize = 0;
            errdefer {
                for (owned[0..filled]) |slug| alloc.free(@constCast(slug));
                alloc.free(owned);
            }
            for (slugs, 0..) |slug, index| {
                owned[index] = try alloc.dupe(u8, slug);
                filled += 1;
            }
            provider_order.free(alloc, self.provider_order);
            self.provider_order = owned;
        }
        if (strict) |value| self.provider_strict = value;
    }

    pub fn takePermissionRules(self: *StartupState) types.PermissionRuleSet {
        const value = self.permission_rules;
        self.permission_rules = .{};
        return value;
    }

    /// Moves the held custom-theme source out.
    pub fn takeThemeSource(self: *StartupState) themes.Source {
        const value = self.theme_source;
        self.theme_source = .{};
        return value;
    }
};

/// Where `fx status` found the selected model.
const ModelOrigin = enum {
    env,
    settings,
    default,

    pub fn label(self: ModelOrigin) []const u8 {
        return switch (self) {
            .env => "FX_MODEL",
            .settings => "settings",
            .default => "default",
        };
    }

    pub fn of(settings: *const config_runtime.Settings, provider: model_provider.ProviderId, env_model: ?[]const u8) ModelOrigin {
        if (env_model != null) return .env;
        return if (settings.models.get(provider) != null) .settings else .default;
    }
};

pub const StartupStatus = struct {
    workspace_root: []u8,
    provider_endpoint: ?[]u8 = null,
    /// The credential's missing help, including any refused key file fix
    /// (`auth_runtime.StatusSnapshot.missingHelpFor`). Null when a credential is set.
    auth_help: ?[]u8 = null,
    provider: model_provider.ProviderId = .gateway,
    selected_model: []const u8,
    owned_selected_model: ?[]u8 = null,
    model_origin: ModelOrigin = .default,
    /// The reasoning effort a new session starts with, as `StartupState` resolves it.
    effort: types.ReasoningEffort = .auto,
    ultrafast_mode: bool = false,
    auth: auth_runtime.StatusSnapshot = .{},
    permission_mode: PermissionMode,
    agent_step_limit: usize,
    update_channel: update_target.Channel = .stable,
    config_diagnostics: []config_runtime.ConfigDiagnostic = &.{},
    /// Resolved `experimental.hooks`; `fx status` and `fx doctor` report the hooks state with it.
    experimental_hooks: bool = false,

    pub fn deinit(self: *StartupStatus, alloc: Allocator) void {
        alloc.free(self.workspace_root);
        if (self.provider_endpoint) |endpoint| alloc.free(endpoint);
        if (self.auth_help) |help| alloc.free(help);
        if (self.owned_selected_model) |model| alloc.free(model);
        self.auth.deinit(alloc);
        if (self.config_diagnostics.len > 0) {
            for (self.config_diagnostics) |*diagnostic| diagnostic.deinit(alloc);
            alloc.free(self.config_diagnostics);
        }
        self.* = undefined;
    }
};

const StartupStatusModel = struct {
    value: []const u8,
    owned: ?[]u8 = null,
};

pub fn loadStartupState(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
) !StartupState {
    return loadStartupStateWithAuthMode(
        alloc,
        transport,
        secret_store,
        default_model,
        default_agent_step_limit,
        .local,
    );
}

pub fn loadStartupStateWithAuthMode(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
) !StartupState {
    return loadStartupStateForRun(alloc, transport, secret_store, default_model, default_agent_step_limit, auth_mode, null, null);
}

/// `provider_override` is the run's `--provider`; it wins over FX_PROVIDER and
/// settings and binds configured provider names like the launch flag does.
/// `model_override` is the run's `--model`. It stands in for a provider without
/// a saved model; callers still apply it over the selected or resumed model.
fn loadStartupStateForRun(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
) !StartupState {
    return loadStartupStateForRunWithOverrides(alloc, transport, secret_store, default_model, default_agent_step_limit, auth_mode, provider_override, model_override, &.{});
}

/// `loadStartupStateForRun` with one run's `--config` values applied as the top
/// settings layer (`fx ask --config key=value`).
pub fn loadStartupStateForRunWithOverrides(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
    settings_overrides: []const config_runtime.SettingOverride,
) !StartupState {
    return loadStartupStateForRunWithBinding(alloc, transport, secret_store, default_model, default_agent_step_limit, auth_mode, provider_override, model_override, settings_overrides, null);
}

/// `loadStartupStateForRunWithOverrides` bound to the caller's owned
/// `oauth_session.RouteBinding` so startup credential resolution records its
/// selected route without process-global state.
pub fn loadStartupStateForRunWithBinding(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
    settings_overrides: []const config_runtime.SettingOverride,
    route_binding: ?*oauth_session.RouteBinding,
) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateWithKeychainReadAndBinding(alloc, transport, secret_store, workspace_root, default_model, default_agent_step_limit, auth_mode, null, .refresh_if_needed, provider_override, model_override, .blocking, settings_overrides, route_binding);
}

/// `loadStartupStateForRunWithOverrides` for a run that reads a credential
/// the macOS Keychain holds beside its start (`startup_credential_read`), as
/// `fx acp` and `fx ask` do: such a credential is left in
/// `deferred_credential`.
pub fn loadStartupStateLeavingKeychainRead(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
    settings_overrides: []const config_runtime.SettingOverride,
) !StartupState {
    return loadStartupStateLeavingKeychainReadWithBinding(alloc, transport, secret_store, default_model, default_agent_step_limit, auth_mode, provider_override, model_override, settings_overrides, null);
}

/// `loadStartupStateLeavingKeychainRead` bound to the caller's owned
/// `oauth_session.RouteBinding`.
pub fn loadStartupStateLeavingKeychainReadWithBinding(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
    settings_overrides: []const config_runtime.SettingOverride,
    route_binding: ?*oauth_session.RouteBinding,
) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateWithKeychainReadAndBinding(alloc, transport, secret_store, workspace_root, default_model, default_agent_step_limit, auth_mode, null, .refresh_if_needed, provider_override, model_override, .deferred, settings_overrides, route_binding);
}

pub fn loadStartupStateWithoutCredentials(alloc: Allocator, default_model: []const u8, default_agent_step_limit: usize) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateFromOwnedWorkspace(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, workspace_root, default_model, default_agent_step_limit, .local, null, null, null, null);
}

pub fn loadEmbeddedStartupState(
    alloc: Allocator,
    home_dir: []const u8,
    workspace_root: []const u8,
    default_model: []const u8,
    default_agent_step_limit: usize,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
) !StartupState {
    const owned_workspace_root = try io_mod.realpathAlloc(alloc, workspace_root);
    return loadStartupStateFromOwnedWorkspace(
        alloc,
        oauth_transport.unavailable_provider,
        host.unavailable_secret_store,
        owned_workspace_root,
        default_model,
        default_agent_step_limit,
        .local,
        home_dir,
        null,
        provider_override,
        model_override,
    );
}

/// A libfx host's startup: it reads no settings files, so it runs `model`,
/// the environment's (`FX_MODEL`) or fx's default, and a new session keeps
/// fx's default model on AI Gateway (`seed_provider`, `seed_model`), never
/// the environment's.
pub fn loadLibfxStartupState(
    alloc: Allocator,
    workspace_root: []const u8,
    model: []const u8,
    default_model: []const u8,
    default_agent_step_limit: usize,
) Allocator.Error!StartupState {
    const owned_workspace = try alloc.dupe(u8, workspace_root);
    errdefer alloc.free(owned_workspace);
    const selected_model = try alloc.dupe(u8, model);
    errdefer alloc.free(selected_model);
    const configured_model = try alloc.dupe(u8, model);
    errdefer alloc.free(configured_model);
    const seed_model = try alloc.dupe(u8, default_model);
    return .{
        .workspace_root = owned_workspace,
        .selected_model = selected_model,
        .configured_model = configured_model,
        .seed_provider = .gateway,
        .seed_model = seed_model,
        .default_model = default_model,
        .permission_mode = .auto,
        .agent_step_limit = default_agent_step_limit,
        .context_enabled = false,
        .auto_upgrade = false,
        .rex_resume_rule = false,
        .prompt_history_enabled = false,
        .prompt_history_store_allowed = false,
    };
}

pub fn loadCatalogStartupStateWithAuthMode(
    alloc: Allocator,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateFromOwnedWorkspace(alloc, oauth_transport.unavailable_provider, secret_store, workspace_root, default_model, default_agent_step_limit, auth_mode, null, .stored, provider_override, model_override);
}

/// The interactive launch counterpart of `loadCatalogStartupStateWithAuthMode`:
/// a credential that would be read from the macOS Keychain is left in
/// `deferred_credential` so the caller can resolve it after the first frame,
/// bound to the caller's owned `oauth_session.RouteBinding`.
pub fn loadInteractiveStartupStateWithBinding(
    alloc: Allocator,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
    route_binding: ?*oauth_session.RouteBinding,
) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateWithKeychainReadAndBinding(alloc, oauth_transport.unavailable_provider, secret_store, workspace_root, default_model, default_agent_step_limit, auth_mode, null, .stored, provider_override, model_override, .deferred, &.{}, route_binding);
}

pub fn loadStartupStatus(
    alloc: Allocator,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
) !StartupStatus {
    return loadStartupStatusWithAuthMode(
        alloc,
        secret_store,
        default_model,
        default_agent_step_limit,
        .local,
    );
}

pub fn loadStartupStatusWithAuthMode(
    alloc: Allocator,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
) !StartupStatus {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    errdefer alloc.free(workspace_root);
    debug_trace.configureFromEnv(alloc, workspace_root);

    var detailed = try config_runtime.loadMergedSettingsDetailed(alloc, workspace_root);
    defer detailed.deinit(alloc);
    const settings = &detailed.settings;

    const run_model = config_runtime.modelEnvOverride();
    const configured_selection = try config_runtime.selectProviderModel(default_model, settings, null, run_model);
    const selected_model = try loadStartupStatusModel(alloc, configured_selection.model, null);
    errdefer if (selected_model.owned) |model| alloc.free(model);

    var auth_status = if (auth_mode == .host_managed)
        auth_runtime.StatusSnapshot{
            .active_source = .host_managed,
            .gateway_connected = true,
            .chatgpt_connected = true,
            .grok_connected = true,
            .google_connected = true,
        }
    else
        try auth_runtime.loadStatusSnapshotForProviderWithOptions(
            alloc,
            secret_store,
            configured_selection.provider,
            config_runtime.credentialSourceForProvider(settings.*, configured_selection.provider),
            .{ .probe_other_providers = configured_selection.provider != .gateway },
        );
    errdefer auth_status.deinit(alloc);

    const definitions: @import("../config/configured_provider.zig").Registry = settings.providers orelse .{};
    const auth_help = try auth_status.missingHelpFor(alloc, .cli);
    errdefer if (auth_help) |help| alloc.free(help);
    const result = StartupStatus{
        .workspace_root = workspace_root,
        .provider_endpoint = if (definitions.get(configured_selection.provider.label())) |definition|
            try alloc.dupe(u8, definition.base_url)
        else if (configured_selection.provider == .gateway and auth_mode == .local)
            if (gateway_endpoint.shownBaseUrl()) |base| try alloc.dupe(u8, base) else null
        else
            null,
        .auth_help = auth_help,
        .provider = configured_selection.provider,
        .selected_model = selected_model.value,
        .owned_selected_model = selected_model.owned,
        .model_origin = ModelOrigin.of(settings, configured_selection.provider, run_model),
        .effort = settings.effort orelse .auto,
        .ultrafast_mode = detailed.ultrafast_mode_env_override orelse (settings.ultrafast_mode orelse false),
        .auth = auth_status,
        .permission_mode = loadPermissionMode(settings.permission_mode),
        .agent_step_limit = loadAgentStepLimit(default_agent_step_limit, settings.max_agent_steps),
        .update_channel = settings.update_channel orelse .stable,
        .config_diagnostics = detailed.diagnostics,
        .experimental_hooks = if (comptime experiment_build.included) (settings.experimental_hooks orelse false) else false,
    };
    auth_status.owned_team = null;
    detailed.diagnostics = &.{};
    return result;
}

pub fn applyWorkspaceLaunch(
    self: *StartupState,
    alloc: Allocator,
    command_line_directories: []const []const u8,
    saved_suppressed: bool,
) !void {
    try self.workspace_access.applyLaunch(
        alloc,
        self.workspace_root,
        command_line_directories,
        saved_suppressed,
    );
}

fn checkRefusedStartupDiagnostics(diagnostics: []const config_runtime.ConfigDiagnostic) !void {
    for (diagnostics) |diagnostic| {
        if (diagnostic.refusedEnvOverride()) |override| return override.startupError();
    }
}

fn isWorkspaceDiagnosticKey(key: []const u8, workspace_root: []const u8) bool {
    const prefix = "workspaces.";
    return std.mem.startsWith(u8, key, prefix) and std.mem.eql(u8, key[prefix.len..], workspace_root);
}

fn isSettingOrWorkspaceField(key: []const u8, workspace_root: []const u8, field: []const u8) bool {
    if (std.mem.eql(u8, key, field)) return true;
    const prefix = "workspaces.";
    if (!std.mem.startsWith(u8, key, prefix)) return false;
    const rest = key[prefix.len..];
    if (!std.mem.startsWith(u8, rest, workspace_root)) return false;
    const suffix = rest[workspace_root.len..];
    return suffix.len == 1 + field.len and suffix[0] == '.' and std.mem.eql(u8, suffix[1..], field);
}

/// Returns true when user settings diagnostics make routing unsafe to fall open
/// to default Gateway selection. Whole-file failures, corrupt workspace maps,
/// and broken `provider_strict`/`provider_order` always block even when a
/// provider flag or `FX_PROVIDER` is set; broken `provider` blocks only when
/// no provider override is active.
fn diagnosticsBlockModelRequests(
    diagnostics: []const config_runtime.ConfigDiagnostic,
    workspace_root: []const u8,
    provider_unoverridden: bool,
) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.layer != .user) continue;
        if (diagnostic.ignoresFile()) return true;
        const key = diagnostic.setting_key orelse continue;
        if (std.mem.eql(u8, key, "workspaces") or
            isWorkspaceDiagnosticKey(key, workspace_root) or
            isSettingOrWorkspaceField(key, workspace_root, "provider_strict") or
            isSettingOrWorkspaceField(key, workspace_root, "provider_order") or
            (provider_unoverridden and isSettingOrWorkspaceField(key, workspace_root, "provider")))
        {
            return true;
        }
    }
    return false;
}

fn loadStartupStateForWorkspace(alloc: Allocator, workspace_root: []const u8, default_model: []const u8, default_agent_step_limit: usize) !StartupState {
    const owned_workspace_root = try alloc.dupe(u8, workspace_root);
    return loadStartupStateFromOwnedWorkspace(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, owned_workspace_root, default_model, default_agent_step_limit, .local, null, null, null, null);
}

const CredentialLoadMode = credentials.LoadMode;

/// The inputs of one `credentials.resolveForProvider` call, with `preferred`
/// as that call acts on it (`credentials.effectivePreferred`).
const CredentialRead = struct {
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
    mode: CredentialLoadMode,
};

/// Whether a launch credential stored in the macOS Keychain is read during
/// startup or left in `StartupState.deferred_credential` for the caller.
const KeychainRead = enum { blocking, deferred };

/// The system and the `FX_DISABLE_KEYCHAIN` value that decide whether the
/// launch can read the macOS Keychain. A test's fake fx login or Google
/// Keychain stands in for it on any system.
const KeychainRule = struct { os_tag: std.Target.Os.Tag, disable_switch: ?[]const u8, custom_fx_home: bool = false };

fn keychainRule() KeychainRule {
    if (comptime builtin.is_test) {
        if (oauth_session.testKeychainInstalled() or google_session.testKeychainInstalled()) {
            return .{ .os_tag = .macos, .disable_switch = null, .custom_fx_home = false };
        }
    }
    return .{
        .os_tag = builtin.target.os.tag,
        .disable_switch = io_mod.getenv("FX_DISABLE_KEYCHAIN"),
        .custom_fx_home = @import("../auth/storage_namespace.zig").isCustomFxHomeStack(),
    };
}

const EnvCredentialPresence = struct {
    gateway_env: bool = false,
    gemini_env: bool = false,
};

/// Reading the macOS Keychain spawns a helper process (`osascript` or
/// `/usr/bin/security`) that dominates launch time, so a lookup is deferred
/// past the first frame whenever the first source its precedence reads lives
/// in the Keychain (AI Gateway fx login and stored key; Google plan login and
/// stored Gemini API key). Lookups where an environment credential wins first
/// (`VERCEL_OIDC_TOKEN`, `AI_GATEWAY_API_KEY`, or `GEMINI_API_KEY` when
/// `.gemini_api_key` is preferred) and file-only providers (Codex, Grok)
/// resolve inline without touching the Keychain.
fn keychainReadDeferrable(
    os_tag: std.Target.Os.Tag,
    disable_switch: ?[]const u8,
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
    env_presence: EnvCredentialPresence,
) bool {
    if (!native_keychain.mayUseKeychainFor(os_tag, disable_switch)) return false;
    const first_source: credentials.Source = switch (provider) {
        .gateway => credentials.effectivePreferred(.gateway, preferred) orelse
            if (env_presence.gateway_env) return false else .fx_login,
        .google => credentials.effectivePreferred(.google, preferred) orelse .google_subscription,
        .codex, .grok, .configured => return false,
    };
    return switch (first_source) {
        .fx_login, .stored_key, .google_subscription => true,
        .gemini_api_key => !env_presence.gemini_env,
        .vercel_oidc_token, .ai_gateway_api_key, .chatgpt_subscription, .grok_subscription, .host_managed, .configured => false,
    };
}

fn envCredentialPresence(secret_store: host.SecretStore) EnvCredentialPresence {
    return .{
        .gateway_env = credentials.sourcePresence(secret_store, .vercel_oidc_token) == .present or
            credentials.sourcePresence(secret_store, .ai_gateway_api_key) == .present,
        .gemini_env = credentials.geminiApiKeyEnvPresent(),
    };
}

fn loadStartupStateFromOwnedWorkspace(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    owned_workspace_root: []u8,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    profile_home: ?[]const u8,
    credential_mode: ?CredentialLoadMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
) !StartupState {
    return loadStartupStateWithKeychainRead(alloc, transport, secret_store, owned_workspace_root, default_model, default_agent_step_limit, auth_mode, profile_home, credential_mode, provider_override, model_override, .blocking, &.{});
}

fn loadStartupStateWithKeychainRead(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    owned_workspace_root: []u8,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    profile_home: ?[]const u8,
    credential_mode: ?CredentialLoadMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
    keychain_read: KeychainRead,
    settings_overrides: []const config_runtime.SettingOverride,
) !StartupState {
    return loadStartupStateWithKeychainReadAndBinding(alloc, transport, secret_store, owned_workspace_root, default_model, default_agent_step_limit, auth_mode, profile_home, credential_mode, provider_override, model_override, keychain_read, settings_overrides, null);
}

fn loadStartupStateWithKeychainReadAndBinding(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    owned_workspace_root: []u8,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    profile_home: ?[]const u8,
    credential_mode: ?CredentialLoadMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
    keychain_read: KeychainRead,
    settings_overrides: []const config_runtime.SettingOverride,
    route_binding: ?*oauth_session.RouteBinding,
) !StartupState {
    var state = StartupState{
        .agent_step_limit = default_agent_step_limit,
        .auth_mode = auth_mode,
    };
    errdefer state.deinit(alloc);

    state.workspace_root = owned_workspace_root;
    debug_trace.configureFromEnv(alloc, state.workspace_root);
    // `--provider` decides the run, so a stale default or FX_PROVIDER it
    // overrides fails nothing, and a refusal names only the flag's provider.
    const default_provider: config_runtime.DefaultProvider = if (provider_override != null) .chosen_by_caller else .resolve;
    var detailed = try config_runtime.loadMergedSettingsDetailedFor(alloc, profile_home orelse io_mod.homeDir(), state.workspace_root, default_provider);
    defer detailed.deinit(alloc);
    if (comptime !experiment_build.included) {
        if (detailed.unsupported_isolation.any()) return error.UnsupportedIsolationSetting;
    }
    // The gateway endpoint setting is read with the other settings, so no
    // later reader of it, such as the footer's credential label, reads disk.
    _ = gateway_endpoint.current();
    // Read before this run's --config values join the settings: they apply
    // to the run alone. A provider that only --config defines has no such
    // model.
    state.durable_provider_model = if (provider_override) |override| durable: {
        const bound = override.bind(detailed.settings.providers orelse .{}) catch break :durable null;
        const selection = config_runtime.selectProviderModel(default_model, &detailed.settings, bound, null) catch break :durable null;
        break :durable try alloc.dupe(u8, selection.model);
    } else null;
    // A provider the settings name with no model, which fx has none of its
    // own for, starts a new session with that provider and no model
    // (`session_codec.no_model`): never with this run's FX_MODEL, and never
    // on another provider (R4.7).
    const seed_provider = detailed.profile_provider orelse .gateway;
    const seed = config_runtime.selectProviderModel(default_model, &detailed.settings, seed_provider, null) catch
        model_provider.ProviderSelection{ .provider = seed_provider, .model = model_provider.no_model };
    state.seed_provider = seed.provider;
    state.seed_model = try alloc.dupe(u8, seed.model);
    const seed_speeds: SeedSpeeds = .{
        .effort = detailed.settings.effort orelse .auto,
        .fast_mode = detailed.settings.fast_mode,
        .fast_mode_source = detailed.sources.fast_mode,
        .fast_mode_model_bound = detailed.settings.fast_mode_model_bound,
        .fast_mode_model_bound_source = detailed.sources.fast_mode_model_bound,
        .ultrafast_mode = detailed.settings.ultrafast_mode orelse false,
    };
    try config_runtime.applySettingOverrides(alloc, &detailed.settings, settings_overrides);
    const settings = &detailed.settings;
    // A malformed process override must never silently fall through to a
    // potentially paid profile preference, or to sending past the providers
    // the person allowed, regardless of credential mode.
    try checkRefusedStartupDiagnostics(detailed.diagnostics);
    // User `settings.json` diagnostics never block startup: valid sibling
    // fields are kept (or defaults are used on whole-file failures) and every
    // warning is carried in `state.config_diagnostics` for startup, status,
    // doctor, and `fx ask` to surface so the user can fix it (User #5).
    // However, when the user explicitly selected a `provider` whose value is
    // invalid, non-string, or missing from `providers`, keep `fx` open for
    // repair while blocking model sends so we never silently switch to
    // `gateway` (`RULES.md` R4.7).
    if (auth_mode == .local) {
        const provider_unoverridden = provider_override == null and config_runtime.providerEnvOverride() == null;
        if (diagnosticsBlockModelRequests(detailed.diagnostics, state.workspace_root, provider_unoverridden)) {
            state.model_requests_blocked = true;
        }
    }

    state.workspace_access = try workspace_access.WorkspaceAccess.init(
        alloc,
        state.workspace_root,
        detailed.additional_directory_sources orelse &.{},
        &.{},
        false,
    );
    // Skill authority checks run across discovery, refresh, and the skill tool,
    // so the profile setting is installed process-wide like the env var.
    try skill_runtime.setConfiguredSymlinkAuthorities(settings.skill_symlink_authorities orelse &.{});
    // The agent's commands start from every surface, so the allowed names are
    // installed process-wide in the same way.
    if (comptime experiment_build.included) {
        try env_secrets.setAllowed(settings.env_allow orelse &.{});
    }

    // A launch --provider override must bind configured provider names against
    // the registry just like the settings and FX_PROVIDER paths do.
    const bound_override = if (provider_override) |override|
        try override.bind(settings.providers orelse .{})
    else
        null;
    const run_model = model_override orelse config_runtime.modelEnvOverride();
    const configured_selection = try config_runtime.selectProviderModel(default_model, settings, bound_override, run_model);
    state.provider = configured_selection.provider;
    state.configured_providers = settings.providers orelse .{};
    settings.providers = null;
    state.configured_model = try alloc.dupe(u8, configured_selection.model);
    state.model_source = if (bound_override) |override|
        detailed.sources.models.get(model_provider.NameKey.fromProvider(override))
    else
        detailed.model_source orelse .compiled_default;
    state.selected_model = try loadInitialModel(alloc, configured_selection.model, null);
    if (hasProcessModelOverride()) state.model_source = .process_override;
    state.config_diagnostics = detailed.diagnostics;
    detailed.diagnostics = &.{};
    state.prompt_history_store_allowed = detailed.prompt_history_store_allowed;
    const preferred_credential = config_runtime.credentialSourceForProvider(settings.*, state.provider);
    state.credential_source_preference = preferred_credential orelse settings.credential_source;
    if (auth_mode == .local and !state.model_requests_blocked) {
        if (credential_mode) |mode| defer_or_resolve: {
            const rule = keychainRule();
            if (keychain_read == .deferred and !rule.custom_fx_home and keychainReadDeferrable(
                rule.os_tag,
                rule.disable_switch,
                state.provider,
                preferred_credential,
                envCredentialPresence(secret_store),
            )) {
                state.deferred_credential = .{
                    .provider = state.provider,
                    .preferred = preferred_credential,
                    .mode = mode,
                };
                break :defer_or_resolve;
            }
            const resolution = if (route_binding) |binding|
                try credentials.resolveForProviderWith(
                    alloc,
                    transport,
                    secret_store,
                    mode,
                    state.provider,
                    preferred_credential,
                    binding,
                )
            else
                try credentials.resolveForProvider(
                    alloc,
                    transport,
                    secret_store,
                    mode,
                    state.provider,
                    preferred_credential,
                );
            state.credential = resolution.credential;
            state.credential_load_failure = resolution.failure;
            state.stored_key_status = resolution.stored_key_status;
            state.fx_login_status = resolution.fx_login_status;
            state.env_preempted_notice = resolution.env_preempted_notice;
            state.credential_read = .{
                .provider = state.provider,
                .preferred = credentials.effectivePreferred(state.provider, preferred_credential),
                .mode = mode,
            };
        }
    }
    try resolveSettings(alloc, &state, &detailed);
    state.settings_models = detailed.settings.models;
    detailed.settings.models = .{};
    state.default_model = default_model;
    state.seed_effort = seed_speeds.effort;
    state.seed_fast_mode = resolveStartupFastMode(state.model_source, seed_speeds.fast_mode, seed_speeds.fast_mode_source, seed_speeds.fast_mode_model_bound, seed_speeds.fast_mode_model_bound_source).enabled;
    state.seed_ultrafast_mode = seed_speeds.ultrafast_mode;

    return state;
}

/// Turns merged settings into the values a run uses, defaults and `FX_*`
/// overrides included. The session and `fx config get` both read settings
/// through it, so the two can't disagree. Call it with `state.agent_step_limit`
/// holding the default and `state.model_source` already set.
/// The settings files' effort and speeds, read before a run's `--config`
/// values join them (`StartupState.seed_effort`).
const SeedSpeeds = struct {
    effort: types.ReasoningEffort,
    fast_mode: ?bool,
    fast_mode_source: config_runtime.ConfigSource,
    fast_mode_model_bound: ?bool,
    fast_mode_model_bound_source: config_runtime.ConfigSource,
    ultrafast_mode: bool,
};

pub fn resolveSettings(alloc: Allocator, state: *StartupState, detailed: *const config_runtime.DetailedSettings) !void {
    const settings = &detailed.settings;
    state.prompt_history_enabled = settings.prompt_history_enabled orelse true;
    state.permission_mode = loadPermissionMode(settings.permission_mode);
    state.yolo_acknowledged = settings.yolo_acknowledged orelse false;
    state.permission_rules = try types.dupePermissionRuleSet(alloc, settings.permission_rules);
    state.agent_step_limit = loadAgentStepLimit(state.agent_step_limit, settings.max_agent_steps);
    state.max_tool_result_bytes = tool_result_limits.resolveMaxToolResultBytes(settings.max_tool_result_bytes, tool_result_limits.default_max_tool_result_bytes);
    state.auto_compact_percent = config_runtime.resolveAutoCompactPercent(settings.auto_compact_percent);
    state.context_limits = config_runtime.resolveContextLimits(settings, &.{});
    state.tool_placement = settings.tool_placement;
    state.context_enabled = settings.context orelse true;
    const fast_mode = resolveStartupFastMode(
        state.model_source,
        settings.fast_mode,
        detailed.sources.fast_mode,
        settings.fast_mode_model_bound,
        detailed.sources.fast_mode_model_bound,
    );
    state.fast_mode = fast_mode.enabled;
    state.fast_mode_model_bound = fast_mode.model_bound;
    state.fast_mode_source = detailed.sources.fast_mode;
    state.configured_ultrafast_mode = settings.ultrafast_mode orelse false;
    state.ultrafast_process_override = detailed.ultrafast_mode_env_override;
    state.ultrafast_mode = state.ultrafast_process_override orelse state.configured_ultrafast_mode;
    state.ultrafast_mode_source = detailed.sources.ultrafast_mode;
    state.slash_menu_categories = settings.slash_menu_categories orelse true;
    state.collapse_tool_calls = settings.collapse_tool_calls orelse false;
    state.auto_upgrade = settings.auto_upgrade orelse true;
    state.rex_resume_rule = settings.rex_resume_rule orelse true;
    state.update_channel = settings.update_channel orelse .stable;
    state.theme = if (settings.theme) |value| try alloc.dupe(u8, value) else null;
    state.theme_setting_source = detailed.sources.theme;
    state.effort = settings.effort orelse .auto;
    state.review_model = try alloc.dupe(u8, settings.review_model orelse "");
    state.first_call_tool_choice = settings.first_call_tool_choice orelse .auto;
    state.provider_strict = settings.provider_strict orelse false;
    if (settings.provider_order) |order| {
        const owned_order = try alloc.alloc([]const u8, order.len);
        var filled: usize = 0;
        errdefer {
            for (owned_order[0..filled]) |slug| alloc.free(@constCast(slug));
            alloc.free(owned_order);
        }
        for (order, 0..) |slug, index| {
            owned_order[index] = try alloc.dupe(u8, slug);
            filled += 1;
        }
        state.provider_order = owned_order;
    }
    state.statusline_context = settings.statusline_context orelse false;
    state.statusline_session = settings.statusline_session orelse false;
    state.statusline_workspace = settings.statusline_workspace orelse false;
    state.session_title_generation = settings.session_titles orelse true;
    state.cache_warming = settings.cache_warming orelse true;
    state.rex_session_rename = settings.rex_session_rename orelse true;
    state.message_background = settings.message_background orelse false;
    if (state.personal_shortcuts) |old| {
        alloc.destroy(old);
        state.personal_shortcuts = null;
    }
    if (settings.shortcuts) |map| {
        const owned = try alloc.create(shortcut_rules.Map);
        owned.* = map.*;
        state.personal_shortcuts = owned;
    }
    const sound_override = env_settings.soundEnvOverride();
    const sound_on_override: ?bool = if (sound_override) |level| level != .off else null;
    const max_override: ?bool = if (sound_override) |level| level == .max else null;
    state.notification_turn_end = sound_on_override orelse settings.notification_turn_end orelse notification_sound.default_enabled;
    if (comptime experiment_build.included) {
        state.workspace_capture = settings.experimental_workspace_capture orelse false;
        state.sandbox_execution = settings.experimental_sandbox_execution orelse false;
        state.monitor = settings.experimental_monitor orelse false;
        state.intercom = settings.experimental_intercom orelse false;
        state.respond_style_short = settings.experimental_respond_style_short orelse false;
        state.sandbox_team = try alloc.dupe(u8, settings.sandbox_team orelse "");
        state.sandbox_project = try alloc.dupe(u8, settings.sandbox_project orelse "");
    } else {
        state.workspace_capture = false;
        state.sandbox_execution = false;
        state.monitor = false;
        state.intercom = false;
        state.respond_style_short = false;
        state.sandbox_team = &.{};
        state.sandbox_project = &.{};
    }
    state.notification_attention_required = sound_on_override orelse settings.notification_attention_required orelse notification_sound.default_enabled;
    state.notification_max = max_override orelse settings.notification_max orelse false;
    state.experimental_hooks = if (comptime experiment_build.included) (settings.experimental_hooks orelse false) else false;
}

const StartupFastMode = struct {
    enabled: bool,
    model_bound: bool,
};

fn resolveStartupFastMode(
    model_source: config_runtime.ModelSource,
    configured_fast_mode: ?bool,
    fast_mode_source: config_runtime.ConfigSource,
    model_bound: ?bool,
    binding_source: config_runtime.ConfigSource,
) StartupFastMode {
    if (configured_fast_mode) |enabled| {
        return .{
            .enabled = enabled,
            .model_bound = enabled and
                model_bound == true and
                model_source == fast_mode_source and
                fast_mode_source == binding_source,
        };
    }
    return .{ .enabled = false, .model_bound = false };
}

const loadPermissionMode = config_runtime.resolvePermissionMode;

/// The permission mode startup would load now, including `FX_PERMISSION_MODE`.
/// Long-running hosts read it when a session starts, so a mode saved by
/// another fx process since startup applies. `home_dir` defaults to `HOME`.
pub fn loadSavedPermissionMode(alloc: Allocator, home_dir: ?[]const u8, workspace_root: []const u8) !PermissionMode {
    var paths = if (home_dir) |home|
        try config_runtime.discoverPathsFromHome(alloc, home, workspace_root)
    else
        try config_runtime.discoverPaths(alloc, workspace_root);
    defer paths.deinit(alloc);
    var settings = try config_runtime.loadStartupStatusSettingsFromPaths(alloc, paths);
    defer settings.deinit(alloc);
    return loadPermissionMode(settings.permission_mode);
}

test "a libfx startup gives a session that saved no model fx's own AI Gateway model" {
    const alloc = std.testing.allocator;
    var state = try loadLibfxStartupState(alloc, "/", "env/model", "fx/default", 10);
    defer state.deinit(alloc);
    try std.testing.expectEqualStrings("fx/default", try state.settingsModelFor(.gateway));
    try std.testing.expectError(error.CodexModelNotSelected, state.settingsModelFor(.codex));
}

test "loadSavedPermissionMode reads the mode saved after startup" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    var env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();
    try std.testing.expectEqual(default_permission_mode, try loadSavedPermissionMode(alloc, null, workspace_root));

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"permission_mode\":\"ask\"}\n");
    try std.testing.expectEqual(PermissionMode.ask, try loadSavedPermissionMode(alloc, null, workspace_root));

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"permission_mode\":\"yolo\"}\n");
    try std.testing.expectEqual(PermissionMode.yolo, try loadSavedPermissionMode(alloc, home_root, workspace_root));
}

test "loadSavedPermissionMode keeps the FX_PERMISSION_MODE override" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"permission_mode\":\"yolo\"}\n");

    var env = try TestEnv.install(alloc, &.{
        .{ .key = "HOME", .value = home_root },
        .{ .key = "FX_PERMISSION_MODE", .value = "ask" },
    });
    defer env.deinit();
    try std.testing.expectEqual(PermissionMode.ask, try loadSavedPermissionMode(alloc, null, home_root));
}

fn loadAgentStepLimit(fallback: usize, configured: ?usize) usize {
    return config_runtime.resolveMaxAgentSteps(configured, fallback);
}

fn initialModelId(default_model: []const u8, configured: ?[]const u8) []const u8 {
    return config_runtime.modelEnvOverride() orelse configured orelse default_model;
}

test "loadStartupState starts Codex from FX_PROVIDER and FX_MODEL without a saved model" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var env = try TestEnv.install(std.testing.allocator, &.{
        .{ .key = "HOME", .value = home_root },
        .{ .key = "FX_PROVIDER", .value = "codex" },
        .{ .key = "FX_MODEL", .value = "  gpt-env  " },
    });
    defer env.deinit();

    var state = try loadStartupStateForWorkspace(std.testing.allocator, workspace_root, "default/model", 25);
    defer state.deinit(std.testing.allocator);
    try std.testing.expectEqual(model_provider.ProviderId.codex, state.provider);
    try std.testing.expectEqualStrings("gpt-env", state.selected_model);
    try std.testing.expectEqualStrings("gpt-env", state.configured_model);
    try std.testing.expectEqual(config_runtime.ModelSource.process_override, state.model_source);

    // A blank FX_MODEL is no model at all, so the setup error still surfaces.
    var blank_env = try TestEnv.install(std.testing.allocator, &.{
        .{ .key = "HOME", .value = home_root },
        .{ .key = "FX_PROVIDER", .value = "codex" },
        .{ .key = "FX_MODEL", .value = " \t " },
    });
    defer blank_env.deinit();
    try std.testing.expectError(
        error.CodexModelNotSelected,
        loadStartupStateForWorkspace(std.testing.allocator, workspace_root, "default/model", 25),
    );
}

test "loadStartupState seeds a provider without a saved model from the launch --model" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    var env = try TestEnv.install(alloc, &.{
        .{ .key = "HOME", .value = home_root },
        .{ .key = "FX_MODEL", .value = "gpt-env" },
    });
    defer env.deinit();

    // fx --provider codex --model gpt-flag from a Gateway-only profile: the
    // flag outranks FX_MODEL as the seeded preference; callers apply it last.
    var state = try loadStartupStateFromOwnedWorkspace(
        alloc,
        oauth_transport.unavailable_provider,
        host.unavailable_secret_store,
        try alloc.dupe(u8, workspace_root),
        "default/model",
        25,
        .local,
        null,
        null,
        .codex,
        "gpt-flag",
    );
    defer state.deinit(alloc);
    try std.testing.expectEqual(model_provider.ProviderId.codex, state.provider);
    try std.testing.expectEqualStrings("gpt-flag", state.configured_model);
}

test "loadStartupStatus reports where the selected model came from" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);

    {
        var env = try TestEnv.install(alloc, &.{
            .{ .key = "HOME", .value = home_root },
            .{ .key = "FX_PROVIDER", .value = "codex" },
            .{ .key = "FX_MODEL", .value = "gpt-env" },
        });
        defer env.deinit();
        var status = try loadStartupStatusWithAuthMode(alloc, host.unavailable_secret_store, "default/model", 25, .host_managed);
        defer status.deinit(alloc);
        try std.testing.expectEqual(model_provider.ProviderId.codex, status.provider);
        try std.testing.expectEqualStrings("gpt-env", status.selected_model);
        try std.testing.expectEqual(ModelOrigin.env, status.model_origin);
    }
    {
        var env = try TestEnv.install(alloc, &.{
            .{ .key = "HOME", .value = home_root },
            .{ .key = "FX_PROVIDER", .value = "codex" },
        });
        defer env.deinit();
        try std.testing.expectError(
            error.CodexModelNotSelected,
            loadStartupStatusWithAuthMode(alloc, host.unavailable_secret_store, "default/model", 25, .host_managed),
        );
    }
    {
        var env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home_root }});
        defer env.deinit();
        var status = try loadStartupStatusWithAuthMode(alloc, host.unavailable_secret_store, "default/model", 25, .host_managed);
        defer status.deinit(alloc);
        try std.testing.expectEqualStrings("default/model", status.selected_model);
        try std.testing.expectEqual(ModelOrigin.default, status.model_origin);
    }
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"provider\":\"codex\",\"models\":{\"codex\":\"gpt-saved\"}}\n");
    {
        var env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home_root }});
        defer env.deinit();
        var status = try loadStartupStatusWithAuthMode(alloc, host.unavailable_secret_store, "default/model", 25, .host_managed);
        defer status.deinit(alloc);
        try std.testing.expectEqualStrings("gpt-saved", status.selected_model);
        try std.testing.expectEqual(ModelOrigin.settings, status.model_origin);
    }
}

fn loadInitialModel(alloc: Allocator, default_model: []const u8, configured: ?[]const u8) ![]u8 {
    return alloc.dupe(u8, initialModelId(default_model, configured));
}

fn hasProcessModelOverride() bool {
    return config_runtime.modelEnvOverride() != null;
}

fn loadStartupStatusModel(alloc: Allocator, default_model: []const u8, configured: ?[]const u8) !StartupStatusModel {
    const owned = try alloc.dupe(u8, initialModelId(default_model, configured));
    return .{ .value = owned, .owned = owned };
}

pub fn credentialOnboardingDisabled() bool {
    return env_settings.testSwitchOn(io_mod.getenv("FX_TEST_SKIP_ONBOARDING"));
}

const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

const TestEnv = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, entries: []const EnvEntry) !*TestEnv {
        const self = try alloc.create(TestEnv);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        for (entries) |entry| {
            try self.map.put(entry.key, entry.value);
        }

        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestEnv) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

test "permission mode parser accepts known modes" {
    try std.testing.expectEqual(PermissionMode.ask, config_runtime.parsePermissionMode("ask").?);
    try std.testing.expectEqual(PermissionMode.auto, config_runtime.parsePermissionMode("auto").?);
    try std.testing.expectEqual(PermissionMode.yolo, config_runtime.parsePermissionMode("yolo").?);
    try std.testing.expect(config_runtime.parsePermissionMode("weird") == null);
}

test "permission mode loader defaults to auto" {
    var env = try TestEnv.install(std.testing.allocator, &.{});
    defer env.deinit();

    try std.testing.expectEqual(PermissionMode.auto, loadPermissionMode(null));
    try std.testing.expectEqual(PermissionMode.ask, loadPermissionMode(.ask));
}

test "permission mode environment accepts yolo without changing fallback" {
    var env = try TestEnv.install(std.testing.allocator, &.{
        .{ .key = "FX_PERMISSION_MODE", .value = "yolo" },
    });
    defer env.deinit();

    try std.testing.expectEqual(PermissionMode.yolo, loadPermissionMode(.ask));
}

test "agent step limit loader distinguishes missing and explicit zero" {
    var env = try TestEnv.install(std.testing.allocator, &.{});
    defer env.deinit();

    try std.testing.expectEqual(agent_steps.default_max_agent_steps, loadAgentStepLimit(agent_steps.default_max_agent_steps, null));
    try std.testing.expectEqual(@as(usize, 0), loadAgentStepLimit(agent_steps.default_max_agent_steps, 0));
    try std.testing.expectEqual(@as(usize, 50), loadAgentStepLimit(agent_steps.default_max_agent_steps, 50));
}

test "startup credential modes select a refresh policy, never a narrower source set" {
    const modes = @typeInfo(CredentialLoadMode).@"enum".field_names;
    try std.testing.expectEqual(@as(usize, 2), modes.len);
    try std.testing.expectEqualStrings("stored", modes[0]);
    try std.testing.expectEqualStrings("refresh_if_needed", modes[1]);
}

test "loadStartupState applies core env overrides" {
    var env = try TestEnv.install(std.testing.allocator, &.{
        .{ .key = "FX_MODEL", .value = "  env-model  " },
        .{ .key = "AI_GATEWAY_API_KEY", .value = "gateway-key" },
        .{ .key = "FX_PERMISSION_MODE", .value = "auto" },
        .{ .key = "FX_MAX_AGENT_STEPS", .value = "37" },
    });
    defer env.deinit();

    var state = try loadStartupState(
        std.testing.allocator,
        oauth_transport.unavailable_provider,
        host.unavailable_secret_store,
        "default-model",
        12,
    );
    defer state.deinit(std.testing.allocator);

    try std.testing.expect(state.workspace_root.len > 0);
    try std.testing.expectEqualStrings("env-model", state.selected_model);
    try std.testing.expectEqualStrings("default-model", state.configured_model);
    try std.testing.expectEqual(config_runtime.ModelSource.process_override, state.model_source);
    try std.testing.expect(!state.fast_mode);
    try std.testing.expectEqualStrings("gateway-key", state.apiKey().?);
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, state.credential.?.source);
    try std.testing.expectEqual(PermissionMode.auto, state.permission_mode);
    try std.testing.expectEqual(@as(usize, 37), state.agent_step_limit);
}

test "ultrafast startup separates profile preferences from process overrides" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "profile-off");
    try tmp.dir.createDirPath(io_mod.getIo(), "profile-on");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const profile_off_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "profile-off");
    defer alloc.free(profile_off_root);
    const profile_on_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "profile-on");
    defer alloc.free(profile_on_root);
    const settings = try alloc.print(
        "{{\"workspaces\":{{\"{s}\":{{\"ultrafast_mode\":false}},\"{s}\":{{\"ultrafast_mode\":true}}}}}}\n",
        .{ profile_off_root, profile_on_root },
    );
    defer alloc.free(settings);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", settings);

    const env = try TestEnv.install(alloc, &.{
        .{ .key = "HOME", .value = home_root },
        .{ .key = "FX_ULTRAFAST", .value = "1" },
    });
    defer env.deinit();
    var profile_off_env_on = try loadStartupStateForWorkspace(alloc, profile_off_root, "default/model", 25);
    defer profile_off_env_on.deinit(alloc);
    try std.testing.expect(!profile_off_env_on.configured_ultrafast_mode);
    try std.testing.expect(profile_off_env_on.ultrafast_mode);
    try std.testing.expectEqual(@as(?bool, true), profile_off_env_on.ultrafast_process_override);

    try env.map.put("FX_ULTRAFAST", "0");
    var profile_on_env_off = try loadStartupStateForWorkspace(alloc, profile_on_root, "default/model", 25);
    defer profile_on_env_off.deinit(alloc);
    try std.testing.expect(profile_on_env_off.configured_ultrafast_mode);
    try std.testing.expect(!profile_on_env_off.ultrafast_mode);
    try std.testing.expectEqual(@as(?bool, false), profile_on_env_off.ultrafast_process_override);

    try env.map.put("FX_ULTRAFAST", "paid");
    try std.testing.expectError(
        error.InvalidUltrafastOverride,
        loadStartupStateForWorkspace(alloc, profile_on_root, "default/model", 25),
    );
}

test "startup refuses an FX_PROVIDER_ORDER, FX_PROVIDER_STRICT, FX_REVIEW_MODEL, FX_PERMISSION_MODE, FX_MAX_AGENT_STEPS or FX_AUTO_COMPACT_PERCENT value fx cannot use" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();

    const cases = [_]struct { key: []const u8, value: []const u8, err: anyerror }{
        // One slug more than a settings file or --provider-order takes.
        .{ .key = "FX_PROVIDER_ORDER", .value = "a,b,c,d,e,f,g,h,i", .err = error.InvalidProviderOrderOverride },
        .{ .key = "FX_PROVIDER_ORDER", .value = "Bad Slug", .err = error.InvalidProviderOrderOverride },
        .{ .key = "FX_PROVIDER_STRICT", .value = "maybe", .err = error.InvalidProviderStrictOverride },
        // Commas with no slug name no list, which provider_strict would send unrestricted.
        .{ .key = "FX_PROVIDER_ORDER", .value = ",", .err = error.InvalidProviderOrderOverride },
        .{ .key = "FX_PROVIDER_ORDER", .value = " , , ", .err = error.InvalidProviderOrderOverride },
        .{ .key = "FX_REVIEW_MODEL", .value = "bad\x07model", .err = error.InvalidReviewModelOverride },
        .{ .key = "FX_PERMISSION_MODE", .value = "ful-access", .err = error.InvalidPermissionModeOverride },
        // A step limit or compaction percent fx cannot read never falls back
        // to the saved one or the default without a word.
        .{ .key = "FX_MAX_AGENT_STEPS", .value = "many", .err = error.InvalidMaxAgentStepsOverride },
        .{ .key = "FX_MAX_AGENT_STEPS", .value = "-3", .err = error.InvalidMaxAgentStepsOverride },
        .{ .key = "FX_AUTO_COMPACT_PERCENT", .value = "5", .err = error.InvalidAutoCompactPercentOverride },
        .{ .key = "FX_AUTO_COMPACT_PERCENT", .value = "half", .err = error.InvalidAutoCompactPercentOverride },
    };
    for (cases) |case| {
        try env.map.put(case.key, case.value);
        try std.testing.expectError(case.err, loadStartupStateForWorkspace(alloc, workspace_root, "default/model", 25));
        _ = env.map.swapRemove(case.key);
    }

    // The values each accepts still apply.
    try env.map.put("FX_PROVIDER_ORDER", "azure,anthropic");
    try env.map.put("FX_PROVIDER_STRICT", "yes");
    var state = try loadStartupStateForWorkspace(alloc, workspace_root, "default/model", 25);
    defer state.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), state.provider_order.len);
    try std.testing.expect(state.provider_strict);
}

test "a launch --effort marks the first turn's check, also when it equals the saved effort" {
    const xhigh = types.ReasoningEffort.literal("xhigh");
    var other = StartupState{ .agent_step_limit = 0, .effort = .literal("low") };
    other.applyLaunchTurnOverrides(xhigh, null, null);
    try std.testing.expectEqual(xhigh, other.effort);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .literal("low")), other.effort_if_unlisted);

    var same = StartupState{ .agent_step_limit = 0, .effort = xhigh };
    same.applyLaunchTurnOverrides(xhigh, null, null);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, xhigh), same.effort_if_unlisted);

    var none = StartupState{ .agent_step_limit = 0, .effort = xhigh };
    none.applyLaunchTurnOverrides(null, null, null);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), none.effort_if_unlisted);

    // Every model takes the default effort, so its first turn waits for no
    // catalog to check it.
    var default = StartupState{ .agent_step_limit = 0, .effort = xhigh };
    default.applyLaunchTurnOverrides(.auto, null, null);
    try std.testing.expectEqual(types.ReasoningEffort.auto, default.effort);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), default.effort_if_unlisted);
}

test "the start model's speed rule never turns fast and ultrafast both on, and matches a fresh launch" {
    const token_pass = @import("../gateway/token_pass.zig");
    // The two speed flags as `fx`'s parser sets them (`cli_surface.zig`):
    // `--fast` also sets `--no-ultrafast`, and `--ultrafast` also sets `--no-fast`.
    const Flag = struct { name: []const u8, fast: ?bool, ultrafast: ?bool };
    const flags = [_]Flag{
        .{ .name = "no flag", .fast = null, .ultrafast = null },
        .{ .name = "--fast", .fast = true, .ultrafast = false },
        .{ .name = "--no-fast", .fast = false, .ultrafast = null },
        .{ .name = "--ultrafast", .fast = false, .ultrafast = true },
        .{ .name = "--no-ultrafast", .fast = null, .ultrafast = false },
    };
    for ([_]bool{ false, true }) |settings_fast| for ([_]bool{ false, true }) |settings_ultrafast| for ([_]?bool{ null, true, false }) |env_ultrafast| for (flags) |flag| for ([_]bool{ false, true }) |has_pass| {
        // A fresh launch: the speeds startup loads, then the launch's flags.
        var fresh = StartupState{
            .agent_step_limit = 0,
            .fast_mode = settings_fast,
            .configured_ultrafast_mode = settings_ultrafast,
            .ultrafast_process_override = env_ultrafast,
            .ultrafast_mode = env_ultrafast orelse settings_ultrafast,
        };
        fresh.applyLaunchTurnOverrides(null, flag.fast, flag.ultrafast);
        // On the Token Pass default, Token Pass turns off each speed that no
        // flag set: a copy of the step `fx ask` takes (`cli_ask.zig`).
        var want: token_pass.Speeds = .{ .fast_mode = fresh.fast_mode, .ultrafast_mode = fresh.ultrafast_mode };
        if (has_pass) {
            if (flag.fast == null) want.fast_mode = false;
            if (flag.ultrafast == null) want.ultrafast_mode = false;
        }
        const got = token_pass.runSpeeds(.{
            .settings = .{ .fast_mode = settings_fast, .ultrafast_mode = env_ultrafast orelse settings_ultrafast },
            .fast_flag = flag.fast,
            .ultrafast_flag = flag.ultrafast,
        }, has_pass);
        errdefer std.debug.print("settings fast={} ultrafast={} FX_ULTRAFAST={?} {s} has_pass={}: got fast={} ultrafast={}\n", .{ settings_fast, settings_ultrafast, env_ultrafast, flag.name, has_pass, got.fast_mode, got.ultrafast_mode });
        try std.testing.expect(!(got.fast_mode and got.ultrafast_mode));
        try std.testing.expectEqual(want, got);
    };
}

test "host-managed startup skips every local credential source" {
    var env = try TestEnv.install(std.testing.allocator, &.{
        .{ .key = "AI_GATEWAY_API_KEY", .value = "must-not-load" },
    });
    defer env.deinit();

    var state = try loadStartupStateWithAuthMode(
        std.testing.allocator,
        oauth_transport.unavailable_provider,
        host.unavailable_secret_store,
        "default-model",
        12,
        .host_managed,
    );
    defer state.deinit(std.testing.allocator);

    try std.testing.expectEqual(credentials.AuthMode.host_managed, state.auth_mode);
    try std.testing.expect(state.credential == null);
    try std.testing.expect(state.apiKey() == null);
    try std.testing.expectEqual(credentials.CatalogAccess.host_managed, state.modelCatalogAccess());
}

test "loadStartupState defaults fast mode off and requires bound explicit preferences" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "absent");
    try tmp.dir.createDirPath(io_mod.getIo(), "configured");
    try tmp.dir.createDirPath(io_mod.getIo(), "disabled");
    try tmp.dir.createDirPath(io_mod.getIo(), "legacy-fast");
    try tmp.dir.createDirPath(io_mod.getIo(), "bound-fast");
    try tmp.dir.createDirPath(io_mod.getIo(), "codex");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const absent_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "absent");
    defer std.testing.allocator.free(absent_root);
    const configured_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "configured");
    defer std.testing.allocator.free(configured_root);
    const disabled_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "disabled");
    defer std.testing.allocator.free(disabled_root);
    const legacy_fast_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "legacy-fast");
    defer std.testing.allocator.free(legacy_fast_root);
    const bound_fast_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "bound-fast");
    defer std.testing.allocator.free(bound_fast_root);
    const codex_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "codex");
    defer std.testing.allocator.free(codex_root);

    const fixture = try std.testing.allocator.print(
        "{{\"workspaces\":{{\"{s}\":{{\"model\":\"openai/gpt-5\"}},\"{s}\":{{\"fast_mode\":false}},\"{s}\":{{\"model\":\"zai/glm-5.3\",\"fast_mode\":true}},\"{s}\":{{\"model\":\"provider/fast-toggle\",\"fast_mode\":true,\"fast_mode_model_bound\":true}},\"{s}\":{{\"provider\":\"codex\",\"codex_model\":\"gpt-5.4-mini\"}}}}}}\n",
        .{ configured_root, disabled_root, legacy_fast_root, bound_fast_root, codex_root },
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);

    var env = try TestEnv.install(std.testing.allocator, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();

    var absent = try loadStartupStateForWorkspace(std.testing.allocator, absent_root, "zai/glm-5.2", 25);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("zai/glm-5.2", absent.selected_model);
    try std.testing.expectEqualStrings("zai/glm-5.2", absent.configured_model);
    try std.testing.expect(!absent.fast_mode);
    try std.testing.expect(!absent.fast_mode_model_bound);

    var configured = try loadStartupStateForWorkspace(std.testing.allocator, configured_root, "zai/glm-5.2", 25);
    defer configured.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("openai/gpt-5", configured.selected_model);
    try std.testing.expectEqualStrings("openai/gpt-5", configured.configured_model);
    try std.testing.expect(!configured.fast_mode);
    try std.testing.expect(!configured.fast_mode_model_bound);

    var disabled = try loadStartupStateForWorkspace(std.testing.allocator, disabled_root, "zai/glm-5.2", 25);
    defer disabled.deinit(std.testing.allocator);
    try std.testing.expect(!disabled.fast_mode);
    try std.testing.expect(!disabled.fast_mode_model_bound);

    var legacy_fast = try loadStartupStateForWorkspace(std.testing.allocator, legacy_fast_root, "zai/glm-5.2", 25);
    defer legacy_fast.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("zai/glm-5.3", legacy_fast.selected_model);
    try std.testing.expect(legacy_fast.fast_mode);
    try std.testing.expect(!legacy_fast.fast_mode_model_bound);

    var bound_fast = try loadStartupStateForWorkspace(std.testing.allocator, bound_fast_root, "zai/glm-5.2", 25);
    defer bound_fast.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("provider/fast-toggle", bound_fast.selected_model);
    try std.testing.expect(bound_fast.fast_mode);
    try std.testing.expect(bound_fast.fast_mode_model_bound);

    var codex = try loadStartupStateForWorkspace(std.testing.allocator, codex_root, "zai/glm-5.2", 25);
    defer codex.deinit(std.testing.allocator);
    try std.testing.expectEqual(model_provider.ProviderId.codex, codex.provider);
    try std.testing.expectEqualStrings("gpt-5.4-mini", codex.selected_model);
    try std.testing.expect(!codex.fast_mode);
}

test "loadStartupState resolves slash menu categories default and explicit false" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var env = try TestEnv.install(std.testing.allocator, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();

    var initial = try loadStartupStateForWorkspace(std.testing.allocator, workspace_root, "default-model", 25);
    defer initial.deinit(std.testing.allocator);
    try std.testing.expect(initial.slash_menu_categories);

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"slash_menu_categories\":false}\n");
    var hidden = try loadStartupStateForWorkspace(std.testing.allocator, workspace_root, "default-model", 25);
    defer hidden.deinit(std.testing.allocator);
    try std.testing.expect(!hidden.slash_menu_categories);
}

test "loadStartupState resolves experimental.respond_style_short off by default and on from the profile only" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var env = try TestEnv.install(std.testing.allocator, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();

    var initial = try loadStartupStateForWorkspace(std.testing.allocator, workspace_root, "default-model", 25);
    defer initial.deinit(std.testing.allocator);
    try std.testing.expect(!initial.respond_style_short);

    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"experimental\":{\"respond_style_short\":true}}\n");
    var project = try loadStartupStateForWorkspace(std.testing.allocator, workspace_root, "default-model", 25);
    defer project.deinit(std.testing.allocator);
    try std.testing.expect(!project.respond_style_short);

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"experimental\":{\"respond_style_short\":true}}\n");
    var on = try loadStartupStateForWorkspace(std.testing.allocator, workspace_root, "default-model", 25);
    defer on.deinit(std.testing.allocator);
    try std.testing.expect(on.respond_style_short);
}

test "loadStartupState resolves max_agent_steps default zero and positive values" {
    var env = try TestEnv.install(std.testing.allocator, &.{});
    defer env.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "absent");
    try tmp.dir.createDirPath(io_mod.getIo(), "zero");
    try tmp.dir.createDirPath(io_mod.getIo(), "positive");
    try writeFixtureFile(tmp.dir, "zero/.fx.json", "{\"max_agent_steps\":0}");
    try writeFixtureFile(tmp.dir, "positive/.fx.json", "{\"max_agent_steps\":50}");

    const absent_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "absent");
    defer std.testing.allocator.free(absent_root);
    const zero_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "zero");
    defer std.testing.allocator.free(zero_root);
    const positive_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "positive");
    defer std.testing.allocator.free(positive_root);

    var absent = try loadStartupStateForWorkspace(std.testing.allocator, absent_root, "default-model", agent_steps.default_max_agent_steps);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expectEqual(agent_steps.default_max_agent_steps, absent.agent_step_limit);

    var zero = try loadStartupStateForWorkspace(std.testing.allocator, zero_root, "default-model", agent_steps.default_max_agent_steps);
    defer zero.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), zero.agent_step_limit);

    var positive = try loadStartupStateForWorkspace(std.testing.allocator, positive_root, "default-model", agent_steps.default_max_agent_steps);
    defer positive.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 50), positive.agent_step_limit);
}

test "loadStartupState resolves max_tool_result_bytes default and explicit values" {
    var env = try TestEnv.install(std.testing.allocator, &.{});
    defer env.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "absent");
    try tmp.dir.createDirPath(io_mod.getIo(), "explicit");
    try writeFixtureFile(tmp.dir, "explicit/.fx.json", "{\"max_tool_result_bytes\":131072}");

    const absent_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "absent");
    defer std.testing.allocator.free(absent_root);
    const explicit_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "explicit");
    defer std.testing.allocator.free(explicit_root);

    var absent = try loadStartupStateForWorkspace(std.testing.allocator, absent_root, "default-model", 25);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expectEqual(tool_result_limits.default_max_tool_result_bytes, absent.max_tool_result_bytes);

    var explicit = try loadStartupStateForWorkspace(std.testing.allocator, explicit_root, "default-model", 25);
    defer explicit.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 131072), explicit.max_tool_result_bytes);
}

test "loadStartupState falls back to auto for invalid first_call_tool_choice" {
    var env = try TestEnv.install(std.testing.allocator, &.{});
    defer env.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"first_call_tool_choice\":\"required\"}");

    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var state = try loadStartupStateForWorkspace(std.testing.allocator, workspace_root, "default-model", 25);
    defer state.deinit(std.testing.allocator);

    try std.testing.expectEqual(types.ToolChoice.auto, state.first_call_tool_choice);
}

test "loadStartupState diagnoses the retired fuzzy skill setting" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"skill_match_fuzzy\":true}");

    var env = try TestEnv.install(std.testing.allocator, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();

    var state = try loadStartupStateForWorkspace(std.testing.allocator, workspace_root, "default-model", 25);
    defer state.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), state.config_diagnostics.len);
    try std.testing.expectEqual(config_runtime.ConfigDiagnosticCause.retired_skill_match_fuzzy, state.config_diagnostics[0].cause);
}

test "credential onboarding can be skipped independently from Keychain" {
    var env = try TestEnv.install(std.testing.allocator, &.{
        .{ .key = "FX_TEST_SKIP_ONBOARDING", .value = "1" },
        .{ .key = "FX_DISABLE_KEYCHAIN", .value = "1" },
    });
    defer env.deinit();

    const onboarding_skipped = credentialOnboardingDisabled();
    try std.testing.expect(onboarding_skipped);
}

test "only a Keychain-backed credential is deferred past the first frame" {
    const none: EnvCredentialPresence = .{};
    const gw_env: EnvCredentialPresence = .{ .gateway_env = true };
    const gemini_env: EnvCredentialPresence = .{ .gemini_env = true };

    // Gateway: Keychain-backed sources defer; env winners do not.
    try std.testing.expect(keychainReadDeferrable(.macos, null, .gateway, .fx_login, none));
    try std.testing.expect(keychainReadDeferrable(.macos, "0", .gateway, .stored_key, gw_env));
    try std.testing.expect(keychainReadDeferrable(.macos, null, .gateway, null, none));
    try std.testing.expect(keychainReadDeferrable(.macos, null, .gateway, null, gemini_env));
    // An environment credential wins automatic Gateway precedence without the Keychain.
    try std.testing.expect(!keychainReadDeferrable(.macos, null, .gateway, null, gw_env));
    try std.testing.expect(!keychainReadDeferrable(.macos, null, .gateway, .ai_gateway_api_key, none));
    try std.testing.expect(!keychainReadDeferrable(.macos, null, .gateway, .vercel_oidc_token, none));
    try std.testing.expect(!keychainReadDeferrable(.macos, "1", .gateway, .fx_login, none));
    try std.testing.expect(!keychainReadDeferrable(.macos, "true", .gateway, .fx_login, none));
    try std.testing.expect(!keychainReadDeferrable(.linux, null, .gateway, .fx_login, none));

    // File-only and custom providers never defer.
    try std.testing.expect(!keychainReadDeferrable(.macos, null, .codex, .fx_login, none));
    try std.testing.expect(!keychainReadDeferrable(.macos, null, .codex, null, none));
    try std.testing.expect(!keychainReadDeferrable(.macos, null, .grok, null, none));
    try std.testing.expect(!keychainReadDeferrable(.macos, null, .{ .configured = .{ .len = 0 } }, null, none));
}

test "Google Keychain credentials defer past the first frame on macOS when Keychain is enabled" {
    const none: EnvCredentialPresence = .{};
    const gw_env: EnvCredentialPresence = .{ .gateway_env = true };
    const gemini_env: EnvCredentialPresence = .{ .gemini_env = true };
    const both_env: EnvCredentialPresence = .{ .gateway_env = true, .gemini_env = true };

    // Automatic Google precedence reads google_subscription (Keychain) before gemini_api_key,
    // even when GEMINI_API_KEY is set.
    try std.testing.expect(keychainReadDeferrable(.macos, null, .google, null, none));
    try std.testing.expect(keychainReadDeferrable(.macos, "0", .google, null, gemini_env));
    try std.testing.expect(keychainReadDeferrable(.macos, null, .google, null, both_env));
    // Non-Google preferences read as none for Google (same automatic precedence).
    for ([_]credentials.Source{ .fx_login, .stored_key, .chatgpt_subscription, .grok_subscription, .host_managed }) |source| {
        try std.testing.expect(keychainReadDeferrable(.macos, null, .google, source, none));
        try std.testing.expect(keychainReadDeferrable(.macos, null, .google, source, gemini_env));
    }

    // Explicit google_subscription always reads Keychain first.
    try std.testing.expect(keychainReadDeferrable(.macos, null, .google, .google_subscription, none));
    try std.testing.expect(keychainReadDeferrable(.macos, null, .google, .google_subscription, gemini_env));

    // Explicit gemini_api_key checks GEMINI_API_KEY env first; defers only when env is unset.
    try std.testing.expect(keychainReadDeferrable(.macos, null, .google, .gemini_api_key, none));
    try std.testing.expect(keychainReadDeferrable(.macos, null, .google, .gemini_api_key, gw_env));
    try std.testing.expect(!keychainReadDeferrable(.macos, null, .google, .gemini_api_key, gemini_env));
    try std.testing.expect(!keychainReadDeferrable(.macos, null, .google, .gemini_api_key, both_env));

    // Disabled switch or non-macOS never defers.
    try std.testing.expect(!keychainReadDeferrable(.macos, "1", .google, null, none));
    try std.testing.expect(!keychainReadDeferrable(.macos, "true", .google, .google_subscription, none));
    try std.testing.expect(!keychainReadDeferrable(.macos, "1", .google, .gemini_api_key, none));
    try std.testing.expect(!keychainReadDeferrable(.linux, null, .google, null, none));
    try std.testing.expect(!keychainReadDeferrable(.linux, null, .google, .google_subscription, none));
    try std.testing.expect(!keychainReadDeferrable(.linux, null, .google, .gemini_api_key, none));
}

test "a preference the Gateway reads as none defers the Keychain read as no preference does" {
    for ([_]credentials.Source{ .chatgpt_subscription, .grok_subscription, .gemini_api_key, .google_subscription }) |source| {
        try std.testing.expect(keychainReadDeferrable(.macos, null, .gateway, source, .{}));
        // An environment credential still wins automatic precedence.
        try std.testing.expect(!keychainReadDeferrable(.macos, null, .gateway, source, .{ .gateway_env = true }));
    }
}

test "a preference the Gateway reads as none leaves the model catalog's access automatic" {
    const alloc = std.testing.allocator;
    var state: StartupState = .{
        .agent_step_limit = 1,
        .provider = .gateway,
        .credential = .{
            .token = try alloc.dupe(u8, "startup-token"),
            .source = .fx_login,
            .team_id = try alloc.dupe(u8, "team_fixture"),
        },
        .credential_source_preference = .chatgpt_subscription,
    };
    defer state.deinit(alloc);
    // An automatic sign-in that the catalog refuses falls back to the public
    // catalog; only a chosen one does not.
    try std.testing.expect(state.modelCatalogAccess().publicFallbackAfterRejection() != null);

    state.credential_source_preference = .fx_login;
    try std.testing.expect(state.modelCatalogAccess().publicFallbackAfterRejection() == null);
}

test "interactive launch leaves a Keychain credential unresolved for the caller" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"credential_source\":\"fx_login\"}");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    // Test builds keep oauth_session on the profile file and use unavailable_secret_store,
    // so clearing FX_DISABLE_KEYCHAIN exercises the deferral gate without reaching Keychain.
    var env = try TestEnv.install(alloc, &.{
        .{ .key = "HOME", .value = home_root },
        .{ .key = "FX_PROVIDER", .value = "" },
        .{ .key = "FX_DISABLE_KEYCHAIN", .value = "" },
    });
    defer env.deinit();

    for ([_]KeychainRead{ .blocking, .deferred }) |keychain_read| {
        var state = try loadStartupStateWithKeychainRead(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, try alloc.dupe(u8, workspace_root), "default/model", 25, .local, null, .stored, null, null, keychain_read, &.{});
        defer state.deinit(alloc);
        try std.testing.expect(state.credential == null);
        if (keychain_read == .deferred and builtin.target.os.tag == .macos) {
            const request = state.deferred_credential orelse return error.TestExpectedDeferredCredential;
            try std.testing.expectEqual(model_provider.ProviderId.gateway, request.provider);
            try std.testing.expectEqual(@as(?credentials.Source, .fx_login), request.preferred);
            try std.testing.expectEqual(credentials.FxLoginReadStatus.not_attempted, state.fx_login_status);
        } else {
            // Test builds keep the fx login in the profile, where it is absent.
            try std.testing.expect(state.deferred_credential == null);
            try std.testing.expectEqual(credentials.FxLoginReadStatus.absent, state.fx_login_status);
        }
    }

    var disabled_env = try TestEnv.install(alloc, &.{
        .{ .key = "HOME", .value = home_root },
        .{ .key = "FX_PROVIDER", .value = "" },
        .{ .key = "FX_DISABLE_KEYCHAIN", .value = "1" },
    });
    defer disabled_env.deinit();
    var state = try loadStartupStateWithKeychainRead(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, try alloc.dupe(u8, workspace_root), "default/model", 25, .local, null, .stored, null, null, .deferred, &.{});
    defer state.deinit(alloc);
    try std.testing.expect(state.deferred_credential == null);
    try std.testing.expectEqual(credentials.FxLoginReadStatus.absent, state.fx_login_status);
}

test "a run that reads its credential beside its start leaves a Keychain fx login to that read" {
    const alloc = std.testing.allocator;
    var home: @import("../auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    var keychain: oauth_session.FakeOAuthKeychain = .{ .alloc = alloc };
    defer keychain.deinit();
    keychain.install();
    try oauth_session.seedLoginForTest(alloc, &keychain, oauth_session.test_keychain_login_json);
    defer oauth_session.FakeOAuthKeychain.uninstall();

    var state = try loadStartupStateWithKeychainRead(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, try io_mod.realpathAlloc(alloc, home.home), "default/model", 25, .local, null, .refresh_if_needed, null, null, .deferred, &.{});
    defer state.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), keychain.load_calls);
    try std.testing.expect(state.credential == null);
    try std.testing.expect(state.credential_read == null);
    const request = state.deferred_credential orelse return error.TestExpectedDeferredCredential;
    try std.testing.expect(request.answers(.gateway, null, .refresh_if_needed));

    // Startup that reads at once reads the Keychain once, as before.
    var blocking = try loadStartupStateWithKeychainRead(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, try io_mod.realpathAlloc(alloc, home.home), "default/model", 25, .local, null, .refresh_if_needed, null, null, .blocking, &.{});
    defer blocking.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), keychain.load_calls);
    try std.testing.expect(blocking.deferred_credential == null);
    try std.testing.expectEqualStrings("keychain-access", blocking.credential.?.token);
}

test "interactive Google launch leaves a Keychain credential unresolved for the caller" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"experimental\":{\"google\":true},\"provider\":\"google\"}");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    // Test with FakeGoogleKeychain installed (exercises the macOS deferred path on every OS).
    var env = try TestEnv.install(alloc, &.{
        .{ .key = "HOME", .value = home_root },
        .{ .key = "FX_PROVIDER", .value = "" },
        .{ .key = "GEMINI_API_KEY", .value = "" },
        .{ .key = "FX_DISABLE_KEYCHAIN", .value = "" },
    });
    defer env.deinit();

    var fake_google: google_session.FakeGoogleKeychain = .{
        .alloc = alloc,
        .value = try google_session.testKeychainLoginJsonAlloc(alloc, "ya29.fxsentinel-p1-google-kc"),
    };
    defer fake_google.deinit();
    fake_google.install();
    defer google_session.FakeGoogleKeychain.uninstall();

    var deferred = try loadStartupStateWithKeychainRead(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, try alloc.dupe(u8, workspace_root), "default/model", 25, .local, null, .stored, null, null, .deferred, &.{});
    defer deferred.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), fake_google.load_calls);
    try std.testing.expect(deferred.credential == null);
    const request = deferred.deferred_credential orelse return error.TestExpectedDeferredCredential;
    try std.testing.expectEqual(model_provider.ProviderId.google, request.provider);
    try std.testing.expectEqual(@as(?credentials.Source, null), request.preferred);

    var blocking = try loadStartupStateWithKeychainRead(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, try alloc.dupe(u8, workspace_root), "default/model", 25, .local, null, .stored, null, null, .blocking, &.{});
    defer blocking.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), fake_google.load_calls);
    try std.testing.expect(blocking.deferred_credential == null);
    try std.testing.expectEqual(credentials.Source.google_subscription, blocking.credential.?.source);
    try std.testing.expectEqualStrings("ya29.fxsentinel-p1-google-kc", blocking.credential.?.token);
}

test "interactive Google launch without fake Keychain defers on macOS only when switch is off" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"experimental\":{\"google\":true},\"provider\":\"google\"}");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    var env = try TestEnv.install(alloc, &.{
        .{ .key = "HOME", .value = home_root },
        .{ .key = "FX_PROVIDER", .value = "" },
        .{ .key = "GEMINI_API_KEY", .value = "" },
        .{ .key = "FX_DISABLE_KEYCHAIN", .value = "" },
    });
    defer env.deinit();

    var state = try loadStartupStateWithKeychainRead(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, try alloc.dupe(u8, workspace_root), "default/model", 25, .local, null, .stored, null, null, .deferred, &.{});
    defer state.deinit(alloc);
    if (comptime builtin.target.os.tag == .macos) {
        const request = state.deferred_credential orelse return error.TestExpectedDeferredCredential;
        try std.testing.expectEqual(model_provider.ProviderId.google, request.provider);
    } else {
        try std.testing.expect(state.deferred_credential == null);
    }

    var disabled_env = try TestEnv.install(alloc, &.{
        .{ .key = "HOME", .value = home_root },
        .{ .key = "FX_PROVIDER", .value = "" },
        .{ .key = "GEMINI_API_KEY", .value = "" },
        .{ .key = "FX_DISABLE_KEYCHAIN", .value = "1" },
    });
    defer disabled_env.deinit();
    var disabled_state = try loadStartupStateWithKeychainRead(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, try alloc.dupe(u8, workspace_root), "default/model", 25, .local, null, .stored, null, null, .deferred, &.{});
    defer disabled_state.deinit(alloc);
    try std.testing.expect(disabled_state.deferred_credential == null);
}

fn writeFixtureFile(dir: std.Io.Dir, sub_path: []const u8, text: []const u8) !void {
    var file = try dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), text);
}

/// A startup state that read an fx login for the Gateway with `.fx_login`
/// preferred. The caller frees it with `deinit`.
fn testStartupWithRead(alloc: Allocator, refresh_after_ms: ?i64) Allocator.Error!StartupState {
    return .{
        .agent_step_limit = 1,
        .credential = .{
            .token = try alloc.dupe(u8, "startup-token"),
            .source = .fx_login,
            .refresh_after_ms = refresh_after_ms,
        },
        .credential_read = .{ .provider = .gateway, .preferred = .fx_login, .mode = .refresh_if_needed },
    };
}

test "startup's credential read is taken once, by the read the caller would make" {
    const alloc = std.testing.allocator;
    var state = try testStartupWithRead(alloc, null);
    defer state.deinit(alloc);

    const taken = state.takeCredentialRead(.gateway, .fx_login, .refresh_if_needed).?;
    var credential = taken.credential.?;
    defer credential.deinit(alloc);
    try std.testing.expectEqualStrings("startup-token", credential.token);
    try std.testing.expect(state.credential == null);
    try std.testing.expect(state.takeCredentialRead(.gateway, .fx_login, .refresh_if_needed) == null);
}

test "a startup credential past its refresh deadline is left for a fresh read" {
    const alloc = std.testing.allocator;
    var state = try testStartupWithRead(alloc, 1);
    defer state.deinit(alloc);

    try std.testing.expect(state.takeCredentialRead(.gateway, .fx_login, .refresh_if_needed) == null);
    try std.testing.expect(state.credential != null);
}

test "another provider, preference, or mode does not take startup's credential read" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { provider: model_provider.ProviderId, preferred: ?credentials.Source, mode: CredentialLoadMode }{
        .{ .provider = .codex, .preferred = .fx_login, .mode = .refresh_if_needed },
        .{ .provider = .gateway, .preferred = .stored_key, .mode = .refresh_if_needed },
        .{ .provider = .gateway, .preferred = null, .mode = .refresh_if_needed },
        .{ .provider = .gateway, .preferred = .fx_login, .mode = .stored },
    };
    for (cases) |case| {
        var state = try testStartupWithRead(alloc, null);
        defer state.deinit(alloc);
        try std.testing.expect(state.takeCredentialRead(case.provider, case.preferred, case.mode) == null);
        try std.testing.expect(state.credential != null);
    }
}

test "a startup read is taken by a preference that the provider reads the same way" {
    const alloc = std.testing.allocator;
    var state = try testStartupWithRead(alloc, null);
    defer state.deinit(alloc);
    // Settings preferred a Codex login while the Gateway was selected, which
    // the Gateway's read treats as no preference.
    state.credential_read.?.preferred = credentials.effectivePreferred(.gateway, .chatgpt_subscription);

    var taken = state.takeCredentialRead(.gateway, null, .refresh_if_needed).?;
    if (taken.credential) |*credential| credential.deinit(alloc);
}

test "takeCredential leaves no startup read to take" {
    const alloc = std.testing.allocator;
    var state = try testStartupWithRead(alloc, null);
    defer state.deinit(alloc);

    var credential = state.takeCredential().?;
    defer credential.deinit(alloc);
    try std.testing.expect(state.takeCredentialRead(.gateway, .fx_login, .refresh_if_needed) == null);
}

test "startup succeeds with defaults and warnings on broken user settings while refusing invalid env overrides" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();

    // Malformed JSON: starts with defaults + malformed_settings diagnostic, blocks model requests.
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{broken");
    {
        var state = try loadStartupStateForWorkspace(alloc, workspace_root, "default/model", 25);
        defer state.deinit(alloc);
        try std.testing.expect(state.model_requests_blocked);
        try std.testing.expectEqualStrings("default/model", state.configured_model);
        try std.testing.expectEqual(@as(usize, 1), state.config_diagnostics.len);
        try std.testing.expectEqual(config_runtime.ConfigDiagnosticCause.malformed_settings, state.config_diagnostics[0].cause);
    }

    // Oversized settings.json: starts with defaults + settings_too_large diagnostic, blocks model requests.
    const oversized: [65 * 1024]u8 = @splat(' ');
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", &oversized);
    {
        var state = try loadStartupStateForWorkspace(alloc, workspace_root, "default/model", 25);
        defer state.deinit(alloc);
        try std.testing.expect(state.model_requests_blocked);
        try std.testing.expectEqualStrings("default/model", state.configured_model);
        try std.testing.expectEqual(@as(usize, 1), state.config_diagnostics.len);
        try std.testing.expectEqual(config_runtime.ConfigDiagnosticCause.settings_too_large, state.config_diagnostics[0].cause);
    }

    // Invalid model id: starts with defaults for model, keeps valid sibling fields, emits invalid_model_id.
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"model\":\" invalid/model \",\"effort\":\"high\"}");
    {
        var state = try loadStartupStateForWorkspace(alloc, workspace_root, "default/model", 25);
        defer state.deinit(alloc);
        try std.testing.expect(!state.model_requests_blocked);
        try std.testing.expectEqualStrings("default/model", state.configured_model);
        try std.testing.expectEqualStrings("high", state.effort.label());
        try std.testing.expectEqual(@as(usize, 1), state.config_diagnostics.len);
        try std.testing.expectEqual(config_runtime.ConfigDiagnosticCause.invalid_model_id, state.config_diagnostics[0].cause);
    }

    // Unknown or non-string provider blocks model requests even when `providers` is absent or valid.
    for ([_][]const u8{
        "{\"provider\":\"local\"}",
        "{\"provider\":42}",
        "{\"provider\":\"\"}",
        "{\"provider\":\"missing\",\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:11434/v1\",\"auth\":{\"type\":\"none\"}}}}",
    }) |payload| {
        try writeFixtureFile(tmp.dir, "home/.fx/settings.json", payload);
        var state = try loadStartupStateForWorkspace(alloc, workspace_root, "default/model", 25);
        defer state.deinit(alloc);
        try std.testing.expect(state.model_requests_blocked);
    }
    const ws_bad_provider = try alloc.print("{{\"workspaces\":{{\"{s}\":{{\"provider\":\"nonexistent\"}}}}}}", .{workspace_root});
    defer alloc.free(ws_bad_provider);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", ws_bad_provider);
    {
        var state = try loadStartupStateForWorkspace(alloc, workspace_root, "default/model", 25);
        defer state.deinit(alloc);
        try std.testing.expect(state.model_requests_blocked);
    }

    // Unsafe durable path (directory where settings.json belongs): starts with defaults + warning, blocks model requests.
    try tmp.dir.deleteFile(io_mod.getIo(), "home/.fx/settings.json");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/settings.json");
    {
        var state = try loadStartupStateForWorkspace(alloc, workspace_root, "default/model", 25);
        defer state.deinit(alloc);
        try std.testing.expect(state.model_requests_blocked);
        try std.testing.expectEqualStrings("default/model", state.configured_model);
        try std.testing.expectEqual(@as(usize, 1), state.config_diagnostics.len);
        try std.testing.expectEqual(config_runtime.ConfigDiagnosticCause.durable_path_unsafe, state.config_diagnostics[0].cause);
    }

    // Direct diagnostic check covers private_state_permissions_unsupported (which POSIX
    // filesystems cannot always trigger through tightening) and keeps env-override refusal.
    try checkRefusedStartupDiagnostics(&.{
        .{ .layer = .user, .cause = .malformed_settings },
        .{ .layer = .user, .cause = .settings_too_large },
        .{ .layer = .user, .cause = .durable_path_unsafe },
        .{ .layer = .user, .cause = .invalid_model_id },
        .{ .layer = .user, .cause = .private_state_permissions_unsupported },
    });
    try std.testing.expectError(
        error.InvalidPermissionModeOverride,
        checkRefusedStartupDiagnostics(&.{
            .{ .layer = .user, .cause = .malformed_settings },
            .{ .layer = .user, .cause = .invalid_permission_mode_override },
        }),
    );
}

test "StartupState.modelCatalogAccess marks explicit authority when gateway_endpoint is set" {
    const alloc = std.testing.allocator;
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.resetForTest();

    var state: StartupState = blk: {
        const token = try alloc.dupe(u8, "startup-token");
        errdefer alloc.free(token);
        const account_id = try alloc.dupe(u8, "acct_fixture");
        errdefer alloc.free(account_id);
        const team_id = try alloc.dupe(u8, "team_fixture");
        break :blk .{
            .agent_step_limit = 1,
            .provider = .gateway,
            .credential = .{
                .token = token,
                .source = .fx_login,
                .account_id = account_id,
                .team_id = team_id,
            },
        };
    };
    defer state.deinit(alloc);

    try std.testing.expect(state.modelCatalogAccess().authenticated.authority == .automatic);

    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    try std.testing.expect(state.modelCatalogAccess().authenticated.authority == .explicit);

    state.provider = .codex;
    try std.testing.expect(state.modelCatalogAccess().authenticated.authority == .automatic);

    state.provider = .gateway;
    state.auth_mode = .host_managed;
    try std.testing.expectEqual(credentials.CatalogAccess.host_managed, state.modelCatalogAccess());

    state.auth_mode = .local;
    gateway_endpoint.test_setting = .{ .unusable = error.GatewayEndpointInvalid };
    try std.testing.expect(state.modelCatalogAccess().authenticated.authority == .explicit);
}

test "loadSavedPermissionMode drops yolo when global or workspace permission is invalid or plural" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "ws");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ws");
    defer alloc.free(ws);

    const bad_global = "{\"permission_mode\":\"yolo\",\"permission\":\"bad\"}";
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = bad_global });
    try std.testing.expect((try loadSavedPermissionMode(alloc, home, ws)) != .yolo);

    const bad_plural = "{\"permission_mode\":\"yolo\",\"permissions\":\"bad\"}";
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = bad_plural });
    try std.testing.expect((try loadSavedPermissionMode(alloc, home, ws)) != .yolo);

    const bad_ws = try alloc.print("{{\"permission_mode\":\"yolo\",\"workspaces\":{{\"{s}\":{{\"permission\":\"bad\"}}}}}}", .{ws});
    defer alloc.free(bad_ws);
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = bad_ws });
    try std.testing.expectEqual(PermissionMode.ask, try loadSavedPermissionMode(alloc, home, ws));

    // Omitted or auto permission_mode still reloads and clamps to ask when permission is invalid.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = "{\"permission\":\"bad\"}" });
    try std.testing.expectEqual(PermissionMode.ask, try loadSavedPermissionMode(alloc, home, ws));

    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = "{\"permission_mode\":\"auto\",\"permission\":\"bad\"}" });
    try std.testing.expectEqual(PermissionMode.ask, try loadSavedPermissionMode(alloc, home, ws));
}

test "startup blocks model requests on workspace map, routing failures, and whole-file diagnostics" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();

    const bad_ws_entry = try alloc.print("{{\"workspaces\":{{\"{s}\":\"invalid\"}}}}", .{workspace_root});
    defer alloc.free(bad_ws_entry);

    for ([_][]const u8{
        "[]",
        "{\"workspaces\":123}",
        bad_ws_entry,
        "{\"provider_strict\":\"yes\"}",
        "{\"provider_order\":\"azure\"}",
    }) |payload| {
        try writeFixtureFile(tmp.dir, "home/.fx/settings.json", payload);
        var state = try loadEmbeddedStartupState(alloc, home_root, workspace_root, "default/model", 25, .gateway, null);
        defer state.deinit(alloc);
        try std.testing.expect(state.model_requests_blocked);
    }

    // An invalid models entry (including inside a workspace) keeps partial recovery unblocked.
    const bad_models = try alloc.print("{{\"models\":{{\"gateway\":\" bad \"}},\"workspaces\":{{\"{s}\":{{\"models\":{{\"provider\":\" bad \"}}}}}}}}", .{workspace_root});
    defer alloc.free(bad_models);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", bad_models);
    {
        var state = try loadStartupStateForWorkspace(alloc, workspace_root, "default/model", 25);
        defer state.deinit(alloc);
        try std.testing.expect(!state.model_requests_blocked);
    }

    // A stale provider alone stays unblocked when an explicit provider override is supplied.
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"provider\":\"missing\"}");
    {
        var state = try loadEmbeddedStartupState(alloc, home_root, workspace_root, "default/model", 25, .gateway, null);
        defer state.deinit(alloc);
        try std.testing.expect(!state.model_requests_blocked);
    }
}
