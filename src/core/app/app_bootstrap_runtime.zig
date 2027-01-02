const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const agents = @import("../agents/agents.zig");
const build_options = @import("build_options");
const app_lifecycle = @import("app_lifecycle.zig");
const startup_state = @import("../config/startup_state.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const app_input_runtime = @import("app_input_runtime.zig");
const app_instances_runtime = @import("app_instances_runtime.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const app_render_runtime = @import("app_render_runtime.zig");
const skill_loading = @import("../skills/skill_loading.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_auth_runtime = @import("app_auth_runtime.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const config_runtime = @import("../config/config_runtime.zig");
const model_provider = @import("../config/model_provider.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const sandbox_policy = @import("../runner/runner.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const record_tape = @import("../workspace/record_tape.zig");
const statusline_identity = @import("../workspace/statusline_identity.zig");
const shared_io = @import("../shared/io.zig");
const mcp_host = @import("../mcp_host/host.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const permissions = @import("../permissions/permissions.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const types = @import("../shared/types.zig");
const session_codec = @import("../session/session_codec.zig");
const auto_upgrade = @import("../upgrade/auto_upgrade.zig");
const update_target = @import("../upgrade/update_target.zig");
const core_input_runtime = @import("../input/runtime.zig");
const ui_render = @import("../../ui/render.zig");
const ui_input = @import("../../ui/input/runtime.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const app_theme_runtime = @import("app_theme_runtime.zig");
const shared_theme = @import("../shared/theme.zig");
const themes = @import("../themes/themes.zig");

const Allocator = std.mem.Allocator;

const SessionAssemblyMcpServer = struct {
    name: []const u8,
    connection: []const u8,
    tools: ?usize,
};

const SessionAssemblyFacts = struct {
    provider: []const u8,
    model: []const u8,
    effort: []const u8,
    system_prompt_bytes: ?usize,
    tool_names: []const []const u8,
    /// Null while the launch skill discovery is still running.
    skill_count: ?usize,
    mcp_servers: []const SessionAssemblyMcpServer,
};

const session_tool_name_preview_max = 8;
const session_mcp_server_preview_max = 10;

/// Pure formatter for the full-only session assembly record. Facts in,
/// bounded body text out; no I/O, no app state.
fn writeSessionAssemblyBody(
    writer: *std.Io.Writer,
    facts: SessionAssemblyFacts,
) !void {
    try writer.print("provider: {s} · model: {s} · effort: {s}\n", .{
        facts.provider,
        facts.model,
        facts.effort,
    });
    if (facts.system_prompt_bytes) |bytes| {
        try writer.print("system prompt: {d} bytes\n", .{bytes});
    }
    try writer.print("tools the model can use: {d}", .{facts.tool_names.len});
    if (facts.tool_names.len > 0) {
        try writer.writeAll(" (");
        const shown = @min(facts.tool_names.len, session_tool_name_preview_max);
        for (facts.tool_names[0..shown], 0..) |name, index| {
            if (index > 0) try writer.writeAll(", ");
            try writer.writeAll(name);
        }
        if (facts.tool_names.len > shown) {
            try writer.print(", +{d} more", .{facts.tool_names.len - shown});
        }
        try writer.writeAll(")");
    }
    try writer.writeByte('\n');
    if (facts.skill_count) |count| {
        try writer.print("skills the model can open: {d}\n", .{count});
    } else {
        try writer.writeAll("skills: still loading\n");
    }
    if (facts.mcp_servers.len == 0) {
        try writer.writeAll("MCP servers: none");
        return;
    }
    try writer.writeAll("MCP servers: ");
    const shown = @min(facts.mcp_servers.len, session_mcp_server_preview_max);
    for (facts.mcp_servers[0..shown], 0..) |server, index| {
        if (index > 0) try writer.writeAll(", ");
        try writer.writeAll(server.name);
        try writer.writeAll(" (");
        try writer.writeAll(server.connection);
        if (server.tools) |tools| try writer.print(", {d} tools", .{tools});
        try writer.writeAll(")");
    }
    if (facts.mcp_servers.len > shown) {
        try writer.print(", +{d} more", .{facts.mcp_servers.len - shown});
    }
}

const CapabilityProviders = struct {
    load_mcp_host: ?mcp_host.LoadFn = null,
    skill_root_policy: skill_contract.RootPolicy,
    terminal_title: host.TerminalTitle,
};

fn BootstrapDeps(comptime App: type) type {
    return struct {
        const BootstrapInteractiveAppFn = *const fn (app_lifecycle.BootstrapConfig) anyerror!startup_state.StartupState;
        const ConfigureSessionPreferencesFn = *const fn (
            *App,
            model_provider.ProviderId,
            []const u8,
            config_runtime.ModelSource,
            []const u8,
            types.ReasoningEffort,
            bool,
            bool,
            bool,
            ?bool,
            ?types.ReasoningEffort,
            ?bool,
            ?model_provider.ProviderId,
        ) anyerror!void;
        const InitializePersistenceFn = *const fn (*App, bool) anyerror!void;
        const LoadSkillsFn = *const fn (
            Allocator,
            []const u8,
            skill_contract.RootPolicy,
        ) skill_loading.LoadSkillsError!skill_loading.LoadedSkills;
        const WelcomeMessageFn = *const fn (Allocator) anyerror![]u8;
        const BeginFreshPersistedSessionFn = *const fn (*App) anyerror!void;
        const EnableSessionStoresFn = *const fn (*App) void;
        const FinishLaunchViewportFn = *const fn (*App, LaunchRows) anyerror!void;
        bootstrap_interactive_app: BootstrapInteractiveAppFn,
        configure_session_preferences: ConfigureSessionPreferencesFn,
        initialize_persistence: InitializePersistenceFn,
        load_mcp_host: ?mcp_host.LoadFn = null,
        load_skills: LoadSkillsFn,
        skill_root_policy: skill_contract.RootPolicy,
        welcome_message: WelcomeMessageFn,
        begin_fresh_persisted_session: BeginFreshPersistedSessionFn,
        enable_session_stores: EnableSessionStoresFn,
        /// Places fx's first row right before the first frame
        /// (`app_lifecycle.finishLaunchViewport`).
        finish_launch_viewport: FinishLaunchViewportFn,
        terminal_title: host.TerminalTitle,
    };
}

/// The rows the launch keeps free below fx's first row.
const LaunchRows = struct {
    startup_min_body_rows: u16,
    takes_over_screen: bool,
};

/// The input runtime's launch cursor, for an app that has one.
fn launchCursorOf(app: anytype) ?*shell_runtime.launch_cursor.LaunchCursor {
    const App = @TypeOf(app.*);
    if (comptime !@hasField(App, "terminal_input_runtime")) return null;
    return &app.terminal_input_runtime.terminal_launch_cursor;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        const LaunchOverrides = struct {
            provider: ?model_provider.ProviderId = null,
            model: ?[]const u8 = null,
            effort: ?types.ReasoningEffort = null,
            /// `model` or `effort` came from the launch profile rather than
            /// `--model`, `--effort`, or `FX_MODEL`. The first instance starts
            /// with them, but later instances don't inherit them as the
            /// process's choice, so `/launch <profile>` applies its own.
            model_from_profile: bool = false,
            effort_from_profile: bool = false,
            fast: ?bool = null,
            ultrafast: ?bool = null,
            /// Borrowed from the launch arguments; StartupState dupes on apply.
            provider_order: ?[]const []const u8 = null,
            provider_strict: ?bool = null,
            /// `--permission-mode` for this launch; the saved mode is untouched.
            permission_mode: ?types.PermissionMode = null,
            /// This launch replaces an older build after an update
            /// (`--upgrade-relaunch`), so it takes over that build's screen.
            upgrade_relaunch: bool = false,
        };

        pub fn bootstrap(
            app: *App,
            agent: *AppAgent,
            footer_rows: u16,
            default_model: []const u8,
            default_agent_step_limit: usize,
            resize_handler: app_lifecycle.ResizeHandler,
            capability_providers: CapabilityProviders,
            launch_overrides: LaunchOverrides,
        ) !void {
            try bootstrapWithDeps(
                app,
                agent,
                footer_rows,
                default_model,
                default_agent_step_limit,
                resize_handler,
                defaultDeps(capability_providers),
                launch_overrides,
            );
        }

        fn defaultDeps(capability_providers: CapabilityProviders) BootstrapDeps(App) {
            return .{
                .bootstrap_interactive_app = bootstrapInteractiveAppDefault,
                .configure_session_preferences = configureSessionPreferencesDefault,
                .initialize_persistence = initializePersistenceDefault,
                .load_mcp_host = capability_providers.load_mcp_host,
                .load_skills = skill_loading.loadSkills,
                .skill_root_policy = capability_providers.skill_root_policy,
                .welcome_message = welcomeMessageDefault,
                .begin_fresh_persisted_session = beginFreshPersistedSessionDefault,
                .enable_session_stores = enableSessionStoresDefault,
                .finish_launch_viewport = finishLaunchViewportDefault,
                .terminal_title = capability_providers.terminal_title,
            };
        }

        fn bootstrapInteractiveAppDefault(cfg: app_lifecycle.BootstrapConfig) !startup_state.StartupState {
            return app_lifecycle.bootstrapInteractiveApp(cfg);
        }

        fn finishLaunchViewportDefault(app: *App, rows: LaunchRows) !void {
            try app_lifecycle.finishLaunchViewport(.{
                .terminal = &app.terminal,
                .shell = &app.shell,
                .metrics = &app.metrics,
                .launch_cursor = launchCursorOf(app),
                .startup_min_body_rows = rows.startup_min_body_rows,
                .takes_over_screen = rows.takes_over_screen,
            });
        }

        fn initializePersistenceDefault(
            app: *App,
            required: bool,
        ) !void {
            try app_session_runtime.Runtime(App).initializePersistence(
                app,
                &app.main_agent,
                required,
            );
        }

        fn configureSessionPreferencesDefault(
            app: *App,
            provider: model_provider.ProviderId,
            configured_model: []const u8,
            model_source: config_runtime.ModelSource,
            selected_model: []const u8,
            effort: types.ReasoningEffort,
            fast_mode: bool,
            fast_mode_model_bound: bool,
            configured_ultrafast_mode: bool,
            ultrafast_process_override: ?bool,
            effort_process_override: ?types.ReasoningEffort,
            fast_process_override: ?bool,
            provider_process_override: ?model_provider.ProviderId,
        ) !void {
            try app_session_runtime.Runtime(App).configureStartupPreferences(
                app,
                &app.main_agent,
                provider,
                configured_model,
                model_source,
                selected_model,
                effort,
                fast_mode,
                fast_mode_model_bound,
                configured_ultrafast_mode,
                ultrafast_process_override,
                effort_process_override,
                fast_process_override,
                provider_process_override,
            );
        }

        fn welcomeMessageDefault(alloc: Allocator) ![]u8 {
            return ui_render.welcomeMessage(alloc);
        }

        fn beginFreshPersistedSessionDefault(app: *App) !void {
            try app_session_runtime.Runtime(App).beginInstanceSession(app, &app.main_agent);
        }

        fn enableSessionStoresDefault(app: *App) void {
            app_session_runtime.Runtime(App).enableSessionStores(app, &app.main_agent);
        }

        // Neutral one-line summary inline; the full detail stays behind Ctrl+O.
        fn writeCollapsedStartupNotice(app: *App, topic: []const u8, summary_lead: []const u8, detail: []const u8) !void {
            const summary = try app.alloc.print("{s} (ctrl+o to view)", .{summary_lead});
            defer app.alloc.free(summary);
            try app.writeDomainNotice(.{ .topic = topic, .tone = .neutral, .body = summary }, true);
            try app.writeDomainNotice(.{ .topic = topic, .tone = .neutral, .body = detail, .visibility = .full_only }, true);
        }

        /// Starts skill discovery on the catalog refresh worker so the first
        /// frame does not wait for it, and queues the discovery notice for
        /// when it lands. Prompts already wait for a current catalog. Returns
        /// false when the host loads skills inline.
        fn beginStartupSkillsLoad(app: *App) !bool {
            if (comptime host_target.is_wasm or !@hasDecl(App, "requestSkillsRefresh")) return false;
            const dir = (try skill_loading.resolveManagedSkillsDir(std.heap.c_allocator)) orelse return false;
            // An empty catalog records the managed directory the refresh scans.
            app.skills.replaceLoaded(std.heap.c_allocator, dir, &.{}, &.{}) catch |err| {
                std.heap.c_allocator.free(dir);
                return err;
            };
            const generation = try app.requestSkillsRefresh();
            try app.skills.queueRefreshAction(std.heap.c_allocator, generation, .startup_notice);
            return true;
        }

        /// Records skill discovery issues. Unreadable roots and unreadable skill
        /// entries are shown inline as warnings so the user knows what was
        /// skipped and why (RULES D10); metadata and link diagnostics stay in the
        /// full transcript because most roots belong to other agent tools.
        /// Claiming the body keeps later refreshes and skill calls from repeating it.
        pub fn writeSkillDiagnosticsNotice(app: *App, agent: *AppAgent) !void {
            if (app.skills.diagnostics.len == 0) return;
            var notice_writer: std.Io.Writer.Allocating = .init(app.alloc);
            defer notice_writer.deinit();
            skill_runtime.writeDiagnosticSummary(app.alloc, &notice_writer.writer, app.skills.diagnostics) catch return error.OutOfMemory;
            const skills_body = notice_writer.toOwnedSlice() catch return error.OutOfMemory;
            defer app.alloc.free(skills_body);
            if (comptime agents.hasAgentField(App, "session") and @hasDecl(@TypeOf(agent.session), "claimContextNotice")) {
                if (!try agent.session.claimContextNotice(app.alloc, skills_body)) return;
            }
            const inline_notice = skill_runtime.hasUnreadableDiagnostic(app.skills.diagnostics);
            try app.writeDomainNotice(.{
                .topic = "skills",
                .tone = if (inline_notice) .warning else .neutral,
                .body = skills_body,
                .visibility = if (inline_notice) .compact_and_full else .full_only,
            }, true);
        }

        /// Hands a Keychain-backed launch credential to an auth worker so the
        /// first frame does not wait for it. Resumed sessions, and launches
        /// whose worker cannot start, resolve it inline as before. Returns
        /// whether the credential is still pending.
        fn beginDeferredCredential(app: *App, startup: *startup_state.StartupState) !bool {
            const request = startup.deferred_credential orelse return false;
            startup.deferred_credential = null;
            if (comptime @hasDecl(@TypeOf(app.auth), "beginStartupCredentialLoad")) {
                if (app.requested_resume == null and app.auth.beginStartupCredentialLoad(request)) return true;
            }
            const resolution = try credentials.resolveForProvider(
                app.alloc,
                oauth_transport.unavailable_provider,
                if (comptime @hasDecl(App, "secretStore")) app.secretStore() else host.unavailable_secret_store,
                .stored,
                request.provider,
                request.preferred,
            );
            startup.credential = resolution.credential;
            startup.credential_load_failure = resolution.failure;
            startup.stored_key_status = resolution.stored_key_status;
            startup.fx_login_status = resolution.fx_login_status;
            return false;
        }

        /// Writes one full-only record describing what this session assembled:
        /// provider/model/effort, system prompt size, advertised tools, skill
        /// catalog size, and MCP server states. Live-session only; resume does
        /// not replay it, matching other full-only startup detail.
        fn writeSessionAssemblyNotice(app: *App, agent: *AppAgent, provider_label: []const u8) !void {
            var mcp_servers: std.ArrayList(SessionAssemblyMcpServer) = .empty;
            // Names are duped: the statuses are released with their arena
            // before the body is rendered.
            defer {
                for (mcp_servers.items) |server| app.alloc.free(server.name);
                mcp_servers.deinit(app.alloc);
            }
            // Names, states and tool counts only: the first frame never waits
            // for saved logins to be read.
            if (comptime @hasDecl(App, "mcpHostStatusesNow")) {
                var statuses_arena: std.heap.ArenaAllocator = .init(app.alloc);
                defer statuses_arena.deinit();
                const statuses = app.mcpHostStatusesNow(statuses_arena.allocator()) catch |err| blk: {
                    debug_trace.logf("bootstrap", "session assembly mcp statuses failed err={t}", .{err});
                    break :blk null;
                };
                if (statuses) |list| for (list) |status| {
                    const name = try app.alloc.dupe(u8, status.name);
                    errdefer app.alloc.free(name);
                    try mcp_servers.append(app.alloc, .{
                        .name = name,
                        .connection = @tagName(status.state),
                        .tools = status.tools,
                    });
                };
            }
            const system_prompt_bytes: ?usize = if (comptime @hasDecl(App, "promptPolicy"))
                app.promptPolicy(agent).system_prompt.len
            else
                null;
            const tool_names: []const []const u8 = if (comptime @hasDecl(App, "toolAdvertisementSet"))
                app.toolAdvertisementSet(agent).order
            else
                &.{};
            const effort_label: []const u8 = if (comptime agents.hasAgentField(App, "effort"))
                agent.effort.label()
            else
                "auto";
            var body: std.Io.Writer.Allocating = .init(app.alloc);
            defer body.deinit();
            try writeSessionAssemblyBody(&body.writer, .{
                .provider = provider_label,
                .model = provider_runtime.modelOf(app, agent),
                .effort = effort_label,
                .system_prompt_bytes = system_prompt_bytes,
                .tool_names = tool_names,
                .skill_count = if (app.skills.refreshActive()) null else app.skills.items.len,
                .mcp_servers = mcp_servers.items,
            });
            try app.writeDomainNotice(.{
                .topic = "session",
                .tone = .neutral,
                .body = body.written(),
                .visibility = .full_only,
            }, true);
        }

        fn bootstrapWithDeps(
            app: *App,
            agent: *AppAgent,
            footer_rows: u16,
            default_model: []const u8,
            default_agent_step_limit: usize,
            resize_handler: app_lifecycle.ResizeHandler,
            deps: BootstrapDeps(App),
            launch_overrides: LaunchOverrides,
        ) !void {
            errdefer app.deinit();

            const launch_rows: LaunchRows = .{
                .startup_min_body_rows = if (app.requested_resume != null) 0 else ui_render.welcome_message_reserved_rows,
                .takes_over_screen = launch_overrides.upgrade_relaunch,
            };
            var startup = try deps.bootstrap_interactive_app(.{
                .alloc = app.alloc,
                .terminal = &app.terminal,
                .shell = &app.shell,
                .metrics = &app.metrics,
                .terminal_title = deps.terminal_title,
                .footer_rows = footer_rows,
                .launch_cursor = launchCursorOf(app),
                .default_model = default_model,
                .default_agent_step_limit = default_agent_step_limit,
                .secret_store = if (comptime @hasDecl(App, "secretStore"))
                    app.secretStore()
                else
                    host.unavailable_secret_store,
                .auth_mode = if (comptime @hasDecl(@TypeOf(app.auth), "authMode"))
                    app.auth.authMode()
                else
                    .local,
                .resize_handler = resize_handler,
                .fx_version = App.app_version,
                .provider_override = launch_overrides.provider,
                .model_override = launch_overrides.model,
            });
            defer startup.deinit(app.alloc);

            // Later instances start from the selection a launch profile's
            // model replaced for the first one. Owned.
            var seed_model: ?[]u8 = null;
            defer if (seed_model) |model| app.alloc.free(model);
            const seed_model_source = startup.model_source;
            if (launch_overrides.model) |model| {
                if (launch_overrides.model_from_profile) seed_model = try app.alloc.dupe(u8, startup.selected_model);
                try startup.applyLaunchModelOverride(app.alloc, model);
            }

            app.workspace_root = startup.takeWorkspaceRoot();
            if (comptime @hasDecl(App, "adoptWorkspaceAccess")) {
                app.adoptWorkspaceAccess(startup.takeWorkspaceAccess());
            }
            const credential_deferred = try beginDeferredCredential(app, &startup);
            // Sign-outs a provider did not confirm are revoked on a worker, so
            // the first frame does not wait for them (`pending_revocation`).
            if (comptime @hasDecl(@TypeOf(app.auth), "beginKeptSignOutRetry")) app.auth.beginKeptSignOutRetry();
            if (startup.takeCredential()) |credential_value| {
                var credential = credential_value;
                defer credential.deinit(app.alloc);
                _ = app.auth.adoptCredential(app.alloc, &credential);
            }
            app.auth.recordStartupStatus(
                startup.stored_key_status,
                startup.fx_login_status,
                startup.credential_load_failure,
                startup.credential_onboarding_skipped,
            );
            // A deferred credential runs the inventory and onboarding steps
            // when it arrives, so the first frame does not wait for them. An
            // active credential needs no onboarding, so a fresh launch probes
            // the other sources after its first frame.
            const can_defer_inventory = comptime @hasDecl(@TypeOf(app.auth), "deferStartupSourceInventory");
            const inventory_deferred = can_defer_inventory and
                !credential_deferred and
                app.requested_resume == null and
                app.auth.view().active_source != null;
            if (comptime can_defer_inventory) {
                if (inventory_deferred) app.auth.deferStartupSourceInventory();
            }
            if (!credential_deferred and !inventory_deferred) {
                if (comptime @hasDecl(@TypeOf(app.auth), "refreshSourceInventory")) {
                    app.auth.refreshSourceInventory(app.alloc) catch |err| {
                        debug_trace.logf("auth", "startup source inventory refresh failed err={t}", .{err});
                    };
                } else if (comptime @hasDecl(@TypeOf(app.auth), "refreshChatGptSourceInventory")) {
                    app.auth.refreshChatGptSourceInventory(app.alloc) catch |err| {
                        debug_trace.logf("auth", "startup source inventory refresh failed err={t}", .{err});
                    };
                }
                const startup_auth_view = app.auth.view();
                if (startup_auth_view.active_source == null and !startup_auth_view.onboarding_skipped) {
                    app.auth.openOnboardingPicker(app.alloc);
                }
            }
            if (comptime @hasField(App, "terminal_input_runtime") and @hasField(App, "terminal")) {
                // Own theme protocol bytes even under FX_THEME; probing stays gated.
                app.terminal_input_runtime.terminal_theme_monitor.start();
                if (startup.theme_background_probe_write_uncertain) {
                    app.terminal_input_runtime.terminal_theme_monitor.noteDa1WriteUncertain();
                } else if (startup.theme_background_probe_asked) {
                    app.terminal_input_runtime.terminal_theme_monitor.noteLaunchBackgroundQuerySent(null, shared_io.milliTimestamp());
                } else if (comptime !host_target.is_wasm) {
                    if (app.terminal.tty_writer != null) if (app.terminal.requestThemeResponseFence()) |_| app.terminal_input_runtime.terminal_theme_monitor.noteLaunchDa1Sent(shared_io.milliTimestamp()) else |_| app.terminal_input_runtime.terminal_theme_monitor.noteDa1WriteUncertain();
                }
                // tmux answers the color-scheme report from its pane's
                // background, which fx's own OSC 11 sets.
                app.terminal_input_runtime.terminal_theme_monitor.report_follows_background = shared_io.getenv("TMUX") != null;
                // A terminal that only names itself kitty or Ghostty may have
                // inherited the name: only its answer turns tool images on.
                if (comptime experiment_build.included and @hasField(App, "tool_image_display")) {
                    if (app.tool_image_display != null) {
                        app.terminal_input_runtime.terminal_theme_monitor.expectImageReply();
                        app.terminal.requestImageSupport() catch |err| {
                            debug_trace.logf("terminal", "image query failed err={t}", .{err});
                        };
                    }
                }
                if (startup.theme_monitor_enabled) {
                    if (startup.theme_background_probe_asked) {
                        // Send mode 2031 and the color-scheme query once the
                        // launch background probe's DA1 fence (or deadline)
                        // finishes, keeping the terminal's launch replies in
                        // order without blocking the first frame.
                        app.terminal_input_runtime.terminal_theme_monitor.holdSchemeRequest();
                    } else {
                        app.terminal.enableThemeNotifications() catch |err| {
                            debug_trace.logf("theme", "theme_notification_enable_failed err={t}", .{err});
                        };
                        app.terminal.requestThemeColorScheme() catch |err| {
                            debug_trace.logf("theme", "theme_color_scheme_query_failed err={t}", .{err});
                        };
                    }
                }
            }
            var prompt_history_unavailable = false;
            if (comptime @hasField(App, "prompt_history")) {
                prompt_history_unavailable =
                    (try app.prompt_history.initialize(
                        app.alloc,
                        shared_io.homeDir(),
                        startup.prompt_history_enabled,
                        startup.prompt_history_store_allowed,
                    )) == .unavailable;
            }

            var selected_model = startup.takeSelectedModel();
            defer if (selected_model.len > 0) app.alloc.free(selected_model);
            if (comptime @hasField(App, "provider_selection")) {
                app.provider_selection.model_requests_blocked = startup.model_requests_blocked;
                app.provider_selection.definitions = startup.configured_providers;
                startup.configured_providers = .{};
                app.provider_selection.adoptOwned(startup.provider, &selected_model);
            } else {
                try provider_runtime.replaceModel(app, selected_model);
            }
            const active_model = provider_runtime.modelOf(app, agent);
            // What the launch's flags chose is the person's choice for every
            // session it starts or resumes, and each saves it, as fx ask's
            // flags are (`session_codec.runChoices`). Borrows the models.
            const launch_choices = session_codec.runChoices(launchRunValues(launch_overrides, &startup, active_model));
            // The configured preferences keep their pre-flag values; the flags
            // reach the sessions through `launch_choices`.
            const persisted_effort = startup.effort;
            const persisted_fast_mode = startup.fast_mode;
            const persisted_ultrafast_mode = startup.configured_ultrafast_mode;
            startup.applyLaunchTurnOverrides(launch_overrides.effort, launch_overrides.fast, launch_overrides.ultrafast);
            if (launch_overrides.provider_order != null or launch_overrides.provider_strict != null) {
                try startup.applyLaunchProviderRouting(app.alloc, launch_overrides.provider_order, launch_overrides.provider_strict);
            }
            try deps.configure_session_preferences(
                app,
                startup.provider,
                startup.configured_model,
                startup.model_source,
                active_model,
                persisted_effort,
                persisted_fast_mode,
                startup.fast_mode_model_bound,
                persisted_ultrafast_mode,
                startup.ultrafast_process_override,
                launch_overrides.effort,
                launch_overrides.fast,
                launch_overrides.provider,
            );
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                try app_session_runtime.Runtime(App).adoptLaunchChoices(app, agent, launch_choices);
            }
            if (comptime @hasField(App, "token_pass_check")) {
                app.token_pass_check.start_model_source = startup.model_source;
            }
            // Every later instance starts from what the first did.
            if (comptime @hasField(App, "instances")) {
                try app.instances.seed.captureLaunchChoices(app.alloc, launch_choices);
                try app.instances.seed.capturePreferences(
                    app.alloc,
                    startup.provider,
                    startup.configured_model,
                    if (seed_model != null) seed_model_source else startup.model_source,
                    seed_model orelse active_model,
                    persisted_effort,
                    persisted_fast_mode,
                    startup.fast_mode_model_bound,
                    persisted_ultrafast_mode,
                    startup.ultrafast_process_override,
                    if (launch_overrides.effort_from_profile) null else launch_overrides.effort,
                    launch_overrides.fast,
                    launch_overrides.provider,
                );
            }
            // `--permission-mode` and its shortcuts reach every instance,
            // and are never saved.
            const permission_mode = launch_overrides.permission_mode orelse startup.permission_mode;
            app_permission_runtime.Runtime(App).initMode(app, agent, permission_mode);
            app.permission_engine.replaceRules(app.alloc, startup.takePermissionRules());
            app.agent_step_limit = startup.agent_step_limit;
            if (comptime @hasField(App, "personal_shortcuts")) {
                if (startup.personal_shortcuts) |map| {
                    app.personal_shortcuts.map = map.*;
                } else {
                    app.personal_shortcuts.map.clear();
                }
            }
            if (comptime @hasField(App, "context_limits")) app.context_limits = startup.context_limits;
            if (comptime @hasField(App, "tool_placement")) {
                app.tool_placement = startup.tool_placement;
                app.toolbox_behind = config_runtime.tool_placement.behindToolbox(startup.tool_placement, &.{});
            }
            if (comptime experiment_build.included and agents.hasAgentField(App, "session_persistence")) {
                agent.session_persistence.workspace_capture = startup.workspace_capture;
            }
            // Worker-owned memory uses the C allocator, matching worker deinit.
            agent.worker.adoptTurnSettings(std.heap.c_allocator, try worker_runtime.AgentTurnSettings.fromStartup(&startup).clone(std.heap.c_allocator));
            app.context_enabled = startup.context_enabled;
            if (comptime experiment_build.included and !host_target.is_wasm and @hasField(App, "sandbox_policy")) {
                if (startup.sandbox_execution) app.sandbox_policy = sandbox_policy.loadForProcess(app.alloc);
            }
            if (comptime experiment_build.included and @hasField(App, "monitor_enabled")) app.monitor_enabled = startup.monitor;
            // A process reads experimental.intercom once, here, so a change takes
            // effect at its next launch (`tests/tla/intercom/IntercomSwitch.tla`
            // RunningKeepsLaunchValue); the model's driver reads this line.
            if (comptime experiment_build.included) debug_trace.logf("config", "experimental.intercom={} at launch", .{startup.intercom});
            if (comptime experiment_build.included and @hasField(App, "intercom")) app.intercom.enabled = startup.intercom;
            app.fast_mode = startup.fast_mode;
            app.input_runtime.slash_menu_categories = startup.slash_menu_categories;
            app.shell.collapse_tool_calls = startup.collapse_tool_calls;
            ui_render.setMessageBackground(startup.message_background);
            app.shell.file_link_root = app.workspace_root;
            app.auto_upgrade_enabled = startup.auto_upgrade;
            app.rex_resume_rule_enabled = startup.rex_resume_rule;
            app.upgrader.configure_channel(startup.update_channel);
            agent.effort = startup.effort;
            if (comptime @hasField(App, "instances")) {
                try app.instances.seed.captureAgent(app.alloc, agent, permission_mode);
                if (launch_overrides.effort_from_profile) app.instances.seed.agent_effort = persisted_effort;
            }
            if (comptime @hasField(App, "theme_source")) {
                app.theme_source = startup.takeThemeSource();
                // The file watch starts from the files startup read, so an
                // edit made before its first check still applies.
                if (comptime @hasField(App, "theme_sync")) app.theme_sync.noteShownFiles(&app.theme_source);
            }
            app.shell.setCommandOutputRenderPolicy(
                app_render_runtime.Runtime(App).shellStyles(),
            );
            app.permission_state.yolo_acknowledged = startup.yolo_acknowledged;
            app_permission_runtime.Runtime(App).initializeYoloWarning(app);
            app.statusline_context = startup.statusline_context;
            app.statusline_session = startup.statusline_session;
            if (comptime @hasField(App, "session_title_generation")) {
                app.session_title_generation = startup.session_title_generation;
                if (comptime @hasField(App, "cache_warming")) app.cache_warming.store(startup.cache_warming, .release);
                if (comptime @hasField(App, "rex_session_rename_enabled")) app.rex_session_rename_enabled = startup.rex_session_rename;
            }
            if (comptime @hasField(App, "workspace_identity")) {
                app.workspace_identity.enabled = startup.statusline_workspace;
            }
            if (comptime @hasDecl(App, "setNotificationPreferences")) {
                app.setNotificationPreferences(
                    startup.notification_turn_end,
                    startup.notification_attention_required,
                    startup.notification_max,
                );
            }
            if (comptime experiment_build.included and @hasField(App, "user_hooks") and !host_target.is_wasm) {
                app.user_hooks = hooks_host.Runtime.init(std.heap.c_allocator, .{
                    .enabled = startup.experimental_hooks,
                    .home = shared_io.homeDir(),
                    .workspace_root = app.workspace_root,
                }) catch |err| blk: {
                    debug_trace.logf("hooks", "could not start hooks: {t}", .{err});
                    break :blk null;
                };
            }
            try deps.initialize_persistence(
                app,
                app.requested_resume != null,
            );
            if (comptime @hasDecl(App, "loadMcpHost")) if (deps.load_mcp_host) |load_host| {
                try app.loadMcpHost(agent, load_host);
            };

            const skills_deferred = try beginStartupSkillsLoad(app);
            if (!skills_deferred) {
                var loaded = try deps.load_skills(
                    std.heap.c_allocator,
                    app.workspace_root,
                    deps.skill_root_policy,
                );
                errdefer loaded.deinit(std.heap.c_allocator);
                skill_runtime.traceDiagnostics("interactive_startup", loaded.diagnostics);
                try app.skills.replaceLoaded(std.heap.c_allocator, loaded.dir, loaded.skills, loaded.diagnostics);
                loaded = .{};
            }

            if (app.requested_resume == null) {
                const welcome_message = try deps.welcome_message(app.alloc);
                defer app.alloc.free(welcome_message);
                if (debug_trace.isScopeEnabled("paint")) {
                    var welcome_preview_buf: [96]u8 = undefined;
                    const welcome_preview = debug_trace.terminalPreview(welcome_preview_buf[0..], welcome_message);
                    debug_trace.logf(
                        "paint",
                        "welcome_write bytes={d} reserved_rows={d} has_version={s} has_help={s} has_feedback={s} preview=\"{s}\"",
                        .{
                            welcome_message.len,
                            ui_render.welcome_message_reserved_rows,
                            if (std.mem.find(u8, welcome_message, " v") != null) "true" else "false",
                            if (std.mem.find(u8, welcome_message, "Run /help") != null) "true" else "false",
                            if (std.mem.find(u8, welcome_message, "Feedback?") != null) "true" else "false",
                            welcome_preview,
                        },
                    );
                }
                try app.writeTranscriptClassified(welcome_message, true, .welcome);
                // Fresh sessions only: on resume the transcript must stay
                // empty until the deferred session load replays history.
                try writeSessionAssemblyNotice(app, agent, startup.provider.label());
                try app_session_runtime.Runtime(App).writeSessionsUnsavedNotice(app, agent);
            }
            // A deferred catalog reports its discovery issues when it lands.
            if (!skills_deferred) try writeSkillDiagnosticsNotice(app, agent);
            if (comptime @hasField(App, "auth")) {
                if (!credential_deferred) {
                    try app_auth_runtime.Runtime(App).writeStartupCredentialFailure(app, startup.provider, startup.credential_load_failure);
                }
            }
            var recording = try record_tape.captureStatus(app.alloc);
            defer recording.deinit(app.alloc);
            if (recording == .active) {
                const recording_body = try app.alloc.print(
                    "visual terminal capture: {s}\nvisible terminal content, including typed prompt text, is recorded",
                    .{recording.active.path},
                );
                defer app.alloc.free(recording_body);
                try app.writeDomainNotice(.{
                    .topic = "recording",
                    .tone = .warning,
                    .body = recording_body,
                    .visibility = if (recording.active.show_inline_notice) .compact_and_full else .full_only,
                }, true);
            }
            if (startup.theme_notice) |body| {
                try app.writeDomainNotice(.{ .topic = "theme", .tone = .warning, .body = body }, true);
            }
            if (launch_choices.provider_not_kept) |not_kept| {
                const body = try not_kept.text(app.alloc);
                defer app.alloc.free(body);
                try app.writeDomainNotice(.{ .topic = "session", .tone = .warning, .body = body }, true);
            }
            if (launch_choices.model_not_kept) |not_kept| {
                const body = try not_kept.text(app.alloc);
                defer app.alloc.free(body);
                try app.writeDomainNotice(.{ .topic = "session", .tone = .warning, .body = body }, true);
            }
            {
                var detail_writer: std.Io.Writer.Allocating = .init(app.alloc);
                defer detail_writer.deinit();
                var warnings: std.Io.Writer.Allocating = .init(app.alloc);
                defer warnings.deinit();
                var reported: usize = 0;
                for (startup.config_diagnostics) |diagnostic| {
                    if (!diagnostic.reportAtStartup()) continue;
                    if (diagnostic.isVisibleWarning()) {
                        if (warnings.written().len > 0) try warnings.writer.writeByte('\n');
                        const start = warnings.written().len;
                        try config_runtime.writeDiagnosticLine(&warnings.writer, diagnostic);
                        try app.writeDomainNotice(.{ .topic = "config", .tone = .warning, .body = warnings.written()[start..] }, true);
                        continue;
                    }
                    if (reported > 0) try detail_writer.writer.writeByte('\n');
                    try config_runtime.writeDiagnosticLine(&detail_writer.writer, diagnostic);
                    reported += 1;
                }
                if (comptime agents.hasAgentField(App, "session_persistence")) {
                    if (warnings.written().len > 0) agent.session_persistence.startup_config_warnings = try warnings.toOwnedSlice();
                }
                if (reported > 0) {
                    const summary = try app.alloc.print("{d} configuration issue{s}", .{
                        reported,
                        if (reported == 1) "" else "s",
                    });
                    defer app.alloc.free(summary);
                    try writeCollapsedStartupNotice(app, "config", summary, detail_writer.written());
                }
                const has_reviewer = hasPermissionReviewer(app, agent);
                for (startup.config_diagnostics) |diagnostic| {
                    if (diagnostic.cause == .removed_review_model and !has_reviewer) continue;
                    const text = diagnostic.note() orelse continue;
                    try app.writeDomainNotice(.{
                        .topic = "note",
                        .tone = if (diagnostic.isWarning()) .warning else .information,
                        .body = text,
                    }, true);
                }
            }
            if (comptime @hasField(App, "prompt_history")) {
                if (prompt_history_unavailable) {
                    try app.writeDomainNotice(.{
                        .topic = "history",
                        .tone = .warning,
                        .body = "durable prompt history unavailable",
                    }, true);
                } else {
                    app_input_runtime.Runtime(App).loadAndInstallPromptHistory(
                        app,
                    ) catch |err| {
                        app.prompt_history.writes_available = false;
                        debug_trace.logf(
                            "prompt_history",
                            "startup load failed err={t}",
                            .{err},
                        );
                        const history_body = try app.alloc.print(
                            "failed to load durable prompt history ({s})",
                            .{@errorName(err)},
                        );
                        defer app.alloc.free(history_body);
                        try app.writeDomainNotice(.{
                            .topic = "history",
                            .tone = .warning,
                            .body = history_body,
                        }, true);
                    };
                }
            }

            if (app.requested_resume == null) {
                try deps.begin_fresh_persisted_session(app);
                deps.enable_session_stores(app);
                app_session_runtime.Runtime(App).syncTerminalTitleWith(app, agent, deps.terminal_title);
            }

            // Read only now, so the terminal answers the launch cursor query
            // while the session loads (`app_lifecycle.finishLaunchViewport`).
            try deps.finish_launch_viewport(app, launch_rows);
            app.shell.render_requests.request(.first_frame);
        }

        fn hasPermissionReviewer(app: *App, agent: *agents.Agent) bool {
            if (comptime @hasDecl(App, "providerSet")) {
                return app.providerSet().select(provider_runtime.providerOf(app, agent)).permission_reviewer != null;
            }
            if (comptime @hasDecl(App, "permissionReviewerProvider")) {
                return app.permissionReviewerProvider(agent) != null;
            }
            return true;
        }
    };
}

/// What a terminal launch runs with, each value with where it came from, for
/// `session_codec.runChoices`: a flag, the launch profile, or the
/// environment. `overrides` is the bootstrap's `LaunchOverrides`. Borrows from
/// `overrides`, `startup`, and `active_model`.
fn launchRunValues(overrides: anytype, startup: *const startup_state.StartupState, active_model: []const u8) session_codec.RunValues {
    var values: session_codec.RunValues = .{ .durable_provider_model = startup.durable_provider_model };
    // The run's provider always goes with its source, as fx ask's does: a
    // flagged model is kept only with the provider it runs on. A session the
    // launch resumes runs on its own provider instead (`resumedLaunchChoices`).
    values.provider = .{
        .value = startup.provider,
        .source = if (overrides.provider != null)
            .flag
        else if (config_runtime.providerEnvOverride() != null)
            .env
        else
            // The settings files' provider, or fx's default when they name none.
            .settings,
    };
    if (overrides.model != null) {
        values.model = .{ .value = active_model, .source = if (overrides.model_from_profile) .profile else .flag };
    } else if (startup.model_source == .process_override) {
        values.model = .{ .value = active_model, .source = .env };
    }
    if (overrides.effort) |effort| values.effort = .{ .value = effort, .source = if (overrides.effort_from_profile) .profile else .flag };
    if (overrides.fast) |fast| values.fast_mode = .{ .value = fast, .source = .flag };
    if (overrides.ultrafast) |ultrafast| values.ultrafast_mode = .{ .value = ultrafast, .source = .flag };
    return values;
}

const TestCapture = struct {
    alloc: Allocator,
    bootstrap_calls: usize = 0,
    footer_rows: u16 = 0,
    startup_min_body_rows: u16 = 0,
    default_model: []const u8 = "",
    default_agent_step_limit: usize = 0,
    fx_version: []const u8 = "",
    configured_model: [64]u8 = undefined,
    configured_model_len: usize = 0,
    configured_model_source: config_runtime.ModelSource = .compiled_default,
    runtime_model: [64]u8 = undefined,
    runtime_model_len: usize = 0,
    configured_effort: types.ReasoningEffort = .auto,
    configured_fast_mode: bool = false,
    configured_fast_mode_model_bound: bool = false,
    configured_ultrafast_mode: bool = false,
    ultrafast_process_override: ?bool = null,
    effort_process_override: ?types.ReasoningEffort = null,
    fast_process_override: ?bool = null,
    provider_process_override: ?model_provider.ProviderId = null,
    initialize_required: bool = false,
    load_skills_workspace: []const u8 = "",
    load_skills_workspace_root_count: usize = 0,
    load_skills_global_root_count: usize = 0,
    transcript_recorded: bool = false,
    begin_calls: usize = 0,
    enable_calls: usize = 0,
    title: [64]u8 = undefined,
    title_len: usize = 0,
    bootstrap_error: ?anyerror = null,
    bootstrap_init_backing_before_error: bool = false,
    load_skills_error: ?skill_loading.LoadSkillsError = null,
    emit_skill_diagnostic: bool = false,
    emit_config_diagnostics: bool = false,
    emit_visible_config_warnings: bool = false,
    emit_removed_review_model: bool = false,
    startup_with_credential: bool = true,
    startup_theme: ?[]const u8 = null,
    initial_model_source: config_runtime.ModelSource = .process_override,
    onboarding_skipped: bool = true,
    early_notice_palette_initialized: bool = false,
    events: [16][]const u8 = undefined,
    event_count: usize = 0,

    fn init(alloc: Allocator) TestCapture {
        return .{ .alloc = alloc };
    }

    fn titleText(self: *const TestCapture) []const u8 {
        return self.title[0..self.title_len];
    }

    fn configuredModel(self: *const TestCapture) []const u8 {
        return self.configured_model[0..self.configured_model_len];
    }

    fn runtimeModel(self: *const TestCapture) []const u8 {
        return self.runtime_model[0..self.runtime_model_len];
    }

    fn recordEvent(self: *TestCapture, event: []const u8) void {
        self.events[self.event_count] = event;
        self.event_count += 1;
    }

    fn eventSlice(self: *const TestCapture) []const []const u8 {
        return self.events[0..self.event_count];
    }
};

var active_capture: ?*TestCapture = null;

const test_workspace_skill_roots = [_]skill_contract.RootSpec{
    .{ .source = .workspace_fx, .path = "skills" },
};

const test_global_skill_roots = [_]skill_contract.RootSpec{
    .{ .source = .global_agents, .path = ".agents/skills" },
};

const TestApp = struct {
    pub const app_version = "0.2.10-test";

    alloc: Allocator,
    terminal: shell_runtime.TerminalState = .{},
    shell: transcript_runtime.TranscriptRuntime = .{},
    metrics: types.Metrics = .{},
    workspace_root: []u8 = &.{},
    auth: auth_runtime.Runtime = .{},
    selected_model: std.ArrayList(u8) = .empty,
    permission_engine: permissions.PermissionEngine = .{},
    agent_step_limit: usize = 0,
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: ui_input.Runtime = .{},
    context_enabled: bool = true,
    fast_mode: bool = false,
    auto_upgrade_enabled: bool = true,
    rex_resume_rule_enabled: bool = true,
    upgrader: auto_upgrade.AutoUpgrade = .{},
    main_agent: agents.Agent = .{},
    instances: struct {
        seed: app_instances_runtime.Seed = .{},
    } = .{},
    token_pass_check: token_pass_check.State = .{},
    permission_state: app_permission_runtime.State = .{},
    statusline_context: bool = false,
    statusline_session: bool = false,
    workspace_identity: statusline_identity.Runtime = .{},
    requested_resume: ?u8 = null,
    skills: skill_runtime.Runtime = .{},
    transcript: std.ArrayList(u8) = .empty,
    transcript_recorded: bool = false,
    begin_fresh_called: bool = false,
    deinit_calls: usize = 0,
    theme_source: themes.Source = .{},
    theme_sync: app_theme_runtime.State = .{},
    reviewer_configured: bool = true,

    pub fn providerSet(self: *const TestApp) @import("../gateway/provider_set.zig").Set {
        const provider_set = @import("../gateway/provider_set.zig");
        const auto_classifier = @import("../permissions/auto_classifier.zig");
        const Dummy = struct {
            fn review(
                _: ?*anyopaque,
                _: Allocator,
                _: auto_classifier.ProviderInput,
                _: auto_classifier.ReviewRequest,
            ) anyerror!auto_classifier.ParseOutcome {
                return error.Unavailable;
            }
        };
        return provider_set.gateway_only(.{
            .permission_reviewer = if (self.reviewer_configured) .{ .review_fn = Dummy.review } else null,
        });
    }

    fn init(alloc: Allocator) TestApp {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *TestApp) void {
        self.deinit_calls += 1;
        if (self.workspace_root.len > 0) {
            self.alloc.free(self.workspace_root);
            self.workspace_root = &.{};
        }
        self.auth.deinit(self.alloc);
        self.token_pass_check.deinit();
        self.instances.seed.deinit(self.alloc);
        self.workspace_identity.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        self.agent().session.deinit(self.alloc);
        self.agent().session_persistence.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.skills.deinit(std.heap.c_allocator);
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.theme_source.deinit(self.alloc);
    }

    fn writeTranscript(self: *TestApp, text: []const u8, record: bool) !void {
        self.transcript_recorded = record;
        try self.transcript.appendSlice(self.alloc, text);
        active_capture.?.recordEvent("welcome");
    }

    fn writeTranscriptClassified(self: *TestApp, text: []const u8, record: bool, class: transcript_runtime.RawEntryClass) !void {
        _ = class;
        try self.writeTranscript(text, record);
    }

    pub fn writeDomainNotice(self: *TestApp, semantic_notice: types.SemanticNotice, record: bool) !void {
        const styles = self.shell.retainedTranscriptStyles();
        active_capture.?.early_notice_palette_initialized =
            styles.notice_information_style.len > 0 and
            styles.system_notice_text_style.len > 0 and
            styles.reset_style.len > 0;
        const notice = if (semantic_notice.topic.len > 0)
            try self.alloc.print("{s} {s}: {s}{s}\n", .{
                types.noticeGlyph(semantic_notice.tone),
                semantic_notice.topic,
                semantic_notice.body,
                if (semantic_notice.visibility == .full_only) " [full-only]" else "",
            })
        else
            try self.alloc.print("{s} {s}{s}\n", .{
                types.noticeGlyph(semantic_notice.tone),
                semantic_notice.body,
                if (semantic_notice.visibility == .full_only) " [full-only]" else "",
            });
        defer self.alloc.free(notice);
        try self.writeTranscriptClassified(notice, record, .subagent_status);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn testDeps() BootstrapDeps(TestApp) {
    return .{
        .bootstrap_interactive_app = bootstrapInteractiveAppForTest,
        .configure_session_preferences = configureSessionPreferencesForTest,
        .initialize_persistence = initializePersistenceForTest,
        .load_skills = loadSkillsForTest,
        .skill_root_policy = .{
            .workspace_roots = &test_workspace_skill_roots,
            .managed_root_source = .global_fx,
            .global_roots = &test_global_skill_roots,
        },
        .welcome_message = welcomeMessageForTest,
        .begin_fresh_persisted_session = beginFreshPersistedSessionForTest,
        .enable_session_stores = enableSessionStoresForTest,
        .finish_launch_viewport = finishLaunchViewportForTest,
        .terminal_title = .{
            .set_fn = setTerminalTitleLabelForTest,
            .clear_fn = clearTerminalTitleForTest,
        },
    };
}

fn bootstrapInteractiveAppForTest(cfg: app_lifecycle.BootstrapConfig) !startup_state.StartupState {
    const capture = active_capture.?;
    capture.bootstrap_calls += 1;
    capture.footer_rows = cfg.footer_rows;
    capture.default_model = cfg.default_model;
    capture.default_agent_step_limit = cfg.default_agent_step_limit;
    capture.fx_version = cfg.fx_version;
    try std.testing.expect(cfg.terminal == &active_app_for_pointer_check.?.terminal);
    active_app_for_pointer_check.?.shell.layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
    };
    if (capture.bootstrap_error) |err| {
        if (capture.bootstrap_init_backing_before_error) {
            try cfg.shell.initBacking(cfg.alloc);
        }
        return err;
    }
    return makeStartupState(capture.alloc);
}

var active_app_for_pointer_check: ?*TestApp = null;

fn makeStartupState(alloc: Allocator) !startup_state.StartupState {
    var state = startup_state.StartupState{ .agent_step_limit = 19 };
    state.max_tool_result_bytes = 131072;
    state.first_call_tool_choice = .none;
    state.workspace_root = try alloc.dupe(u8, "/workspace");
    errdefer alloc.free(state.workspace_root);
    state.review_model = try alloc.dupe(u8, "openai/test-review-model");
    errdefer alloc.free(state.review_model);
    if (active_capture.?.startup_with_credential) {
        const credential_token = try alloc.dupe(u8, "api-key");
        errdefer alloc.free(credential_token);
        const credential_team = try alloc.dupe(u8, "team_123");
        errdefer alloc.free(credential_team);
        state.credential = .{
            .token = credential_token,
            .source = .ai_gateway_api_key,
            .team_id = credential_team,
        };
    }
    state.stored_key_status = .not_found;
    state.credential_onboarding_skipped = active_capture.?.onboarding_skipped;
    state.selected_model = try alloc.dupe(u8, "model-x");
    errdefer alloc.free(state.selected_model);
    state.configured_model = try alloc.dupe(u8, "configured-model");
    errdefer alloc.free(state.configured_model);
    state.model_source = active_capture.?.initial_model_source;
    state.permission_mode = .auto;
    state.context_enabled = false;
    state.fast_mode = true;
    state.fast_mode_model_bound = true;
    state.configured_ultrafast_mode = true;
    state.ultrafast_mode = false;
    state.ultrafast_process_override = false;
    state.auto_upgrade = false;
    state.update_channel = .dev;
    state.effort = types.ReasoningEffort.literal("high");
    state.statusline_workspace = true;
    if (active_capture.?.emit_config_diagnostics) {
        const key = try alloc.dupe(u8, "model");
        errdefer alloc.free(key);
        const backup = try alloc.dupe(u8, "/Users/example/.fx/settings.json.bak");
        errdefer alloc.free(backup);
        const diagnostics = try alloc.alloc(config_runtime.ConfigDiagnostic, 2);
        diagnostics[0] = .{ .layer = .project, .cause = .ignored_project_user_only_setting, .setting_key = key };
        diagnostics[1] = .{ .layer = .user, .cause = .manual_backup_available, .recovery_path = backup };
        state.config_diagnostics = diagnostics;
    } else if (active_capture.?.emit_visible_config_warnings) {
        const diagnostics = try alloc.alloc(config_runtime.ConfigDiagnostic, 2);
        diagnostics[0] = .{ .layer = .user, .cause = .invalid_tool_placement };
        diagnostics[1] = .{ .layer = .user, .cause = .malformed_settings };
        state.config_diagnostics = diagnostics;
    } else if (active_capture.?.emit_removed_review_model) {
        const diagnostics = try alloc.alloc(config_runtime.ConfigDiagnostic, 1);
        diagnostics[0] = .{ .layer = .user, .cause = .removed_review_model };
        state.config_diagnostics = diagnostics;
    }
    // Startup showing a theme from its file.
    if (active_capture.?.startup_theme) |name| {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        _ = try state.theme_source.resolve(alloc, scratch.allocator(), name, false, .{});
        shared_theme.setSource(name, .none);
    }
    return state;
}

fn initializePersistenceForTest(
    app: *TestApp,
    required: bool,
) !void {
    _ = app;
    active_capture.?.initialize_required = required;
    active_capture.?.recordEvent("persistence");
}

fn finishLaunchViewportForTest(app: *TestApp, rows: LaunchRows) !void {
    _ = app;
    const capture = active_capture.?;
    capture.startup_min_body_rows = rows.startup_min_body_rows;
    capture.recordEvent("launch_viewport");
}

fn loadSkillsForTest(
    alloc: Allocator,
    workspace_root: []const u8,
    root_policy: skill_contract.RootPolicy,
) skill_loading.LoadSkillsError!skill_loading.LoadedSkills {
    active_capture.?.recordEvent("load_skills");
    active_capture.?.load_skills_workspace = workspace_root;
    active_capture.?.load_skills_workspace_root_count = root_policy.workspace_roots.len;
    active_capture.?.load_skills_global_root_count = root_policy.global_roots.len;
    if (active_capture.?.load_skills_error) |err| return err;

    const dir = try alloc.dupe(u8, "/skills");
    errdefer alloc.free(dir);
    if (!active_capture.?.emit_skill_diagnostic) {
        return .{ .dir = dir, .skills = &.{} };
    }

    const diagnostics = try alloc.alloc(skill_runtime.SkillDiagnostic, 1);
    errdefer alloc.free(diagnostics);
    diagnostics[0] = .{
        .path = try alloc.dupe(u8, "/skills/hostile\npath/body-sentinel"),
        .source = .global_fx,
        .scope = .candidate,
        .cause = .{ .invalid_metadata = .missing_name },
    };
    return .{ .dir = dir, .skills = &.{}, .diagnostics = diagnostics };
}

fn welcomeMessageForTest(alloc: Allocator) ![]u8 {
    return alloc.dupe(u8, "welcome\n");
}

fn configureSessionPreferencesForTest(
    _: *TestApp,
    _: model_provider.ProviderId,
    configured_model: []const u8,
    model_source: config_runtime.ModelSource,
    selected_model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    fast_mode_model_bound: bool,
    configured_ultrafast_mode: bool,
    ultrafast_process_override: ?bool,
    effort_process_override: ?types.ReasoningEffort,
    fast_process_override: ?bool,
    provider_process_override: ?model_provider.ProviderId,
) !void {
    const capture = active_capture.?;
    capture.configured_model_len = @min(
        configured_model.len,
        capture.configured_model.len,
    );
    @memcpy(
        capture.configured_model[0..capture.configured_model_len],
        configured_model[0..capture.configured_model_len],
    );
    capture.configured_model_source = model_source;
    capture.runtime_model_len = @min(
        selected_model.len,
        capture.runtime_model.len,
    );
    @memcpy(
        capture.runtime_model[0..capture.runtime_model_len],
        selected_model[0..capture.runtime_model_len],
    );
    capture.configured_effort = effort;
    capture.configured_fast_mode = fast_mode;
    capture.configured_fast_mode_model_bound = fast_mode_model_bound;
    capture.configured_ultrafast_mode = configured_ultrafast_mode;
    capture.ultrafast_process_override = ultrafast_process_override;
    capture.effort_process_override = effort_process_override;
    capture.fast_process_override = fast_process_override;
    capture.provider_process_override = provider_process_override;
}

fn beginFreshPersistedSessionForTest(app: *TestApp) !void {
    active_capture.?.begin_calls += 1;
    active_capture.?.recordEvent("begin_fresh");
    app.begin_fresh_called = true;
}

fn enableSessionStoresForTest(_: *TestApp) void {
    const capture = active_capture.?;
    capture.enable_calls += 1;
    capture.recordEvent("enable_stores");
}

fn setTerminalTitleLabelForTest(_: ?*anyopaque, label: []const u8) void {
    const capture = active_capture.?;
    capture.title_len = @min(label.len, capture.title.len);
    @memcpy(capture.title[0..capture.title_len], label[0..capture.title_len]);
    capture.recordEvent("title");
}

fn clearTerminalTitleForTest(_: ?*anyopaque) void {
    const capture = active_capture.?;
    capture.title_len = 0;
    capture.recordEvent("title_clear");
}

fn runBootstrapForTest(app: *TestApp, capture: *TestCapture) !void {
    active_capture = capture;
    active_app_for_pointer_check = app;
    defer {
        active_capture = null;
        active_app_for_pointer_check = null;
    }

    try Runtime(TestApp).bootstrapWithDeps(
        app,
        &app.main_agent,
        4,
        "default-model",
        24,
        resizeHandlerForTest,
        testDeps(),
        .{},
    );
}

fn runBootstrapWithOverridesForTest(app: *TestApp, capture: *TestCapture, overrides: Runtime(TestApp).LaunchOverrides) !void {
    active_capture = capture;
    active_app_for_pointer_check = app;
    defer {
        active_capture = null;
        active_app_for_pointer_check = null;
    }

    try Runtime(TestApp).bootstrapWithDeps(
        app,
        &app.main_agent,
        4,
        "default-model",
        24,
        resizeHandlerForTest,
        testDeps(),
        overrides,
    );
}

fn resizeHandlerForTest(_: std.posix.SIG) callconv(.c) void {}

test "app_bootstrap_runtime applies interactive launch flag overrides" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    var app = TestApp.init(alloc);
    defer app.deinit();

    try runBootstrapWithOverridesForTest(&app, &capture, .{
        .model = "launch-model",
        .effort = types.ReasoningEffort.literal("low"),
        .fast = true,
        .ultrafast = false,
    });

    try std.testing.expectEqualStrings("launch-model", capture.runtimeModel());
    try std.testing.expectEqualStrings("launch-model", app.selected_model.items);
    try std.testing.expect(app.fast_mode);
    try std.testing.expect(!app.agent().worker.agent_turn_settings.ultrafast_mode);
    try std.testing.expect(app.agent().effort.eql(types.ReasoningEffort.literal("low")));
    // The first turn checks the launch effort, and runs at the configured one
    // when the model does not list it. The seed keeps no such mark: each
    // instance marks its own launch effort when it starts.
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .literal("high")), app.agent().worker.agent_turn_settings.effort_if_unlisted);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), app.instances.seed.turn_settings.effort_if_unlisted);
    // Stored preferences keep the configured values; the flags stay per-launch.
    try std.testing.expect(capture.configured_effort.eql(types.ReasoningEffort.literal("high")));
    try std.testing.expect(!capture.configured_fast_mode);
    // --fast binds to the launch model so the footer indicator reflects it.
    try std.testing.expect(capture.configured_fast_mode_model_bound);
    try std.testing.expect(capture.configured_ultrafast_mode);
    try std.testing.expectEqual(@as(?bool, false), capture.ultrafast_process_override);
    try std.testing.expectEqualStrings("configured-model", capture.configuredModel());
    // The process overrides carry the flag values so a resume re-applies them.
    try std.testing.expect(capture.effort_process_override.?.eql(types.ReasoningEffort.literal("low")));
    try std.testing.expectEqual(@as(?bool, true), capture.fast_process_override);
    try std.testing.expectEqual(@as(?model_provider.ProviderId, null), capture.provider_process_override);
    // The flags are the person's choices for the sessions this launch opens;
    // its --effort waits for a turn's check, and its --model for the
    // catalog, before a session keeps them.
    const persistence = &app.agent().session_persistence;
    try std.testing.expect(persistence.launch_choices.pair == null);
    try std.testing.expectEqualStrings("launch-model", persistence.launch_pair_choice.?.model);
    try std.testing.expectEqual(@as(?bool, true), persistence.launch_choices.fast_mode);
    try std.testing.expectEqual(@as(?bool, false), persistence.launch_choices.ultrafast_mode);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), persistence.launch_choices.effort);
    try std.testing.expect(persistence.launch_effort_choice.?.eql(types.ReasoningEffort.literal("low")));
    try std.testing.expectEqualStrings("launch-model", app.instances.seed.launch_choices.pair.?.model);
}

test "app_bootstrap_runtime applies provider routing launch overrides" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    var app = TestApp.init(alloc);
    defer app.deinit();

    const order = [_][]const u8{ "azure", "anthropic" };
    try runBootstrapWithOverridesForTest(&app, &capture, .{
        .provider_order = &order,
        .provider_strict = true,
    });

    const settings = app.agent().worker.agent_turn_settings;
    try std.testing.expectEqual(@as(usize, 2), settings.provider_order.len);
    try std.testing.expectEqualStrings("azure", settings.provider_order[0]);
    try std.testing.expectEqualStrings("anthropic", settings.provider_order[1]);
    try std.testing.expect(settings.provider_strict);
}

test "app_bootstrap_runtime launch provider override marks the provider for resume" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    var app = TestApp.init(alloc);
    defer app.deinit();

    try runBootstrapWithOverridesForTest(&app, &capture, .{
        .provider = .grok,
    });

    try std.testing.expectEqual(
        @as(?model_provider.ProviderId, .grok),
        capture.provider_process_override,
    );
}

test "app_bootstrap_runtime model override drops compiled-default fast mode" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    var app = TestApp.init(alloc);
    defer app.deinit();

    try runBootstrapWithOverridesForTest(&app, &capture, .{
        .model = "other-model",
    });

    try std.testing.expectEqualStrings("other-model", capture.runtimeModel());
    try std.testing.expectEqualStrings("other-model", app.selected_model.items);
    try std.testing.expect(!app.fast_mode);
    try std.testing.expect(!capture.configured_fast_mode);
    try std.testing.expect(capture.configured_effort.eql(types.ReasoningEffort.literal("high")));
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), capture.effort_process_override);
    try std.testing.expectEqual(@as(?bool, null), capture.fast_process_override);
}

test "app_bootstrap_runtime transfers startup state and starts a fresh session" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    var app = TestApp.init(alloc);
    defer app.deinit();

    try runBootstrapForTest(&app, &capture);

    try std.testing.expectEqual(@as(usize, 1), capture.bootstrap_calls);
    try std.testing.expectEqual(@as(u16, 4), capture.footer_rows);
    try std.testing.expectEqualStrings("default-model", capture.default_model);
    try std.testing.expectEqual(@as(usize, 24), capture.default_agent_step_limit);
    try std.testing.expectEqualStrings(TestApp.app_version, capture.fx_version);
    try std.testing.expectEqualStrings(
        "configured-model",
        capture.configuredModel(),
    );
    try std.testing.expectEqual(
        config_runtime.ModelSource.process_override,
        capture.configured_model_source,
    );
    try std.testing.expectEqualStrings("model-x", capture.runtimeModel());
    try std.testing.expectEqual(
        types.ReasoningEffort.literal("high"),
        capture.configured_effort,
    );
    try std.testing.expect(capture.configured_fast_mode);
    try std.testing.expect(capture.configured_fast_mode_model_bound);
    try std.testing.expect(capture.configured_ultrafast_mode);
    try std.testing.expectEqual(@as(?bool, false), capture.ultrafast_process_override);
    try std.testing.expectEqual(
        update_target.Channel.dev,
        app.upgrader.channel(),
    );
    try std.testing.expect(!capture.initialize_required);
    try std.testing.expectEqualStrings("/workspace", capture.load_skills_workspace);
    try std.testing.expectEqual(@as(usize, 1), capture.load_skills_workspace_root_count);
    try std.testing.expectEqual(@as(usize, 1), capture.load_skills_global_root_count);
    const events = capture.eventSlice();
    try std.testing.expectEqual(@as(usize, 8), events.len);
    try std.testing.expectEqualStrings("persistence", events[0]);
    try std.testing.expectEqualStrings("load_skills", events[1]);
    try std.testing.expectEqualStrings("welcome", events[2]);
    // The session's full-only assembly notice, right after the welcome.
    try std.testing.expectEqualStrings("welcome", events[3]);
    try std.testing.expectEqualStrings("begin_fresh", events[4]);
    try std.testing.expectEqualStrings("enable_stores", events[5]);
    try std.testing.expectEqualStrings("title", events[6]);
    // fx's first row is placed last, right before the first frame.
    try std.testing.expectEqualStrings("launch_viewport", events[7]);
    try std.testing.expectEqual(@as(usize, 1), capture.begin_calls);
    try std.testing.expectEqual(@as(usize, 1), capture.enable_calls);
    try std.testing.expectEqualStrings("fx v" ++ build_options.app_version ++ " | workspace", capture.titleText());

    try std.testing.expectEqualStrings("/workspace", app.workspace_root);
    try std.testing.expectEqualStrings("api-key", app.auth.apiKey().?);
    try std.testing.expectEqual(types.CredentialSource.ai_gateway_api_key, app.auth.credentialSource().?);
    try std.testing.expectEqualStrings("team_123", app.auth.gatewayTeam().?);
    const auth_view = app.auth.view();
    try std.testing.expectEqual(credentials.StoredKeyReadStatus.not_found, auth_view.stored_key_status);
    try std.testing.expect(auth_view.onboarding_skipped);
    try std.testing.expectEqualStrings("model-x", app.selected_model.items);
    try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);
    try std.testing.expectEqual(@as(usize, 19), app.agent_step_limit);
    try std.testing.expectEqual(@as(usize, 131072), app.agent().worker.agent_turn_settings.max_tool_result_bytes);
    try std.testing.expectEqual(types.ToolChoice.none, app.agent().worker.agent_turn_settings.first_call_tool_choice);
    try std.testing.expect(app.agent().worker.agent_turn_settings.fast_mode);
    try std.testing.expect(!app.agent().worker.agent_turn_settings.ultrafast_mode);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), app.agent().worker.agent_turn_settings.effort);
    // The worker keeps its own copy of startup's review model, which the
    // reviewer of each of its turns reads.
    try std.testing.expectEqualStrings("openai/test-review-model", app.agent().worker.agent_turn_settings.review_model);
    try std.testing.expect(!app.context_enabled);
    try std.testing.expect(app.fast_mode);
    try std.testing.expect(!app.auto_upgrade_enabled);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), app.agent().effort);
    try std.testing.expect(app.workspace_identity.enabled);
    try std.testing.expectEqualStrings("/skills", app.skills.dir);
    try std.testing.expect(std.mem.startsWith(u8, app.transcript.items, "welcome\n"));
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "session: provider:") != null);
    try std.testing.expect(app.transcript_recorded);
    try std.testing.expect(app.shell.render_requests.hasReason(.first_frame));
    try std.testing.expect(app.begin_fresh_called);
}

test "app_bootstrap_runtime watches the startup theme's files from what startup read" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fx/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/mytheme.json", .data = "{\"type\":\"dark\",\"colors\":{\"hint\":\"#00FF00\"}}" });
    const home = try shared_io.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    shared_io.setEnvironMap(&env);
    defer shared_io.resetEnvironForTest();
    defer shared_theme.setSource(null, .none);

    var capture = TestCapture.init(alloc);
    capture.startup_theme = "mytheme";
    var app = TestApp.init(alloc);
    defer app.deinit();
    try runBootstrapForTest(&app, &capture);

    // The watch holds the stamp startup read, so an edit to mytheme.json
    // before the loop's first check differs from it and applies.
    const stamp = app.theme_source.filesStamp("mytheme");
    try std.testing.expect(stamp != null);
    try std.testing.expectEqualStrings("mytheme", app.theme_sync.files_for_buf[0..app.theme_sync.files_for_len]);
    try std.testing.expectEqual(stamp, app.theme_sync.files_stamp);
}

test "app_bootstrap_runtime opens onboarding before first frame without a credential" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    capture.startup_with_credential = false;
    capture.onboarding_skipped = false;
    var app = TestApp.init(alloc);
    defer app.deinit();

    try runBootstrapForTest(&app, &capture);

    const picker = app.auth.pickerView();
    try std.testing.expect(picker.active);
    try std.testing.expect(picker.include_skip);
    try std.testing.expectEqual(auth_runtime.PickerStage.root, picker.stage);
    try std.testing.expect(app.shell.render_requests.hasReason(.first_frame));
}

test "app_bootstrap_runtime defers requested session loading until after bootstrap" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    var app = TestApp.init(alloc);
    app.requested_resume = 1;
    defer app.deinit();

    try runBootstrapForTest(&app, &capture);

    try std.testing.expect(capture.initialize_required);
    try std.testing.expectEqual(@as(usize, 0), capture.begin_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.enable_calls);
    try std.testing.expectEqualStrings("", capture.titleText());
    try std.testing.expect(app.shell.render_requests.hasReason(.first_frame));
    try std.testing.expectEqual(@as(?u8, 1), app.requested_resume);
    try std.testing.expect(!app.begin_fresh_called);
    try std.testing.expectEqualStrings("", app.transcript.items);
    try std.testing.expect(!app.transcript_recorded);
    const events = capture.eventSlice();
    // The launch cursor answer is read after the session loads, so the
    // terminal answers while it does.
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "persistence", "load_skills", "launch_viewport" },
        events,
    );
}

test "app_bootstrap_runtime renders startup notices without a resume cache" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    capture.emit_skill_diagnostic = true;
    var app = TestApp.init(alloc);
    app.requested_resume = 1;
    defer app.deinit();

    try runBootstrapForTest(&app, &capture);

    try std.testing.expectEqualSlices(
        []const u8,
        &.{
            "persistence",
            "load_skills",
            "welcome",
            "launch_viewport",
        },
        capture.eventSlice(),
    );
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "» skills: skill discovery warning:") != null);
}

test "app_bootstrap_runtime deinitializes app after bootstrap dependency failure" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    capture.bootstrap_error = error.LayoutFailed;
    capture.bootstrap_init_backing_before_error = true;
    var app = TestApp.init(alloc);

    try std.testing.expectError(error.LayoutFailed, runBootstrapForTest(&app, &capture));
    try std.testing.expectEqual(@as(usize, 1), app.deinit_calls);
}

test "app_bootstrap_runtime propagates skill discovery allocation failure" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    capture.load_skills_error = error.OutOfMemory;
    var app = TestApp.init(alloc);

    try std.testing.expectError(error.OutOfMemory, runBootstrapForTest(&app, &capture));
    try std.testing.expectEqual(@as(usize, 1), app.deinit_calls);
}

test "app_bootstrap_runtime keeps skill discovery warnings in the full transcript only" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    capture.emit_skill_diagnostic = true;
    var app = TestApp.init(alloc);
    defer app.deinit();

    try runBootstrapForTest(&app, &capture);

    try std.testing.expectEqual(@as(usize, 1), app.skills.diagnostics.len);
    try std.testing.expect(capture.early_notice_palette_initialized);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "discovery issue") == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "ctrl+o to view") == null);
    const start = std.mem.find(u8, app.transcript.items, "» skills: skill discovery warning:") orelse return error.TestExpectedEqual;
    const end = std.mem.findScalarPos(u8, app.transcript.items, start, '\n') orelse return error.TestExpectedEqual;
    const notice = app.transcript.items[start..end];
    try std.testing.expect(std.mem.find(u8, notice, "hostile&#x0a;path/body-sentinel") != null);
    try std.testing.expect(std.mem.find(u8, notice, "metadata is invalid (missing_name)") != null);
    try std.testing.expect(std.mem.endsWith(u8, notice, " [full-only]"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.transcript.items, "» skills:"));
}

test "app_bootstrap_runtime shows unreadable skill root diagnostics inline as a warning" {
    const alloc = std.testing.allocator;
    var app = TestApp.init(alloc);
    defer app.deinit();

    const dir = try std.heap.c_allocator.dupe(u8, "/skills");
    const diagnostics = try std.heap.c_allocator.alloc(skill_runtime.SkillDiagnostic, 1);
    diagnostics[0] = .{
        .path = try std.heap.c_allocator.dupe(u8, "/Users/example/.fx/skills"),
        .source = .global_fx,
        .scope = .root,
        .cause = .unreadable,
        .reason = "permission denied",
    };
    try app.skills.replaceLoaded(std.heap.c_allocator, dir, &.{}, diagnostics);

    var capture = TestCapture.init(alloc);
    active_capture = &capture;
    defer active_capture = null;

    try Runtime(TestApp).writeSkillDiagnosticsNotice(&app, app.agent());
    // Repeating the same unreadable diagnostic in the same session does not spam a second notice.
    try Runtime(TestApp).writeSkillDiagnosticsNotice(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.transcript.items, "! skills: skill discovery warning:"));
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "/Users/example/.fx/skills") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "permission denied") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, " [full-only]") == null);
}

test "app_bootstrap_runtime collapses config diagnostics into one neutral summary" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    capture.emit_config_diagnostics = true;
    var app = TestApp.init(alloc);
    defer app.deinit();

    try runBootstrapForTest(&app, &capture);

    try std.testing.expect(std.mem.find(u8, app.transcript.items, "» config: 2 configuration issues (ctrl+o to view)\n") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, ".fx.json: model is ignored, since only ~/.fx/settings.json can set it\n~/.fx/settings.json: a backup you can restore is at /Users/example/.fx/settings.json.bak [full-only]\n") != null);
    try std.testing.expectEqual(@as(usize, 0), app.agent().session_persistence.startup_config_warnings.len);
}

test "app_bootstrap_runtime renders visible config warnings inline and stores them for resume" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    capture.emit_visible_config_warnings = true;
    var app = TestApp.init(alloc);
    defer app.deinit();

    try runBootstrapForTest(&app, &capture);

    try std.testing.expect(std.mem.find(u8, app.transcript.items, "configuration issue") == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "! config: ~/.fx/settings.json: tool_placement is ignored, and other settings still load;") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "! config: ~/.fx/settings.json is ignored: fx can't read it as settings\n") != null);
    try std.testing.expect(std.mem.find(u8, app.agent().session_persistence.startup_config_warnings, "tool_placement") != null);
    try std.testing.expect(std.mem.find(u8, app.agent().session_persistence.startup_config_warnings, "fx can't read it as settings") != null);
}

test "writeSessionAssemblyBody renders bounded facts" {
    const alloc = std.testing.allocator;
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();
    const tool_names = [_][]const u8{ "read_file", "edit_file", "run_command" };
    const mcp_servers = [_]SessionAssemblyMcpServer{
        .{ .name = "linear", .connection = "ready", .tools = 12 },
        .{ .name = "slack", .connection = "connecting", .tools = null },
    };
    try writeSessionAssemblyBody(&body.writer, .{
        .provider = "gateway",
        .model = "kimi-k3",
        .effort = "high",
        .system_prompt_bytes = 12345,
        .tool_names = &tool_names,
        .skill_count = 7,
        .mcp_servers = &mcp_servers,
    });
    try std.testing.expectEqualStrings(
        "provider: gateway · model: kimi-k3 · effort: high\n" ++
            "system prompt: 12345 bytes\n" ++
            "tools the model can use: 3 (read_file, edit_file, run_command)\n" ++
            "skills the model can open: 7\n" ++
            "MCP servers: linear (ready, 12 tools), slack (connecting)",
        body.written(),
    );
}

test "writeSessionAssemblyBody caps long tool and server lists" {
    const alloc = std.testing.allocator;
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();
    var tool_names: [12][]const u8 = undefined;
    for (&tool_names, 0..) |*name, index| {
        name.* = try alloc.print("tool_{d}", .{index});
    }
    defer for (&tool_names) |*name| alloc.free(name.*);
    try writeSessionAssemblyBody(&body.writer, .{
        .provider = "gateway",
        .model = "m",
        .effort = "auto",
        .system_prompt_bytes = null,
        .tool_names = &tool_names,
        .skill_count = 0,
        .mcp_servers = &.{},
    });
    try std.testing.expect(std.mem.find(u8, body.written(), "system prompt") == null);
    try std.testing.expect(std.mem.find(u8, body.written(), "+4 more") != null);
    try std.testing.expect(std.mem.find(u8, body.written(), "MCP servers: none") != null);
}

test "writeSessionAssemblyBody says the skills are still loading in words" {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeSessionAssemblyBody(&writer, .{
        .provider = "gateway",
        .model = "m",
        .effort = "auto",
        .system_prompt_bytes = null,
        .tool_names = &.{},
        .skill_count = null,
        .mcp_servers = &.{},
    });
    try std.testing.expectEqualStrings(
        "provider: gateway · model: m · effort: auto\ntools the model can use: 0\nskills: still loading\nMCP servers: none",
        writer.buffered(),
    );
}

test "app_bootstrap_runtime records a full-only session assembly record" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    var app = TestApp.init(alloc);
    defer app.deinit();

    try runBootstrapForTest(&app, &capture);

    // A full-only notice after the welcome, where the session started.
    const written = app.transcript.items;
    try std.testing.expect(std.mem.startsWith(u8, written, "welcome\n"));
    const record = written["welcome\n".len..];
    try std.testing.expect(std.mem.find(u8, record, "session: provider:") != null);
    try std.testing.expect(std.mem.endsWith(u8, record, " [full-only]\n"));
    try std.testing.expect(std.mem.find(u8, record, "model: model-x") != null);
    try std.testing.expect(std.mem.find(u8, record, "skills the model can open: 0") != null);
    try std.testing.expect(std.mem.find(u8, record, "MCP servers: none") != null);
}

test "app_bootstrap_runtime reserves welcome rows only for fresh launches" {
    const alloc = std.testing.allocator;
    {
        var capture = TestCapture.init(alloc);
        var app = TestApp.init(alloc);
        defer app.deinit();

        try runBootstrapForTest(&app, &capture);
        try std.testing.expectEqual(ui_render.welcome_message_reserved_rows, capture.startup_min_body_rows);
    }
    {
        var capture = TestCapture.init(alloc);
        var app = TestApp.init(alloc);
        defer app.deinit();
        app.requested_resume = 1;

        try runBootstrapForTest(&app, &capture);
        try std.testing.expectEqual(@as(u16, 0), capture.startup_min_body_rows);
    }
}

test "app_bootstrap_runtime keeps launch profile model for main agent while keeping instance seed compiled_default" {
    const alloc = std.testing.allocator;
    var capture = TestCapture.init(alloc);
    capture.initial_model_source = .compiled_default;
    var app = TestApp.init(alloc);
    defer app.deinit();

    try runBootstrapWithOverridesForTest(&app, &capture, .{
        .model = "profile-model",
        .model_from_profile = true,
    });

    try std.testing.expectEqual(config_runtime.ModelSource.process_override, app.token_pass_check.start_model_source);
    try std.testing.expectEqualStrings("profile-model", app.selected_model.items);
    try std.testing.expectEqual(config_runtime.ModelSource.compiled_default, app.instances.seed.model_source);
    try std.testing.expectEqualStrings("model-x", app.instances.seed.selected_model);
    try std.testing.expectEqual(@as(?[]const u8, null), app.instances.seed.launchDefaults().model_override);
    // A launch profile's model is a setting, so no session keeps it.
    try std.testing.expect(app.agent().session_persistence.launch_choices.pair == null);
    try std.testing.expect(app.agent().session_persistence.launch_pair_choice == null);
    try std.testing.expect(app.instances.seed.launch_choices.pair == null);
}

test "app_bootstrap_runtime gates removed review model note on providerSet permission_reviewer" {
    const alloc = std.testing.allocator;
    const note_text = (config_runtime.ConfigDiagnostic{
        .layer = .user,
        .cause = .removed_review_model,
    }).note().?;

    // App declaring providerSet without permissionReviewerProvider:
    // without a reviewer, the fallback note stays hidden even when Jev was set.
    {
        var capture = TestCapture.init(alloc);
        capture.emit_removed_review_model = true;
        var app = TestApp.init(alloc);
        defer app.deinit();
        app.reviewer_configured = false;

        try runBootstrapForTest(&app, &capture);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, note_text) == null);
    }
    // With a reviewer and Jev configured, the fallback note is emitted once.
    {
        var capture = TestCapture.init(alloc);
        capture.emit_removed_review_model = true;
        var app = TestApp.init(alloc);
        defer app.deinit();
        app.reviewer_configured = true;

        try runBootstrapForTest(&app, &capture);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, note_text) != null);
    }
    // With a reviewer and Jev not configured, the fallback note is not emitted.
    {
        var capture = TestCapture.init(alloc);
        var app = TestApp.init(alloc);
        defer app.deinit();
        app.reviewer_configured = true;

        try runBootstrapForTest(&app, &capture);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, note_text) == null);
    }
    // Fallback app declaring only permissionReviewerProvider.
    {
        const LegacyApp = struct {
            present: bool,
            pub fn permissionReviewerProvider(self: *const @This(), _: *const agents.Agent) ?u8 {
                return if (self.present) 1 else null;
            }
        };
        var dummy_agent: agents.Agent = .{};
        var legacy_none = LegacyApp{ .present = false };
        var legacy_some = LegacyApp{ .present = true };
        try std.testing.expect(!Runtime(LegacyApp).hasPermissionReviewer(&legacy_none, &dummy_agent));
        try std.testing.expect(Runtime(LegacyApp).hasPermissionReviewer(&legacy_some, &dummy_agent));
    }
}
