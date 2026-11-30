const std = @import("std");
const build_options = @import("build_options");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const agent_steps = @import("../config/agent_steps.zig");
const env_settings = @import("../config/env_settings.zig");
const config_runtime = @import("../config/config_runtime.zig");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const host = @import("../hosts/host.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");
const request_recovery = @import("../agent/runtime/request_recovery.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const shared_theme = @import("../shared/theme.zig");
const record_tape = @import("../workspace/record_tape.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const update_target = @import("../upgrade/update_target.zig");
const notification_sound = @import("../notifications/sound.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const compactor = @import("../compactor/compactor.zig");
const types = @import("../shared/types.zig");
const ui_render = @import("../../ui/render.zig");
const transcript_presentation = @import("../output/transcript_presentation.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const ui_terminal = @import("../../ui/terminal/terminal.zig");
const program_status = @import("../../ui/terminal/program_status.zig");
const terminal_diff = @import("../../ui/render_engine/terminal_diff.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const PermissionMode = types.PermissionMode;
const CursorPosition = shell_runtime.CursorPosition;
const TerminalState = shell_runtime.TerminalState;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
pub const ResizeHandler = shell_runtime.ResizeHandler;
pub const default_permission_mode = config_runtime.default_permission_mode;

/// Compile-time terminal restoration for one async-signal-safe `write(2)` call.
/// Resets terminal modes and the default text color a theme may have set,
/// clears fx's program status, and ends with a newline before the next shell
/// prompt.
const abnormal_exit_restore_prefix = "\x1b[?2026l\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l\x1b[?1l\x1b>\x1b[?1049l\x1b[?7h\x1b[4l\x1b[?6l\x1b[0m\x1b[?25h\x1b[?2031l\x1b[?2004l" ++ ui_terminal.foreground_reset_sequence ++ program_status.clear_sequence;
const abnormal_exit_restore = abnormal_exit_restore_prefix ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m\n";
const tmux_abnormal_exit_restore = abnormal_exit_restore_prefix ++ "\x1b[>4;0m\n";
const normal_exit_restore_prefix = ui_terminal.theme_notification_disable_sequence ++ "\x1b[?2026l\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l\x1b[?1l\x1b>\x1b[4l\x1b[?6l\x1b[?2004l" ++ ui_terminal.foreground_reset_sequence ++ program_status.clear_sequence;
const normal_exit_restore = normal_exit_restore_prefix ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m";
const tmux_normal_exit_restore = normal_exit_restore_prefix ++ "\x1b[>4;0m";
const alternate_screen_enter = "\x1b[?1049h";
const alternate_mouse_tracking_enter = "\x1b[?1000h\x1b[?1006h";

/// Original handlers, written at bootstrap and restored at shutdown.
/// Signal context never mutates them.
var old_sigterm_action: ?std.posix.Sigaction = null;
var old_sighup_action: ?std.posix.Sigaction = null;

/// The tty mode fx found at startup. Written once, before the close handlers
/// are installed, and only read by them after that.
var found_termios: ?std.posix.termios = null;

/// Puts back the tty mode fx found at startup. It runs in signal context, so it
/// uses the raw call, whose result cannot be reported from there, and TCSANOW,
/// which does not wait for queued output the way DRAIN and FLUSH do.
/// `tests/tla/tui_close/TuiClose.tla` `TtyRestored` pins this restore.
fn restoreFoundTty(fd: std.posix.fd_t) void {
    const found = found_termios orelse return;
    _ = std.c.tcsetattr(fd, .NOW, &found);
}

/// Kills the process groups of fx's runs in flight, restores terminal state,
/// stops the hook groups, installs the default disposition, and re-raises.
/// `closerMain` reaches this too, so the TUI's close path stops hook groups
/// as well (R3.9). Must remain async-signal-safe: only `kill(2)` (directly
/// and through `killLiveGroups`), `tcsetattr(3)`, `write(2)`, `sigaction(2)`,
/// and `raise(3)`.
fn abnormalExitHandlerWithRestore(comptime restore: []const u8, sig: std.posix.SIG) void {
    // A sign-in helper or git runs in a group of its own, so the terminal's
    // signal never reached it (`tests/tla/process_group/ProcessGroup.tla`
    // `NoGroupAfterEnd`). The closer has already stopped them with `stopAll`.
    process_group.killLive();
    restoreFoundTty(std.posix.STDIN_FILENO);
    // Signal context cannot recover from a failed async-signal-safe write.
    _ = std.c.write(
        std.posix.STDOUT_FILENO,
        restore.ptr,
        restore.len,
    );

    const default_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    hooks_host.killLiveGroups();
    std.posix.sigaction(sig, &default_action, null);
    _ = std.c.raise(sig);
}

fn abnormalExitHandler(sig: std.posix.SIG) callconv(.c) void {
    abnormalExitHandlerWithRestore(abnormal_exit_restore, sig);
}

fn tmuxAbnormalExitHandler(sig: std.posix.SIG) callconv(.c) void {
    abnormalExitHandlerWithRestore(tmux_abnormal_exit_restore, sig);
}

/// SIGINT, SIGTERM, and SIGHUP close fx: an outside interrupt, a closed window,
/// a logout, or a reboot. The handler only wakes `closerMain`, which saves
/// the model request in flight outside signal context, marked as a clean
/// close, so the next launch
/// resumes it without counting a crash (`RequestRecovery.closeActive`,
/// `tests/tla/recovery/Resume.tla` NoFalseCrashQuestion). It then restores
/// the terminal and re-raises as the handler did before. Without that
/// thread, the handler restores and re-raises itself. A terminal that hangs
/// up closes fx the same way (`closeOnHangup`).
var close_pipe: [2]std.posix.fd_t = .{ -1, -1 };
var close_signal: std.atomic.Value(i32) = .init(0);
var closer_tmux = false;
var closer_started = false;

/// Must remain async-signal-safe: one atomic exchange and one `write(2)`.
fn closeSignalHandler(sig: std.posix.SIG) callconv(.c) void {
    if (close_signal.cmpxchgStrong(0, @intCast(@backingInt(sig)), .seq_cst, .seq_cst) != null) return;
    const byte = [1]u8{1};
    _ = std.c.write(close_pipe[1], &byte, 1);
}

fn closerMain() void {
    var byte: [1]u8 = undefined;
    while (true) {
        const read = std.c.read(close_pipe[0], &byte, 1);
        if (read == 1) break;
        if (read < 0 and std.posix.errno(read) == .INTR) continue;
        return;
    }
    const sig: std.posix.SIG = @fromBackingInt(@intCast(close_signal.load(.seq_cst)));
    const saved = request_recovery.RequestRecovery.closeActive();
    debug_trace.logf("app", "event=closing signal={d} records_saved={d}", .{ close_signal.load(.seq_cst), saved });
    // After the save, so a helper killed here cannot change the saved
    // request (`tests/tla/process_group/ProcessGroup.tla` `OwnerStop`).
    process_group.stopAll();
    if (closer_tmux) {
        abnormalExitHandlerWithRestore(tmux_abnormal_exit_restore, sig);
    } else {
        abnormalExitHandlerWithRestore(abnormal_exit_restore, sig);
    }
}

/// A terminal that hangs up is a closed window too, and fx often sees the
/// hang-up before SIGHUP. With a turn running, fx closes here as `closerMain`
/// does: it saves the request in flight marked clean and ends by SIGHUP, so
/// the turn stays open and the next launch resumes it
/// (`tests/tla/recovery/Resume.tla` Close). A graceful shutdown would cancel
/// the turn as Esc does, and nothing would send it again. Returns only when
/// no turn is running.
pub fn closeOnHangup(turn_running: bool) void {
    if (!turn_running) {
        // The terminal's hang-up never reached a sign-in helper or git in a
        // group of its own, and releasing the terminal next puts SIGHUP's
        // default back, so stop them first
        // (`tests/tla/process_group/ProcessGroup.tla` `ForeignRestore`).
        process_group.stopAll();
        return;
    }
    const saved = request_recovery.RequestRecovery.closeActive();
    debug_trace.logf("app", "event=closing cause=hangup records_saved={d} turn=left_open", .{saved});
    process_group.stopAll();
    if (io_mod.getenv("TMUX") != null) {
        abnormalExitHandlerWithRestore(tmux_abnormal_exit_restore, std.posix.SIG.HUP);
    } else {
        abnormalExitHandlerWithRestore(abnormal_exit_restore, std.posix.SIG.HUP);
    }
    // SIGHUP is blocked in this thread: end at once, with the status it
    // gives, as a death by SIGHUP would.
    std.c._exit(128 + @as(c_int, @intCast(@backingInt(std.posix.SIG.HUP))));
}

/// Starts the closer once per process. False when it cannot run.
fn startCloser(tmux: bool) bool {
    if (closer_started) return true;
    // Close-on-exec, so the commands and servers fx starts do not inherit it.
    close_pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch return false;
    closer_tmux = tmux;
    const thread = std.Thread.spawn(.{}, closerMain, .{}) catch |err| {
        debug_trace.logf("app", "closer unavailable err={s}", .{@errorName(err)});
        _ = std.c.close(close_pipe[0]);
        _ = std.c.close(close_pipe[1]);
        close_pipe = .{ -1, -1 };
        return false;
    };
    thread.detach();
    closer_started = true;
    return true;
}

/// Installs handlers for SIGINT, SIGTERM, and SIGHUP, so an externally ended
/// fx saves the request in flight and restores the tty and the screen before
/// dying. Raw mode turns the terminal's own Ctrl-C into a key, so a SIGINT
/// here comes from outside. Called before raw mode turns on, with the tty
/// mode fx found at startup.
pub fn installAbnormalExitHandlers(tmux: ?[]const u8, found: std.posix.termios) void {
    if (!shell_runtime.supports_resize_signal) return;
    found_termios = found;

    const handler: std.posix.Sigaction.handler_fn = if (startCloser(tmux != null))
        closeSignalHandler
    else if (tmux == null)
        abnormalExitHandler
    else
        tmuxAbnormalExitHandler;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    var old_term: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, &act, &old_term);
    old_sigterm_action = old_term;

    var old_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.HUP, &act, &old_hup);
    old_sighup_action = old_hup;

    std.posix.sigaction(std.posix.SIG.INT, &act, null);
}

/// SIGINT keeps its close handler. The shutdown guard holds SIGINT ignored
/// while the normal shutdown runs and restores this handler when it ends, so
/// restoring SIGINT's old action here would cut that shutdown
/// (`tests/tla/tui_close/TuiClose.tla` `ShutdownNotCut`).
pub fn uninstallAbnormalExitHandlers() void {
    if (!shell_runtime.supports_resize_signal) return;

    if (old_sigterm_action) |old| {
        std.posix.sigaction(std.posix.SIG.TERM, &old, null);
        old_sigterm_action = null;
    }
    if (old_sighup_action) |old| {
        std.posix.sigaction(std.posix.SIG.HUP, &old, null);
        old_sighup_action = null;
    }
}

pub const StartupState = struct {
    workspace_root: []u8 = &.{},
    workspace_access: workspace_access.WorkspaceAccess = .{},
    credential: ?credentials.Credential = null,
    /// Set instead of `credential` when the interactive launch leaves a
    /// Keychain-backed credential to be resolved after the first frame.
    deferred_credential: ?auth_runtime.StartupCredentialRequest = null,
    credential_load_failure: ?credentials.LoadFailure = null,
    auth_mode: credentials.AuthMode = .local,
    credential_source_preference: ?credentials.Source = null,
    credential_onboarding_skipped: bool = false,
    stored_key_status: credentials.StoredKeyReadStatus = .not_attempted,
    fx_login_status: credentials.FxLoginReadStatus = .not_attempted,
    configured_providers: @import("../config/configured_provider.zig").Registry = .{},
    model_requests_blocked: bool = false,
    provider: model_provider.ProviderId = .gateway,
    selected_model: []u8 = &.{},
    configured_model: []u8 = &.{},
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
    notification_turn_end: bool = false,
    /// `experimental.workspace_capture`: capture the repository at each
    /// turn's start and end.
    workspace_capture: bool = false,
    /// `experimental.sandbox_execution`: run the shell commands that the
    /// sandbox config places in a sandbox.
    sandbox_execution: bool = false,
    /// Resolved `sandbox_team` slug from the profile; empty when unset or rejected.
    sandbox_team: []u8 = &.{},
    /// Resolved `sandbox_project` name from the profile; empty when unset or rejected.
    sandbox_project: []u8 = &.{},
    notification_attention_required: bool = false,
    notification_max: bool = false,
    experimental_hooks: bool = false,
    theme_monitor_enabled: bool = false,
    theme: ?[]const u8 = null,
    /// `shortcuts` from the profile, read by the same settings load as the rest.
    personal_shortcuts: shortcut_rules.Map = .{},
    theme_source: shared_theme.PinnedSource = .{},

    pub fn deinit(self: *StartupState, alloc: Allocator) void {
        self.theme_source.deinit(alloc);
        self.workspace_access.deinit(alloc);
        self.configured_providers.deinit(alloc);
        if (self.workspace_root.len > 0) alloc.free(self.workspace_root);
        if (self.credential) |*credential| credential.deinit(alloc);
        if (self.selected_model.len > 0) alloc.free(self.selected_model);
        if (self.configured_model.len > 0) alloc.free(self.configured_model);
        if (self.review_model.len > 0) alloc.free(self.review_model);
        if (self.sandbox_team.len > 0) alloc.free(self.sandbox_team);
        if (self.sandbox_project.len > 0) alloc.free(self.sandbox_project);
        if (self.provider_order.len > 0) {
            for (self.provider_order) |slug| alloc.free(@constCast(slug));
            alloc.free(self.provider_order);
        }
        self.permission_rules.deinit(alloc);
        if (self.config_diagnostics.len > 0) {
            for (self.config_diagnostics) |*diagnostic| diagnostic.deinit(alloc);
            alloc.free(self.config_diagnostics);
        }
        if (self.theme) |value| alloc.free(value);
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

    pub fn apiKey(self: *const StartupState) ?[]const u8 {
        const credential = self.credential orelse return null;
        if (credential.needsRefreshAt(io_mod.milliTimestamp())) return null;
        return credential.token;
    }

    pub fn modelCatalogAccess(self: *const StartupState) credentials.CatalogAccess {
        if (self.auth_mode == .host_managed) return .host_managed;
        const access = credentials.catalogAccessAt(self.credential, io_mod.milliTimestamp());
        return if (self.credential_source_preference == null)
            access
        else
            access.withExplicitAuthority();
    }

    pub fn gatewayTeam(self: *const StartupState) ?[]const u8 {
        const credential = self.credential orelse return null;
        if (credential.needsRefreshAt(io_mod.milliTimestamp())) return null;
        return credential.gatewayTeam();
    }

    pub fn takeCredential(self: *StartupState) ?credentials.Credential {
        const value = self.credential;
        self.credential = null;
        return value;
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

    /// Applies per-launch turn overrides after session preferences are
    /// configured, so they shape runtime state without rewriting persistence.
    pub fn applyLaunchTurnOverrides(self: *StartupState, effort: ?types.ReasoningEffort, fast: ?bool, ultrafast: ?bool) void {
        if (effort) |value| self.effort = value;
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

    /// Applies per-launch `--provider-order`/`--provider-strict` flags. Like
    /// the turn overrides, flags shape this launch only and never rewrite
    /// stored settings.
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
            if (self.provider_order.len > 0) {
                for (self.provider_order) |slug| alloc.free(@constCast(slug));
                alloc.free(self.provider_order);
            }
            self.provider_order = owned;
        }
        if (strict) |value| self.provider_strict = value;
    }

    pub fn takePermissionRules(self: *StartupState) types.PermissionRuleSet {
        const value = self.permission_rules;
        self.permission_rules = .{};
        return value;
    }

    /// Moves the owned review-model override out; caller owns the bytes.
    pub fn takeReviewModel(self: *StartupState) []u8 {
        const value = self.review_model;
        self.review_model = &.{};
        return value;
    }

    /// Moves the held custom-theme source (and any mod pin) out.
    pub fn takeThemeSource(self: *StartupState) shared_theme.PinnedSource {
        const value = self.theme_source;
        self.theme_source = .{};
        return value;
    }
};

/// Where `fx status` found the selected model.
pub const ModelOrigin = enum {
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

pub const BootstrapConfig = struct {
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
    footer_rows: u16,
    startup_min_body_rows: u16 = 0,
    /// The terminal still shows the screen of the fx build this launch
    /// replaces after an update, and the first frame clears it and draws the
    /// conversation from the top. Startup leaves that screen where it is
    /// instead of scrolling it to keep rows free for the welcome.
    takes_over_screen: bool = false,
    default_model: []const u8,
    default_agent_step_limit: usize,
    secret_store: host.SecretStore,
    auth_mode: credentials.AuthMode = .local,
    resize_handler: ResizeHandler,
    fx_version: []const u8 = "",
    /// Interactive launch `--provider` override; null keeps the configured provider.
    provider_override: ?model_provider.ProviderId = null,
    /// Interactive launch `--model`; stands in for a provider without a saved model.
    model_override: ?[]const u8 = null,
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
pub fn loadStartupStateForRun(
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
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateWithKeychainRead(alloc, transport, secret_store, workspace_root, default_model, default_agent_step_limit, auth_mode, null, .refresh_if_needed, provider_override, model_override, .blocking, settings_overrides);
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
        null,
        model_override,
    );
}

pub fn loadLibfxStartupState(
    alloc: Allocator,
    workspace_root: []const u8,
    model: []const u8,
    default_agent_step_limit: usize,
) Allocator.Error!StartupState {
    const owned_workspace = try alloc.dupe(u8, workspace_root);
    errdefer alloc.free(owned_workspace);
    const selected_model = try alloc.dupe(u8, model);
    errdefer alloc.free(selected_model);
    const configured_model = try alloc.dupe(u8, model);
    return .{
        .workspace_root = owned_workspace,
        .selected_model = selected_model,
        .configured_model = configured_model,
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
/// `deferred_credential` so the caller can resolve it after the first frame.
pub fn loadInteractiveStartupState(
    alloc: Allocator,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateWithKeychainRead(alloc, oauth_transport.unavailable_provider, secret_store, workspace_root, default_model, default_agent_step_limit, auth_mode, null, .stored, provider_override, model_override, .deferred, &.{});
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
        try auth_runtime.loadStatusSnapshotForProvider(
            alloc,
            secret_store,
            configured_selection.provider,
            settings.credential_source,
        );
    errdefer auth_status.deinit(alloc);

    const definitions: @import("../config/configured_provider.zig").Registry = settings.providers orelse .{};
    const result = StartupStatus{
        .workspace_root = workspace_root,
        .provider_endpoint = if (definitions.get(configured_selection.provider.label())) |definition| try alloc.dupe(u8, definition.base_url) else null,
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
        .experimental_hooks = settings.experimental_hooks orelse false,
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

fn loadStartupStateForWorkspace(alloc: Allocator, workspace_root: []const u8, default_model: []const u8, default_agent_step_limit: usize) !StartupState {
    const owned_workspace_root = try alloc.dupe(u8, workspace_root);
    return loadStartupStateFromOwnedWorkspace(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, owned_workspace_root, default_model, default_agent_step_limit, .local, null, null, null, null);
}

const CredentialLoadMode = credentials.LoadMode;

/// Whether a launch credential stored in the macOS Keychain is read during
/// startup or left in `StartupState.deferred_credential` for the caller.
const KeychainRead = enum { blocking, deferred };

/// Reading the Keychain spawns a helper process that dominates launch time,
/// so only lookups that can reach it are worth resolving after the first
/// frame. An environment credential wins precedence without touching the
/// Keychain, and other providers read profile files.
fn keychainReadDeferrable(
    is_macos: bool,
    keychain_disabled: bool,
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
    env_credential_present: bool,
) bool {
    if (!is_macos or keychain_disabled or provider != .gateway) return false;
    const source = preferred orelse return !env_credential_present;
    return switch (source) {
        .fx_login, .stored_key => true,
        .vercel_oidc_token, .ai_gateway_api_key, .chatgpt_subscription, .grok_subscription, .gemini_api_key, .google_subscription, .host_managed, .configured => false,
    };
}

fn envCredentialPresent(secret_store: host.SecretStore) bool {
    return credentials.sourcePresence(secret_store, .vercel_oidc_token) == .present or
        credentials.sourcePresence(secret_store, .ai_gateway_api_key) == .present;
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
    var state = StartupState{
        .agent_step_limit = default_agent_step_limit,
        .auth_mode = auth_mode,
    };
    errdefer state.deinit(alloc);

    state.workspace_root = owned_workspace_root;
    debug_trace.configureFromEnv(alloc, state.workspace_root);
    var detailed = if (profile_home) |home_dir|
        try config_runtime.loadMergedSettingsDetailedFromHome(alloc, home_dir, state.workspace_root)
    else
        try config_runtime.loadMergedSettingsDetailed(alloc, state.workspace_root);
    defer detailed.deinit(alloc);
    try config_runtime.applySettingOverrides(alloc, &detailed.settings, settings_overrides);
    const settings = &detailed.settings;
    // A malformed process override must never silently fall through to a
    // potentially paid profile preference, regardless of credential mode.
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.cause == .invalid_ultrafast_mode_override) {
            return error.InvalidUltrafastOverride;
        }
    }
    // A rejected local profile cannot safely identify the destination of model data.
    if (auth_mode == .local) for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer != .user) continue;
        switch (diagnostic.cause) {
            .durable_path_unsafe => {
                if (credential_mode != .stored) return error.InvalidProfileConfiguration;
                state.model_requests_blocked = true;
            },
            .malformed_settings,
            .settings_too_large,
            .invalid_model_id,
            => return error.InvalidProfileConfiguration,
            else => {},
        }
    };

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
    state.credential_source_preference = settings.credential_source;
    if (auth_mode == .local and !state.model_requests_blocked) {
        if (credential_mode) |mode| defer_or_resolve: {
            if (keychain_read == .deferred and mode == .stored and keychainReadDeferrable(
                builtin.target.os.tag == .macos,
                secret_store.isDisabled(),
                state.provider,
                settings.credential_source,
                envCredentialPresent(secret_store),
            )) {
                state.deferred_credential = .{
                    .provider = state.provider,
                    .preferred = settings.credential_source,
                };
                break :defer_or_resolve;
            }
            const resolution = try credentials.resolveForProvider(
                alloc,
                transport,
                secret_store,
                mode,
                state.provider,
                settings.credential_source,
            );
            state.credential = resolution.credential;
            state.credential_load_failure = resolution.failure;
            state.stored_key_status = resolution.stored_key_status;
            state.fx_login_status = resolution.fx_login_status;
        }
    }
    try resolveSettings(alloc, &state, &detailed);

    return state;
}

/// Turns merged settings into the values a run uses, defaults and `FX_*`
/// overrides included. The session and `fx config get` both read settings
/// through it, so the two can't disagree. Call it with `state.agent_step_limit`
/// holding the default and `state.model_source` already set.
pub fn resolveSettings(alloc: Allocator, state: *StartupState, detailed: *const config_runtime.DetailedSettings) !void {
    const settings = &detailed.settings;
    state.prompt_history_enabled = settings.prompt_history_enabled orelse true;
    state.permission_mode = loadPermissionMode(settings.permission_mode);
    state.yolo_acknowledged = settings.yolo_acknowledged orelse false;
    state.permission_rules = try types.dupePermissionRuleSet(alloc, settings.permission_rules);
    state.agent_step_limit = loadAgentStepLimit(state.agent_step_limit, settings.max_agent_steps);
    state.max_tool_result_bytes = tool_result_limits.resolveMaxToolResultBytes(settings.max_tool_result_bytes, tool_result_limits.default_max_tool_result_bytes);
    state.auto_compact_percent = compactor.resolvePercent(settings.auto_compact_percent, io_mod.getenv("FX_AUTO_COMPACT_PERCENT"));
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
    state.personal_shortcuts = if (settings.shortcuts) |map| map.* else .{};
    const sound_override = soundEnvOverride();
    const sound_on_override: ?bool = if (sound_override) |level| level != .off else null;
    const max_override: ?bool = if (sound_override) |level| level == .max else null;
    state.notification_turn_end = sound_on_override orelse settings.notification_turn_end orelse notification_sound.default_enabled;
    state.workspace_capture = settings.experimental_workspace_capture orelse false;
    state.sandbox_execution = settings.experimental_sandbox_execution orelse false;
    state.sandbox_team = try alloc.dupe(u8, settings.sandbox_team orelse "");
    state.sandbox_project = try alloc.dupe(u8, settings.sandbox_project orelse "");
    state.notification_attention_required = sound_on_override orelse settings.notification_attention_required orelse notification_sound.default_enabled;
    state.notification_max = max_override orelse settings.notification_max orelse false;
    state.experimental_hooks = settings.experimental_hooks orelse false;
}

/// `FX_THEME`, which beats the `theme` setting. An empty value counts as unset.
pub fn themeEnvOverride() ?[]const u8 {
    const value = io_mod.getenv("FX_THEME") orelse return null;
    return if (value.len > 0) value else null;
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

pub fn bootstrapInteractiveApp(cfg: BootstrapConfig) !StartupState {
    try cfg.terminal.ensureInteractive();
    try cfg.terminal.captureOriginalTermios();

    cfg.shell.sync_updates_enabled = shell_runtime.detectSyncUpdatesEnabled(cfg.alloc);
    cfg.shell.history_reset_uses_ris = shell_runtime.detectHistoryResetUsesRis(cfg.alloc);
    cfg.shell.layout = minimalLayout();
    try cfg.shell.initBacking(cfg.alloc);

    var state = try loadInteractiveStartupState(
        cfg.alloc,
        cfg.secret_store,
        cfg.default_model,
        cfg.default_agent_step_limit,
        cfg.auth_mode,
        cfg.provider_override,
        cfg.model_override,
    );
    errdefer state.deinit(cfg.alloc);

    state.credential_onboarding_skipped = cfg.auth_mode == .host_managed or credentialOnboardingDisabled();

    errdefer shutdownInteractiveShell(
        cfg.terminal,
        cfg.shell,
        cfg.metrics,
        cfg.terminal_title,
    );

    installAbnormalExitHandlers(io_mod.getenv("TMUX"), cfg.terminal.original_termios);
    try cfg.terminal.enableRawMode();
    cfg.terminal.installResizeSignal(cfg.resize_handler);
    cfg.shell.layout = try cfg.terminal.queryLayout(cfg.footer_rows);

    record_tape.configureFromEnv(
        cfg.alloc,
        cfg.shell.layout.cols,
        cfg.shell.layout.rows,
        cfg.fx_version,
    ) catch |err| {
        debug_trace.logf("record", "startup recording failed err={s}", .{@errorName(err)});
        return record_tape.startFailure(err);
    };

    // The shadow VT is load-bearing: frame commit diffs the target
    // surface against it and records the accepted terminal state.
    try cfg.shell.enableShadowVt(cfg.alloc);

    const truecolor = ui_render.truecolorSupportedForValues(
        io_mod.getenv("COLORTERM"),
        io_mod.getenv("TERM_PROGRAM"),
    );
    ui_render.setTruecolorSupport(truecolor);
    // Theme selection: FX_THEME wins over the settings "theme" key; an empty
    // FX_THEME counts as unset per the codebase convention. light/dark pin the
    // builtin variant and skip the OSC 11 probe; any other value names a theme
    // file under ~/.fx/themes.
    var configured_theme: ?[]const u8 = state.theme;
    if (themeEnvOverride()) |value| configured_theme = value;
    if (if (configured_theme) |value| shared_theme.classifyValue(value) else null) |choice| {
        switch (choice) {
            .pin_light, .pin_dark => {
                const light = choice == .pin_light;
                // The flag marks "pinned", not the direction: any configured
                // pin locks live theme updates out.
                shared_theme.setSource(null, true);
                ui_render.initTheme(light, null);
            },
            .custom => |name| {
                shared_theme.setSource(name, false);
                const detected = ui_render.detectTheme(cfg.alloc, cfg.terminal);
                ui_render.noteTerminalMode(detected.light);
                const custom_theme = state.theme_source.resolveNamed(cfg.alloc, name, detected.light, .{ .truecolor = truecolor }) catch |err| blk: {
                    debug_trace.logf("theme", "custom_theme_resolve_failed name={s} err={s}", .{ name, @errorName(err) });
                    break :blk null;
                };
                if (custom_theme) |resolved| {
                    ui_render.applyTheme(resolved, detected.rgb);
                } else {
                    ui_render.initTheme(detected.light, detected.rgb);
                }
            },
        }
    } else {
        shared_theme.setSource(null, false);
        const detected = ui_render.detectTheme(cfg.alloc, cfg.terminal);
        ui_render.noteTerminalMode(detected.light);
        ui_render.initTheme(detected.light, detected.rgb);
    }
    // Custom themes keep live monitoring: terminal mode flips re-resolve the
    // theme pair. Only a configured light/dark pin locks updates out.
    state.theme_monitor_enabled = !ui_render.themeInputLocked();

    const cursor = cfg.terminal.queryCursorPosition() catch blk: {
        break :blk CursorPosition{
            .row = cfg.shell.layout.content_bottom,
            .col = 1,
        };
    };
    const start_row = shell_runtime.normalizeStartCursor(cfg.shell.layout, cursor).row;
    if (cursor.row == 0 or cursor.row > cfg.shell.layout.rows) {
        debug_trace.logf("render", "launch_cursor_clamped raw_row={d} raw_col={d} clamped_row={d} rows={d}", .{
            cursor.row,
            cursor.col,
            start_row,
            cfg.shell.layout.rows,
        });
    }
    var launch_start_row = start_row;
    const effective_startup_min_body_rows = if (cfg.takes_over_screen) kept: {
        // Scrolling here would move the old screen up until the first frame
        // clears it.
        debug_trace.logf("render", "launch_scrollback_push skipped start_row={d} reason=first_frame_clears_terminal", .{start_row});
        break :kept cfg.startup_min_body_rows;
    } else try prepareStartupViewport(
        cfg.shell,
        cfg.metrics,
        &launch_start_row,
        cfg.startup_min_body_rows,
    );
    // Enable keyboard/paste protocol modes and disable autowrap for the
    // interactive session. Shutdown restores each mode.
    try enableInteractiveTerminalModes(cfg.shell, cfg.metrics, true);
    try cfg.shell.initViewportWithReservedRows(cfg.metrics, launch_start_row, effective_startup_min_body_rows);

    return state;
}

fn prepareStartupViewport(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    launch_start_row: *u16,
    startup_min_body_rows: u16,
) !u16 {
    if (shell.layout.content_bottom > 0) {
        const reserve_rows = @min(startup_min_body_rows, shell.layout.content_bottom);
        const max_start_row = if (reserve_rows > 0)
            shell.layout.content_bottom - reserve_rows + 1
        else
            shell.layout.content_bottom;
        if (launch_start_row.* > max_start_row) {
            try pushLaunchRowsIntoScrollback(shell, metrics, launch_start_row.* - max_start_row);
            launch_start_row.* = max_start_row;
        }
    }
    return startup_min_body_rows;
}

fn pushLaunchRowsIntoScrollback(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    rows: u16,
) !void {
    if (rows == 0 or shell.layout.rows == 0) return;
    debug_trace.logf("render", "launch_scrollback_push rows={d} cols={d} content_bottom={d}", .{
        rows,
        shell.layout.cols,
        shell.layout.content_bottom,
    });
    var cursor_buf: [32]u8 = undefined;
    const cursor = try ui_terminal.moveCursorSequence(&cursor_buf, shell.layout.rows, 1);
    try writeLifecycleTerminalBytes(shell, metrics, cursor);

    var newlines: [64]u8 = undefined;
    @memset(newlines[0..], '\n');
    var remaining = rows;
    while (remaining > 0) {
        const count: u16 = @min(remaining, newlines.len);
        try writeLifecycleTerminalBytes(shell, metrics, newlines[0..count]);
        remaining -= count;
    }
}

const shutdown_hold_timeout_ms: i64 = 15_000;
const shutdown_hold_file_permissions = std.Io.File.Permissions.fromMode(0o600);

const ShutdownReleaseControls = struct {
    held_path: []const u8,
    release_path: []const u8,
};

fn shutdownReleaseControls(
    held_path: ?[]const u8,
    release_path: ?[]const u8,
) ?ShutdownReleaseControls {
    return .{
        .held_path = held_path orelse return null,
        .release_path = release_path orelse return null,
    };
}

fn writeShutdownMarker(path: []const u8) !void {
    var marker = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{
        .truncate = true,
        .permissions = shutdown_hold_file_permissions,
    });
    defer marker.close(io_mod.getIo());
    try marker.writeStreamingAll(io_mod.getIo(), "shutdown_release_held");
    try marker.sync(io_mod.getIo());
}

// Test-only barrier holding `shutdownInteractiveShell` before `disableRawMode`
// (`tests/e2e/tui-resume.test.ts`); compiled out of libfx and returns after one
// getenv when unset. Move onto `test_markers.zig` after PR #2295 merges.
var before_disable_raw_test_hook: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

fn holdBeforeDisableRawMode() void {
    if (builtin.is_test) {
        if (before_disable_raw_test_hook) |hook| hook();
    }
    if (comptime build_options.libfx) return;
    const controls = shutdownReleaseControls(
        io_mod.getenvAbsolutePath("FX_TEST_SHUTDOWN_RELEASE_HELD"),
        io_mod.getenvAbsolutePath("FX_TEST_SHUTDOWN_RELEASE_RELEASE"),
    ) orelse return;
    writeShutdownMarker(controls.held_path) catch return;

    const deadline = io_mod.milliTimestamp() + shutdown_hold_timeout_ms;
    while (io_mod.milliTimestamp() < deadline) {
        if (std.Io.Dir.accessAbsolute(io_mod.getIo(), controls.release_path, .{})) |_| break else |_| {}
        io_mod.sleep(std.time.ns_per_ms);
    }
}

pub fn shutdownInteractiveShell(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
) void {
    shutdownInteractiveShellWithOptions(terminal, shell, metrics, terminal_title, true);
}

/// Restores the terminal without removing TERM/HUP close handlers yet, so
/// `App.shutdownForProcessExit` keeps saving any active request until
/// persistence finishes (`tests/tla/tui_close/TuiClose.tla` `CloseSavesRequest`).
pub fn shutdownInteractiveShellForProcessExit(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
) void {
    shutdownInteractiveShellWithOptions(terminal, shell, metrics, terminal_title, false);
}

fn shutdownInteractiveShellWithOptions(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
    uninstall_close_handlers: bool,
) void {
    leaveAlternateScreens(terminal, shell, metrics);
    _ = writeLifecycleTerminalBytes(shell, metrics, normalExitRestoreSequence(io_mod.getenv("TMUX"))) catch {};
    terminal_title.clear();
    record_tape.shutdown();
    holdBeforeDisableRawMode();
    finishLeavingInteractiveMode(terminal, shell, metrics);
    terminal.uninstallResizeSignal();
    if (uninstall_close_handlers) uninstallAbnormalExitHandlers();
}

/// Stage timing for interactive shutdown. Each mark logs the delta since the
/// previous stage plus the total, so a slow exit names its stage in
/// FX_TRACE_LOG under the "shutdown" scope. Stages are also recorded in
/// memory and persisted at exit, so the next session's /trace report shows
/// the last shutdown breakdown without any flag.
pub const ShutdownStageTrace = struct {
    pub const max_recorded_stages = 16;

    pub const Stage = struct {
        name: []const u8,
        step_ms: i64,
        total_ms: i64,
    };

    started_ms: i64,
    last_ms: i64,
    stages: [max_recorded_stages]Stage = undefined,
    stages_len: usize = 0,

    pub fn init() ShutdownStageTrace {
        const now_ms = io_mod.milliTimestamp();
        return .{ .started_ms = now_ms, .last_ms = now_ms };
    }

    pub fn mark(self: *ShutdownStageTrace, stage: []const u8) void {
        const now_ms = io_mod.milliTimestamp();
        const step_ms = now_ms - self.last_ms;
        const total_ms = now_ms - self.started_ms;
        debug_trace.logf(
            "shutdown",
            "stage name={s} step_ms={d} total_ms={d}",
            .{ stage, step_ms, total_ms },
        );
        self.last_ms = now_ms;
        if (self.stages_len < max_recorded_stages) {
            self.stages[self.stages_len] = .{ .name = stage, .step_ms = step_ms, .total_ms = total_ms };
            self.stages_len += 1;
        }
    }

    pub fn recordedStages(self: *const ShutdownStageTrace) []const Stage {
        return self.stages[0..self.stages_len];
    }

    pub fn totalMs(self: *const ShutdownStageTrace) i64 {
        return self.last_ms - self.started_ms;
    }
};

/// Persists the shutdown breakdown for the next session's /trace report.
/// Best-effort: a diagnostics write failure must never fail exit.
pub fn writeLastShutdownReport(alloc: Allocator, trace: *const ShutdownStageTrace) void {
    writeLastShutdownReportInner(alloc, trace) catch |err| {
        debug_trace.logf("shutdown", "last shutdown report write failed err={s}", .{@errorName(err)});
    };
}

fn writeLastShutdownReportInner(alloc: Allocator, trace: *const ShutdownStageTrace) !void {
    const home = io_mod.homeDir() orelse return;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"version\":1,\"recorded_at_ms\":");
    try out.writer.print("{d}", .{io_mod.milliTimestamp()});
    try out.writer.writeAll(",\"total_ms\":");
    try out.writer.print("{d}", .{trace.totalMs()});
    try out.writer.writeAll(",\"stages\":[");
    for (trace.recordedStages(), 0..) |stage, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print(
            "{{\"name\":\"{s}\",\"step_ms\":{d},\"total_ms\":{d}}}",
            .{ stage.name, stage.step_ms, stage.total_ms },
        );
    }
    try out.writer.writeAll("]}");

    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }),
    };
    defer home_dir.close();
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
    defer fx_dir.close();
    var diagnostics = try io_mod.openOrCreateVerifiedPrivateDir(&fx_dir, profile_paths.diagnostics_dir_name);
    defer diagnostics.close();
    try io_mod.durableReplaceVerified(
        alloc,
        &diagnostics,
        profile_paths.last_shutdown_report_file_name,
        out.writer.buffered(),
    );
}

/// Reads the persisted shutdown breakdown for the /trace report. A home folder
/// that is not known reads as missing; the bytes are allocated in `alloc`.
pub fn readLastShutdownReport(alloc: Allocator) io_mod.FileRead {
    const home = io_mod.homeDir() orelse return .missing;
    const path = profile_paths.lastShutdownReportPath(alloc, home) catch return .unreadable;
    defer alloc.free(path);
    return readLastShutdownReportAt(alloc, path);
}

/// The most bytes of the saved shutdown report that the reader reads.
const last_shutdown_max_bytes = 64 * 1024;

/// Reads the shutdown breakdown at `path`, up to `last_shutdown_max_bytes`.
fn readLastShutdownReportAt(alloc: Allocator, path: []const u8) io_mod.FileRead {
    return io_mod.readRegularFile(alloc, path, last_shutdown_max_bytes);
}

test "last shutdown report read refuses a FIFO at once and reads a regular file" {
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fifo = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "last-shutdown.json" });
    const fifo_z = try arena.allocator().allocSentinel(u8, fifo.len, 0);
    @memcpy(fifo_z, fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo_z, 0o600));
    try std.testing.expect(std.meta.activeTag(readLastShutdownReportAt(arena.allocator(), fifo)) == .unreadable);

    const normal_name = "shutdown.json";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = normal_name, .data = "{\"total_ms\":1}" });
    const normal = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, normal_name });
    switch (readLastShutdownReportAt(arena.allocator(), normal)) {
        .bytes => |bytes| try std.testing.expectEqualStrings("{\"total_ms\":1}", bytes),
        else => return error.TestExpectedBytes,
    }
}

test "shutdown stage trace advances monotonically and records stages" {
    var trace = ShutdownStageTrace.init();
    trace.mark("first");
    try std.testing.expect(trace.last_ms >= trace.started_ms);
    trace.mark("second");
    try std.testing.expect(trace.last_ms >= trace.started_ms);
    try std.testing.expectEqual(@as(usize, 2), trace.recordedStages().len);
    try std.testing.expectEqualStrings("first", trace.recordedStages()[0].name);
}

test "shutdown stage trace bounds recorded stages" {
    var trace = ShutdownStageTrace.init();
    for (0..ShutdownStageTrace.max_recorded_stages + 4) |_| trace.mark("stage");
    try std.testing.expectEqual(ShutdownStageTrace.max_recorded_stages, trace.recordedStages().len);
}

/// Cooked-mode handoff for Ctrl-Z / SIGTSTP. Same terminal restore as
/// shutdown, but keeps signal handlers, title, and recording so resume can
/// continue the same session.
fn suspendTerminalForJobControl(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) void {
    leaveAlternateScreens(terminal, shell, metrics);
    _ = writeLifecycleTerminalBytes(shell, metrics, normalExitRestoreSequence(io_mod.getenv("TMUX"))) catch {};
    finishLeavingInteractiveMode(terminal, shell, metrics);
}

/// Raise SIGTSTP after restoring cooked mode; on SIGCONT rebuild interactive
/// terminal state and request a full repaint. Platforms without job-control
/// signals (same set as `supports_resize_signal`) are a no-op.
pub fn suspendToJobControl(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    footer_rows: u16,
    paste_events_enabled: bool,
) !void {
    if (!shell_runtime.supports_resize_signal) return;

    suspendTerminalForJobControl(terminal, shell, metrics);
    _ = std.c.raise(std.posix.SIG.TSTP);
    try resumeTerminalAfterJobControl(terminal, shell, metrics, footer_rows, paste_events_enabled);
}

fn leaveAlternateScreens(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) void {
    switch (terminal.alternate_screen_owner) {
        .none => {},
        .file_approval => _ = leaveApprovalScreen(terminal, shell, metrics) catch {},
        .full_transcript => _ = leaveFullTranscriptScreen(terminal, shell, metrics) catch {},
        .catalog_menu => _ = leaveCatalogMenuScreen(terminal, shell, metrics) catch {},
    }
}

fn finishLeavingInteractiveMode(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) void {
    shell.footer_viewport.eraseCurrentFrame(shell, metrics) catch {};
    terminal.disableRawMode();
    emitShutdownCleanupAndResume(shell, metrics);
}

/// Re-arm raw mode after a job-control continue, re-query layout in case the
/// terminal was resized while stopped, then request a full repaint.
fn resumeTerminalAfterJobControl(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    footer_rows: u16,
    paste_events_enabled: bool,
) !void {
    shell.layout = terminal.queryLayout(footer_rows) catch shell.layout;
    try terminal.captureOriginalTermios();
    try terminal.enableRawMode();
    try enableInteractiveTerminalModes(shell, metrics, paste_events_enabled);
    debug_trace.logf("app", "event=job_control_resume_redraw dropped=terminal_screen_and_scrollback reason=resumed_after_suspend", .{});
    try shell.requestTerminalReset(metrics);
    shell.render_requests.request(.first_frame);
}

fn enableInteractiveTerminalModes(shell: *TranscriptRuntime, metrics: *Metrics, paste_events_enabled: bool) !void {
    try writeLifecycleTerminalBytes(
        shell,
        metrics,
        ui_terminal.interactiveModeEnableSequenceWithPasteEvents(io_mod.getenv("TMUX"), paste_events_enabled),
    );
}

fn normalExitRestoreSequence(tmux: ?[]const u8) []const u8 {
    return if (tmux == null)
        normal_exit_restore
    else
        tmux_normal_exit_restore;
}

/// Full transcript steady state is `active`: the terminal owns the
/// full-transcript alternate screen and the shell projection is active.
/// The drift states exist only while a recovery or approval handoff path
/// is resolving a partially transitioned screen.
const FullTranscriptLifecycleState = enum {
    inactive,
    active,
    terminal_only,
    projection_only,
};

pub const FullTranscriptApprovalTransition = enum {
    inactive,
    closed,
    handed_off,
};

fn fullTranscriptLifecycleState(
    terminal: *const TerminalState,
    shell: *const TranscriptRuntime,
) FullTranscriptLifecycleState {
    const terminal_active = terminal.fullTranscriptScreenActive();
    const projection_active = shell.fullTranscriptActive();
    if (terminal_active and projection_active) return .active;
    if (terminal_active) return .terminal_only;
    if (projection_active) return .projection_only;
    return .inactive;
}

fn fullTranscriptActive(
    terminal: *const TerminalState,
    shell: *const TranscriptRuntime,
) bool {
    return fullTranscriptStateIsActive(fullTranscriptLifecycleState(terminal, shell));
}

fn fullTranscriptStateIsActive(state: FullTranscriptLifecycleState) bool {
    return state != .inactive;
}

fn fullTranscriptStateOwnsAlternateScreen(state: FullTranscriptLifecycleState) bool {
    return state == .active or state == .terminal_only;
}

fn fullTranscriptStateDrifted(state: FullTranscriptLifecycleState) bool {
    return state == .terminal_only or state == .projection_only;
}

pub fn closeFullTranscriptIfActive(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !bool {
    if (!fullTranscriptActive(terminal, shell)) return false;
    try closeFullTranscript(alloc, terminal, shell, metrics);
    return true;
}

pub fn recoverFullTranscriptDriftBeforeRender(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !bool {
    const state = fullTranscriptLifecycleState(terminal, shell);
    if (!fullTranscriptStateDrifted(state)) return false;

    debug_trace.logf(
        "full_transcript",
        "reconcile_before_render state={s} action=recover_to_inline",
        .{@tagName(state)},
    );
    try closeFullTranscript(alloc, terminal, shell, metrics);
    return true;
}

pub fn transitionFullTranscriptForApproval(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    approval_screen_active: bool,
) !FullTranscriptApprovalTransition {
    const state = fullTranscriptLifecycleState(terminal, shell);
    if (!fullTranscriptStateIsActive(state)) return .inactive;

    if (approval_screen_active and fullTranscriptStateOwnsAlternateScreen(state)) {
        try handoffFullTranscriptToApproval(alloc, terminal, shell, metrics);
        return .handed_off;
    }

    try closeFullTranscript(alloc, terminal, shell, metrics);
    return .closed;
}

pub fn enterApprovalScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .file_approval);
}

pub fn leaveApprovalScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .file_approval);
}

pub fn approvalInlineRestoreTransition(
    terminal: *const TerminalState,
) terminal_diff.FrameTerminalTransition {
    if (!terminal.fileApprovalScreenActive()) return .none;
    return .{ .restore_normal_screen = .{
        .mouse_tracking_active = terminal.alternate_mouse_tracking_active,
    } };
}

pub fn commitApprovalInlineRestore(terminal: *TerminalState) void {
    if (!terminal.fileApprovalScreenActive()) return;
    terminal.alternate_mouse_tracking_active = false;
    terminal.alternate_screen_owner = .none;
    terminal.alternate_frame_layout = .{};
}

pub fn setApprovalScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    enabled: bool,
) !void {
    try setAlternateScreenMouseTracking(terminal, shell, metrics, .file_approval, enabled);
}

pub fn enterCatalogMenuScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .catalog_menu);
}

pub fn leaveCatalogMenuScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .catalog_menu);
}

pub fn openFullTranscript(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    if (terminal.alternate_screen_owner != .none and !terminal.fullTranscriptScreenActive()) {
        return error.AlternateScreenAlreadyOwned;
    }

    try setFullTranscriptProjection(alloc, shell, .full);
    errdefer {
        if (terminal.fullTranscriptScreenActive()) {
            leaveFullTranscriptScreen(terminal, shell, metrics) catch {};
        }
        setFullTranscriptProjection(alloc, shell, .inline_mode) catch {};
    }

    try enterFullTranscriptScreen(terminal, shell, metrics);
}

pub fn closeFullTranscript(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    const primary_restore = shell.fullTranscriptPrimaryRestore();
    debug_trace.logf(
        "full_transcript",
        "close_full_transcript restore={s}",
        .{@tagName(primary_restore)},
    );
    if (terminal.fullTranscriptScreenActive()) {
        try leaveFullTranscriptScreen(terminal, shell, metrics);
    }
    try setFullTranscriptProjection(alloc, shell, .inline_mode);
    switch (primary_restore) {
        .changed => {},
        .exact => shell.retainRestoredPrimaryTranscript(),
        .resized => shell.repaintRestoredPrimaryTranscriptAfterResize(),
    }
}

pub fn handoffFullTranscriptToApproval(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    if (!fullTranscriptStateOwnsAlternateScreen(fullTranscriptLifecycleState(terminal, shell))) {
        return error.FullTranscriptScreenNotActive;
    }
    try setFullTranscriptScreenMouseTracking(terminal, shell, metrics, true);
    const from = shell.transcriptPresentationDepth();
    try setFullTranscriptProjection(alloc, shell, .inline_mode);
    debug_trace.logf(
        "full_transcript",
        "depth_transition from={s} to=inline route=root trigger=approval_handoff",
        .{switch (from) {
            .inline_mode => "inline",
            .full => "full",
        }},
    );
    terminal.alternate_screen_owner = .file_approval;
    terminal.alternate_frame_layout = .{};
}

fn setFullTranscriptProjection(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    depth: transcript_presentation.Depth,
) !void {
    _ = try shell.setTranscriptPresentationDepth(alloc, depth);
}

fn enterFullTranscriptScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .full_transcript);
}

fn leaveFullTranscriptScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .full_transcript);
}

fn setFullTranscriptScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    enabled: bool,
) !void {
    try setAlternateScreenMouseTracking(terminal, shell, metrics, .full_transcript, enabled);
}

fn enterAlternateScreen(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
) !void {
    if (terminal.alternate_screen_owner == owner) return;
    if (terminal.alternate_screen_owner != .none) return error.AlternateScreenAlreadyOwned;
    // Keep the flag set if the write fails so shutdown still attempts a restore.
    terminal.alternate_screen_owner = owner;
    terminal.alternate_frame_layout = .{};
    try writeLifecycleTerminalBytes(shell, metrics, alternate_screen_enter);
}

fn leaveAlternateScreen(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
) !void {
    if (terminal.alternate_screen_owner != owner) return;
    const restore = ui_terminal.alternateScreenLeaveSequence(
        terminal.alternate_mouse_tracking_active,
    );
    try writeLifecycleTerminalBytes(shell, metrics, restore);
    terminal.alternate_mouse_tracking_active = false;
    terminal.alternate_screen_owner = .none;
    terminal.alternate_frame_layout = .{};
}

fn setAlternateScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
    enabled: bool,
) !void {
    if (terminal.alternate_screen_owner != owner or
        terminal.alternate_mouse_tracking_active == enabled)
    {
        return;
    }
    if (enabled) {
        // Keep the state armed on an enable write failure so leave/shutdown
        // still attempts to restore the terminal mode.
        terminal.alternate_mouse_tracking_active = true;
        try writeLifecycleTerminalBytes(shell, metrics, alternate_mouse_tracking_enter);
        return;
    }

    // Keep the state armed on a disable failure so leave/shutdown still
    // attempts to restore the terminal mode.
    try writeLifecycleTerminalBytes(
        shell,
        metrics,
        ui_terminal.alternate_mouse_tracking_leave_sequence,
    );
    terminal.alternate_mouse_tracking_active = false;
}

fn emitShutdownCleanupAndResume(shell: *TranscriptRuntime, metrics: *Metrics) void {
    if (shell.sync_updates_enabled) {
        _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?2026l") catch {};
    }
    _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?7h\x1b[0m") catch {};

    // Before a frame commits, this process has not drawn on the terminal, so
    // erasing from a clamped startup row or printing a newline would disturb
    // the previous screen (for example during an upgrade relaunch fallback).
    if (!shell.has_committed_frame and !shell.footer_viewport.has_frame) {
        // Best-effort visibility restore during shutdown; caller is already exiting.
        _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?25h") catch {};
        return;
    }

    var cursor_buf: [32]u8 = undefined;
    if (ui_terminal.moveCursorSequence(&cursor_buf, shutdownCleanupRow(shell), 1)) |cursor| {
        _ = writeLifecycleTerminalBytes(shell, metrics, cursor) catch {};
    } else |_| {}
    _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[J\x1b[?25h\n") catch {};
}

pub fn writeLifecycleTerminalBytes(shell: *TranscriptRuntime, metrics: *Metrics, bytes: []const u8) !void {
    shell.stdout_file.writeStreamingAll(io_mod.getIo(), bytes) catch |err| {
        if (ui_terminal.terminalGone(shell.stdout_file.handle, err)) return error.TerminalHungUp;
        return err;
    };
    if (shell.shadow_vt) |grid| {
        grid.feed(bytes) catch |err| debug_trace.logf(
            "render",
            "lifecycle_shadow_feed_drop bytes={d} err={s}",
            .{ bytes.len, @errorName(err) },
        );
    }
    record_tape.recordStdout(bytes);
    metrics.ansi_bytes += bytes.len;
}

fn shutdownCleanupRow(shell: *const TranscriptRuntime) u16 {
    const row = if (shell.footer_viewport.has_frame)
        shell.footer_viewport.geometry.top
    else
        shell.cursor_row;

    if (row == 0) return 1;
    if (shell.layout.rows == 0) return row;
    return @min(row, shell.layout.rows);
}

fn loadPermissionMode(configured: ?PermissionMode) PermissionMode {
    const fallback = configured orelse default_permission_mode;
    const mode = io_mod.getenv("FX_PERMISSION_MODE") orelse return fallback;
    return config_runtime.parsePermissionMode(mode) orelse fallback;
}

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
    return agent_steps.resolveMaxAgentStepsWithOverride(
        configured,
        fallback,
        io_mod.getenv("FX_MAX_AGENT_STEPS"),
    );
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

fn credentialOnboardingDisabled() bool {
    return env_settings.testSwitchOn(io_mod.getenv("FX_TEST_SKIP_ONBOARDING"));
}

fn soundEnvOverride() ?env_settings.SoundPreset {
    return env_settings.soundPreset(io_mod.getenv("FX_SOUND") orelse return null);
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

fn minimalLayout() types.Layout {
    return .{
        .rows = 1,
        .cols = 1,
        .content_bottom = 1,
        .divider_top_row = 1,
        .input_row = 1,
        .divider_bottom_row = 1,
        .hint_row = 1,
    };
}

test "minimal layout is safe for shutdown fallback" {
    const layout = minimalLayout();
    try std.testing.expectEqual(@as(u16, 1), layout.rows);
    try std.testing.expectEqual(@as(u16, 1), layout.cols);
    try std.testing.expectEqual(@as(u16, 1), layout.input_row);
}

test "lifecycle terminal writer updates bytes metrics and shadow" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "lifecycle.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 8,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
            .divider_bottom_row = 3,
            .hint_row = 4,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    try writeLifecycleTerminalBytes(&shell, &metrics, "x");
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 32);
    defer alloc.free(bytes);

    try std.testing.expectEqualStrings("x", bytes);
    try std.testing.expectEqual(@as(usize, 1), metrics.ansi_bytes);
    try std.testing.expectEqual(@as(u21, 'x'), shell.shadow_vt.?.cellAt(1, 1).?.codepoint);
}

test "approval alternate screen lifecycle restores the shadow terminal once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "approval-screen.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
            .divider_bottom_row = 3,
            .hint_row = 4,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal = TerminalState{};
    try writeLifecycleTerminalBytes(&shell, &metrics, "normal");

    try enterApprovalScreen(&terminal, &shell, &metrics);
    try enterApprovalScreen(&terminal, &shell, &metrics);
    try setApprovalScreenMouseTracking(&terminal, &shell, &metrics, true);
    try setApprovalScreenMouseTracking(&terminal, &shell, &metrics, true);
    try writeLifecycleTerminalBytes(&shell, &metrics, "approval");
    try leaveApprovalScreen(&terminal, &shell, &metrics);
    try leaveApprovalScreen(&terminal, &shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 256);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006l"));
    try std.testing.expect(!terminal.fileApprovalScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u21, 'n'), shell.shadow_vt.?.cellAt(1, 1).?.codepoint);
}

test "approval inline restore keeps ownership armed until frame commit" {
    var terminal = TerminalState{
        .alternate_screen_owner = .file_approval,
        .alternate_mouse_tracking_active = true,
        .alternate_frame_layout = .{ .layout_id = 51 },
    };

    switch (approvalInlineRestoreTransition(&terminal)) {
        .none => return error.TestExpectedApprovalRestore,
        .restore_normal_screen => |restore| {
            try std.testing.expect(restore.mouse_tracking_active);
        },
    }
    try std.testing.expect(terminal.fileApprovalScreenActive());
    try std.testing.expect(terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u64, 51), terminal.alternate_frame_layout.layout_id);

    commitApprovalInlineRestore(&terminal);
    try std.testing.expect(!terminal.fileApprovalScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try std.testing.expectEqual(
        terminal_diff.FrameTerminalTransition.none,
        approvalInlineRestoreTransition(&terminal),
    );
}

test "full transcript alternate screen preserves native selection and restores the shadow terminal once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "full-transcript-screen.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
            .divider_bottom_row = 3,
            .hint_row = 4,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal = TerminalState{
        .alternate_frame_layout = .{ .layout_id = 41 },
    };
    try enterFullTranscriptScreen(&terminal, &shell, &metrics);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try enterFullTranscriptScreen(&terminal, &shell, &metrics);
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    terminal.alternate_frame_layout.layout_id = 42;
    try leaveFullTranscriptScreen(&terminal, &shell, &metrics);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try leaveFullTranscriptScreen(&terminal, &shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 256);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1000h"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1006h"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1000l"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1006l"));
    try std.testing.expect(!terminal.fullTranscriptScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
}

test "skills menu alternate screen lifecycle restores the shadow terminal once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "skills-menu-screen.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
            .divider_bottom_row = 3,
            .hint_row = 4,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal = TerminalState{};
    try enterCatalogMenuScreen(&terminal, &shell, &metrics);
    try enterCatalogMenuScreen(&terminal, &shell, &metrics);
    try writeLifecycleTerminalBytes(&shell, &metrics, "skills");
    try leaveCatalogMenuScreen(&terminal, &shell, &metrics);
    try leaveCatalogMenuScreen(&terminal, &shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 256);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expect(!terminal.catalogMenuScreenActive());
    try std.testing.expectEqual(@as(u21, ' '), shell.shadow_vt.?.cellAt(1, 1).?.codepoint);
}

test "full transcript handoff to approval reuses the alternate screen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "full-transcript-to-approval-screen.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
            .divider_bottom_row = 3,
            .hint_row = 4,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal = TerminalState{};
    try writeLifecycleTerminalBytes(&shell, &metrics, "normal");
    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try writeLifecycleTerminalBytes(&shell, &metrics, "viewer");
    try std.testing.expect(shell.fullTranscriptActive());
    terminal.alternate_frame_layout.layout_id = 43;
    try handoffFullTranscriptToApproval(alloc, &terminal, &shell, &metrics);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try std.testing.expect(terminal.fileApprovalScreenActive());
    try std.testing.expect(!shell.fullTranscriptActive());
    try std.testing.expect(terminal.alternate_mouse_tracking_active);
    try writeLifecycleTerminalBytes(&shell, &metrics, "approval");
    try leaveApprovalScreen(&terminal, &shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 256);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006l"));
    try std.testing.expect(!terminal.fileApprovalScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u21, 'n'), shell.shadow_vt.?.cellAt(1, 1).?.codepoint);
}

test "full transcript transitions own terminal and projection together" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "full-transcript-transition.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
            .divider_bottom_row = 3,
            .hint_row = 4,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal = TerminalState{};

    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.active,
        fullTranscriptLifecycleState(&terminal, &shell),
    );
    try std.testing.expect(terminal.fullTranscriptScreenActive());
    try std.testing.expect(shell.fullTranscriptActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);

    try handoffFullTranscriptToApproval(alloc, &terminal, &shell, &metrics);
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.inactive,
        fullTranscriptLifecycleState(&terminal, &shell),
    );
    try std.testing.expect(terminal.fileApprovalScreenActive());
    try std.testing.expect(!shell.fullTranscriptActive());
    try std.testing.expect(terminal.alternate_mouse_tracking_active);
    try leaveApprovalScreen(&terminal, &shell, &metrics);
    try std.testing.expect(!terminal.fileApprovalScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);

    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try std.testing.expect(terminal.fullTranscriptScreenActive());
    try std.testing.expect(shell.fullTranscriptActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    shell.render_requests.clearReason(.footer);
    try closeFullTranscript(alloc, &terminal, &shell, &metrics);
    try closeFullTranscript(alloc, &terminal, &shell, &metrics);
    try std.testing.expect(!terminal.fullTranscriptScreenActive());
    try std.testing.expect(!shell.fullTranscriptActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    try std.testing.expect(!shell.transcript_band_dirty);
    try std.testing.expect(!shell.render_requests.hasReason(.transcript));
    try std.testing.expect(shell.render_requests.hasReason(.footer));

    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    shell.layout.cols += 1;
    shell.terminal_reset_pending = true;
    shell.resize_history_row_delta = 12;
    try closeFullTranscript(alloc, &terminal, &shell, &metrics);
    try std.testing.expect(shell.transcript_band_dirty);
    try std.testing.expect(shell.render_requests.hasReason(.transcript));
    try std.testing.expect(shell.terminal_reset_pending);
    try std.testing.expectEqual(@as(?i32, null), shell.resize_history_row_delta);
    shell.layout.cols -= 1;
    shell.terminal_reset_pending = false;
    shell.transcript_band_dirty = false;
    shell.render_requests.clearReason(.transcript);

    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    shell.markTranscriptContentDirty();
    try closeFullTranscript(alloc, &terminal, &shell, &metrics);
    try std.testing.expect(shell.transcript_band_dirty);
    try std.testing.expect(shell.render_requests.hasReason(.transcript));

    shell.stdout_file.close(io_mod.getIo());
    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 512);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006l"));
}

test "full transcript drift recovery is explicit and scoped to lifecycle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const terminal_only_path = "terminal-only.out";
    const terminal_only_file = try tmp.dir.createFile(io_mod.getIo(), terminal_only_path, .{ .truncate = true });
    var terminal_only_shell = TranscriptRuntime{
        .stdout_file = terminal_only_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
            .divider_bottom_row = 3,
            .hint_row = 4,
        },
    };
    defer terminal_only_shell.deinit(alloc);
    try terminal_only_shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal_only = TerminalState{ .alternate_screen_owner = .full_transcript };
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.terminal_only,
        fullTranscriptLifecycleState(&terminal_only, &terminal_only_shell),
    );
    try std.testing.expect(try recoverFullTranscriptDriftBeforeRender(
        alloc,
        &terminal_only,
        &terminal_only_shell,
        &metrics,
    ));
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.inactive,
        fullTranscriptLifecycleState(&terminal_only, &terminal_only_shell),
    );
    terminal_only_shell.stdout_file.close(io_mod.getIo());

    var terminal_only_read = try tmp.dir.openFile(io_mod.getIo(), terminal_only_path, .{});
    defer terminal_only_read.close(io_mod.getIo());
    const terminal_only_bytes = try io_mod.readFileToEnd(alloc, &terminal_only_read, 64);
    defer alloc.free(terminal_only_bytes);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(
            u8,
            terminal_only_bytes,
            ui_terminal.alternate_screen_leave_sequence,
        ),
    );

    const projection_only_path = "projection-only.out";
    const projection_only_file = try tmp.dir.createFile(io_mod.getIo(), projection_only_path, .{ .truncate = true });
    var projection_only_shell = TranscriptRuntime{
        .stdout_file = projection_only_file,
        .layout = terminal_only_shell.layout,
    };
    defer projection_only_shell.deinit(alloc);
    try setFullTranscriptProjection(alloc, &projection_only_shell, .full);

    var projection_only = TerminalState{};
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.projection_only,
        fullTranscriptLifecycleState(&projection_only, &projection_only_shell),
    );
    try std.testing.expect(try recoverFullTranscriptDriftBeforeRender(
        alloc,
        &projection_only,
        &projection_only_shell,
        &metrics,
    ));
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.inactive,
        fullTranscriptLifecycleState(&projection_only, &projection_only_shell),
    );
    projection_only_shell.stdout_file.close(io_mod.getIo());

    var projection_only_read = try tmp.dir.openFile(io_mod.getIo(), projection_only_path, .{});
    defer projection_only_read.close(io_mod.getIo());
    const projection_only_bytes = try io_mod.readFileToEnd(alloc, &projection_only_read, 64);
    defer alloc.free(projection_only_bytes);
    try std.testing.expectEqual(
        @as(usize, 0),
        std.mem.count(
            u8,
            projection_only_bytes,
            ui_terminal.alternate_screen_leave_sequence,
        ),
    );
}

test "abnormal exit restoration leaves the alternate screen" {
    try std.testing.expect(std.mem.startsWith(u8, abnormal_exit_restore, "\x1b[?2026l"));
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?2026l").? <
        std.mem.find(u8, abnormal_exit_restore, ui_terminal.alternate_screen_leave_sequence).?);
    try std.testing.expect(std.mem.startsWith(
        u8,
        normal_exit_restore,
        ui_terminal.theme_notification_disable_sequence ++ "\x1b[?2026l",
    ));
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?1000l") != null);
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?1006l") != null);
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?1049l") != null);
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?2031l") != null);
    try std.testing.expect(std.mem.find(u8, normal_exit_restore, "\x1b[?2031l") != null);
}

test "installed close handlers cover SIGINT as they cover SIGTERM" {
    if (!shell_runtime.supports_resize_signal) return error.SkipZigTest;
    var saved_int: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, null, &saved_int);
    defer std.posix.sigaction(std.posix.SIG.INT, &saved_int, null);

    installAbnormalExitHandlers(null, std.mem.zeroes(std.posix.termios));
    defer uninstallAbnormalExitHandlers();

    var int_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, null, &int_action);
    try std.testing.expectEqual(@as(?std.posix.Sigaction.handler_fn, closeSignalHandler), int_action.handler.handler);
}

test "uninstalling the close handlers keeps SIGINT's close handler" {
    if (!shell_runtime.supports_resize_signal) return error.SkipZigTest;
    var saved_int: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, null, &saved_int);
    defer std.posix.sigaction(std.posix.SIG.INT, &saved_int, null);

    installAbnormalExitHandlers(null, std.mem.zeroes(std.posix.termios));
    uninstallAbnormalExitHandlers();

    var int_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, null, &int_action);
    try std.testing.expectEqual(@as(?std.posix.Sigaction.handler_fn, closeSignalHandler), int_action.handler.handler);
}

test "the close path puts back the tty mode fx found at startup" {
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;
    const pty = try shell_runtime.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);

    const found = try io_mod.tcgetattr(pty.slave);
    found_termios = found;
    defer found_termios = null;

    var raw = found;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    try io_mod.tcsetattr(pty.slave, .NOW, raw);

    restoreFoundTty(pty.slave);

    const after = try io_mod.tcgetattr(pty.slave);
    try std.testing.expectEqual(found.lflag.ICANON, after.lflag.ICANON);
    try std.testing.expectEqual(found.lflag.ECHO, after.lflag.ECHO);
    try std.testing.expectEqual(found.lflag.ISIG, after.lflag.ISIG);
}

test "shutdown release test controls require both absolute paths" {
    try std.testing.expect(shutdownReleaseControls("/tmp/held", null) == null);
    try std.testing.expect(shutdownReleaseControls(null, "/tmp/release") == null);
    try std.testing.expect(shutdownReleaseControls("/tmp/held", "/tmp/release") != null);
}

test "shutdownInteractiveShell keeps TERM and HUP close handlers until after disableRawMode" {
    if (!shell_runtime.supports_resize_signal or !shell_runtime.supports_test_pty) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pty = try shell_runtime.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);

    var saved_int: std.posix.Sigaction = undefined;
    var saved_term: std.posix.Sigaction = undefined;
    var saved_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, null, &saved_int);
    std.posix.sigaction(std.posix.SIG.TERM, null, &saved_term);
    std.posix.sigaction(std.posix.SIG.HUP, null, &saved_hup);
    defer std.posix.sigaction(std.posix.SIG.INT, &saved_int, null);
    defer std.posix.sigaction(std.posix.SIG.TERM, &saved_term, null);
    defer std.posix.sigaction(std.posix.SIG.HUP, &saved_hup, null);

    const found = try io_mod.tcgetattr(pty.slave);
    installAbnormalExitHandlers(null, found);
    defer uninstallAbnormalExitHandlers();
    defer found_termios = null;

    var raw = found;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    try io_mod.tcsetattr(pty.slave, .NOW, raw);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_file = try tmp.dir.createFile(io_mod.getIo(), "shut.out", .{ .truncate = true });
    var shell = TranscriptRuntime{ .stdout_file = out_file };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{
        .stdin_fd = pty.slave,
        .original_termios = found,
        .raw_enabled = true,
    };

    const Probe = struct {
        var saw_term_during_raw: bool = false;
        var saw_hup_during_raw: bool = false;
        fn check() void {
            var act_term: std.posix.Sigaction = undefined;
            var act_hup: std.posix.Sigaction = undefined;
            std.posix.sigaction(std.posix.SIG.TERM, null, &act_term);
            std.posix.sigaction(std.posix.SIG.HUP, null, &act_hup);
            saw_term_during_raw = act_term.handler.handler == closeSignalHandler;
            saw_hup_during_raw = act_hup.handler.handler == closeSignalHandler;
        }
    };
    Probe.saw_term_during_raw = false;
    Probe.saw_hup_during_raw = false;
    before_disable_raw_test_hook = Probe.check;
    defer before_disable_raw_test_hook = null;

    shutdownInteractiveShell(&terminal, &shell, &metrics, host.unavailable_terminal_title);
    shell.stdout_file.close(io_mod.getIo());

    try std.testing.expect(Probe.saw_term_during_raw);
    try std.testing.expect(Probe.saw_hup_during_raw);
    try std.testing.expect(!terminal.raw_enabled);
    const after_tty = try io_mod.tcgetattr(pty.slave);
    try std.testing.expectEqual(found.lflag.ICANON, after_tty.lflag.ICANON);
    try std.testing.expectEqual(found.lflag.ECHO, after_tty.lflag.ECHO);
    try std.testing.expectEqual(found.lflag.ISIG, after_tty.lflag.ISIG);

    var term_after: std.posix.Sigaction = undefined;
    var hup_after: std.posix.Sigaction = undefined;
    var int_after: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, null, &term_after);
    std.posix.sigaction(std.posix.SIG.HUP, null, &hup_after);
    std.posix.sigaction(std.posix.SIG.INT, null, &int_after);
    try std.testing.expectEqual(saved_term.handler.handler, term_after.handler.handler);
    try std.testing.expectEqual(saved_hup.handler.handler, hup_after.handler.handler);
    try std.testing.expectEqual(@as(?std.posix.Sigaction.handler_fn, closeSignalHandler), int_after.handler.handler);
}

test "shutdownInteractiveShellForProcessExit keeps TERM and HUP close handlers until uninstall" {
    if (!shell_runtime.supports_resize_signal or !shell_runtime.supports_test_pty) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pty = try shell_runtime.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);

    var saved_int: std.posix.Sigaction = undefined;
    var saved_term: std.posix.Sigaction = undefined;
    var saved_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, null, &saved_int);
    std.posix.sigaction(std.posix.SIG.TERM, null, &saved_term);
    std.posix.sigaction(std.posix.SIG.HUP, null, &saved_hup);
    defer std.posix.sigaction(std.posix.SIG.INT, &saved_int, null);
    defer std.posix.sigaction(std.posix.SIG.TERM, &saved_term, null);
    defer std.posix.sigaction(std.posix.SIG.HUP, &saved_hup, null);

    const found = try io_mod.tcgetattr(pty.slave);
    installAbnormalExitHandlers(null, found);
    defer uninstallAbnormalExitHandlers();
    defer found_termios = null;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_file = try tmp.dir.createFile(io_mod.getIo(), "shut-pe.out", .{ .truncate = true });
    var shell = TranscriptRuntime{ .stdout_file = out_file };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{
        .stdin_fd = pty.slave,
        .original_termios = found,
        .raw_enabled = true,
    };

    shutdownInteractiveShellForProcessExit(&terminal, &shell, &metrics, host.unavailable_terminal_title);
    shell.stdout_file.close(io_mod.getIo());
    try std.testing.expect(!terminal.raw_enabled);

    var term_mid: std.posix.Sigaction = undefined;
    var hup_mid: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, null, &term_mid);
    std.posix.sigaction(std.posix.SIG.HUP, null, &hup_mid);
    try std.testing.expectEqual(@as(?std.posix.Sigaction.handler_fn, closeSignalHandler), term_mid.handler.handler);
    try std.testing.expectEqual(@as(?std.posix.Sigaction.handler_fn, closeSignalHandler), hup_mid.handler.handler);

    uninstallAbnormalExitHandlers();
    var term_end: std.posix.Sigaction = undefined;
    var hup_end: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, null, &term_end);
    std.posix.sigaction(std.posix.SIG.HUP, null, &hup_end);
    try std.testing.expectEqual(saved_term.handler.handler, term_end.handler.handler);
    try std.testing.expectEqual(saved_hup.handler.handler, hup_end.handler.handler);
}

test "exit and suspend restoration clear the program status record" {
    for ([_][]const u8{
        normal_exit_restore,
        tmux_normal_exit_restore,
        abnormal_exit_restore,
        tmux_abnormal_exit_restore,
    }) |restore| {
        try std.testing.expect(std.mem.find(u8, restore, program_status.clear_sequence) != null);
    }
}

test "terminal keyboard stack restore stays paired with enable policy" {
    try std.testing.expect(std.mem.find(u8, normalExitRestoreSequence(null), "\x1b[<u") != null);
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[<u") != null);
    try std.testing.expect(std.mem.find(u8, normalExitRestoreSequence(null), "\x1b[?5522l") != null);
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?5522l") != null);

    const tmux_restore = normalExitRestoreSequence("");
    try std.testing.expect(std.mem.find(u8, tmux_restore, "\x1b[<u") == null);
    try std.testing.expect(std.mem.find(u8, tmux_abnormal_exit_restore, "\x1b[<u") == null);
    try std.testing.expect(std.mem.find(u8, tmux_restore, "\x1b[?5522l") == null);
    try std.testing.expect(std.mem.find(u8, tmux_abnormal_exit_restore, "\x1b[?5522l") == null);
    try std.testing.expect(std.mem.find(u8, tmux_restore, "\x1b[?2004l") != null);
    try std.testing.expect(std.mem.find(u8, tmux_restore, "\x1b[>4;0m") != null);
}

test "every exit returns the default text color a theme set" {
    for ([_][]const u8{
        normalExitRestoreSequence(null),
        normalExitRestoreSequence(""),
        abnormal_exit_restore,
        tmux_abnormal_exit_restore,
    }) |restore| {
        try std.testing.expect(std.mem.find(u8, restore, ui_terminal.foreground_reset_sequence) != null);
    }
}

test "launch scrollback push creates top-of-viewport space" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "launch.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
    };
    defer shell.deinit(alloc);

    var metrics = Metrics{};
    try pushLaunchRowsIntoScrollback(&shell, &metrics, 3);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 1024);
    defer alloc.free(bytes);

    try std.testing.expectEqualStrings("\x1b[24;1H\n\n\n", bytes);
}

test "prepare startup viewport scrolls only the rows that do not fit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const fits_path = "fits.out";
    const fits_file = try tmp.dir.createFile(io_mod.getIo(), fits_path, .{ .truncate = true });
    var fits_shell = TranscriptRuntime{
        .stdout_file = fits_file,
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
    };
    defer fits_shell.deinit(alloc);

    var metrics = Metrics{};
    var fits_launch_row: u16 = 6;
    const fits_reservation = try prepareStartupViewport(&fits_shell, &metrics, &fits_launch_row, 11);
    fits_shell.stdout_file.close(io_mod.getIo());

    var fits_read = try tmp.dir.openFile(io_mod.getIo(), fits_path, .{});
    defer fits_read.close(io_mod.getIo());
    const fits_bytes = try io_mod.readFileToEnd(alloc, &fits_read, 1024);
    defer alloc.free(fits_bytes);

    try std.testing.expectEqual(@as(u16, 6), fits_launch_row);
    try std.testing.expectEqual(@as(u16, 11), fits_reservation);
    try std.testing.expectEqualStrings("", fits_bytes);

    const low_path = "low.out";
    const low_file = try tmp.dir.createFile(io_mod.getIo(), low_path, .{ .truncate = true });
    var low_shell = TranscriptRuntime{
        .stdout_file = low_file,
        .layout = fits_shell.layout,
    };
    defer low_shell.deinit(alloc);

    var low_launch_row: u16 = 15;
    const low_reservation = try prepareStartupViewport(&low_shell, &metrics, &low_launch_row, 11);
    low_shell.stdout_file.close(io_mod.getIo());

    var low_read = try tmp.dir.openFile(io_mod.getIo(), low_path, .{});
    defer low_read.close(io_mod.getIo());
    const low_bytes = try io_mod.readFileToEnd(alloc, &low_read, 1024);
    defer alloc.free(low_bytes);

    try std.testing.expectEqual(@as(u16, 10), low_launch_row);
    try std.testing.expectEqual(@as(u16, 11), low_reservation);
    try std.testing.expectEqualStrings("\x1b[24;1H\n\n\n\n\n", low_bytes);
}

test "prepare startup viewport with welcome reservation does not push ten blank lines" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "bottom.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 49,
            .cols = 146,
            .content_bottom = 45,
            .divider_top_row = 46,
            .input_row = 47,
            .divider_bottom_row = 48,
            .hint_row = 49,
        },
    };
    defer shell.deinit(alloc);

    var metrics = Metrics{};
    var launch_row: u16 = 45;
    _ = try prepareStartupViewport(&shell, &metrics, &launch_row, ui_render.welcome_message_reserved_rows);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 1024);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(u16, 2), ui_render.welcome_message_reserved_rows);
    try std.testing.expectEqual(@as(u16, 44), launch_row);
    try std.testing.expectEqualStrings("\x1b[49;1H\n", bytes);
}

test "shutdown cleanup erases from footer frame top after frame commit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "shutdown.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .sync_updates_enabled = false,
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .cursor_row = 6,
        .cursor_col = 1,
        .has_committed_frame = true,
    };
    defer shell.deinit(alloc);
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry = .{
        .top = 21,
        .top_divider = 21,
        .input_base = 22,
        .bottom_divider = 23,
        .hint = 24,
    };

    var metrics = Metrics{};
    emitShutdownCleanupAndResume(&shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 1024);
    defer alloc.free(bytes);

    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[6;1H\x1b[J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[21;1H\x1b[J") != null);
}

test "shutdown cleanup before first frame leaves existing screen untouched" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "shutdown_unpainted.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .sync_updates_enabled = false,
        .layout = .{
            .rows = 49,
            .cols = 146,
            .content_bottom = 45,
            .divider_top_row = 46,
            .input_row = 47,
            .divider_bottom_row = 48,
            .hint_row = 49,
        },
        .cursor_row = 35,
        .cursor_col = 1,
        .has_committed_frame = false,
    };
    defer shell.deinit(alloc);

    var metrics = Metrics{};
    emitShutdownCleanupAndResume(&shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 1024);
    defer alloc.free(bytes);

    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[35;1H") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[J") == null);
    try std.testing.expect(std.mem.findScalar(u8, bytes, '\n') == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[?25h") != null);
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

test "only a Keychain-backed Gateway credential is deferred past the first frame" {
    try std.testing.expect(keychainReadDeferrable(true, false, .gateway, .fx_login, false));
    try std.testing.expect(keychainReadDeferrable(true, false, .gateway, .stored_key, true));
    try std.testing.expect(keychainReadDeferrable(true, false, .gateway, null, false));
    // An environment credential wins automatic precedence without the Keychain.
    try std.testing.expect(!keychainReadDeferrable(true, false, .gateway, null, true));
    try std.testing.expect(!keychainReadDeferrable(true, false, .gateway, .ai_gateway_api_key, false));
    try std.testing.expect(!keychainReadDeferrable(true, false, .gateway, .vercel_oidc_token, false));
    try std.testing.expect(!keychainReadDeferrable(true, false, .codex, .fx_login, false));
    try std.testing.expect(!keychainReadDeferrable(true, true, .gateway, .fx_login, false));
    try std.testing.expect(!keychainReadDeferrable(false, false, .gateway, .fx_login, false));
}

fn keychainEnabledForTest(_: ?*anyopaque) bool {
    return false;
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
    // The real Keychain stays off; the fake store below reports it enabled.
    var env = try TestEnv.install(alloc, &.{
        .{ .key = "HOME", .value = home_root },
        .{ .key = "FX_PROVIDER", .value = "" },
        .{ .key = "FX_DISABLE_KEYCHAIN", .value = "1" },
    });
    defer env.deinit();

    var keychain_store = host.unavailable_secret_store;
    keychain_store.is_disabled_fn = keychainEnabledForTest;
    for ([_]KeychainRead{ .blocking, .deferred }) |keychain_read| {
        var state = try loadStartupStateWithKeychainRead(alloc, oauth_transport.unavailable_provider, keychain_store, try alloc.dupe(u8, workspace_root), "default/model", 25, .local, null, .stored, null, null, keychain_read, &.{});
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
}

fn writeFixtureFile(dir: std.Io.Dir, sub_path: []const u8, text: []const u8) !void {
    var file = try dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), text);
}

test "writeLifecycleTerminalBytes returns TerminalHungUp when the terminal hangs up" {
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const pty = try shell_runtime.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    var shell = TranscriptRuntime{ .stdout_file = slave };
    defer shell.deinit(std.testing.allocator);
    var metrics = Metrics{};

    try writeLifecycleTerminalBytes(&shell, &metrics, "abc");

    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expectError(error.TerminalHungUp, writeLifecycleTerminalBytes(&shell, &metrics, "abc"));
}
