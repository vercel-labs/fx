const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const agents = @import("../agents/agents.zig");
const build_options = @import("build_options");
const app_permission_runtime = @import("../app/app_permission_runtime.zig");
const app_session_runtime = @import("../app/app_session_runtime.zig");
const app_commands = @import("../app/app_commands.zig");
const app_agent_runtime = @import("../app/app_agent_runtime.zig");
const app_hook_gate_runtime = @import("../app/app_hook_gate_runtime.zig");
const runtime_user_hooks = @import("../agent/runtime/user_hooks.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const collections = @import("../shared/collections.zig");
const config_runtime = @import("../config/config_runtime.zig");
const settings_catalog = @import("../config/settings_catalog.zig");
const setting_change = @import("../config/setting_change.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const host = @import("../hosts/host.zig");
const io_mod = @import("../shared/io.zig");
const gateway_endpoint = @import("../gateway_endpoint/gateway_endpoint.zig");
const model_cache_runtime = @import("../app/model_cache_runtime.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const output_contracts = @import("../output/output_contracts.zig");
const permissions = @import("../permissions/permissions.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const prompt_history_runtime = @import("../app/prompt_history_runtime.zig");
const provider_runtime = @import("../app/provider_runtime.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const render_request = @import("../../ui/render_request.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const session_persistence = @import("session_persistence.zig");
const info_panel = @import("../input/info_panel.zig");
const status_note = @import("../output/status_note.zig");

const freeStringList = collections.freeStringList;
const containsIgnoreCase = text_utils.containsIgnoreCase;
const permissions_usage = "usage: /permissions [ask|auto|full-access|reset]\n       /permissions remember <allow|deny> <tool-name> <arguments-json>\n       /permissions revoke <rule-id>";

/// The Gateway endpoint's address for `/status` while the setting is on.
fn gatewayEndpointBase(provider: model_provider.ProviderId) ?[]const u8 {
    return if (provider == .gateway) gateway_endpoint.shownBaseUrl() else null;
}

pub fn reportUserSettingsCommit(
    app: anytype,
    label: []const u8,
    patch: config_runtime.UserSettingsPatch,
    outcome: config_runtime.CommitOutcome,
    session_error: ?anyerror,
    // False when the caller announces state; drops the redundant "saved" line.
    announce_commit: bool,
) !?config_runtime.ConfigSources {
    var detailed = loadDetailedSettingsForNotice(app) catch |err| {
        debug_trace.logf(
            "config",
            "{s} post-commit source resolution failed err={s}",
            .{ label, @errorName(err) },
        );
        try writeUserSettingsCommitUnknownSource(
            app,
            label,
            outcome,
            session_error,
            err,
        );
        return null;
    };
    defer detailed.deinit(app.alloc);
    if (postCommitResolutionError(detailed)) |err| {
        debug_trace.logf(
            "config",
            "{s} post-commit source resolution diagnostic err={s}",
            .{ label, @errorName(err) },
        );
        try writeUserSettingsCommitUnknownSource(
            app,
            label,
            outcome,
            session_error,
            err,
        );
        return null;
    }

    var out: std.Io.Writer.Allocating = .init(app.alloc);
    defer out.deinit();

    const benign_commit = "saved to global settings (scope=global)";
    try out.writer.writeAll(benign_commit);
    try appendShadowedUserSources(&out.writer, patch, detailed.sources);
    try appendCommitCleanup(&out.writer, outcome);
    if (session_error) |err| {
        try fmt_rt.print(&out.writer, "; current-session recovery degraded ({s})", .{@errorName(err)});
    }
    const text = try out.toOwnedSlice();
    defer app.alloc.free(text);
    // Keep the line when any warning suffix was appended.
    if (announce_commit or !std.mem.eql(u8, text, benign_commit)) {
        try app.writeDomainNotice(.{ .topic = label, .tone = .neutral, .body = text }, true);
    }
    return detailed.sources;
}

fn writeUserSettingsCommitUnknownSource(
    app: anytype,
    label: []const u8,
    outcome: config_runtime.CommitOutcome,
    session_error: ?anyerror,
    resolution_error: anyerror,
) !void {
    var out: std.Io.Writer.Allocating = .init(app.alloc);
    defer out.deinit();

    try fmt_rt.print(
        &out.writer,
        "saved to global settings (scope=global); next-startup source unknown ({s})",
        .{@errorName(resolution_error)},
    );
    try appendCommitCleanup(&out.writer, outcome);
    if (session_error) |err| {
        try fmt_rt.print(&out.writer, "; current-session recovery degraded ({s})", .{@errorName(err)});
    }
    const text = try out.toOwnedSlice();
    defer app.alloc.free(text);
    try app.writeDomainNotice(.{ .topic = label, .tone = .warning, .body = text }, true);
}

pub fn reportUserSettingsFailure(
    app: anytype,
    label: []const u8,
    err: anyerror,
    cleanup: config_runtime.LegacyCleanup,
    runtime_changed: bool,
) !void {
    var out: std.Io.Writer.Allocating = .init(app.alloc);
    defer out.deinit();

    if (err == error.SettingsCommitIndeterminate) {
        try fmt_rt.print(
            &out.writer,
            "global settings persistence uncertain (scope=global, error={s})",
            .{@errorName(err)},
        );
    } else {
        try fmt_rt.print(
            &out.writer,
            "{s}not saved to global settings ({s})",
            .{ if (runtime_changed) "active for this process but " else "", @errorName(err) },
        );
    }
    try appendLegacyCleanup(&out.writer, cleanup);
    const text = try out.toOwnedSlice();
    defer app.alloc.free(text);
    try app.writeDomainNotice(.{ .topic = label, .tone = .@"error", .body = text }, true);
}

fn loadDetailedSettingsForNotice(app: anytype) !config_runtime.DetailedSettings {
    if (comptime @hasDecl(@TypeOf(app.*), "loadDetailedSettingsForNotice")) {
        return app.loadDetailedSettingsForNotice();
    }
    return config_runtime.loadMergedSettingsDetailed(app.alloc, app.workspace_root);
}

fn postCommitResolutionError(
    detailed: config_runtime.DetailedSettings,
) ?anyerror {
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer != .user) continue;
        switch (diagnostic.cause) {
            .malformed_settings => return error.InvalidSettingsFormat,
            .settings_too_large => return error.SettingsPrimaryTooLarge,
            .durable_path_unsafe => return error.DurablePathUnsafe,
            .private_state_permissions_unsupported => return error.PrivateStatePermissionsUnsupported,
            .invalid_model_id => return error.InvalidModelValue,
            .invalid_additional_directories,
            .invalid_ultrafast_mode_override,
            .invalid_provider_order_override,
            .invalid_provider_strict_override,
            .invalid_review_model_override,
            .invalid_permission_mode_override,
            .invalid_max_agent_steps_override,
            .invalid_auto_compact_percent_override,
            => return error.InvalidSettingsFormat,
            .retired_skill_match_fuzzy,
            .invalid_context_limits,
            .invalid_tool_placement,
            .invalid_skill_symlink_authorities,
            .invalid_env_allow,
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
            => {},
        }
    }
    return null;
}

fn appendShadowedUserSources(
    writer: *std.Io.Writer,
    patch: config_runtime.UserSettingsPatch,
    sources: config_runtime.ConfigSources,
) !void {
    var wrote_header = false;
    const model_source = if (patch.model_preference) |preference|
        sources.models.get(model_provider.NameKey.fromProvider(preference.provider))
    else
        .compiled_default;
    try appendShadowedUserSource(writer, "model", patch.model_preference != null, model_source, &wrote_header);
    try appendShadowedUserSource(writer, "permission_mode", patch.permission_mode != null, sources.permission_mode, &wrote_header);
    try appendShadowedUserSource(writer, "effort", patch.effort != null, sources.effort, &wrote_header);
    try appendShadowedUserSource(writer, "fast_mode", patch.fast_mode != null, sources.fast_mode, &wrote_header);
    try appendShadowedUserSource(writer, "ultrafast_mode", patch.ultrafast_mode != null, sources.ultrafast_mode, &wrote_header);
    try appendShadowedUserSource(writer, "prompt_history", patch.prompt_history_enabled != null, sources.prompt_history_enabled, &wrote_header);
    if (patch.statusline_item) |item| {
        const source: ?config_runtime.ConfigSource = switch (item.item) {
            .context => sources.statusline_context,
            .session => sources.statusline_session,
            .workspace => null,
        };
        if (source) |resolved| {
            const field = switch (item.item) {
                .context => "status_line.context",
                .session => "status_line.session",
                .workspace => unreachable,
            };
            try appendShadowedUserSource(writer, field, true, resolved, &wrote_header);
        }
    }
    try appendShadowedUserSource(
        writer,
        "sound.turn_end",
        patch.notification_turn_end != null,
        sources.notification_turn_end,
        &wrote_header,
    );
    try appendShadowedUserSource(
        writer,
        "sound.attention_required",
        patch.notification_attention_required != null,
        sources.notification_attention_required,
        &wrote_header,
    );
    try appendShadowedUserSource(
        writer,
        "sound.max",
        patch.notification_max != null,
        sources.notification_max,
        &wrote_header,
    );
}

fn appendShadowedUserSource(
    writer: *std.Io.Writer,
    field: []const u8,
    present: bool,
    source: config_runtime.ConfigSource,
    wrote_header: *bool,
) !void {
    if (!present or source == .user_global) return;
    if (!wrote_header.*) {
        try writer.writeAll("; fresh sessions here use higher-precedence ");
        wrote_header.* = true;
    } else {
        try writer.writeAll(", ");
    }
    try fmt_rt.print(writer, "{s}={s}", .{ field, @tagName(source) });
}

fn appendCommitCleanup(writer: *std.Io.Writer, outcome: config_runtime.CommitOutcome) !void {
    switch (outcome) {
        .unchanged => {},
        .committed => |committed| try appendLegacyCleanup(writer, committed.cleanup),
    }
}

fn appendLegacyCleanup(writer: *std.Io.Writer, cleanup: config_runtime.LegacyCleanup) !void {
    if (cleanup.fields_removed > 0) {
        try fmt_rt.print(
            writer,
            "; normalized {d} legacy value{s} across {d} workspace{s}",
            .{
                cleanup.fields_removed,
                if (cleanup.fields_removed == 1) "" else "s",
                cleanup.workspaces_changed,
                if (cleanup.workspaces_changed == 1) "" else "s",
            },
        );
    }
    for (cleanup.recovery_paths) |path| {
        try fmt_rt.print(writer, "; recovery={s}", .{path});
    }
}

pub fn Commands(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        fn update_channel_label(app: *App) []const u8 {
            if (comptime @hasField(App, "upgrader")) {
                const Upgrader = @TypeOf(app.upgrader);
                if (comptime @hasDecl(Upgrader, "channel")) {
                    return app.upgrader.channel().label();
                }
            }
            return "stable";
        }

        /// The rows the `/status` panel opens with. The profile settings are
        /// read here, once, for the credential they select; a panel whose
        /// settings cannot be read says so in a row instead of showing auth.
        pub fn openStatusSnapshot(app: *App, agent: *AppAgent) !info_panel.Snapshot {
            var preferred: ?types.CredentialSource = null;
            var settings_error: ?[]const u8 = null;
            if (provider_runtime.providerOf(app, agent) == .gateway and app.auth.credentialSource() == null) {
                if (config_runtime.loadMergedSettings(app.alloc, app.workspace_root)) |loaded| {
                    var settings = loaded;
                    defer settings.deinit(app.alloc);
                    preferred = settings.credential_source;
                } else |err| {
                    settings_error = @errorName(err);
                }
            }
            return statusSnapshot(app, agent, preferred, settings_error);
        }

        /// New rows for the open `/status` panel when a running turn changed
        /// what `shown` was built from; null while nothing did. Reads no file.
        pub fn refreshedStatusSnapshot(app: *App, agent: *AppAgent, shown: *const info_panel.Snapshot) !?info_panel.Snapshot {
            if (std.meta.eql(statusFacts(app, agent, shellSession(agent)), shown.facts)) return null;
            const inputs = shown.inputs.status;
            return try statusSnapshot(app, agent, inputs.preferred, inputs.settings_error);
        }

        fn statusSnapshot(app: *App, agent: *AppAgent, preferred: ?types.CredentialSource, settings_error: ?[]const u8) !info_panel.Snapshot {
            const provider = provider_runtime.providerOf(app, agent);
            const auth = app.auth.statusSnapshot(provider, preferred);
            const auth_help = try auth.missingHelpFor(app.alloc, .interactive);
            defer if (auth_help) |text| app.alloc.free(text);
            const fx_home = try profile_paths.activeRoot(app.alloc, io_mod.homeDir());
            defer if (fx_home) |path| app.alloc.free(path);
            const session = shellSession(agent);
            const status: output_contracts.StatusSnapshot = .{
                .model = provider_runtime.modelOf(app, agent),
                .provider = provider,
                .provider_endpoint = if (comptime @hasField(App, "provider_selection"))
                    if (app.provider_selection.definitions.get(provider.label())) |definition| definition.base_url else gatewayEndpointBase(provider)
                else
                    gatewayEndpointBase(provider),
                .update_channel = update_channel_label(app),
                .build_channel = if (@hasDecl(App, "build_update_channel")) App.build_update_channel.label() else "stable",
                .build_revision = if (@hasDecl(App, "build_revision")) App.build_revision else "",
                .auth = auth,
                .auth_help = auth_help,
                .permission_mode = app_permission_runtime.Runtime(App).viewOf(app, agent).mode,
                .workspace_root = app.workspace_root,
                .session = session,
                .settings_error = settings_error,
                .fx_home = fx_home,
                .history_turns = agent.session.historyLen(),
                .session_permission_grants = app_permission_runtime.Runtime(App).liveGrantCount(app, agent),
                .agent_step_limit = app.agent_step_limit,
                .ultrafast_requested = agent.worker.ultrafastMode(),
            };
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            errdefer arena.deinit();
            const rows = try status.panelRows(arena.allocator());
            return .{
                .arena = arena,
                .rows = rows,
                .facts = statusFacts(app, agent, session),
                .inputs = .{ .status = .{ .preferred = preferred, .settings_error = settings_error } },
            };
        }

        fn statusFacts(app: *App, agent: *AppAgent, session: ?output_contracts.StatusSnapshot.ShellSession) info_panel.Facts {
            return .{ .status = .{
                .history_turns = agent.session.historyLen(),
                .session_saved = if (session) |shown| switch (shown) {
                    .unavailable => null,
                    .open => |open| open.saved,
                } else null,
                .session_grants = app_permission_runtime.Runtime(App).liveGrantCount(app, agent),
            } };
        }

        /// The rows the `/permissions` panel opens with: the mode, the
        /// configured rules, the session grants that still apply, and the
        /// open saved session's remembered rules.
        pub fn openPermissionsSnapshot(app: *App, agent: *AppAgent) !info_panel.Snapshot {
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            errdefer arena.deinit();
            const alloc = arena.allocator();
            var mcp_permission_names: []const []const u8 = &.{};
            var mcp_permission_only_names: []const []const u8 = &.{};
            var mcp_servers: []const []const u8 = &.{};
            if (comptime @hasField(App, "mcp") and @hasDecl(@TypeOf(app.mcp), "permissionNames")) {
                mcp_permission_names = try app.mcp.permissionNames(alloc);
                mcp_servers = try app.mcp.serverNames(alloc);
                const exact_allows = try @import("../mcp/tool_names.zig").exactAllowNames(alloc, app.permission_engine.rules);
                mcp_permission_only_names = try app.mcp.permissionOnlyNames(alloc, exact_allows);
            }
            const snapshot: output_contracts.PermissionsSnapshot = .{
                .workspace_root = app.workspace_root,
                .mode = app_permission_runtime.Runtime(App).viewOf(app, agent).mode,
                .grants = try app_permission_runtime.Runtime(App).liveGrants(app, agent, alloc),
                .rules = app.permission_engine.rules,
                .saved_rules = try savedPermissionRules(app, agent, alloc),
                .mcp_permission_names = mcp_permission_names,
                .mcp_permission_only_names = mcp_permission_only_names,
                .tools = if (comptime @hasDecl(App, "baseToolSet")) app.baseToolSet().registry else null,
                .mcp_servers = mcp_servers,
            };
            const rows = try snapshot.panelRows(alloc);
            return .{ .arena = arena, .rows = rows, .facts = permissionsFacts(app, agent), .inputs = .permissions };
        }

        /// New rows for the open `/permissions` panel when an approval
        /// changed what `shown` was built from; null while nothing did.
        pub fn refreshedPermissionsSnapshot(app: *App, agent: *AppAgent, shown: *const info_panel.Snapshot) !?info_panel.Snapshot {
            if (std.meta.eql(permissionsFacts(app, agent), shown.facts)) return null;
            return try openPermissionsSnapshot(app, agent);
        }

        fn permissionsFacts(app: *App, agent: *AppAgent) info_panel.Facts {
            return .{ .permissions = .{
                .mode = app_permission_runtime.Runtime(App).viewOf(app, agent).mode,
                .session_grants = app_permission_runtime.Runtime(App).liveGrantCount(app, agent),
                .configured_rules = app.permission_engine.rules.rules.len,
            } };
        }

        /// The open saved session's remembered rules, copied into `alloc`;
        /// null in a host whose sessions keep none.
        fn savedPermissionRules(app: *App, agent: *AppAgent, alloc: std.mem.Allocator) !?[]const output_contracts.PermissionsSnapshot.SavedRule {
            if (comptime !@hasDecl(@TypeOf(agent.session), "snapshotPermissionState")) return null;
            var state = try agent.session.snapshotPermissionState(app.alloc);
            defer state.deinit(app.alloc);
            const saved = try alloc.alloc(output_contracts.PermissionsSnapshot.SavedRule, state.rules.items.len);
            for (state.rules.items, saved) |rule, *entry| entry.* = .{
                .id = rule.id.value,
                .decision = @tagName(rule.decision),
                .identity = try alloc.dupe(u8, rule.display_identity),
            };
            return saved;
        }

        /// The open session as `/status` shows it, so its id can be copied
        /// before quitting. Saved means a resume opens it
        /// (`tests/tla/session/ShellSession.tla` StatusSavedIsOnDisk).
        fn shellSession(agent: *AppAgent) ?output_contracts.StatusSnapshot.ShellSession {
            if (comptime !runtime_profile.allows(App, .durable_sessions) or !agents.hasAgentField(App, "session_persistence")) return null;
            const v2 = agent.session_persistence.v2 orelse return .unavailable;
            return .{ .open = .{ .id = v2.id(), .saved = v2.saved() } };
        }

        pub fn handleSettings(app: *App, rest: []const u8) !void {
            const trimmed = std.mem.trim(u8, rest, " \t");
            if (trimmed.len == 0) {
                try writeSettingsStatus(app);
                return;
            }
            try writeSettingsUsage(app);
        }

        pub fn handleModel(app: *App, agent: *AppAgent, query: []const u8) !void {
            if (query.len == 0) {
                // A catalog's model id is outside text (RULES S8).
                const body = try app.alloc.print("{f}", .{text_utils.terminalSafe(provider_runtime.modelOf(app, agent))});
                defer app.alloc.free(body);
                try app.writeDomainNotice(.{ .topic = "model", .tone = .neutral, .body = body }, true);
                return;
            }

            const wait_gen = activeMissingModelWaitGeneration(agent);
            const resolved = (try resolveModelQuery(app, query)) orelse {
                // No catalog is loaded yet: the query waits for the load off
                // the input loop, and `applyHeldModelQuery` finishes it against
                // the exact wait generation captured here.
                if (comptime @hasDecl(App, "holdModelQueryForCatalog")) {
                    if (!try app.holdModelQueryForCatalog(query, wait_gen)) {
                        return applyHeldModelQuery(app, agent, query, wait_gen);
                    }
                    const message = try app.alloc.print("Loading the model list to find {f}.", .{text_utils.terminalSafe(query)});
                    defer app.alloc.free(message);
                    try app.writeDomainNotice(.{ .topic = "model", .tone = .neutral, .body = message }, true);
                }
                return;
            };
            defer app.alloc.free(resolved);
            try setResolvedModel(app, agent, resolved, true, wait_gen);
        }

        /// Tells the person a `/model <name>` that waited for the catalog was
        /// dropped: the chat, provider, or sign-in changed, so the list it
        /// waited for would name another chat's or provider's models.
        pub fn dropStaleHeldModelQuery(app: *App, query: []const u8) !void {
            debug_trace.logf("catalog", "held model query dropped reason=stale bytes={d}", .{query.len});
            const message = try app.alloc.print("Model not changed: the chat, provider, or sign-in changed before the model list loaded. Run /model {f} again.", .{text_utils.terminalSafe(query)});
            defer app.alloc.free(message);
            try app.writeDomainNotice(.{ .topic = "model", .tone = .warning, .body = message }, true);
        }

        /// Finishes a `/model <name>` that waited for the catalog, once the
        /// load has ended, or that could not wait: the name resolves against
        /// the loaded list, or goes as typed when there is none, as a typed
        /// name no model matches does.
        pub fn applyHeldModelQuery(app: *App, agent: *AppAgent, query: []const u8, wait_gen: u64) !void {
            const resolved = (try resolveModelQueryFromCache(app, query)) orelse try app.alloc.dupe(u8, query);
            defer app.alloc.free(resolved);
            try setResolvedModel(app, agent, resolved, true, wait_gen);
        }

        /// `/permissions` with a mode or `reset`. Bare `/permissions` opens its
        /// panel instead (`openPermissionsSnapshot`), and anything else gets
        /// the usage.
        pub fn handlePermissions(app: *App, agent: *AppAgent, rest: []const u8) !void {
            if (config_runtime.parsePermissionMode(rest)) |mode| {
                // A refused mode is not set or saved, so no "mode set" notice follows. A pending one prints its notice
                // when a hook's answer applies it (app_permission_runtime.finishGatedChange).
                if (try app_permission_runtime.Runtime(App).trySelectMode(app, agent, mode, .typed) == .applied) {
                    try app_permission_runtime.Runtime(App).writeModeNotice(app, mode);
                }
                return;
            }

            if (std.ascii.eqlIgnoreCase(rest, "reset")) {
                if (try app_permission_runtime.Runtime(App).tryReset(app, agent, .typed) == .applied) {
                    try app_permission_runtime.Runtime(App).writeResetNotice(app);
                }
                return;
            }

            try app.writeDomainNotice(.{ .topic = "", .tone = .@"error", .body = permissions_usage }, true);
        }

        pub fn handleAllowlist(app: *App, agent: *AppAgent, rest: []const u8) !void {
            const trimmed = std.mem.trim(u8, rest, " \t");
            if (trimmed.len == 0) {
                try writeAllowlistStatus(app, .effective);
                return;
            }

            const first = splitFirstWord(trimmed).?;
            if (std.ascii.eqlIgnoreCase(first.word, "view")) {
                const view = parseAllowlistView(first.rest) orelse {
                    try writeAllowlistUsage(app);
                    return;
                };
                try writeAllowlistStatus(app, view);
                return;
            }

            var permission_scope: config_runtime.PermissionScope = .local;
            var action = first;
            if (allowlistScope(first.word)) |scope| {
                permission_scope = scope;
                action = splitFirstWord(first.rest) orelse {
                    try writeAllowlistUsage(app);
                    return;
                };
            }

            if (std.ascii.eqlIgnoreCase(action.word, "add")) {
                try handleAllowlistAdd(app, agent, permission_scope, action.rest);
                return;
            }

            if (std.ascii.eqlIgnoreCase(action.word, "remove")) {
                try handleAllowlistRemove(app, agent, permission_scope, action.rest);
                return;
            }

            if (std.ascii.eqlIgnoreCase(action.word, "reset")) {
                try handleAllowlistReset(app, permission_scope, action.rest);
                return;
            }

            try writeAllowlistUsage(app);
        }

        pub fn handleHistory(app: *App, rest: []const u8) !void {
            const trimmed = std.mem.trim(u8, rest, " \t");
            // on or off changes the setting; any other argument does not, so it asks no hook.
            const requested: ?bool = if (std.ascii.eqlIgnoreCase(trimmed, "off")) false else if (std.ascii.eqlIgnoreCase(trimmed, "on")) true else null;
            if (requested) |enabled| {
                if (enabled != app.prompt_history.enabled and try app_agent_runtime.holdOnOffSetting(app, .prompt_history, enabled)) return;
                try applyHistoryNow(app, enabled);
                return;
            }
            try app.writeDomainNotice(.{ .topic = "history", .tone = .@"error", .body = "prompt history options: on, off" }, true);
        }

        /// The prompt history setting itself, once no hook holds it: turns history on or off and saves the choice.
        pub fn applyHistoryNow(app: *App, enabled: bool) !void {
            if (!enabled) {
                app.prompt_history.disable();
                var attempt = config_runtime.attemptUserPreferences(
                    app.alloc,
                    .{ .prompt_history_enabled = false },
                );
                defer attempt.deinit(app.alloc);
                switch (attempt) {
                    .failure => |failure| {
                        try reportUserSettingsFailure(
                            app,
                            "history",
                            failure.err,
                            failure.cleanup,
                            true,
                        );
                        return;
                    },
                    .outcome => |outcome| _ = try reportUserSettingsCommit(
                        app,
                        "history",
                        .{ .prompt_history_enabled = false },
                        outcome,
                        null,
                        true,
                    ),
                }
                return;
            }

            if (enabled) {
                var attempt = config_runtime.attemptUserPreferences(
                    app.alloc,
                    .{ .prompt_history_enabled = true },
                );
                defer attempt.deinit(app.alloc);
                switch (attempt) {
                    .failure => |failure| {
                        app.prompt_history.disable();
                        try reportUserSettingsFailure(
                            app,
                            "history",
                            failure.err,
                            failure.cleanup,
                            false,
                        );
                        return;
                    },
                    .outcome => |outcome| {
                        app.prompt_history.enable();
                        _ = try reportUserSettingsCommit(
                            app,
                            "history",
                            .{ .prompt_history_enabled = true },
                            outcome,
                            null,
                            true,
                        );
                    },
                }
                return;
            }
        }

        fn writeAllowlistUsage(app: *App) !void {
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /allowlist [view [effective|workspace|global]|[workspace|global] add|remove|reset ...]",
            }, true);
        }

        fn handleAllowlistAdd(
            app: *App,
            agent: *AppAgent,
            permission_scope: config_runtime.PermissionScope,
            raw: []const u8,
        ) !void {
            const target = (try parseAllowlistTargetAlloc(app.alloc, app.toolRegistry(agent), raw)) orelse {
                try app.writeDomainNotice(.{
                    .topic = "",
                    .tone = .@"error",
                    .body = "usage: /allowlist add [command|tool|url|web-fetch-domain] <pattern>",
                }, true);
                return;
            };
            defer target.deinit(app.alloc);

            var outcome = config_runtime.addPermissionRule(
                app.alloc,
                permission_scope,
                permissionWorkspaceRoot(app, permission_scope),
                target.category,
                target.pattern,
                .allow,
            ) catch |err| {
                const notice_rule_write_fail = if (err == error.PermissionRuleNotAllow)
                    try fmt_rt.allocPrint(app.alloc, "cannot overwrite an existing deny or ask rule (scope={s}); edit settings.json directly", .{allowlistScopeWord(permission_scope)})
                else
                    try fmt_rt.allocPrint(
                        app.alloc,
                        "failed to add rule to settings (scope={s}, error={s})",
                        .{ allowlistScopeWord(permission_scope), @errorName(err) },
                    );
                defer app.alloc.free(notice_rule_write_fail);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .@"error", .body = notice_rule_write_fail }, true);
                debug_trace.logf(
                    "config",
                    "allowlist add failed scope={s} err={s}",
                    .{ allowlistScopeWord(permission_scope), @errorName(err) },
                );
                return;
            };
            defer outcome.deinit(app.alloc);
            switch (outcome) {
                .unchanged => {
                    const msg = try formatAllowlistChange(app.alloc, "already allowed", target, permission_scope, "");
                    defer app.alloc.free(msg);
                    try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .neutral, .body = msg }, true);
                },
                .committed => try finishAllowlistMutation(app, permission_scope, "added", target),
            }
        }

        fn handleAllowlistRemove(
            app: *App,
            agent: *AppAgent,
            permission_scope: config_runtime.PermissionScope,
            raw: []const u8,
        ) !void {
            const target = (try parseAllowlistTargetAlloc(app.alloc, app.toolRegistry(agent), raw)) orelse {
                try app.writeDomainNotice(.{
                    .topic = "",
                    .tone = .@"error",
                    .body = "usage: /allowlist remove [command|tool|url|web-fetch-domain] <pattern>",
                }, true);
                return;
            };
            defer target.deinit(app.alloc);

            var outcome = config_runtime.removePermissionRule(
                app.alloc,
                permission_scope,
                permissionWorkspaceRoot(app, permission_scope),
                target.category,
                target.pattern,
            ) catch |err| {
                const notice = try fmt_rt.allocPrint(
                    app.alloc,
                    "failed to remove rule from settings (scope={s}, error={s})",
                    .{ allowlistScopeWord(permission_scope), @errorName(err) },
                );
                defer app.alloc.free(notice);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .@"error", .body = notice }, true);
                debug_trace.logf(
                    "config",
                    "allowlist remove failed scope={s} err={s}",
                    .{ allowlistScopeWord(permission_scope), @errorName(err) },
                );
                return;
            };
            defer outcome.deinit(app.alloc);
            switch (outcome) {
                .unchanged => {
                    const msg = try formatAllowlistChange(app.alloc, "no matching rule for", target, permission_scope, "");
                    defer app.alloc.free(msg);
                    try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .neutral, .body = msg }, true);
                },
                .committed => try finishAllowlistMutation(app, permission_scope, "removed", target),
            }
        }

        fn handleAllowlistReset(
            app: *App,
            permission_scope: config_runtime.PermissionScope,
            raw: []const u8,
        ) !void {
            const reset_scope = parseAllowlistResetScope(raw) orelse {
                try app.writeDomainNotice(.{
                    .topic = "",
                    .tone = .@"error",
                    .body = "usage: /allowlist reset [commands|tools|urls|web-fetch-domains|all]",
                }, true);
                return;
            };

            var outcome = config_runtime.removeAllowlistRules(
                app.alloc,
                permission_scope,
                permissionWorkspaceRoot(app, permission_scope),
                reset_scope,
            ) catch |err| {
                const notice_reset_fail = try fmt_rt.allocPrint(
                    app.alloc,
                    "failed to reset rules in settings (scope={s}, error={s})",
                    .{ allowlistScopeWord(permission_scope), @errorName(err) },
                );
                defer app.alloc.free(notice_reset_fail);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .@"error", .body = notice_reset_fail }, true);
                debug_trace.logf(
                    "config",
                    "allowlist reset failed scope={s} err={s}",
                    .{ allowlistScopeWord(permission_scope), @errorName(err) },
                );
                return;
            };
            defer outcome.deinit(app.alloc);
            const removed: usize = switch (outcome) {
                .unchanged => {
                    const msg = try fmt_rt.allocPrint(app.alloc, "reset {s}: removed 0 rules (scope={s})", .{ allowlistResetScopeLabel(reset_scope), allowlistScopeWord(permission_scope) });
                    defer app.alloc.free(msg);
                    try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .neutral, .body = msg }, true);
                    return;
                },
                .committed => |committed| committed.permission_rules_removed,
            };

            var detailed = loadDetailedSettingsForNotice(app) catch |err| {
                const msg = try fmt_rt.allocPrint(
                    app.alloc,
                    "reset {s}: removed {d} rule{s} (scope={s}); saved but effective source unknown and runtime reload failed ({s})",
                    .{
                        allowlistResetScopeLabel(reset_scope),
                        removed,
                        if (removed == 1) "" else "s",
                        allowlistScopeWord(permission_scope),
                        @errorName(err),
                    },
                );
                defer app.alloc.free(msg);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .warning, .body = msg }, true);
                return;
            };
            defer detailed.deinit(app.alloc);
            if (postCommitResolutionError(detailed)) |err| {
                const msg = try fmt_rt.allocPrint(
                    app.alloc,
                    "reset {s}: removed {d} rule{s} (scope={s}); saved but effective source unknown and runtime reload failed ({s})",
                    .{
                        allowlistResetScopeLabel(reset_scope),
                        removed,
                        if (removed == 1) "" else "s",
                        allowlistScopeWord(permission_scope),
                        @errorName(err),
                    },
                );
                defer app.alloc.free(msg);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .warning, .body = msg }, true);
                return;
            }
            replaceEffectivePermissionRules(app, &detailed);

            const shadow = permissionShadowLabel(detailed.permission_sources, permission_scope);
            const msg = try fmt_rt.allocPrint(
                app.alloc,
                "reset {s}: removed {d} rule{s} (scope={s}){s}{s}",
                .{
                    allowlistResetScopeLabel(reset_scope),
                    removed,
                    if (removed == 1) "" else "s",
                    allowlistScopeWord(permission_scope),
                    if (shadow.len > 0) "; global allow rules shadowed by " else "",
                    shadow,
                },
            );
            defer app.alloc.free(msg);
            try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .neutral, .body = msg }, true);
        }

        pub fn toggleFast(app: *App, agent: *AppAgent) !void {
            try setFastMode(app, agent, !fastModeOf(app, agent));
        }

        /// `/fast` toggles; `/fast on` and `/fast off` set the mode and are
        /// idempotent. Turning it on still checks that the model supports it.
        pub fn handleFast(app: *App, agent: *AppAgent, rest: []const u8) !void {
            const command = std.mem.trim(u8, rest, " \t");
            if (command.len == 0) return toggleFast(app, agent);
            if (std.ascii.eqlIgnoreCase(command, "on")) return setFastMode(app, agent, true);
            if (std.ascii.eqlIgnoreCase(command, "off")) return setFastMode(app, agent, false);
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /fast [on|off]",
            }, true);
        }

        pub fn handleUltrafast(app: *App, agent: *AppAgent, rest: []const u8) !void {
            const command = std.mem.trim(u8, rest, " \t");
            if (command.len == 0 or std.ascii.eqlIgnoreCase(command, "status")) {
                try writeUltrafastStatus(app, agent);
                return;
            }
            if (std.ascii.eqlIgnoreCase(command, "on")) return setUltrafastMode(app, agent, true);
            if (std.ascii.eqlIgnoreCase(command, "off")) return setUltrafastMode(app, agent, false);
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /ultrafast [on|off|status]",
            }, true);
        }

        const ultrafast_unavailable_notice = "This model does not come with an Ultrafast mode.";

        /// What fx knows about the agent's model's Ultrafast mode, from one read of its capabilities. A command
        /// takes this once and both decides and explains from it.
        fn ultrafastAvailabilityOf(app: *App, agent: *AppAgent) model_capabilities.UltrafastAvailability {
            const model = provider_runtime.modelOf(app, agent);
            return model_capabilities.ultrafastAvailability(
                model_capabilities.resolveForApp(App, app, model),
                provider_runtime.providerOf(app, agent),
                model,
            );
        }

        /// Reports the request, except that a model fx knows has no Ultrafast says so while nothing is requested.
        /// An active request always shows, because the footer and every prompt still use it.
        fn writeUltrafastStatus(app: *App, agent: *AppAgent) !void {
            if (!agent.worker.ultrafastMode() and ultrafastAvailabilityOf(app, agent) == .missing) {
                try app.writeDomainNotice(.{ .topic = "ultrafast", .tone = .neutral, .body = ultrafast_unavailable_notice }, true);
                app.shell.render_requests.request(.footer);
                return;
            }
            try status_note.showNamedOn(app, .{
                .topic = "ultrafast",
                .tone = .neutral,
                .body = if (agent.worker.ultrafastMode()) "requested: on" else "requested: off",
            });
        }

        /// Says why `/ultrafast on` left Ultrafast off, from the availability the refusal was decided on. Only a
        /// model fx knows has none gets the "does not come with" line; before its catalog entry loads, fx says it
        /// cannot tell yet.
        fn writeUltrafastOnRefused(app: *App, refused: UltrafastRefusal) !void {
            const body = switch (refused) {
                .missing => ultrafast_unavailable_notice,
                .loading => "Ultrafast availability for this model is still loading; try /ultrafast on again in a moment.",
                .unconfirmed => "fx cannot confirm that this model has an Ultrafast mode, so Ultrafast stays off.",
            };
            try app.writeDomainNotice(.{ .topic = "ultrafast", .tone = .neutral, .body = body }, true);
        }

        /// Why Ultrafast cannot turn on: the availability values that refuse it.
        const UltrafastRefusal = enum { missing, loading, unconfirmed };

        fn ultrafastRefusal(availability: model_capabilities.UltrafastAvailability) ?UltrafastRefusal {
            return switch (availability) {
                .available => null,
                .missing => .missing,
                .loading => .loading,
                .unconfirmed => .unconfirmed,
            };
        }

        /// Sets fast mode as `/fast` does. A change asks ConfigChange first (RULES H3), and turning fast mode on needs a model
        /// that supports it. A value that already matches applies at once, as before.
        pub fn setFastMode(app: *App, agent: *AppAgent, enabled: bool) !void {
            if (enabled == fastModeOf(app, agent)) return applyFastMode(app, agent, enabled, true, true);
            const availability = fastAvailabilityOf(app, agent);
            if (!try fastChangeAllowed(app, availability, enabled)) return;
            if (try app_agent_runtime.holdConfigChange(app, agent, setting_change.onOffSettingChange(.fast_mode, enabled))) return;
            try applyFastModeFrom(app, agent, enabled, availability, true, true);
        }

        /// The fast mode apply step, once no hook holds it. `setFastMode` calls it after its check, and so does the
        /// settings gate's finish. It reads the capabilities once, for its own check and apply.
        pub fn applyFastChange(app: *App, agent: *AppAgent, enabled: bool) !void {
            const availability = fastAvailabilityOf(app, agent);
            if (!try fastChangeAllowed(app, availability, enabled)) return;
            try applyFastModeFrom(app, agent, enabled, availability, true, true);
        }

        /// What fx knows about the agent's model's fast mode, from one read of its capabilities. A command takes this
        /// once and both decides and applies from it.
        fn fastAvailabilityOf(app: *App, agent: *AppAgent) model_capabilities.FastAvailability {
            const model = provider_runtime.modelOf(app, agent);
            return model_capabilities.fastAvailability(
                model_capabilities.resolveForApp(App, app, model),
                provider_runtime.providerOf(app, agent),
            );
        }

        /// Whether fast mode can turn to `enabled` given `availability`, the one read its caller decided on. Only
        /// turning it on needs support; any other answer gets its notice and no change.
        fn fastChangeAllowed(app: *App, availability: model_capabilities.FastAvailability, enabled: bool) !bool {
            if (!enabled) return true;
            const body = switch (availability) {
                .available => return true,
                .missing => "This model does not come with a fast mode.",
                .loading => "Fast mode availability for this model is still loading; try /fast again in a moment.",
                .unconfirmed => "fx cannot confirm that this model has a fast mode, so fast mode stays off.",
            };
            try status_note.showNamedOn(app, .{ .topic = "fast", .tone = .neutral, .body = body });
            app.shell.render_requests.request(.footer);
            return false;
        }

        /// Sets ultrafast mode as `/ultrafast on|off` does. A change asks ConfigChange first (RULES H3). A model without
        /// ultrafast mode gets the refusal notice and no check, because nothing changes. One availability read
        /// decides both, so a catalog that lands between them cannot turn Ultrafast on unchecked.
        pub fn setUltrafastMode(app: *App, agent: *AppAgent, enabled: bool) !void {
            const availability = ultrafastAvailabilityOf(app, agent);
            const applies = !enabled or availability == .available;
            if (enabled != agent.worker.ultrafastMode() and applies) {
                if (try app_agent_runtime.holdConfigChange(app, agent, setting_change.onOffSettingChange(.ultrafast_mode, enabled))) return;
            }
            try applyUltrafastModeFrom(app, agent, enabled, availability, true, true);
        }

        /// The ultrafast mode apply step, once no hook holds it. `setUltrafastMode` calls it after its check, and so does
        /// the settings gate's finish.
        pub fn applyUltrafastChange(app: *App, agent: *AppAgent, enabled: bool) !void {
            try applyUltrafastMode(app, agent, enabled, true, true);
        }

        /// `agent`'s fast mode: the app's for the agent in context, else the
        /// mode its slot keeps while it is hidden. The setter follows the
        /// same split, so a subagent's change never moves the screen's mode.
        pub fn fastModeOf(app: *App, agent: *const AppAgent) bool {
            if (comptime @hasDecl(App, "fastModeOf")) return app.fastModeOf(agent);
            return app.fast_mode;
        }

        fn storeFastMode(app: *App, agent: *AppAgent, enabled: bool) void {
            if (comptime @hasDecl(App, "setFastModeFor")) return app.setFastModeFor(agent, enabled);
            app.fast_mode = enabled;
        }

        fn applyFastMode(app: *App, agent: *AppAgent, enabled: bool, announce: bool, persist: bool) !void {
            try applyFastModeFrom(app, agent, enabled, fastAvailabilityOf(app, agent), announce, persist);
        }

        /// Applies the person's fast mode from `availability`, the one read its
        /// caller decided on, in place of what the launch chose for the speed.
        fn applyFastModeFrom(app: *App, agent: *AppAgent, enabled: bool, availability: model_capabilities.FastAvailability, announce: bool, persist: bool) !void {
            personChose(app, agent, .fast_mode);
            if (enabled) personChose(app, agent, .ultrafast_mode);
            try changeFastModeFrom(app, agent, enabled, availability, announce, persist);
        }

        fn invalidateCacheWarming(agent: *AppAgent, why: []const u8) void {
            if (comptime !agents.hasAgentField(App, "session")) return;
            if (comptime !@hasDecl(@FieldType(AppAgent, "session"), "invalidateCacheWarming")) return;
            agent.session.invalidateCacheWarming(why, false);
        }

        /// Changes fast mode from `availability` without taking it as the
        /// person's choice, as for the start model fx picks for the person
        /// (`adoptStartModel`): the launch's `--fast` and `--ultrafast` stay.
        fn changeFastModeFrom(app: *App, agent: *AppAgent, enabled: bool, availability: model_capabilities.FastAvailability, announce: bool, persist: bool) !void {
            const previous = fastModeOf(app, agent);
            const previous_ultrafast = agent.worker.ultrafastMode();
            // Fast mode on turns ultrafast off.
            const ultrafast = previous_ultrafast and !enabled;
            storeFastMode(app, agent, enabled);
            const next_fast = fastModeOf(app, agent);
            if (previous != next_fast or previous_ultrafast != ultrafast) {
                invalidateCacheWarming(agent, if (previous != next_fast) "fast" else "ultrafast");
            }
            agent.worker.syncQueuedPromptFastMode(next_fast);
            if (previous_ultrafast != ultrafast) agent.worker.syncQueuedPromptUltrafastMode(ultrafast);
            debug_trace.logf(
                "session",
                "fast mode changed old={s} new={s} ultrafast_old={s} ultrafast_new={s} model={s} supports_fast={s}",
                .{
                    if (previous) "true" else "false",
                    if (fastModeOf(app, agent)) "true" else "false",
                    if (previous_ultrafast) "true" else "false",
                    if (ultrafast) "true" else "false",
                    provider_runtime.modelOf(app, agent),
                    if (availability == .available) "true" else "false",
                },
            );

            if (persist and savesModeChange(app, agent, "fast")) {
                try persistPreferenceTargets(
                    app,
                    agent,
                    .{
                        .provider = provider_runtime.providerOf(app, agent),
                        .model = provider_runtime.modelOf(app, agent),
                        .fast_mode = fastModeOf(app, agent),
                        .ultrafast_mode = ultrafast,
                    },
                    "fast",
                    !announce,
                );
            }

            if (announce) {
                const label = if (fastModeOf(app, agent)) "on" else "off";
                try status_note.showNamedOn(app, .{ .topic = "fast", .tone = .neutral, .body = label });
                const model = provider_runtime.modelOf(app, agent);
                if (fastModeOf(app, agent) and isGatewayTokenPassModel(app, agent, model) and availability == .available) {
                    try warnTokenPassFast(app);
                }
                if (comptime @hasDecl(App, "playInteractionSound")) app.playInteractionSound();
            }
            app.shell.render_requests.request(.footer);
        }

        fn applyUltrafastMode(app: *App, agent: *AppAgent, enabled: bool, announce: bool, persist: bool) !void {
            try applyUltrafastModeFrom(app, agent, enabled, ultrafastAvailabilityOf(app, agent), announce, persist);
        }

        /// Applies the mode from `availability`, the one read its caller decided on.
        fn applyUltrafastModeFrom(
            app: *App,
            agent: *AppAgent,
            enabled: bool,
            availability: model_capabilities.UltrafastAvailability,
            announce: bool,
            persist: bool,
        ) !void {
            const refused = ultrafastRefusal(availability);
            if (enabled and refused != null) {
                // A request that is already on stays on, so it is reported as `/ultrafast status` reports it.
                if (announce) {
                    if (agent.worker.ultrafastMode()) {
                        try status_note.showNamedOn(app, .{ .topic = "ultrafast", .tone = .neutral, .body = "requested on" });
                    } else {
                        try writeUltrafastOnRefused(app, refused.?);
                    }
                }
                app.shell.render_requests.request(.footer);
                return;
            }

            const previous_ultrafast = agent.worker.ultrafastMode();
            const previous_fast = fastModeOf(app, agent);
            personChose(app, agent, .ultrafast_mode);
            if (enabled) {
                storeFastMode(app, agent, false);
                personChose(app, agent, .fast_mode);
            }
            const next_fast = fastModeOf(app, agent);
            if (previous_ultrafast != enabled or previous_fast != next_fast) {
                invalidateCacheWarming(agent, if (previous_ultrafast != enabled) "ultrafast" else "fast");
            }
            agent.worker.syncQueuedPromptUltrafastMode(enabled);
            if (previous_fast != next_fast) agent.worker.syncQueuedPromptFastMode(next_fast);
            debug_trace.logf(
                "session",
                "ultrafast mode changed old={s} new={s} fast_old={s} fast_new={s} model={s} availability={s}",
                .{
                    if (previous_ultrafast) "true" else "false",
                    if (enabled) "true" else "false",
                    if (previous_fast) "true" else "false",
                    if (fastModeOf(app, agent)) "true" else "false",
                    provider_runtime.modelOf(app, agent),
                    @tagName(availability),
                },
            );

            if (persist and savesModeChange(app, agent, "ultrafast")) {
                try persistPreferenceTargets(
                    app,
                    agent,
                    .{
                        .provider = provider_runtime.providerOf(app, agent),
                        .model = provider_runtime.modelOf(app, agent),
                        .fast_mode = fastModeOf(app, agent),
                        .ultrafast_mode = enabled,
                    },
                    "ultrafast",
                    !announce,
                );
            }

            if (announce) {
                try status_note.showNamedOn(app, .{
                    .topic = "ultrafast",
                    .tone = .neutral,
                    .body = if (enabled) "requested on" else "requested off",
                });
                if (comptime @hasDecl(App, "playInteractionSound")) app.playInteractionSound();
            }
            app.shell.render_requests.request(.footer);
        }

        /// What the transcript says about an applied effort.
        const EffortReport = enum {
            /// One line naming the level and the model.
            named,
            /// The settings line saying where the level was saved.
            saved,
            /// Nothing unless saving failed or left a warning: the caller
            /// reports the change, or the status line alone names the level.
            none,
        };

        /// Holds an effort change for its ConfigChange hooks (RULES H3). True when it must not apply now: a hook refused it or
        /// its check waits, or the check could not start. Compares labels, since a ReasoningEffort holds a name. `pick` is a
        /// model pick whose model changes once the effort is allowed.
        fn holdEffortChange(
            app: *App,
            agent: *AppAgent,
            effort: types.ReasoningEffort,
            feedback: setting_change.SettingFeedback,
            pick: ?setting_change.PickedModel,
        ) !bool {
            if (std.mem.eql(u8, effort.label(), agent.effort.label())) return false;
            return app_agent_runtime.holdConfigChange(app, agent, .{
                .setting = .effort,
                .source = settings_catalog.effort_change_source,
                .old_value = agent.effort.label(),
                .new_value = effort.label(),
                .value = effort.label(),
                .effort = effort,
                .feedback = feedback,
                .picked = pick,
            });
        }

        /// The person chose `choice` for `agent` in the session, which replaces
        /// what the launch chose for it (`Persistence.personChose`).
        fn personChose(app: *App, agent: *AppAgent, choice: session_persistence.Persistence.PersonChoice) void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            agent.session_persistence.personChose(app.alloc, choice);
        }

        fn applyEffort(app: *App, agent: *AppAgent, effort: types.ReasoningEffort, report: EffortReport, persist: bool) !void {
            const previous = agent.effort;
            agent.effort = effort;
            personChose(app, agent, .effort);
            if (!std.mem.eql(u8, previous.label(), effort.label())) invalidateCacheWarming(agent, "effort");
            agent.worker.syncQueuedPromptEffort(agent.effort);

            if (persist) {
                try persistPreferenceTargets(
                    app,
                    agent,
                    .{ .effort = agent.effort },
                    "effort",
                    report == .saved,
                );
            }

            if (report == .named) try announceEffortSelection(app, agent, previous);
            app.shell.render_requests.request(.footer);
        }

        /// Whether changing `agent` on `model` from `previous` may reset a
        /// cached prompt prefix: prior completed history exists, the provider
        /// does not deliver effort changes as conversation updates
        /// (`effortUpdates`), and the effective level
        /// (`model_capabilities.effectiveEffort`) changed.
        fn mayResetPromptCache(app: *App, agent: *AppAgent, model: []const u8, previous: types.ReasoningEffort) bool {
            const has_history = if (comptime agents.hasAgentField(App, "session") and @hasDecl(@FieldType(AppAgent, "session"), "historyLen"))
                agent.session.historyLen() > 0
            else
                false;
            if (!has_history or previous.eql(agent.effort)) return false;
            const takes_updates = if (comptime @hasDecl(App, "agentStreamProvider"))
                app.agentStreamProvider(agent).effortUpdates(model)
            else
                false;
            if (takes_updates) return false;
            const capabilities = model_capabilities.resolveForApp(App, app, model);
            return !model_capabilities.effectiveEffort(capabilities, previous).eql(model_capabilities.effectiveEffort(capabilities, agent.effort));
        }

        /// Names the effort now in use, as `/model` names the model it
        /// switched to. A running turn keeps the effort it started with.
        fn announceEffortSelection(app: *App, agent: *AppAgent, previous: types.ReasoningEffort) !void {
            const active_response = if (comptime agents.hasAgentField(App, "stream")) agent.stream.active else false;
            const prefix: []const u8 = if (active_response) "Next turn will use reasoning effort " else "Reasoning effort set to ";
            const model = provider_runtime.modelOf(app, agent);
            const suffix: []const u8 = if (mayResetPromptCache(app, agent, model, previous)) " (may reset prompt cache)" else "";
            const line = try app.alloc.print("{s}{s} for {f}{s}", .{ prefix, agent.effort.displayLabel(), text_utils.terminalSafe(model), suffix });
            defer app.alloc.free(line);
            try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = line }, true);
            if (comptime @hasDecl(App, "playInteractionSound")) app.playInteractionSound();
        }

        pub fn selectEffortFromSettings(app: *App, agent: *AppAgent, effort: types.ReasoningEffort) !void {
            if (try holdEffortChange(app, agent, effort, .saved, null)) return;
            try applyEffort(app, agent, effort, .saved, true);
        }

        /// Applies `effort` to `agent`'s model, saves it, and names it.
        pub fn selectEffort(app: *App, agent: *AppAgent, effort: types.ReasoningEffort) !void {
            if (try holdEffortChange(app, agent, effort, .named, null)) return;
            try applyEffort(app, agent, effort, .named, true);
        }

        /// The effort apply step after its hooks allowed it: applies and saves `effort` as the synchronous path does,
        /// reported as `feedback` says.
        pub fn applyEffortChange(app: *App, agent: *AppAgent, effort: types.ReasoningEffort, feedback: setting_change.SettingFeedback) !void {
            const report: EffortReport = switch (feedback) {
                .saved => .saved,
                .named => .named,
                .none => .none,
                .announce, .silent => unreachable,
            };
            try applyEffort(app, agent, effort, report, true);
        }

        /// Ctrl+T: moves `agent`'s model to the next effort in the cycle
        /// `default`, then each level the model lists in its order, then
        /// `default` again (`model_capabilities.nextReasoningEffort`). Saves
        /// the effort as `/effort` does and, unless saving fails or leaves a
        /// warning, writes nothing to the transcript, as Shift+Tab does for
        /// the permission mode: the status line names the level in use. A
        /// running turn keeps the effort it started with. A model without
        /// levels gets a notice saying so.
        pub fn cycleEffort(app: *App, agent: *AppAgent) !void {
            const model = provider_runtime.modelOf(app, agent);
            const capabilities = model_capabilities.resolveForApp(App, app, model);
            const next = model_capabilities.nextReasoningEffort(capabilities, agent.effort) orelse {
                try writeNoEffortLevelsNotice(app, model, "ctrl+t", capabilities.catalog_loading and !capabilities.catalog_listed);
                return;
            };
            if (try holdEffortChange(app, agent, next, .none, null)) return;
            try applyEffort(app, agent, next, .none, true);
        }

        /// Says why `model` offers no levels: it has none, or its catalog
        /// entry has not loaded, in which case `retry` names what to try again. `loading` is the catalog state of the
        /// capabilities the caller read, so the notice explains the same read that found no levels.
        fn writeNoEffortLevelsNotice(app: *App, model: []const u8, retry: []const u8, loading: bool) !void {
            const message = if (loading)
                try app.alloc.print("levels for {f} are still loading; try {s} again in a moment", .{ text_utils.terminalSafe(model), retry })
            else
                try app.alloc.print("{f} has no levels to choose from", .{text_utils.terminalSafe(model)});
            defer app.alloc.free(message);
            try status_note.showNamedOn(app, .{ .topic = "effort", .tone = .neutral, .body = message });
        }

        /// What `/effort` asks of the shell once its arguments are handled.
        pub const EffortRequest = union(enum) {
            /// Nothing more: a level was applied, or a notice said why not.
            done,
            /// Open the menu of these levels for the current model.
            open_menu: model_capabilities.Capabilities,
        };

        /// `/effort` with no arguments asks for the menu of the current
        /// model's levels; `/effort <level>` applies that level. A model
        /// without levels, or a level it does not offer, gets a notice.
        pub fn handleEffort(app: *App, agent: *AppAgent, rest: []const u8) !EffortRequest {
            const model = provider_runtime.modelOf(app, agent);
            const capabilities = model_capabilities.resolveForApp(App, app, model);
            if (capabilities.reasoning_efforts.len == 0) {
                try writeNoEffortLevelsNotice(app, model, "/effort", capabilities.catalog_loading and !capabilities.catalog_listed);
                return .done;
            }
            const level = std.mem.trim(u8, rest, " \t\r\n");
            if (level.len == 0) return .{ .open_menu = capabilities };
            const parsed = types.ReasoningEffort.parse(level);
            if (parsed) |effort| {
                if (model_capabilities.reasoningEffortSupported(capabilities, effort)) {
                    try selectEffort(app, agent, effort);
                    return .done;
                }
            }
            var offered: std.ArrayList(u8) = .empty;
            defer offered.deinit(app.alloc);
            try offered.appendSlice(app.alloc, "default");
            for (capabilities.reasoning_efforts.slice()) |*option| {
                try offered.appendSlice(app.alloc, ", ");
                try offered.appendSlice(app.alloc, option.displayLabel());
            }
            // Only a well-formed level name is repeated back.
            const message = if (parsed) |effort|
                try app.alloc.print("{s} is not available for {f}; levels: {s}", .{ effort.label(), text_utils.terminalSafe(model), offered.items })
            else
                try app.alloc.print("levels for {f}: {s}", .{ text_utils.terminalSafe(model), offered.items });
            defer app.alloc.free(message);
            try status_note.showNamedOn(app, .{ .topic = "effort", .tone = .neutral, .body = message });
            return .done;
        }

        pub fn selectModelFromPicker(
            app: *App,
            agent: *AppAgent,
            model: []const u8,
            effort: types.ReasoningEffort,
            fast_mode: bool,
            ultrafast_mode: bool,
        ) !void {
            return selectModelFromPickerFrom(app, agent, model, model_capabilities.resolveForApp(App, app, model), effort, fast_mode, ultrafast_mode);
        }

        /// `selectModelFromPicker` for a model whose capabilities `picked` the caller already read.
        pub fn selectModelFromPickerFrom(
            app: *App,
            agent: *AppAgent,
            model: []const u8,
            picked: model_capabilities.Capabilities,
            effort: types.ReasoningEffort,
            fast_mode: bool,
            ultrafast_mode: bool,
        ) !void {
            return selectPickFrom(app, agent, .{ .model = model, .fast_mode = fast_mode, .ultrafast_mode = ultrafast_mode }, picked, effort);
        }

        /// `selectModelFromPickerFrom` for `pick`. With `pick.effort_stands`, the
        /// effort is checked and applied though `picked` lists no levels.
        pub fn selectPickFrom(
            app: *App,
            agent: *AppAgent,
            pick: setting_change.PickedModel,
            picked: model_capabilities.Capabilities,
            effort: types.ReasoningEffort,
        ) !void {
            // The picker's choice belongs to the agent it was opened for: a
            // view changes a subagent's model without touching the screen's.
            const target = modelChoiceTarget(app) orelse agent;
            // Capture the active missing-model wait once at user submission so
            // deferred effort/speed/model hooks cannot claim a later wait.
            var stamped_pick = pick;
            stamped_pick.expected_missing_model_wait_gen = activeMissingModelWaitGeneration(target);
            // Before a hook check can hold the choice: the newer choice wins
            // even while the check runs.
            dropHeldModelQueryFor(app, target);
            // Submitting the choice ends the picker: it lets go of its agent
            // and gives back the draft it borrowed the composer for. The pick
            // now owns its target, and a hook check that holds it carries the
            // target itself (`app_agent_runtime.gatedTarget`), so closing menus
            // never drops it and its end never touches a newer picker.
            endPickerOnSubmit(app);
            // A refused effort refuses the whole pick, so the model stays as it was too. The effort is checked first, and the
            // model changes with it: from the effort's finish when a hook asks, or here when none does (RULES H3).
            const sets_effort = picked.reasoning_efforts.len > 0 or stamped_pick.effort_stands;
            if (sets_effort and try holdEffortChange(app, target, effort, .none, stamped_pick)) return;
            try continuePickedModel(app, target, stamped_pick, effort, picked);
        }

        /// The speed a picker pick sets, as `finishPickerChoice` applies it: ultrafast wins over fast, and only a model that
        /// offers a speed gets it.
        /// `capabilities` is `model`'s, read once by the caller.
        fn pickedSpeed(app: *App, agent: *AppAgent, model: []const u8, capabilities: model_capabilities.Capabilities, fast_mode: bool, ultrafast_mode: bool) struct { fast: bool, ultrafast: bool } {
            const ultrafast = ultrafast_mode and model_capabilities.ultrafastSupported(capabilities, provider_runtime.providerOf(app, agent), model);
            return .{ .fast = capabilities.supports_fast_mode and fast_mode and !ultrafast, .ultrafast = ultrafast };
        }

        /// The speed a pick changes, for its ConfigChange check, or null when the pick keeps both speeds. A change that
        /// turns a speed on is named first, so a pick is checked as the speed it chooses.
        const PickedSpeedChange = struct { setting: settings_catalog.SettingId, enabled: bool };

        fn pickedSpeedChange(app: *App, agent: *AppAgent, pick: setting_change.PickedModel, capabilities: model_capabilities.Capabilities) ?PickedSpeedChange {
            const speed = pickedSpeed(app, agent, pick.model, capabilities, pick.fast_mode, pick.ultrafast_mode);
            const ultrafast_now = agent.worker.ultrafastMode();
            const fast_now = fastModeOf(app, agent);
            if (speed.ultrafast and !ultrafast_now) return .{ .setting = .ultrafast_mode, .enabled = true };
            if (speed.fast and !fast_now) return .{ .setting = .fast_mode, .enabled = true };
            if (ultrafast_now and !speed.ultrafast) return .{ .setting = .ultrafast_mode, .enabled = false };
            if (fast_now and !speed.fast) return .{ .setting = .fast_mode, .enabled = false };
            return null;
        }

        /// Holds a picker pick's speed change for its ConfigChange check (RULES H3). True when the pick must wait.
        /// `capabilities` is the picked model's, read once by `continuePickedModel`.
        fn holdPickedSpeed(app: *App, agent: *AppAgent, pick: setting_change.PickedModel, effort: types.ReasoningEffort, capabilities: model_capabilities.Capabilities) !bool {
            const change = pickedSpeedChange(app, agent, pick, capabilities) orelse return false;
            var setting = setting_change.onOffSettingChange(change.setting, change.enabled);
            setting.effort = effort;
            setting.picked = pick;
            return app_agent_runtime.holdConfigChange(app, agent, setting);
        }

        /// The steps of a picker pick after its effort, once the effort's check allows it or none asks: the speed's check,
        /// then the model (RULES H3). A half-applied pick never shows: the speed and the effort apply with the model.
        pub fn continuePickedModel(app: *App, agent: *AppAgent, pick: setting_change.PickedModel, effort: types.ReasoningEffort, picked: ?model_capabilities.Capabilities) !void {
            const capabilities = picked orelse model_capabilities.resolveForApp(App, app, pick.model);
            if (try holdPickedSpeed(app, agent, pick, effort, capabilities)) return;
            try startPickedModel(app, agent, pick, effort, capabilities);
        }

        /// Changes the model to a picker pick's model, with the pick's effort and speed. Runs once every check that asks
        /// has allowed the pick.
        pub fn startPickedModel(app: *App, agent: *AppAgent, pick: setting_change.PickedModel, effort: types.ReasoningEffort, picked: ?model_capabilities.Capabilities) !void {
            try startModelChange(app, agent, .{
                .from = provider_runtime.modelOf(app, agent),
                .to = pick.model,
                .announce = false,
                .picker = .{ .effort = effort, .fast_mode = pick.fast_mode, .ultrafast_mode = pick.ultrafast_mode, .effort_stands = pick.effort_stands },
                .expected_missing_model_wait_gen = pick.expected_missing_model_wait_gen,
            }, picked);
        }

        /// Ends the picker opened for an agent (`openModelPickerForAgent`)
        /// once its choice is submitted: the picker lets go of the agent and
        /// gives back the draft it set aside. A Ctrl+P draft settles after
        /// the key (`settleModelPickerDraft`).
        fn endPickerOnSubmit(app: *App) void {
            clearModelChoiceTarget(app);
            if (comptime !@hasField(App, "input_runtime")) return;
            _ = app_commands.Handlers(App).giveBackModelPickerDraftOf(app, .agent_choice);
        }

        /// The agent the picker changes: the one a view opened it for, while
        /// that picker is open.
        pub fn modelChoiceTarget(app: *App) ?*AppAgent {
            if (comptime !@hasField(App, "model_choice_target")) return null;
            return app.model_choice_target;
        }

        /// The choice is applied, so the next picker starts from the agent on
        /// screen again.
        fn clearModelChoiceTarget(app: *App) void {
            if (comptime @hasField(App, "model_choice_target")) app.model_choice_target = null;
        }

        fn permissionWorkspaceRoot(
            app: *App,
            permission_scope: config_runtime.PermissionScope,
        ) ?[]const u8 {
            return switch (permission_scope) {
                .user => null,
                .local => app.workspace_root,
            };
        }

        fn replaceEffectivePermissionRules(
            app: *App,
            detailed: *config_runtime.DetailedSettings,
        ) void {
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            if (detailed.settings.has_permission_rules) {
                app.permission_engine.replaceRules(app.alloc, detailed.settings.permission_rules);
                detailed.settings.permission_rules = .{};
                detailed.settings.has_permission_rules = false;
            } else {
                app.permission_engine.rules.deinit(app.alloc);
                app.permission_engine.rules = .{};
            }
        }

        fn finishAllowlistMutation(
            app: *App,
            permission_scope: config_runtime.PermissionScope,
            verb: []const u8,
            target: AllowlistTarget,
        ) !void {
            var detailed = loadDetailedSettingsForNotice(app) catch |err| {
                const detail = try fmt_rt.allocPrint(
                    app.alloc,
                    "saved but effective source unknown and runtime reload failed ({s})",
                    .{@errorName(err)},
                );
                defer app.alloc.free(detail);
                const msg = try formatAllowlistChange(app.alloc, verb, target, permission_scope, detail);
                defer app.alloc.free(msg);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .warning, .body = msg }, true);
                return;
            };
            defer detailed.deinit(app.alloc);
            if (postCommitResolutionError(detailed)) |err| {
                const detail = try fmt_rt.allocPrint(
                    app.alloc,
                    "saved but effective source unknown and runtime reload failed ({s})",
                    .{@errorName(err)},
                );
                defer app.alloc.free(detail);
                const msg = try formatAllowlistChange(app.alloc, verb, target, permission_scope, detail);
                defer app.alloc.free(msg);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .warning, .body = msg }, true);
                return;
            }
            replaceEffectivePermissionRules(app, &detailed);

            const shadow = permissionShadowLabel(detailed.permission_sources, permission_scope);
            const detail = if (shadow.len > 0)
                try fmt_rt.allocPrint(app.alloc, "global allow rules shadowed by {s}", .{shadow})
            else
                try app.alloc.dupe(u8, "");
            defer app.alloc.free(detail);
            const msg = try formatAllowlistChange(app.alloc, verb, target, permission_scope, detail);
            defer app.alloc.free(msg);
            try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .neutral, .body = msg }, true);
        }

        fn writeAllowlistStatus(app: *App, view: AllowlistView) !void {
            const default_provider: config_runtime.DefaultProvider = if (comptime @hasField(App, "instances"))
                if (app.instances.seed.provider_process_override != null) .chosen_by_caller else .resolve
            else
                .resolve;
            var loaded = try config_runtime.loadProfilePermissionsReadOnly(app.alloc, io_mod.homeDir(), app.workspace_root, default_provider);
            defer loaded.deinit(app.alloc);
            const has_drift = switch (loaded) {
                .ok => |snap| blk: {
                    app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                    defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                    break :blk !snap.effective.eql(app.permission_engine.rules);
                },
                .rejected, .writable_by_others => false,
            };
            const notice = try renderAllowlistStatus(app.alloc, view, &loaded, has_drift);
            defer app.alloc.free(notice.body);
            try app.writeDomainNotice(.{ .topic = "allowlist", .tone = notice.tone, .body = notice.body }, true);
        }

        fn writeSettingsStatus(app: *App) !void {
            var detailed = config_runtime.loadMergedSettingsDetailed(app.alloc, app.workspace_root) catch |err| {
                try writeSettingsLoadError(app, err);
                return;
            };
            defer detailed.deinit(app.alloc);
            const msg = try app.alloc.print("model: {f}\nmodel_config_source: {s}\npermission_mode: {s}\nworkspace: {f}\nstep_limit: {d}", .{
                text_utils.terminalSafe(provider_runtime.model(app)),
                @tagName(detailed.sources.models.get(model_provider.NameKey.fromProvider(.gateway))),
                permissions.permissionModeDisplayLabel(app_permission_runtime.Runtime(App).viewOf(app, agents.screenAgentOf(app)).mode),
                text_utils.terminalSafe(app.workspace_root),
                app.agent_step_limit,
            });
            defer app.alloc.free(msg);
            try app.writeDomainNotice(.{ .topic = "settings", .tone = .neutral, .body = msg }, true);
        }

        fn writeSettingsUsage(app: *App) !void {
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /settings",
            }, true);
        }

        fn writeSettingsLoadError(app: *App, err: anyerror) !void {
            const msg = try fmt_rt.allocPrint(app.alloc, "Failed to load settings: {s}", .{@errorName(err)});
            defer app.alloc.free(msg);
            try app.writeDomainNotice(.{ .topic = "settings", .tone = .@"error", .body = msg }, true);
        }

        fn fetchModelIds(app: *App) !std.ArrayList([]u8) {
            return app.fetchModelIds();
        }

        /// The model `query` names in the loaded catalog, the query as typed
        /// when the catalog matches nothing, or null when no catalog is loaded.
        /// Caller owns the returned text.
        fn resolveModelQueryFromCache(app: *App, query: []const u8) !?[]u8 {
            var ids = (try app.snapshotCachedModelIds(app.alloc)) orelse return null;
            defer freeStringList(app.alloc, &ids);
            return (try resolveModelQueryFromIds(app.alloc, ids.items, query)) orelse try app.alloc.dupe(u8, query);
        }

        /// The model `query` names, or null when it must wait for the catalog
        /// to load. An app that can hold the query never fetches the list here,
        /// on the input loop (RULES.md H3). Caller owns the returned text.
        fn resolveModelQuery(app: *App, query: []const u8) !?[]u8 {
            if (comptime @hasDecl(App, "holdModelQueryForCatalog")) return resolveModelQueryFromCache(app, query);
            if (try app.snapshotCachedModelIds(app.alloc)) |snapshot| {
                var ids = snapshot;
                defer freeStringList(app.alloc, &ids);
                if (try resolveModelQueryFromIds(app.alloc, ids.items, query)) |resolved| {
                    return resolved;
                }
            }

            var ids = fetchModelIds(app) catch {
                return try app.alloc.dupe(u8, query);
            };
            defer freeStringList(app.alloc, &ids);

            if (try resolveModelQueryFromIds(app.alloc, ids.items, query)) |resolved| {
                return resolved;
            }

            return try app.alloc.dupe(u8, query);
        }

        fn setResolvedModel(app: *App, agent: *AppAgent, resolved: []const u8, announce: bool, expected_missing_model_wait_gen: u64) !void {
            dropHeldModelQueryFor(app, agent);
            try startModelChange(app, agent, .{
                .from = provider_runtime.modelOf(app, agent),
                .to = resolved,
                .announce = announce,
                .picker = null,
                .expected_missing_model_wait_gen = expected_missing_model_wait_gen,
            }, null);
        }

        /// Whether a `/fast` or `/ultrafast` change is saved. Each saves the
        /// model it is bound to, so while `agent` runs the model a run flag
        /// chose, the change lasts for this run only.
        fn savesModeChange(app: *App, agent: *AppAgent, label: []const u8) bool {
            if (!provider_runtime.runsProcessModel(app, agent)) return true;
            debug_trace.logf(
                "session",
                "{s} mode not saved: model={s} is this run's --model, --provider, or FX_MODEL choice",
                .{ label, provider_runtime.modelOf(app, agent) },
            );
            return false;
        }

        fn persistPreferenceTargets(
            app: *App,
            agent: *AppAgent,
            patch: app_session_runtime.SessionPreferencePatch,
            label: []const u8,
            // False when the caller announces state; failures still report.
            announce_commit: bool,
        ) !void {
            var result = if (comptime @hasDecl(App, "persistRuntimePreferences")) blk: {
                break :blk app.persistRuntimePreferences(agent, patch);
            } else blk: {
                var committed = app_session_runtime.PreferenceCommitResult{};
                const attempt = config_runtime.attemptUserPreferences(
                    app.alloc,
                    patch.userSettingsPatch(),
                );
                switch (attempt) {
                    .outcome => |outcome| committed.settings_outcome = outcome,
                    .failure => |failure| {
                        committed.settings_error = failure.err;
                        committed.settings_failure_cleanup = failure.cleanup;
                    },
                }
                break :blk committed;
            };
            defer result.deinit(app.alloc);

            if (result.settings_error) |err| {
                debug_trace.logf(
                    "session",
                    "{s} settings persistence failed err={s}",
                    .{ label, @errorName(err) },
                );
                try reportUserSettingsFailure(
                    app,
                    label,
                    err,
                    result.settings_failure_cleanup,
                    true,
                );
            } else if (result.settings_outcome) |outcome| {
                _ = try reportUserSettingsCommit(
                    app,
                    label,
                    patch.userSettingsPatch(),
                    outcome,
                    result.session_error,
                    announce_commit,
                );
            }
            if (result.session_error) |err| {
                debug_trace.logf(
                    "session",
                    "{s} session persistence failed err={s}",
                    .{ label, @errorName(err) },
                );
                if (result.settings_outcome == null) {
                    try app.writeDomainNotice(.{
                        .topic = label,
                        .tone = .@"error",
                        .body = "failed to persist current session",
                    }, true);
                }
            }
        }

        /// Drops the `/model <name>` still waiting for the catalog when a model
        /// choice starts for the agent on screen, which typed it: the newer
        /// choice wins. A choice for another agent, such as a subagent's from
        /// its wait card, leaves it. A held name being applied is taken first.
        fn dropHeldModelQueryFor(app: *App, target: *AppAgent) void {
            if (comptime !@hasDecl(App, "dropHeldModelQuery")) return;
            if (target != agents.screenAgentOf(app)) return;
            app.dropHeldModelQuery("model_chosen");
        }

        /// Changes the model: at once when no trusted PreModelSwitch hook would run, and otherwise on the hook gate, which
        /// the tick finishes (RULES H3). A busy gate, or a gate that cannot start, refuses the change with a notice (RULES S1).
        /// `picked` is the capabilities of a picker pick's model, read once by the pick. It is used only when the change applies
        /// now; a change that a hook holds reads them again when it finishes.
        fn startModelChange(app: *App, agent: *AppAgent, change: app_hook_gate_runtime.ModelChange, picked: ?model_capabilities.Capabilities) !void {
            if (comptime !@hasField(App, "hook_gate")) return applyModelChange(app, agent, change, picked);
            if (std.mem.eql(u8, change.from, change.to)) return applyModelChange(app, agent, change, picked);
            const lifecycle = app_agent_runtime.Runtime(App).lifecycleContext(app, agent);
            const session_id = app_session_runtime.Runtime(App).activeSessionId(agent);
            const started = app.hook_gate.begin(lifecycle, .{ .model = change }, @intFromPtr(agent), session_id) catch |err| {
                switch (err) {
                    error.HookGateBusy => app_permission_runtime.Runtime(App).writeChangeNotice(app, "A hook check is still running. Press Esc twice to stop it."),
                    else => {
                        debug_trace.logf("hooks", "refused the model change: its hook check could not start: {s}", .{@errorName(err)});
                        app_permission_runtime.Runtime(App).writeChangeNotice(app, "The model change was refused: its hook check could not start.");
                    },
                }
                return;
            };
            if (!started) try applyModelChange(app, agent, change, picked);
        }

        fn activeMissingModelWaitGeneration(agent: *AppAgent) u64 {
            if (comptime !@hasDecl(@TypeOf(agent.worker), "activeMissingModelWaitGeneration")) return 0;
            if (comptime agents.hasAgentField(App, "role")) {
                if (agent.role == .subagent) return 0;
            }
            return agent.worker.activeMissingModelWaitGeneration();
        }

        /// The model change itself and what follows it, once no hook refuses it: replaces the model, starts the
        /// PostModelSwitch check, then finishes what the change asked for. A picker change sets its effort and speed; a
        /// typed change prints its announcement. Both save the choice. Runs on the UI thread.
        fn applyModelChange(app: *App, agent: *AppAgent, change: app_hook_gate_runtime.ModelChange, picked: ?model_capabilities.Capabilities) !void {
            var arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer arena_state.deinit();
            // Copied before the change: replacing the model frees the text it was holding.
            const previous = try arena_state.allocator().dupe(u8, change.from);
            const model_changed = !std.mem.eql(u8, provider_runtime.modelOf(app, agent), change.to);
            try applyResolvedModel(app, agent, change.to);
            personChose(app, agent, .pair);
            if (model_changed) app_agent_runtime.announceModelSwitch(app, agent, previous, change.to);
            settleStartModel(app, agent);
            if (change.picker) |choice| {
                try finishPickerChoiceFrom(
                    app,
                    agent,
                    change.to,
                    choice,
                    picked orelse model_capabilities.resolveForApp(App, app, change.to),
                    change.expected_missing_model_wait_gen,
                );
            } else {
                try finishTypedChange(app, agent, change, model_changed);
            }
            continueWaitingRequest(app, agent, change.to);
        }

        fn modelConfirmedInCatalog(app: *App, model: []const u8) !bool {
            if (comptime @hasField(App, "model_cache") and @hasDecl(@TypeOf(app.model_cache), "metadataForModel")) {
                return app.model_cache.metadataForModel(model) != null;
            }
            if (comptime !@hasDecl(App, "snapshotCachedModelIds")) return false;
            var ids = (try app.snapshotCachedModelIds(app.alloc)) orelse return false;
            defer freeStringList(app.alloc, &ids);
            for (ids.items) |id| {
                if (std.mem.eql(u8, id, model)) return true;
            }
            return false;
        }

        fn continueMissingModelWait(app: *App, agent: *AppAgent, model: []const u8, expected_wait_gen: u64) !bool {
            // Fast path: avoid any catalog lookup when nothing waits.
            if (expected_wait_gen == 0) return false;
            if (comptime !@hasDecl(@TypeOf(agent.worker), "tryContinueMissingModelWait")) return false;
            if (comptime agents.hasAgentField(App, "role")) {
                if (agent.role == .subagent) return false;
            }
            if (!try modelConfirmedInCatalog(app, model)) return false;
            if (comptime !@hasField(App, "auth") or !@hasDecl(@TypeOf(app.auth), "queuedPromptCredential")) return false;
            const queued = app.auth.queuedPromptCredential() orelse return false;
            return agent.worker.tryContinueMissingModelWait(.{
                .expected_generation = expected_wait_gen,
                .provider = provider_runtime.providerOf(app, agent),
                .credential_source = queued.source,
                .account_id = queued.account,
                .gateway_team = queued.gateway_team,
                .model = model,
            });
        }

        /// A typed change's steps once its model applies: the speed a new model drops, the announcement, and the saved
        /// choice.
        fn finishTypedChange(app: *App, agent: *AppAgent, change: app_hook_gate_runtime.ModelChange, model_changed: bool) !void {
            if (model_changed and fastModeOf(app, agent)) {
                try applyFastMode(app, agent, false, false, false);
            }
            if (model_changed and agent.worker.ultrafastMode()) {
                try applyUltrafastMode(app, agent, false, false, false);
            }
            const resumed_wait = try continueMissingModelWait(app, agent, change.to, change.expected_missing_model_wait_gen);
            if (change.announce) try announceModelSelectionWithContinue(app, agent, resumed_wait);
            try persistPreferenceTargets(
                app,
                agent,
                .{
                    .provider = provider_runtime.providerOf(app, agent),
                    .model = change.to,
                    .fast_mode = fastModeOf(app, agent),
                    .ultrafast_mode = agent.worker.ultrafastMode(),
                },
                "model",
                !change.announce,
            );
        }

        /// The model picker's steps once its model applies, reading `model`'s capabilities once for them.
        fn finishPickerChoice(app: *App, agent: *AppAgent, model: []const u8, choice: app_hook_gate_runtime.PickerChoice) !void {
            return finishPickerChoiceFrom(app, agent, model, choice, model_capabilities.resolveForApp(App, app, model), 0);
        }

        /// The model picker's steps once its model applies: the effort it chose, the speed, the announcement, and the saved
        /// choice. `capabilities` is `model`'s, read once by the caller and decides all three.
        fn finishPickerChoiceFrom(app: *App, agent: *AppAgent, model: []const u8, choice: app_hook_gate_runtime.PickerChoice, capabilities: model_capabilities.Capabilities, expected_wait_gen: u64) !void {
            var patch = app_session_runtime.SessionPreferencePatch{
                .provider = provider_runtime.providerOf(app, agent),
                .model = model,
            };
            const provider = provider_runtime.providerOf(app, agent);
            if (capabilities.reasoning_efforts.len > 0 or choice.effort_stands) {
                try applyEffort(app, agent, choice.effort, .none, false);
                patch.effort = choice.effort;
            }
            const speed = pickedSpeed(app, agent, model, capabilities, choice.fast_mode, choice.ultrafast_mode);
            if (speed.fast != fastModeOf(app, agent)) {
                try applyFastModeFrom(app, agent, speed.fast, model_capabilities.fastAvailability(capabilities, provider), false, false);
            }
            if (speed.ultrafast != agent.worker.ultrafastMode()) {
                try applyUltrafastModeFrom(app, agent, speed.ultrafast, model_capabilities.ultrafastAvailability(capabilities, provider, model), false, false);
            }
            patch.fast_mode = fastModeOf(app, agent);
            patch.ultrafast_mode = agent.worker.ultrafastMode();
            const resumed_wait = try continueMissingModelWait(app, agent, model, expected_wait_gen);
            try announceModelSelectionFrom(app, agent, model, capabilities, choice.effort_stands, resumed_wait);
            try persistPreferenceTargets(app, agent, patch, "model picker", false);
        }

        /// A model change for a waiting subagent, picked or typed, continues that subagent's request with it, from any
        /// view (`tests/tla/subagent/ViewWaits.tla` ActionReachesOwner). The waiting request reads the copy from its own
        /// worker, under that worker's lock (`tests/tla/subagent/ViewWaits.tla` ModelChosen). A test fake's worker may
        /// lack these members; the real worker has them.
        fn continueWaitingRequest(app: *App, agent: *AppAgent, model: []const u8) void {
            if (comptime !@hasDecl(@TypeOf(agent.worker), "setContinueSelection")) return;
            if (comptime !@hasDecl(App, "requestWaitsForUser")) return;
            if (!app.requestWaitsForUser(agent)) return;
            agent.worker.setContinueSelection(provider_runtime.providerOf(app, agent), model);
            agent.worker.requestRecoveryModelPick();
        }

        /// Applies or shows a finished PreModelSwitch check (RULES H3). The model changes only when the change still reaches
        /// the agent it was made for (`gatedTarget`), and no hook refused it; a drop names its cause.
        pub fn finishGatedModelChange(app: *App, taken: *app_hook_gate_runtime.Taken) !void {
            const target = switch (app_agent_runtime.gatedTarget(app, taken)) {
                .agent => |agent| agent,
                .dropped => |reach| {
                    debug_trace.logf("hooks", "dropped the model change: reason={t}", .{reach});
                    app_permission_runtime.Runtime(App).writeChangeNotice(app, reach.droppedNotice("model change"));
                    return;
                },
            };
            switch (taken.result.outcome) {
                .allowed => {},
                .refused => app_permission_runtime.Runtime(App).writeChangeNotice(app, taken.result.refusal orelse "A hook refused the model change."),
                .cancelled => app_permission_runtime.Runtime(App).writeChangeNotice(app, "The model change was cancelled. Its hooks were stopped."),
            }
            app_agent_runtime.showHookNotices(app, taken.result.notices, "PreModelSwitch");
            // A refused or stopped pick changes nothing: its picker ended when
            // it was submitted.
            if (taken.result.outcome != .allowed) return;
            switch (taken.change) {
                .model => |change| try applyModelChange(app, target, change, null),
                .permission_mode, .setting, .model_switched => unreachable,
            }
        }

        /// Shows a finished PostModelSwitch check (RULES H3): its notices, and its context for the next turn of the session
        /// that switched, wherever the screen is. An agent that closed or changed session meanwhile drops it, with a
        /// trace that names the cause. A cancelled check keeps no context.
        pub fn finishObservedSwitch(app: *App, taken: *app_hook_gate_runtime.Taken) void {
            const switched = switch (app_agent_runtime.gatedTarget(app, taken)) {
                .agent => |agent| agent,
                .dropped => |reach| {
                    debug_trace.logf("hooks", "dropped the PostModelSwitch result: reason={t}", .{reach});
                    return;
                },
            };
            if (taken.result.outcome == .cancelled) {
                app_permission_runtime.Runtime(App).writeChangeNotice(app, "The model switch hooks were stopped.");
                return;
            }
            app_agent_runtime.showHookNotices(app, taken.result.notices, "PostModelSwitch");
            const framed = taken.result.context orelse return;
            const hooks_runtime = app_agent_runtime.Runtime(App).lifecycleContext(app, switched).user_hooks orelse return;
            runtime_user_hooks.queueObservedContext(hooks_runtime, taken.session_id, framed);
        }

        /// The model change itself, with no hook asked or announced: replaces the model, syncs the
        /// queued prompt, saves the choice, and retitles the terminal.
        fn applyResolvedModel(app: *App, agent: *AppAgent, resolved: []const u8) !void {
            if (!std.mem.eql(u8, provider_runtime.modelOf(app, agent), resolved)) {
                try provider_runtime.replaceModelFor(app, agent, resolved);
                invalidateCacheWarming(agent, "model");
            }
            const selected = provider_runtime.modelOf(app, agent);
            try agent.worker.syncQueuedPromptModel(std.heap.c_allocator, selected);
            if (comptime @hasDecl(App, "persistAcceptedModel")) try app.persistAcceptedModel(selected);
            app_session_runtime.Runtime(App).syncTerminalTitle(app, agent);
        }

        /// A model the user chose for the first instance keeps its place: the
        /// Token Pass check no longer picks its start model
        /// (`src/core/gateway/token_pass_check.zig`). A choice for another
        /// instance or a subagent leaves that start model to the check.
        fn settleStartModel(app: *App, agent: *const AppAgent) void {
            if (comptime !@hasField(App, "token_pass_check")) return;
            if (comptime @hasField(App, "main_agent")) {
                if (agent != &app.main_agent) return;
            }
            app.token_pass_check.settle("model_choice");
        }

        /// Puts `agent` on `model` at `speeds`, without a notice: the model a
        /// new session starts on for its team, at the speeds
        /// `token_pass.runSpeeds` gives it (`src/core/app/token_pass_runtime.zig`).
        /// The session saves the model and no setting changes. The launch's
        /// flags stay the person's choice.
        pub fn adoptStartModel(app: *App, agent: *AppAgent, model: []const u8, speeds: token_pass.Speeds) !void {
            // Not asked of the hooks or announced: the token-pass start model is picked for the person.
            try applyResolvedModel(app, agent, model);
            app_session_runtime.Runtime(App).saveStartModel(app, agent, model);
            if (fastModeOf(app, agent) != speeds.fast_mode) try changeFastModeFrom(app, agent, speeds.fast_mode, fastAvailabilityOf(app, agent), false, false);
            if (agent.worker.ultrafastMode() != speeds.ultrafast_mode) {
                invalidateCacheWarming(agent, "ultrafast");
                agent.worker.syncQueuedPromptUltrafastMode(speeds.ultrafast_mode);
                app.shell.render_requests.request(.footer);
            }
        }

        /// The line a model change writes: the view's own for the agent on
        /// screen, and the agent's name for a change made for another agent,
        /// since that choice never reaches the agent on screen. A subagent
        /// continues its waiting request with the model; another instance
        /// takes it for its next turn. `effort_stands` is
        /// `PickerChoice.effort_stands`. Caller owns the returned text.
        fn modelChangeLine(app: *App, agent: *AppAgent, selected: []const u8, capabilities: model_capabilities.Capabilities, effort_stands: bool, resumed_wait: bool) ![]u8 {
            const speed: []const u8 = if (agent.worker.ultrafastMode())
                "ultrafast"
            else if (fastModeOf(app, agent) or capabilities.intrinsic_fast)
                "fast"
            else
                "normal";
            // The level the new model runs at: a saved effort it does not
            // list shows the level it fits to (`model_capabilities.effectiveEffort`).
            // A level that stands with no model list read shows as typed:
            // its fit is known only once the list loads.
            const runs_at = if (effort_stands) agent.effort else model_capabilities.effectiveEffort(capabilities, agent.effort);
            const active_response = if (comptime agents.hasAgentField(App, "stream")) agent.stream.active else false;
            // A catalog's model id and a subagent's name are outside text, so
            // their escapes show as text (RULES S8).
            if (agent != agents.screenAgentOf(app)) {
                var name_buf: [32]u8 = undefined;
                const subagent = if (comptime agents.hasAgentField(App, "role")) agent.role == .subagent else true;
                const verb: []const u8 = if (subagent or resumed_wait)
                    " continues with "
                else if (active_response)
                    "'s next turn will use "
                else
                    " switched to ";
                return app.alloc.print("{f}{s}{f} (effort: {s}, speed: {s})", .{
                    text_utils.terminalSafe(agentNameOf(app, agent, &name_buf)),
                    verb,
                    text_utils.terminalSafe(selected),
                    runs_at.displayLabel(),
                    speed,
                });
            }
            const prefix: []const u8 = if (resumed_wait)
                "Continuing with "
            else if (active_response)
                "Next turn will use "
            else
                "Switched to ";
            return app.alloc.print("{s}{f} (effort: {s}, speed: {s})", .{ prefix, text_utils.terminalSafe(selected), runs_at.displayLabel(), speed });
        }

        /// The view's name for `agent`, when the app names its agents. May use `buf`.
        fn agentNameOf(app: *App, agent: *AppAgent, buf: []u8) []const u8 {
            if (comptime @hasDecl(App, "agentNameOf")) return app.agentNameOf(agent, buf);
            return "";
        }

        fn announceModelSelectionWithContinue(app: *App, agent: *AppAgent, resumed_wait: bool) !void {
            const selected = provider_runtime.modelOf(app, agent);
            try announceModelSelectionFrom(app, agent, selected, model_capabilities.resolveForApp(App, app, selected), false, resumed_wait);
        }

        /// The announcement of `selected`, from `capabilities`, the one read its caller made of `selected`.
        /// `effort_stands` is `PickerChoice.effort_stands`.
        fn announceModelSelectionFrom(app: *App, agent: *AppAgent, selected: []const u8, capabilities: model_capabilities.Capabilities, effort_stands: bool, resumed_wait: bool) !void {
            const line = try modelChangeLine(app, agent, selected, capabilities, effort_stands, resumed_wait);
            defer app.alloc.free(line);
            try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = line }, true);
            try announceTokenPass(app, agent, selected, capabilities);
            if (comptime @hasDecl(App, "playInteractionSound")) app.playInteractionSound();
        }

        /// After a switch to a Token Pass model of a team with Token Pass: a
        /// warning when Fast mode would bill AI Gateway credits instead.
        fn announceTokenPass(app: *App, agent: *AppAgent, selected: []const u8, capabilities: model_capabilities.Capabilities) !void {
            if (!isGatewayTokenPassModel(app, agent, selected)) return;
            if (tokenPassModelRunsFast(app, agent, capabilities)) try warnTokenPassFast(app);
        }

        /// Whether Token Pass credit can pay for `model` on the agent's
        /// provider: only AI Gateway serves Token Pass, and only for a model
        /// the team's catalog marks.
        fn isGatewayTokenPassModel(app: *App, agent: *AppAgent, model: []const u8) bool {
            if (comptime !provider_runtime.supported(App)) return false;
            if (provider_runtime.providerOf(app, agent) != .gateway) return false;
            return token_pass_team.paysFor(model);
        }

        /// Whether the agent's speed setting sends a model with `capabilities` at a speed Token
        /// Pass credit does not pay for.
        fn tokenPassModelRunsFast(app: *App, agent: *AppAgent, capabilities: model_capabilities.Capabilities) bool {
            return agent.worker.ultrafastMode() or
                (fastModeOf(app, agent) and capabilities.supports_fast_mode);
        }

        fn warnTokenPassFast(app: *App) !void {
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .warning,
                .body = "Fast mode bills AI Gateway credits, not Token Pass. Run /fast off to use Token Pass credit.",
            }, true);
        }

        /// The model `/model <query>` switches to: the one the Models menu
        /// and the inline suggestions list first for the same query.
        fn resolveModelQueryFromIds(alloc: std.mem.Allocator, ids: []const []u8, query: []const u8) !?[]u8 {
            if (std.mem.trim(u8, query, " \t\r\n").len == 0) return null;
            const ranking: fuzzy_match.Ranking(ModelIdMatches) = .{
                .context = .{ .ids = ids, .query = query },
                .len = ids.len,
            };
            const position = ranking.at(0) orelse return null;
            return try alloc.dupe(u8, ids[position]);
        }
    };
}

/// Model ids in catalog order, matched as the Models menu matches them.
const ModelIdMatches = struct {
    ids: []const []u8,
    query: []const u8,

    pub fn matchAt(self: ModelIdMatches, position: usize) ?fuzzy_match.Match {
        return model_cache_runtime.modelIdMatch(self.query, self.ids[position]);
    }
};

fn startsWithWord(text: []const u8, word: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(text, word)) return false;
    if (text.len == word.len) return true;
    return text[word.len] == ' ' or text[word.len] == '\t';
}

const AllowlistKind = enum {
    command,
    tool,
    url,
    web_fetch_domain,
};

const AllowlistTarget = struct {
    kind: AllowlistKind,
    category: []const u8,
    pattern: []const u8,
    pattern_owned: bool = false,

    fn deinit(self: AllowlistTarget, alloc: std.mem.Allocator) void {
        if (self.pattern_owned) alloc.free(self.pattern);
    }
};

fn parseAllowlistTargetAlloc(
    alloc: std.mem.Allocator,
    tool_registry: tool_dispatch.Registry,
    raw: []const u8,
) !?AllowlistTarget {
    const trimmed = std.mem.trim(u8, raw, " \t");
    const kind_split = splitFirstWord(trimmed) orelse return null;
    const pattern = parseQuotedOrRest(kind_split.rest);
    if (pattern.len == 0) return null;

    if (std.ascii.eqlIgnoreCase(kind_split.word, "web-fetch-domain")) {
        const canonical = permissions.canonicalWebFetchDomainPattern(alloc, pattern) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        return .{
            .kind = .web_fetch_domain,
            .category = permissions.web_fetch_permission,
            .pattern = canonical,
            .pattern_owned = true,
        };
    }

    return parseAllowlistTarget(tool_registry, raw);
}

fn parseAllowlistTarget(tool_registry: tool_dispatch.Registry, raw: []const u8) ?AllowlistTarget {
    const trimmed = std.mem.trim(u8, raw, " \t");
    const kind_split = splitFirstWord(trimmed) orelse return null;
    const pattern = parseQuotedOrRest(kind_split.rest);
    if (pattern.len == 0) return null;

    if (std.ascii.eqlIgnoreCase(kind_split.word, "command")) {
        return .{ .kind = .command, .category = "bash", .pattern = pattern };
    }
    if (std.ascii.eqlIgnoreCase(kind_split.word, "url")) {
        return .{ .kind = .url, .category = "url", .pattern = pattern };
    }
    if (std.ascii.eqlIgnoreCase(kind_split.word, "tool")) {
        if (std.mem.eql(u8, pattern, permissions.web_fetch_permission)) return null;
        if (!isKnownAllowlistTool(tool_registry, pattern)) return null;
        return .{ .kind = .tool, .category = permissions.permissionNameForTool(pattern), .pattern = "*" };
    }

    return null;
}

fn isKnownAllowlistTool(tool_registry: tool_dispatch.Registry, name: []const u8) bool {
    if (tool_registry.lookup(name) != null) return true;

    const categories = [_][]const u8{
        "edit",
        "read",
        "glob",
        "grep",
        "skill",
        permissions.web_search_permission,
    };
    for (categories) |category| {
        if (std.mem.eql(u8, name, category)) return true;
    }
    return false;
}

const WordSplit = struct {
    word: []const u8,
    rest: []const u8,
};

fn splitFirstWord(text: []const u8) ?WordSplit {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return null;
    for (trimmed, 0..) |c, idx| {
        if (c == ' ' or c == '\t') {
            return .{
                .word = trimmed[0..idx],
                .rest = std.mem.trimStart(u8, trimmed[idx + 1 ..], " \t"),
            };
        }
    }
    return .{ .word = trimmed, .rest = "" };
}

fn parseQuotedOrRest(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len > 0 and trimmed[0] == '"') {
        if (std.mem.findScalarPos(u8, trimmed, 1, '"')) |close| {
            return trimmed[1..close];
        }
        return trimmed[1..];
    }
    return trimmed;
}

fn parseAllowlistResetScope(raw: []const u8) ?config_runtime.AllowlistResetScope {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (std.ascii.eqlIgnoreCase(trimmed, "all")) return .all;
    if (std.ascii.eqlIgnoreCase(trimmed, "command") or std.ascii.eqlIgnoreCase(trimmed, "commands")) return .commands;
    if (std.ascii.eqlIgnoreCase(trimmed, "tool") or std.ascii.eqlIgnoreCase(trimmed, "tools")) return .tools;
    if (std.ascii.eqlIgnoreCase(trimmed, "url") or std.ascii.eqlIgnoreCase(trimmed, "urls")) return .urls;
    if (std.ascii.eqlIgnoreCase(trimmed, "web-fetch-domain") or std.ascii.eqlIgnoreCase(trimmed, "web-fetch-domains")) return .web_fetch_domains;
    return null;
}

const AllowlistView = enum {
    effective,
    local,
    user,
};

const AllowlistNotice = struct { tone: types.NoticeTone, body: []u8 };
const allowlist_drift_notice = "this session still uses its active rules; restart fx to apply the saved rules";

/// Renders an allowlist view notice without touching app state. Caller owns `body`.
fn renderAllowlistStatus(alloc: std.mem.Allocator, view: AllowlistView, loaded: *const config_runtime.ProfilePermissionLoad, has_drift: bool) !AllowlistNotice {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    switch (loaded.*) {
        .rejected => |cause| {
            try config_runtime.writeDiagnosticLine(&out.writer, .{ .layer = .user, .cause = cause });
            const body = try out.toOwnedSlice();
            return .{ .tone = .@"error", .body = body };
        },
        .writable_by_others => {
            const body = try fmt_rt.allocPrint(alloc, "{s} is ignored: other users can change it or its folder; restart fx to repair it", .{config_runtime.diagnosticFile(.user)});
            return .{ .tone = .@"error", .body = body };
        },
        .ok => |snap| {
            const rules = switch (view) {
                .effective => snap.effective.rules,
                .local => snap.sources.local.rules,
                .user => snap.sources.user.rules,
            };
            if (hasAllowlistRules(rules)) {
                try fmt_rt.print(&out.writer, "{s} persistent allow rules:\n", .{allowlistViewWord(view)});
                try writeAllowlistRuleGroups(&out.writer, rules);
            } else {
                try fmt_rt.print(&out.writer, "{s} persistent allow rules: (none)\n", .{allowlistViewWord(view)});
            }
            const shadow = permissionShadowLabel(snap.sources, .user);
            if ((view == .effective or view == .user) and shadow.len > 0) {
                try fmt_rt.print(&out.writer, "global allow rules are shadowed by {s}\n", .{shadow});
            }
            const web_fetch_warning_count = permissions.webFetchRuleWarningCount(rules);
            if (web_fetch_warning_count > 0) {
                try fmt_rt.print(&out.writer, "ignored {d} malformed web_fetch rule{s}; expected domain:<canonical-hostname>\n", .{
                    web_fetch_warning_count,
                    if (web_fetch_warning_count == 1) "" else "s",
                });
            }
            if (has_drift) try out.writer.writeAll(allowlist_drift_notice ++ "\n");
            const body = try alloc.dupe(u8, std.mem.trimEnd(u8, out.written(), "\n"));
            return .{
                .tone = if (web_fetch_warning_count == 0) .neutral else .warning,
                .body = body,
            };
        },
    }
}

fn parseAllowlistView(raw: []const u8) ?AllowlistView {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "effective")) return .effective;
    const scope = allowlistScope(trimmed) orelse return null;
    return switch (scope) {
        .local => .local,
        .user => .user,
    };
}

/// The scope words `/allowlist` shows: `global` for the profile's
/// top level, `workspace` for this folder's entry in the profile.
fn allowlistScopeWord(scope: config_runtime.PermissionScope) []const u8 {
    return switch (scope) {
        .user => "global",
        .local => "workspace",
    };
}

/// The scope words `/allowlist` takes: `global` and `workspace`.
fn allowlistScope(word: []const u8) ?config_runtime.PermissionScope {
    if (std.ascii.eqlIgnoreCase(word, "global")) return .user;
    if (std.ascii.eqlIgnoreCase(word, "workspace")) return .local;
    return null;
}

fn allowlistViewWord(view: AllowlistView) []const u8 {
    return switch (view) {
        .effective => "effective",
        .local => "workspace",
        .user => "global",
    };
}

fn permissionShadowLabel(
    views: config_runtime.PermissionSourceViews,
    permission_scope: config_runtime.PermissionScope,
) []const u8 {
    if (permission_scope != .user or !hasAllowlistRules(views.user.rules)) return "";
    if (views.user_shadowed_by_local) return "workspace settings";
    return "";
}

fn allowlistResetScopeLabel(scope: config_runtime.AllowlistResetScope) []const u8 {
    return switch (scope) {
        .all => "all",
        .commands => "commands",
        .tools => "tools",
        .urls => "urls",
        .web_fetch_domains => "web-fetch-domains",
    };
}

const AllowlistDisplayKind = enum {
    tool,
    command,
    url,
    web_fetch_domain,
};

const AllowlistRuleGroup = struct {
    kind: AllowlistDisplayKind,
    name: []const u8,
};

fn hasAllowlistRules(rules: []const types.PermissionRule) bool {
    for (rules) |rule| {
        if (allowlistRuleDisplayable(rule)) return true;
    }
    return false;
}

fn writeAllowlistRuleGroups(writer: *std.Io.Writer, rules: []const types.PermissionRule) !void {
    try writeAllowlistSection(writer, rules, .tool);
    try writeAllowlistSection(writer, rules, .command);
    try writeAllowlistSection(writer, rules, .url);
    try writeAllowlistSection(writer, rules, .web_fetch_domain);
}

fn writeAllowlistSection(writer: *std.Io.Writer, rules: []const types.PermissionRule, kind: AllowlistDisplayKind) !void {
    if (!hasAllowlistKind(rules, kind)) return;

    switch (kind) {
        .tool => try writer.writeAll("  tools:\n"),
        .command => try writer.writeAll("  commands:\n"),
        .url => try writer.writeAll("  urls:\n"),
        .web_fetch_domain => try writer.writeAll("  web-fetch domains:\n"),
    }

    for (rules, 0..) |rule, idx| {
        if (!allowlistRuleDisplayable(rule)) continue;
        const group = allowlistRuleGroup(rule);
        if (group.kind != kind) continue;
        if (allowlistGroupSeen(rules[0..idx], group)) continue;
        try writeAllowlistGroupLine(writer, rules, group);
    }
}

fn hasAllowlistKind(rules: []const types.PermissionRule, kind: AllowlistDisplayKind) bool {
    for (rules) |rule| {
        if (!allowlistRuleDisplayable(rule)) continue;
        if (allowlistRuleGroup(rule).kind == kind) return true;
    }
    return false;
}

fn writeAllowlistGroupLine(writer: *std.Io.Writer, rules: []const types.PermissionRule, group: AllowlistRuleGroup) !void {
    // Rule names and patterns come from the settings files.
    switch (group.kind) {
        .tool => try writer.print("    {f}: ", .{text_utils.terminalSafe(group.name)}),
        .command, .url, .web_fetch_domain => try writer.writeAll("    "),
    }

    var first = true;
    for (rules) |rule| {
        if (!allowlistRuleDisplayable(rule)) continue;
        if (!sameAllowlistGroup(allowlistRuleGroup(rule), group)) continue;
        if (!first) try writer.writeAll(", ");
        first = false;
        try writeAllowlistPattern(writer, group, rule.pattern);
    }
    try writer.writeByte('\n');
}

fn writeAllowlistPattern(writer: *std.Io.Writer, group: AllowlistRuleGroup, pattern: []const u8) !void {
    if (group.kind == .tool and std.mem.eql(u8, pattern, "*") and isWorkspacePathToolPermission(group.name)) {
        try writer.writeAll("workspace");
        return;
    }
    try writer.print("{f}", .{text_utils.terminalSafe(pattern)});
}

fn isWorkspacePathToolPermission(permission: []const u8) bool {
    const path_permissions = [_][]const u8{
        "edit",
        "read",
        "glob",
        "grep",
    };
    for (path_permissions) |path_permission| {
        if (std.mem.eql(u8, permission, path_permission)) return true;
    }
    return false;
}

fn allowlistGroupSeen(rules: []const types.PermissionRule, group: AllowlistRuleGroup) bool {
    for (rules) |rule| {
        if (!allowlistRuleDisplayable(rule)) continue;
        if (sameAllowlistGroup(allowlistRuleGroup(rule), group)) return true;
    }
    return false;
}

fn allowlistRuleGroup(rule: types.PermissionRule) AllowlistRuleGroup {
    if (std.mem.eql(u8, rule.permission, "bash")) {
        return .{ .kind = .command, .name = "command" };
    }
    if (std.mem.eql(u8, rule.permission, "url")) {
        return .{ .kind = .url, .name = "url" };
    }
    if (std.mem.eql(u8, rule.permission, permissions.web_fetch_permission)) {
        return .{ .kind = .web_fetch_domain, .name = "web-fetch-domain" };
    }
    return .{ .kind = .tool, .name = rule.permission };
}

fn allowlistRuleDisplayable(rule: types.PermissionRule) bool {
    if (rule.action != .allow) return false;
    if (std.mem.eql(u8, rule.permission, permissions.web_fetch_permission)) {
        return permissions.isCanonicalWebFetchDomainPattern(rule.pattern);
    }
    return true;
}

fn sameAllowlistGroup(a: AllowlistRuleGroup, b: AllowlistRuleGroup) bool {
    return a.kind == b.kind and std.mem.eql(u8, a.name, b.name);
}

fn formatAllowlistChange(
    alloc: std.mem.Allocator,
    verb: []const u8,
    target: AllowlistTarget,
    permission_scope: config_runtime.PermissionScope,
    detail: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try fmt_rt.print(&out.writer, "{s} ", .{verb});
    const pattern = text_utils.terminalSafe(target.pattern);
    switch (target.kind) {
        .command => try out.writer.print("command: \"{f}\"", .{pattern}),
        .url => try out.writer.print("url: \"{f}\"", .{pattern}),
        .tool => try out.writer.print("tool {f}: \"{f}\"", .{ text_utils.terminalSafe(target.category), pattern }),
        .web_fetch_domain => try out.writer.print("web-fetch-domain: \"{f}\"", .{pattern}),
    }
    try fmt_rt.print(&out.writer, " (scope={s})", .{allowlistScopeWord(permission_scope)});
    if (detail.len > 0) try fmt_rt.print(&out.writer, "; {s}", .{detail});
    return out.toOwnedSlice();
}

test "allowlist notices draw escapes in rule names and patterns as text" {
    const alloc = std.testing.allocator;
    var tool_name = "mcp_x\x1b]0;t\x07\u{009b}".*;
    var tool_pattern = "src/\x1b[31m**".*;
    var command_name = "bash".*;
    var command_pattern = "make \u{009b}31m\u{202e}x".*;
    const rules = [_]types.PermissionRule{
        .{ .permission = &tool_name, .pattern = &tool_pattern, .action = .allow },
        .{ .permission = &command_name, .pattern = &command_pattern, .action = .allow },
    };
    var status: std.Io.Writer.Allocating = .init(alloc);
    defer status.deinit();
    try writeAllowlistRuleGroups(&status.writer, &rules);
    try std.testing.expectEqualStrings(
        "  tools:\n    mcp_x\\x1b]0;t\\x07\\u{009b}: src/\\x1b[31m**\n  commands:\n    make \\u{009b}31m\\u{202e}x\n",
        status.written(),
    );

    // Each kind of change, with ESC, BEL, a C1 CSI, and a BiDi override.
    const Case = struct { target: AllowlistTarget, want: []const u8 };
    for ([_]Case{
        .{ .target = .{ .kind = .tool, .category = "mcp_x\x1b]0;t\x07", .pattern = "src/\u{009b}31m**" }, .want = "allowed tool mcp_x\\x1b]0;t\\x07: \"src/\\u{009b}31m**\" (scope=global)" },
        .{ .target = .{ .kind = .command, .category = "command", .pattern = "make \u{202e}x" }, .want = "allowed command: \"make \\u{202e}x\" (scope=global)" },
        .{ .target = .{ .kind = .url, .category = "url", .pattern = "https://h/\x1b[2J" }, .want = "allowed url: \"https://h/\\x1b[2J\" (scope=global)" },
        .{ .target = .{ .kind = .web_fetch_domain, .category = "web-fetch-domain", .pattern = "h\u{009b}.example\u{202e}" }, .want = "allowed web-fetch-domain: \"h\\u{009b}.example\\u{202e}\" (scope=global)" },
    }) |case| {
        const msg = try formatAllowlistChange(alloc, "allowed", case.target, .user, "");
        defer alloc.free(msg);
        try std.testing.expectEqualStrings(case.want, msg);
    }
}

const FakeSession = struct {
    history_len: usize = 0,
    warming_invalidations: usize = 0,
    warming_cancels: usize = 0,

    pub fn historyLen(self: *FakeSession) usize {
        return self.history_len;
    }

    pub fn invalidateCacheWarming(self: *FakeSession, _: []const u8, cancel_in_flight: bool) void {
        self.warming_invalidations += 1;
        if (cancel_in_flight) self.warming_cancels += 1;
    }
};

const FakeWorker = struct {
    synced_mode: ?types.PermissionMode = null,
    synced_state_mode: ?types.PermissionMode = null,
    synced_model: ?[]u8 = null,
    synced_model_alloc: ?std.mem.Allocator = null,
    synced_fast_mode: ?bool = null,
    fast_sync_count: usize = 0,
    ultrafast_mode: bool = false,
    synced_ultrafast_mode: ?bool = null,
    ultrafast_sync_count: usize = 0,
    synced_effort: ?types.ReasoningEffort = null,
    effort_sync_count: usize = 0,
    continue_model: [64]u8 = undefined,
    continue_model_len: usize = 0,
    model_picks: usize = 0,

    fn deinit(self: *FakeWorker) void {
        if (self.synced_model) |model| self.synced_model_alloc.?.free(model);
        self.* = .{};
    }

    pub fn syncQueuedPromptPermissionSnapshot(self: *FakeWorker, snapshot: worker_runtime.PermissionSnapshot) void {
        self.synced_mode = snapshot.mode;
    }

    pub fn syncQueuedPromptPermissionState(self: *FakeWorker, alloc: std.mem.Allocator, grants: []const types.PermissionGrant, snapshot: worker_runtime.PermissionSnapshot) !void {
        _ = alloc;
        _ = grants;
        self.synced_state_mode = snapshot.mode;
    }

    fn syncQueuedPromptModel(self: *FakeWorker, alloc: std.mem.Allocator, model: []const u8) !void {
        if (self.synced_model) |old| {
            self.synced_model_alloc.?.free(old);
            self.synced_model = null;
            self.synced_model_alloc = null;
        }
        self.synced_model = try alloc.dupe(u8, model);
        self.synced_model_alloc = alloc;
    }

    fn syncQueuedPromptFastMode(self: *FakeWorker, enabled: bool) void {
        self.synced_fast_mode = enabled;
        self.fast_sync_count += 1;
    }

    fn syncQueuedPromptUltrafastMode(self: *FakeWorker, enabled: bool) void {
        self.ultrafast_mode = enabled;
        self.synced_ultrafast_mode = enabled;
        self.ultrafast_sync_count += 1;
    }

    fn ultrafastMode(self: *const FakeWorker) bool {
        return self.ultrafast_mode;
    }

    fn syncQueuedPromptEffort(self: *FakeWorker, effort: types.ReasoningEffort) void {
        self.synced_effort = effort;
        self.effort_sync_count += 1;
    }

    pub fn setContinueSelection(self: *FakeWorker, _: model_provider.ProviderId, model: []const u8) void {
        self.continue_model_len = model.len;
        @memcpy(self.continue_model[0..model.len], model);
    }

    pub fn requestRecoveryModelPick(self: *FakeWorker) void {
        self.model_picks += 1;
    }

    fn continueModel(self: *const FakeWorker) []const u8 {
        return self.continue_model[0..self.continue_model_len];
    }
};

const FakeHistoryCommandApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []u8,
    prompt_history: prompt_history_runtime.PromptHistoryRuntime = .{},
    transcript: std.ArrayList(u8) = .empty,
    last_tone: ?types.NoticeTone = null,

    fn init(
        alloc: std.mem.Allocator,
        home: []const u8,
        workspace_root: []const u8,
    ) !FakeHistoryCommandApp {
        var app = FakeHistoryCommandApp{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
        errdefer app.deinit();
        _ = try app.prompt_history.initialize(alloc, home, true, true);
        return app;
    }

    fn deinit(self: *FakeHistoryCommandApp) void {
        self.prompt_history.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn writeDomainNotice(self: *FakeHistoryCommandApp, notice: types.SemanticNotice, _: bool) !void {
        self.last_tone = notice.tone;
        try self.transcript.appendSlice(self.alloc, notice.body);
        try self.transcript.append(self.alloc, '\n');
    }
};

const FakeApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []u8,
    tool_registry: tool_dispatch.Registry = .{},
    selected_model: std.ArrayList(u8) = .empty,
    selected_provider: model_provider.ProviderId = .gateway,
    auth: auth_runtime.Runtime = .{},
    permission_engine: permissions.PermissionEngine = .{},
    permission_state: app_permission_runtime.State = .{},
    shell: struct {
        render_requests: render_request.RenderRequestState = .{},
    } = .{},
    transcript: std.ArrayList(u8) = .empty,
    agent_step_limit: usize = 24,
    fast_mode: bool = false,
    /// The fast mode a hidden subagent keeps, which `fastModeOf` reports for any agent that is not on screen.
    hidden_fast_mode: bool = false,
    main_agent: struct {
        effort: types.ReasoningEffort = .auto,
        session: FakeSession = .{},
        stream: struct { active: bool = false } = .{},
        worker: FakeWorker = .{},
        session_persistence: session_persistence.Persistence = .{},
    } = .{},
    effort_updates: bool = false,
    cached_ids: ?[]const []const u8 = null,
    gateway_metadata_model: ?[]const u8 = null,
    gateway_metadata: model_capabilities.GatewayMetadata = .{},
    fetch_ids: []const []const u8 = &.{},
    fail_fetch: bool = false,
    last_tone: ?types.NoticeTone = null,
    model_cache_loading: bool = false,
    catalog_misses_left: usize = 0,
    capability_reads: usize = 0,
    preference_commit_count: usize = 0,
    last_preference_model: std.ArrayList(u8) = .empty,
    last_preference_provider: ?model_provider.ProviderId = null,
    last_preference_effort: ?types.ReasoningEffort = null,
    last_preference_fast_mode: ?bool = null,
    last_preference_ultrafast_mode: ?bool = null,
    preference_settings_error: ?anyerror = null,
    preference_session_error: ?anyerror = null,
    preference_failure_cleanup: config_runtime.LegacyCleanup = .{},
    post_commit_resolution_error: ?anyerror = null,
    post_commit_resolution_diagnostic: ?config_runtime.ConfigDiagnosticCause = null,
    post_commit_resolution_count: usize = 0,
    permission_mode_preference_commit_count: usize = 0,
    last_preference_permission_mode: ?types.PermissionMode = null,
    semantic_write_count: usize = 0,
    terminal_title_label: [128]u8 = undefined,
    terminal_title_label_len: usize = 0,
    request_waits_for_user: bool = false,

    fn init(alloc: std.mem.Allocator, workspace_root: []const u8, model: []const u8) !FakeApp {
        var app = FakeApp{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
        errdefer app.deinit();
        try app.selected_model.appendSlice(alloc, model);
        return app;
    }

    fn deinit(self: *FakeApp) void {
        self.selected_model.deinit(self.alloc);
        self.auth.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        self.agent().worker.deinit();
        self.transcript.deinit(self.alloc);
        self.last_preference_model.deinit(self.alloc);
        self.preference_failure_cleanup.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn writeDomainNotice(self: *FakeApp, notice: types.SemanticNotice, _: bool) !void {
        self.semantic_write_count += 1;
        self.last_tone = notice.tone;
        const rendered = if (notice.topic.len > 0)
            try self.alloc.print("{s} {s}: {s}\n", .{
                types.noticeGlyph(notice.tone),
                notice.topic,
                notice.body,
            })
        else
            try self.alloc.print("{s} {s}\n", .{ types.noticeGlyph(notice.tone), notice.body });
        defer self.alloc.free(rendered);
        try self.transcript.appendSlice(self.alloc, rendered);
    }

    fn text(self: *const FakeApp) []const u8 {
        return self.transcript.items;
    }

    pub fn requestWaitsForUser(self: *const FakeApp, _: anytype) bool {
        return self.request_waits_for_user;
    }

    fn clearTranscript(self: *FakeApp) void {
        self.transcript.clearRetainingCapacity();
    }

    fn toolRegistry(self: *const FakeApp, _: anytype) tool_dispatch.Registry {
        return self.tool_registry;
    }

    // Public so `@hasDecl` sees it from the session runtime, which is where
    // the terminal title is now resolved.
    pub fn terminalTitle(self: *FakeApp) host.TerminalTitle {
        return .{
            .context = self,
            .set_fn = setTerminalTitleLabelForTest,
            .clear_fn = clearTerminalTitleForTest,
        };
    }

    fn setTerminalTitleLabelForTest(raw: ?*anyopaque, label: []const u8) void {
        const self: *FakeApp = @ptrCast(@alignCast(raw.?));
        self.terminal_title_label_len = @min(label.len, self.terminal_title_label.len);
        @memcpy(
            self.terminal_title_label[0..self.terminal_title_label_len],
            label[0..self.terminal_title_label_len],
        );
    }

    fn clearTerminalTitleForTest(raw: ?*anyopaque) void {
        const self: *FakeApp = @ptrCast(@alignCast(raw.?));
        self.terminal_title_label_len = 0;
    }

    fn terminalTitleLabelText(self: *const FakeApp) []const u8 {
        return self.terminal_title_label[0..self.terminal_title_label_len];
    }

    fn snapshotCachedModelIds(self: *FakeApp, alloc: std.mem.Allocator) !?std.ArrayList([]u8) {
        if (self.cached_ids) |ids| return try makeStringList(alloc, ids);
        return null;
    }

    pub fn persistPermissionModePreference(self: *FakeApp, mode: types.PermissionMode) !void {
        self.permission_mode_preference_commit_count += 1;
        self.last_preference_permission_mode = mode;
    }

    pub fn resolvedModelCapabilities(self: *FakeApp, model: []const u8) model_capabilities.Capabilities {
        self.capability_reads += 1;
        // A catalog that lands while a command runs: the first reads still miss the entry, with the catalog loading.
        if (self.catalog_misses_left > 0) {
            self.catalog_misses_left -= 1;
            var missed = model_capabilities.capabilitiesForModel(model);
            missed.catalog_loading = true;
            return missed;
        }
        var capabilities = model_capabilities.capabilitiesForModel(model);
        if (self.gateway_metadata_model) |metadata_model| {
            if (std.mem.eql(u8, metadata_model, model)) {
                capabilities = model_capabilities.resolveCapabilities(model, self.gateway_metadata);
            }
        }
        capabilities.catalog_loading = self.model_cache_loading;
        return capabilities;
    }

    pub fn isModelCacheLoading(self: *const FakeApp) bool {
        return self.model_cache_loading;
    }

    pub fn fastModeOf(self: *const FakeApp, who: *const @FieldType(FakeApp, "main_agent")) bool {
        return if (who == &self.main_agent) self.fast_mode else self.hidden_fast_mode;
    }

    pub fn setFastModeFor(self: *FakeApp, who: *const @FieldType(FakeApp, "main_agent"), enabled: bool) void {
        if (who == &self.main_agent) self.fast_mode = enabled else self.hidden_fast_mode = enabled;
    }

    fn setGatewayControls(
        self: *FakeApp,
        model: []const u8,
        efforts: []const types.ReasoningEffort,
        supports_fast_mode: bool,
    ) void {
        self.gateway_metadata_model = model;
        self.gateway_metadata = .{
            .reasoning_efforts = .fromSlice(efforts),
            .supports_fast_mode = supports_fast_mode,
        };
    }

    fn fetchModelIds(self: *FakeApp) !std.ArrayList([]u8) {
        if (self.fail_fetch) return error.FetchFailed;
        return makeStringList(self.alloc, self.fetch_ids);
    }

    pub fn loadDetailedSettingsForNotice(self: *FakeApp) !config_runtime.DetailedSettings {
        self.post_commit_resolution_count += 1;
        if (self.post_commit_resolution_error) |err| return err;
        if (self.post_commit_resolution_diagnostic) |cause| {
            const diagnostics = try self.alloc.alloc(config_runtime.ConfigDiagnostic, 1);
            diagnostics[0] = .{ .layer = .user, .cause = cause };
            return .{
                .settings = .{},
                .diagnostics = diagnostics,
            };
        }
        return config_runtime.loadMergedSettingsDetailed(self.alloc, self.workspace_root);
    }

    pub fn persistRuntimePreferences(
        self: *FakeApp,
        _: anytype,
        patch: app_session_runtime.SessionPreferencePatch,
    ) app_session_runtime.PreferenceCommitResult {
        self.preference_commit_count += 1;
        self.last_preference_provider = patch.provider;
        self.last_preference_model.clearRetainingCapacity();
        if (patch.model) |model| {
            self.last_preference_model.appendSlice(self.alloc, model) catch
                return .{ .settings_error = error.OutOfMemory };
        }
        self.last_preference_effort = patch.effort;
        self.last_preference_fast_mode = patch.fast_mode;
        self.last_preference_ultrafast_mode = patch.ultrafast_mode;
        if (self.preference_settings_error == null) {
            const attempt = config_runtime.attemptUserPreferences(
                self.alloc,
                patch.userSettingsPatch(),
            );
            return switch (attempt) {
                .outcome => |outcome| .{
                    .settings_outcome = outcome,
                    .session_error = self.preference_session_error,
                },
                .failure => |failure| .{
                    .settings_error = failure.err,
                    .settings_failure_cleanup = failure.cleanup,
                    .session_error = self.preference_session_error,
                },
            };
        }
        const cleanup = self.preference_failure_cleanup;
        self.preference_failure_cleanup = .{};
        return .{
            .settings_error = self.preference_settings_error,
            .settings_failure_cleanup = cleanup,
            .session_error = self.preference_session_error,
        };
    }

    const FakeStreamProvider = struct {
        takes_effort_updates: bool,

        pub fn effortUpdates(self: FakeStreamProvider, _: []const u8) bool {
            return self.takes_effort_updates;
        }
    };

    pub fn agentStreamProvider(self: *const FakeApp, _: anytype) FakeStreamProvider {
        return .{ .takes_effort_updates = self.effort_updates };
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn makeStringList(alloc: std.mem.Allocator, ids: []const []const u8) !std.ArrayList([]u8) {
    var list: std.ArrayList([]u8) = .empty;
    errdefer freeStringList(alloc, &list);
    for (ids) |id| {
        try list.append(alloc, try alloc.dupe(u8, id));
    }
    return list;
}

fn expectTranscriptContains(app: *const FakeApp, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, app.text(), needle) != null);
}

const SessionCommandTestHome = struct {
    alloc: std.mem.Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: std.mem.Allocator, home: ?[]const u8) !*SessionCommandTestHome {
        const self = try alloc.create(SessionCommandTestHome);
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

    fn deinit(self: *SessionCommandTestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

fn expectRule(rule: types.PermissionRule, permission: []const u8, pattern: []const u8, action: types.PermissionAction) !void {
    try std.testing.expectEqualStrings(permission, rule.permission);
    try std.testing.expectEqualStrings(pattern, rule.pattern);
    try std.testing.expectEqual(action, rule.action);
}

fn writeFixtureFile(dir: std.Io.Dir, sub_path: []const u8, text: []const u8) !void {
    var file = try dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), text);
}

test "session_commands status snapshot builds the panel rows and writes no transcript" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home_root);
    const env = try SessionCommandTestHome.install(alloc, home_root);
    defer env.deinit();
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/test-model");
    defer app.deinit();
    app.permission_engine.mode = .auto;
    app.agent().session.history_len = 7;

    var snapshot = try Commands(FakeApp).openStatusSnapshot(&app, (&app).agent());
    defer snapshot.deinit();
    try expectStatusRow(snapshot, "Model", "anthropic/test-model");
    try expectStatusRow(snapshot, "Auth", "missing");
    try expectStatusRow(snapshot, "Permissions", "auto");
    try expectStatusRow(snapshot, "Turns", "7");
    try expectStatusRow(snapshot, "Step limit", "24");
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
    try std.testing.expect(try Commands(FakeApp).refreshedStatusSnapshot(&app, (&app).agent(), &snapshot) == null);

    app.permission_engine.mode = .yolo;
    app.agent().session.history_len = 8;
    var refreshed = (try Commands(FakeApp).refreshedStatusSnapshot(&app, (&app).agent(), &snapshot)).?;
    defer refreshed.deinit();
    try expectStatusRow(refreshed, "Permissions", "full access");
    try expectStatusRow(refreshed, "Turns", "8");
}

fn expectStatusRow(snapshot: info_panel.Snapshot, label: []const u8, value: []const u8) !void {
    for (snapshot.rows) |row| {
        if (std.mem.eql(u8, row.label, label)) return std.testing.expectEqualStrings(value, row.value);
    }
    return error.TestExpectedEqual;
}

test "session_commands history setting toggles durable input history" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace_root);

    const env = try SessionCommandTestHome.install(alloc, home_root);
    defer env.deinit();
    var app = try FakeHistoryCommandApp.init(
        alloc,
        home_root,
        workspace_root,
    );
    defer app.deinit();
    try Commands(FakeHistoryCommandApp).handleHistory(&app, "off");
    try std.testing.expect(!app.prompt_history.enabled);
    var disabled = try config_runtime.loadMergedSettings(
        alloc,
        workspace_root,
    );
    defer disabled.deinit(alloc);
    try std.testing.expectEqual(false, disabled.prompt_history_enabled.?);

    try Commands(FakeHistoryCommandApp).handleHistory(&app, "on");
    try std.testing.expect(app.prompt_history.enabled);
    var enabled = try config_runtime.loadMergedSettings(
        alloc,
        workspace_root,
    );
    defer enabled.deinit(alloc);
    try std.testing.expectEqual(true, enabled.prompt_history_enabled.?);
}

test "session_commands handleSettings shows settings status" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", "{\"startup_scrollback\":false}");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    var app = try FakeApp.init(std.testing.allocator, workspace_root, "anthropic/test-model");
    defer app.deinit();
    app.permission_engine.mode = .auto;
    app.agent_step_limit = 12;

    try Commands(FakeApp).handleSettings(&app, "");

    try expectTranscriptContains(&app, "model: anthropic/test-model");
    try expectTranscriptContains(&app, "permission_mode: auto");
    try expectTranscriptContains(&app, "step_limit: 12");
    try std.testing.expect(std.mem.find(u8, app.text(), "startup_scrollback") == null);
}

test "session_commands settings status draws escapes in the model id and workspace as text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "ws\x1b]0;title\x07x");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "ws\x1b]0;title\x07x");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    var app = try FakeApp.init(std.testing.allocator, workspace_root, "acme/\x1b[31mred");
    defer app.deinit();

    try Commands(FakeApp).handleSettings(&app, "");

    try expectTranscriptContains(&app, "model: acme/\\x1b[31mred");
    try expectTranscriptContains(&app, "/ws\\x1b]0;title\\x07x\n");
    try std.testing.expect(std.mem.findScalar(u8, app.text(), 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, app.text(), 0x07) == null);
}

test "session_commands statusline shadow notice names the preference field" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try appendShadowedUserSources(
        &out.writer,
        .{
            .statusline_item = .{
                .item = .context,
                .enabled = false,
            },
        },
        .{ .statusline_context = .project },
    );

    try std.testing.expectEqualStrings(
        "; fresh sessions here use higher-precedence status_line.context=project",
        out.written(),
    );
}

test "session_commands notification shadow notice preserves valid workspace scope" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try appendShadowedUserSources(
        &out.writer,
        .{
            .notification_turn_end = true,
            .notification_max = true,
        },
        .{
            .notification_turn_end = .user_workspace,
            .notification_max = .user_workspace,
        },
    );

    try std.testing.expectEqualStrings(
        "; fresh sessions here use higher-precedence sound.turn_end=user_workspace, sound.max=user_workspace",
        out.written(),
    );
}

test "session_commands handleSettings reports usage" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const env = try SessionCommandTestHome.install(std.testing.allocator, null);
    defer env.deinit();

    var app = try FakeApp.init(std.testing.allocator, workspace_root, "anthropic/test-model");
    defer app.deinit();

    try Commands(FakeApp).handleSettings(&app, "bogus");
    try expectTranscriptContains(&app, "usage: /settings");

    app.clearTranscript();
    try Commands(FakeApp).handleSettings(&app, "startup-scrollback off extra");
    try expectTranscriptContains(&app, "usage: /settings");
    try std.testing.expectEqual(types.NoticeTone.@"error", app.last_tone.?);
}

test "session_commands handleModel reports current model for empty query" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/claude-opus-4.6");
    defer app.deinit();

    try Commands(FakeApp).handleModel(&app, (&app).agent(), "");

    try std.testing.expectEqualStrings("» model: anthropic/claude-opus-4.6\n", app.text());
    try std.testing.expect(app.agent().worker.synced_model == null);
    try std.testing.expectEqualStrings("", app.terminalTitleLabelText());
}

test "session_commands handleModel resolves fuzzy cached model and syncs queued prompts" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{
        "openai/gpt-4o-mini",
        "anthropic/claude-sonnet-4-20250514",
    };
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-4o");
    defer app.deinit();
    app.cached_ids = &ids;
    app.selected_provider = .codex;

    try Commands(FakeApp).handleModel(&app, (&app).agent(), "claude sonnet");

    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4-20250514", app.selected_model.items);
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4-20250514", app.agent().worker.synced_model.?);
    try std.testing.expectEqual(model_provider.ProviderId.codex, app.last_preference_provider.?);
    try std.testing.expectEqualStrings(
        "fx v" ++ build_options.app_version ++ " | workspace",
        app.terminalTitleLabelText(),
    );
    try expectTranscriptContains(&app, "» Switched to anthropic/claude-sonnet-4-20250514");
}

test "session_commands handleModel picks the model the Models menu lists first" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{
        "openai/gpt-4o-mini",
        "openai/gpt-4o",
        "anthropic/claude-sonnet-4.5",
    };
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/claude-sonnet-4.5");
    defer app.deinit();
    app.cached_ids = &ids;

    // The model's own name ranks it above a longer id listed earlier.
    try Commands(FakeApp).handleModel(&app, (&app).agent(), "GPT-4o");
    try std.testing.expectEqualStrings("openai/gpt-4o", app.selected_model.items);

    try Commands(FakeApp).handleModel(&app, (&app).agent(), "cs45");
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.5", app.selected_model.items);

    // Every word must match, so a query no model matches is used as typed.
    app.fail_fetch = true;
    try Commands(FakeApp).handleModel(&app, (&app).agent(), "openai/test-unknown-model");
    try std.testing.expectEqualStrings("openai/test-unknown-model", app.selected_model.items);
}

test "a typed /model for a waiting subagent continues its request on that model, as a picker pick does" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{ "openai/gpt-4o", "openai/gpt-4o-mini" };
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-4o");
    defer app.deinit();
    app.cached_ids = &ids;
    app.request_waits_for_user = true;
    const worker = &app.agent().worker;

    try Commands(FakeApp).handleModel(&app, app.agent(), "openai/gpt-4o-mini");
    try std.testing.expectEqual(@as(usize, 1), worker.model_picks);
    try std.testing.expectEqualStrings("openai/gpt-4o-mini", worker.continueModel());

    // A `/model <name>` that waited for the model list goes on the same way.
    try Commands(FakeApp).applyHeldModelQuery(&app, app.agent(), "custom/provider-model", 0);
    try std.testing.expectEqual(@as(usize, 2), worker.model_picks);
    try std.testing.expectEqualStrings("custom/provider-model", worker.continueModel());

    // The picker continues it once.
    try Commands(FakeApp).selectModelFromPicker(&app, app.agent(), "openai/gpt-4o", .auto, false, false);
    try std.testing.expectEqual(@as(usize, 3), worker.model_picks);
    try std.testing.expectEqualStrings("openai/gpt-4o", worker.continueModel());

    // A request that does not wait is left alone.
    app.request_waits_for_user = false;
    try Commands(FakeApp).handleModel(&app, app.agent(), "openai/gpt-4o-mini");
    try std.testing.expectEqual(@as(usize, 3), worker.model_picks);
}

test "session_commands handleModel falls back to raw query when model fetch fails" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-4o");
    defer app.deinit();
    app.fail_fetch = true;

    try Commands(FakeApp).handleModel(&app, (&app).agent(), "custom/provider-model");

    try std.testing.expectEqualStrings("custom/provider-model", app.selected_model.items);
    try std.testing.expectEqualStrings("custom/provider-model", app.agent().worker.synced_model.?);
    try std.testing.expectEqualStrings(
        "fx v" ++ build_options.app_version ++ " | workspace",
        app.terminalTitleLabelText(),
    );
}

test "session_commands handlePermissions persists modes and reset clears session grants" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/claude-opus-4.6");
    defer app.deinit();
    try app.permission_engine.allow(alloc, "bash", "git *", 0);

    try Commands(FakeApp).handlePermissions(&app, (&app).agent(), "auto");
    try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);
    try std.testing.expectEqual(types.PermissionMode.auto, app.agent().worker.synced_mode.?);
    try std.testing.expectEqual(@as(usize, 1), app.permission_mode_preference_commit_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .auto), app.last_preference_permission_mode);
    try expectTranscriptContains(&app, "mode set to auto");

    app.clearTranscript();
    try Commands(FakeApp).handlePermissions(&app, (&app).agent(), "yolo");
    try std.testing.expectEqual(types.PermissionMode.yolo, app.permission_engine.mode);
    try std.testing.expectEqual(types.PermissionMode.yolo, app.agent().worker.synced_mode.?);
    try std.testing.expectEqual(@as(usize, 2), app.permission_mode_preference_commit_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), app.last_preference_permission_mode);
    try expectTranscriptContains(&app, "mode set to full access");

    app.clearTranscript();
    try Commands(FakeApp).handlePermissions(&app, (&app).agent(), "ask");
    try std.testing.expectEqual(types.PermissionMode.ask, app.permission_engine.mode);
    try std.testing.expectEqual(types.PermissionMode.ask, app.agent().worker.synced_mode.?);
    try std.testing.expectEqual(@as(usize, 3), app.permission_mode_preference_commit_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.last_preference_permission_mode);
    try expectTranscriptContains(&app, "mode set to ask");

    app.clearTranscript();
    try Commands(FakeApp).handlePermissions(&app, (&app).agent(), "reset");
    try std.testing.expectEqual(types.PermissionMode.ask, app.permission_engine.mode);
    try std.testing.expectEqual(@as(usize, 0), app.permission_engine.grants.items.len);
    try std.testing.expectEqual(types.PermissionMode.ask, app.agent().worker.synced_state_mode.?);
    try std.testing.expectEqual(@as(usize, 4), app.permission_mode_preference_commit_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.last_preference_permission_mode);
    try expectTranscriptContains(&app, "permissions reset to ask, session grants cleared");
}

test "session_commands permissions snapshot shows the mode and grants and changes nothing" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/claude-opus-4.6");
    defer app.deinit();
    app.permission_engine.mode = .auto;
    try app.permission_engine.allow(alloc, "bash", "git *", 0);

    var snapshot = try Commands(FakeApp).openPermissionsSnapshot(&app, (&app).agent());
    defer snapshot.deinit();
    try expectStatusRow(snapshot, "Mode", "auto");
    try expectStatusRow(snapshot, "Configured rules", "none");
    try expectStatusRow(snapshot, "Session grants", "1");
    const grants_at = for (snapshot.rows, 0..) |row, at| {
        if (std.mem.eql(u8, row.label, "Session grants")) break at;
    } else return error.TestExpectedEqual;
    try std.testing.expect(snapshot.rows[grants_at + 1].item);
    try std.testing.expectEqualStrings("bash → git *", snapshot.rows[grants_at + 1].value);
    try expectStatusRow(snapshot, "Change mode", "/permissions ask, auto, full-access, or reset");
    try std.testing.expect(try Commands(FakeApp).refreshedPermissionsSnapshot(&app, (&app).agent(), &snapshot) == null);

    try std.testing.expectEqual(@as(usize, 0), app.semantic_write_count);
    try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);
    try std.testing.expectEqual(@as(usize, 1), app.permission_engine.grants.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.permission_mode_preference_commit_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, null), app.agent().worker.synced_mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, null), app.agent().worker.synced_state_mode);

    try app.permission_engine.allow(alloc, "read_file", "src/**", 0);
    var refreshed = (try Commands(FakeApp).refreshedPermissionsSnapshot(&app, (&app).agent(), &snapshot)).?;
    defer refreshed.deinit();
    try expectStatusRow(refreshed, "Session grants", "2");
}

test "session_commands handlePermissions reports usage and invalid action before touching settings" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/claude-opus-4.6");
    defer app.deinit();

    try Commands(FakeApp).handlePermissions(&app, (&app).agent(), "add");
    try expectTranscriptContains(&app, "usage: /permissions [ask|auto|full-access|reset]");

    app.clearTranscript();
    try Commands(FakeApp).handlePermissions(&app, (&app).agent(), "remove");
    try expectTranscriptContains(&app, "usage: /permissions [ask|auto|full-access|reset]");
    try std.testing.expectEqual(@as(usize, 0), app.permission_mode_preference_commit_count);
}

test "session_commands handleAllowlist adds lists and removes workspace rules" {
    const builtin_tools = @import("../../builtins/tools.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    var app = try FakeApp.init(std.testing.allocator, workspace_root, "anthropic/claude-opus-4.6");
    defer app.deinit();
    app.tool_registry = .{ .tools = &.{builtin_tools.read_file} };

    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add command \"git *\"");
    try expectTranscriptContains(&app, "» allowlist: added command: \"git *\"");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add tool read_file");
    try expectTranscriptContains(&app, "» allowlist: added tool read: \"*\"");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add url \"https://example.com/*\"");
    try expectTranscriptContains(&app, "» allowlist: added url: \"https://example.com/*\"");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add command echo");
    try expectTranscriptContains(&app, "» allowlist: added command: \"echo\"");

    _ = try config_runtime.addPermissionRule(std.testing.allocator, .local, workspace_root, "read", "docs/*", .allow);

    var settings = try config_runtime.loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 5), settings.permission_rules.rules.len);
    try expectRule(settings.permission_rules.rules[0], "bash", "git *", .allow);
    try expectRule(settings.permission_rules.rules[1], "bash", "echo", .allow);
    try expectRule(settings.permission_rules.rules[2], "read", "*", .allow);
    try expectRule(settings.permission_rules.rules[3], "read", "docs/*", .allow);
    try expectRule(settings.permission_rules.rules[4], "url", "https://example.com/*", .allow);

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "");
    try expectTranscriptContains(&app, "» allowlist: effective persistent allow rules:");
    try expectTranscriptContains(&app, "  tools:\n    read: workspace, docs/*");
    try expectTranscriptContains(&app, "  commands:\n    git *, echo");
    try expectTranscriptContains(&app, "  urls:\n    https://example.com/*");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "view");
    try expectTranscriptContains(&app, "» allowlist: effective persistent allow rules:");
    try expectTranscriptContains(&app, "  commands:\n    git *, echo");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "remove command \"git *\"");
    try expectTranscriptContains(&app, "» allowlist: removed command: \"git *\"");

    var after_remove = try config_runtime.loadMergedSettings(std.testing.allocator, workspace_root);
    defer after_remove.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), after_remove.permission_rules.rules.len);
    try expectRule(after_remove.permission_rules.rules[0], "bash", "echo", .allow);
    try expectRule(after_remove.permission_rules.rules[1], "read", "*", .allow);
    try expectRule(after_remove.permission_rules.rules[2], "read", "docs/*", .allow);
    try expectRule(after_remove.permission_rules.rules[3], "url", "https://example.com/*", .allow);

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "reset tools");
    try expectTranscriptContains(&app, "» allowlist: reset tools: removed 2 rules");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "reset all");
    try expectTranscriptContains(&app, "» allowlist: reset all: removed 2 rules");

    var after_reset = try config_runtime.loadMergedSettings(std.testing.allocator, workspace_root);
    defer after_reset.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), after_reset.permission_rules.rules.len);

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "view");
    try expectTranscriptContains(&app, "» allowlist: effective persistent allow rules: (none)");
}

test "allowlist scopes are global and workspace, and the older user and local still work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    var app = try FakeApp.init(std.testing.allocator, workspace_root, "anthropic/claude-opus-4.6");
    defer app.deinit();

    // `global` is the profile's top level, `workspace` this folder's entry.
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "global add command \"global *\"");
    try expectTranscriptContains(&app, "command: \"global *\" (scope=global)");
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "workspace add command \"workspace *\"");
    try expectTranscriptContains(&app, "command: \"workspace *\" (scope=workspace)");
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "view global");
    try expectTranscriptContains(&app, "» allowlist: global persistent allow rules:");
    try expectTranscriptContains(&app, "global *");
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "view workspace");
    try expectTranscriptContains(&app, "» allowlist: workspace persistent allow rules:");
    try expectTranscriptContains(&app, "workspace *");
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "nowhere add command \"x *\"");
    try expectTranscriptContains(&app, "usage: /allowlist [view [effective|workspace|global]|[workspace|global] add|remove|reset ...]");
}

test "session_commands allowlist scopes expose and mutate hidden user rules independently" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    var app = try FakeApp.init(std.testing.allocator, workspace_root, "anthropic/claude-opus-4.6");
    defer app.deinit();

    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "global add command \"user *\"");
    try expectTranscriptContains(&app, "(scope=global)");
    try std.testing.expect(std.mem.find(u8, app.text(), "shadowed") == null);

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add command \"local *\"");
    try expectTranscriptContains(&app, "(scope=workspace)");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "view global");
    try expectTranscriptContains(&app, "» allowlist: global persistent allow rules:");
    try expectTranscriptContains(&app, "user *");
    try expectTranscriptContains(&app, "global allow rules are shadowed by workspace settings");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "view workspace");
    try expectTranscriptContains(&app, "» allowlist: workspace persistent allow rules:");
    try expectTranscriptContains(&app, "local *");
    try std.testing.expect(std.mem.find(u8, app.text(), "user *") == null);

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "view effective");
    try expectTranscriptContains(&app, "» allowlist: effective persistent allow rules:");
    try expectTranscriptContains(&app, "local *");
    try std.testing.expect(std.mem.find(u8, app.text(), "user *") == null);

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "global remove command \"user *\"");
    try expectTranscriptContains(&app, "(scope=global)");
    try std.testing.expect(std.mem.find(u8, app.text(), "shadowed") == null);

    var after_remove = try config_runtime.loadMergedSettingsDetailed(
        std.testing.allocator,
        workspace_root,
    );
    defer after_remove.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), after_remove.permission_sources.user.rules.len);
    try std.testing.expectEqual(@as(usize, 1), after_remove.permission_sources.local.rules.len);

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "global add command \"user-again *\"");
    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "global reset all");
    try expectTranscriptContains(&app, "reset all: removed 1 rule (scope=global)");
    try std.testing.expect(std.mem.find(u8, app.text(), "shadowed") == null);

    var after_reset = try config_runtime.loadMergedSettingsDetailed(
        std.testing.allocator,
        workspace_root,
    );
    defer after_reset.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), after_reset.permission_sources.user.rules.len);
    try std.testing.expectEqual(@as(usize, 1), after_reset.permission_sources.local.rules.len);
}

test "session_commands allowlist view reports unsafe settings without returning an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    tmp.dir.symLink(io_mod.getIo(), "../outside", "home/.fx", .{
        .is_directory = true,
    }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    var app = try FakeApp.init(std.testing.allocator, workspace_root, "anthropic/claude-opus-4.6");
    defer app.deinit();

    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "view");
    try expectTranscriptContains(&app, "✗ allowlist: ~/.fx/settings.json is ignored: it is not a regular file");
}

test "web_fetch allowlist add remove view and reset persist exact canonical domains" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    var app = try FakeApp.init(std.testing.allocator, workspace_root, "anthropic/claude-opus-4.6");
    defer app.deinit();

    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add web-fetch-domain Example.COM.");
    try expectTranscriptContains(&app, "» allowlist: added web-fetch-domain: \"domain:example.com\"");

    var settings = try config_runtime.loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), settings.permission_rules.rules.len);
    try expectRule(settings.permission_rules.rules[0], "web_fetch", "domain:example.com", .allow);

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "view");
    try expectTranscriptContains(&app, "  web-fetch domains:\n    domain:example.com");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "remove web-fetch-domain EXAMPLE.com");
    try expectTranscriptContains(&app, "» allowlist: removed web-fetch-domain: \"domain:example.com\"");

    _ = try config_runtime.addPermissionRule(std.testing.allocator, .local, workspace_root, "web_fetch", "domain:example.com", .allow);
    _ = try config_runtime.addPermissionRule(std.testing.allocator, .local, workspace_root, "web_fetch", "domain:example.org", .allow);
    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "reset web-fetch-domains");
    try expectTranscriptContains(&app, "» allowlist: reset web-fetch-domains: removed 2 rules");
}

test "web_fetch allowlist rejects wildcard url shaped and tool wide authorization" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/claude-opus-4.6");
    defer app.deinit();

    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add web-fetch-domain *");
    try expectTranscriptContains(&app, "usage: /allowlist add [command|tool|url|web-fetch-domain] <pattern>");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add web-fetch-domain https://example.com");
    try expectTranscriptContains(&app, "usage: /allowlist add [command|tool|url|web-fetch-domain] <pattern>");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add tool web_fetch");
    try expectTranscriptContains(&app, "usage: /allowlist add [command|tool|url|web-fetch-domain] <pattern>");
}

test "web_fetch malformed hand edited rules render bounded allowlist warnings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    var app = try FakeApp.init(std.testing.allocator, workspace_root, "anthropic/claude-opus-4.6");
    defer app.deinit();

    _ = try config_runtime.addPermissionRule(std.testing.allocator, .local, workspace_root, "web_fetch", "*", .allow);
    _ = try config_runtime.addPermissionRule(std.testing.allocator, .local, workspace_root, "read", "*", .allow);

    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "view");
    try expectTranscriptContains(&app, "ignored 1 malformed web_fetch rule");
    try expectTranscriptContains(&app, "  tools:\n    read: workspace");
}

test "session_commands handleAllowlist reports usage for invalid input" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/claude-opus-4.6");
    defer app.deinit();

    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add");
    try expectTranscriptContains(&app, "usage: /allowlist add [command|tool|url|web-fetch-domain] <pattern>");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "remove nope value");
    try expectTranscriptContains(&app, "usage: /allowlist remove [command|tool|url|web-fetch-domain] <pattern>");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add tool not_a_tool");
    try expectTranscriptContains(&app, "usage: /allowlist add [command|tool|url|web-fetch-domain] <pattern>");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "remove tool not_a_tool");
    try expectTranscriptContains(&app, "usage: /allowlist remove [command|tool|url|web-fetch-domain] <pattern>");

    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "reset");
    try expectTranscriptContains(&app, "usage: /allowlist reset [commands|tools|urls|web-fetch-domains|all]");
}

test "session_commands allowlist recognizes whole-tool web_search grant" {
    const builtin_tools = @import("../../builtins/tools.zig");
    const tool_registry = tool_dispatch.Registry{ .tools = &.{builtin_tools.web_search} };
    const target = parseAllowlistTarget(tool_registry, "tool web_search") orelse return error.TestExpectedEqual;

    try std.testing.expectEqual(AllowlistKind.tool, target.kind);
    try std.testing.expectEqualStrings("web_search", target.category);
    try std.testing.expectEqualStrings("*", target.pattern);
    try std.testing.expect(parseAllowlistTarget(tool_registry, "tool web_search current news") == null);
}

test "session_commands handleAllowlist recognizes tools from the active registry" {
    const builtin_tools = @import("../../builtins/tools.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    const provider_tool = blk: {
        var tool = builtin_tools.read_file;
        tool.name = "provider_custom";
        break :blk tool;
    };
    var app = try FakeApp.init(std.testing.allocator, workspace_root, "test-model");
    defer app.deinit();
    app.tool_registry = .{ .tools = &.{provider_tool} };

    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "add tool provider_custom");
    try expectTranscriptContains(&app, "» allowlist: added tool provider_custom: \"*\"");

    var settings = try config_runtime.loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), settings.permission_rules.rules.len);
    try expectRule(settings.permission_rules.rules[0], "provider_custom", "*", .allow);

    app.tool_registry = .{};
    app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), "remove tool provider_custom");
    try expectTranscriptContains(&app, "usage: /allowlist remove [command|tool|url|web-fetch-domain] <pattern>");
    try std.testing.expect(parseAllowlistTarget(.{}, "tool read") != null);
    try std.testing.expect(parseAllowlistTarget(.{}, "tool memory") == null);
}

test "session_commands rejects invalid ultrafast payloads without changing the requested state" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-4o");
    defer app.deinit();

    try Commands(FakeApp).handleUltrafast(&app, (&app).agent(), "status on");

    try std.testing.expect(!app.agent().worker.ultrafast_mode);
    try expectTranscriptContains(&app, "usage: /ultrafast [on|off|status]");
}

test "session_commands /ultrafast on a model without Ultrafast says so once instead of a request state" {
    const alloc = std.testing.allocator;
    const unavailable = "» ultrafast: This model does not come with an Ultrafast mode.";
    for ([_][]const u8{ "", "status", "on" }) |payload| {
        var app = try FakeApp.init(alloc, "/tmp/workspace", "google/gemini-4-neon");
        defer app.deinit();

        try Commands(FakeApp).handleUltrafast(&app, (&app).agent(), payload);

        try std.testing.expect(!app.agent().worker.ultrafast_mode);
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.text(), unavailable));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.text(), "ultrafast:"));
        try std.testing.expect(std.mem.find(u8, app.text(), "requested") == null);
    }
}

test "session_commands /ultrafast status on a model with Ultrafast keeps the request state" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("xhigh")};
    app.setGatewayControls("openai/gpt-6-astra", &efforts, true);
    app.gateway_metadata.supports_ultrafast_mode = true;

    try Commands(FakeApp).handleUltrafast(&app, (&app).agent(), "status");

    try expectTranscriptContains(&app, "» ultrafast: requested: off");
    try std.testing.expect(std.mem.find(u8, app.text(), "does not come with") == null);
}

test "session_commands /ultrafast status never hides an active request" {
    const alloc = std.testing.allocator;
    // A model fx knows has no Ultrafast, and an OpenAI model whose catalog entry has not loaded.
    for ([_][]const u8{ "google/gemini-4-neon", "openai/gpt-6-astra" }) |model| {
        for ([_][]const u8{ "", "status" }) |payload| {
            var app = try FakeApp.init(alloc, "/tmp/workspace", model);
            defer app.deinit();
            app.agent().worker.ultrafast_mode = true;

            try Commands(FakeApp).handleUltrafast(&app, (&app).agent(), payload);

            try std.testing.expect(app.agent().worker.ultrafast_mode);
            try expectTranscriptContains(&app, "» ultrafast: requested: on");
            try std.testing.expect(std.mem.find(u8, app.text(), "does not come with") == null);
        }
    }
}

test "session_commands /ultrafast on with a request already on reports it instead of refusing" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "google/gemini-4-neon", "openai/gpt-6-astra" }) |model| {
        var app = try FakeApp.init(alloc, "/tmp/workspace", model);
        defer app.deinit();
        app.agent().worker.ultrafast_mode = true;

        try Commands(FakeApp).handleUltrafast(&app, (&app).agent(), "on");

        try std.testing.expect(app.agent().worker.ultrafast_mode);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.text(), "» ultrafast: requested on"));
        try std.testing.expect(std.mem.find(u8, app.text(), "does not come with") == null);
        try std.testing.expect(std.mem.find(u8, app.text(), "cannot confirm") == null);
        try std.testing.expect(std.mem.find(u8, app.text(), "still loading") == null);
        try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
    }
}

test "session_commands /ultrafast does not say an OpenAI model lacks Ultrafast before its catalog entry loads" {
    const alloc = std.testing.allocator;
    var status_app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer status_app.deinit();
    try Commands(FakeApp).handleUltrafast(&status_app, (&status_app).agent(), "status");
    try expectTranscriptContains(&status_app, "» ultrafast: requested: off");
    try std.testing.expect(std.mem.find(u8, status_app.text(), "does not come with") == null);

    const cases = [_]struct { loading: bool, notice: []const u8 }{
        .{ .loading = true, .notice = "» ultrafast: Ultrafast availability for this model is still loading; try /ultrafast on again in a moment." },
        .{ .loading = false, .notice = "» ultrafast: fx cannot confirm that this model has an Ultrafast mode, so Ultrafast stays off." },
    };
    for (cases) |case| {
        var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
        defer app.deinit();
        app.model_cache_loading = case.loading;

        try Commands(FakeApp).handleUltrafast(&app, (&app).agent(), "on");

        try std.testing.expect(!app.agent().worker.ultrafast_mode);
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.text(), case.notice));
        try std.testing.expect(std.mem.find(u8, app.text(), "does not come with") == null);
        try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
    }
}

test "session_commands /ultrafast on an OpenAI model whose loaded catalog entry has no Ultrafast says it has none" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "status", "on" }) |payload| {
        var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-5.6-sol");
        defer app.deinit();
        app.setGatewayControls("openai/gpt-5.6-sol", &.{}, true);

        try Commands(FakeApp).handleUltrafast(&app, (&app).agent(), payload);

        try std.testing.expect(!app.agent().worker.ultrafast_mode);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.text(), "» ultrafast: This model does not come with an Ultrafast mode."));
    }
}

test "session_commands /ultrafast on refuses a model off the Ultrafast route even when its catalog entry has the tier" {
    const alloc = std.testing.allocator;
    // The Gateway catalog marks an OpenAI-owned model with an Ultrafast price, but fx sends Ultrafast only to
    // `openai/` models, so the request would fail every prompt.
    for ([_][]const u8{ "on", "status" }) |payload| {
        var app = try FakeApp.init(alloc, "/tmp/workspace", "partner/gpt-6-astra");
        defer app.deinit();
        app.setGatewayControls("partner/gpt-6-astra", &.{}, false);
        app.gateway_metadata.supports_ultrafast_mode = true;

        try Commands(FakeApp).handleUltrafast(&app, (&app).agent(), payload);

        try std.testing.expect(!app.agent().worker.ultrafast_mode);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.text(), "» ultrafast: This model does not come with an Ultrafast mode."));
        try std.testing.expect(std.mem.find(u8, app.text(), "requested") == null);
        try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
    }
}

test "session_commands /ultrafast on decides and explains from one read of the catalog" {
    const alloc = std.testing.allocator;
    // The catalog entry lands while the command runs: its first reads miss the entry, later ones find it. The
    // refusal must explain the read it decided on, never call the model one without Ultrafast.
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer app.deinit();
    app.setGatewayControls("openai/gpt-6-astra", &.{}, false);
    app.gateway_metadata.supports_ultrafast_mode = true;
    app.model_cache_loading = true;
    app.catalog_misses_left = 2;

    try Commands(FakeApp).handleUltrafast(&app, (&app).agent(), "on");

    try std.testing.expect(!app.agent().worker.ultrafast_mode);
    try std.testing.expect(std.mem.find(u8, app.text(), "does not come with") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(
        u8,
        app.text(),
        "» ultrafast: Ultrafast availability for this model is still loading; try /ultrafast on again in a moment.",
    ));
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
}

test "session_commands /ultrafast on asks its hook and applies from the same read" {
    const alloc = std.testing.allocator;
    // The ConfigChange check is asked only for a change that can apply. When the check and the apply read the catalog
    // apart, a catalog that lands between them turns Ultrafast on with no check asked. One read decides both.
    var supported = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer supported.deinit();
    supported.setGatewayControls("openai/gpt-6-astra", &.{}, false);
    supported.gateway_metadata.supports_ultrafast_mode = true;
    try Commands(FakeApp).handleUltrafast(&supported, (&supported).agent(), "on");
    try std.testing.expect(supported.agent().worker.ultrafast_mode);
    try std.testing.expectEqual(@as(usize, 1), supported.capability_reads);

    var landing = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer landing.deinit();
    landing.setGatewayControls("openai/gpt-6-astra", &.{}, false);
    landing.gateway_metadata.supports_ultrafast_mode = true;
    landing.catalog_misses_left = 1;
    try Commands(FakeApp).handleUltrafast(&landing, (&landing).agent(), "on");
    try std.testing.expect(!landing.agent().worker.ultrafast_mode);
    try std.testing.expectEqual(@as(usize, 1), landing.capability_reads);
    try std.testing.expectEqual(@as(usize, 0), landing.preference_commit_count);
}

test "session_commands /ultrafast on says still loading from the read it refused on" {
    const alloc = std.testing.allocator;
    // The refused read found the catalog still loading. By the time the notice is written the catalog has landed
    // without this entry, so a second look at the loading state would say fx cannot confirm instead.
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer app.deinit();
    app.catalog_misses_left = 2;
    app.model_cache_loading = false;

    try Commands(FakeApp).handleUltrafast(&app, (&app).agent(), "on");

    try std.testing.expect(!app.agent().worker.ultrafast_mode);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(
        u8,
        app.text(),
        "» ultrafast: Ultrafast availability for this model is still loading; try /ultrafast on again in a moment.",
    ));
    try std.testing.expect(std.mem.find(u8, app.text(), "cannot confirm") == null);
}

test "session_commands /ultrafast off on a model without Ultrafast still turns an active request off" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "google/gemini-4-neon");
    defer app.deinit();
    app.agent().worker.ultrafast_mode = true;

    try Commands(FakeApp).handleUltrafast(&app, (&app).agent(), "off");

    try std.testing.expect(!app.agent().worker.ultrafast_mode);
    try expectTranscriptContains(&app, "» ultrafast: requested off");
    try std.testing.expect(std.mem.find(u8, app.text(), "does not come with") == null);
}

test "session_commands /effort says still loading from the read it refused on" {
    const alloc = std.testing.allocator;
    // The one read found the catalog still loading. By the time the notice is written the catalog has landed
    // without this model, so a second look at the loading state would say the model has no levels.
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer app.deinit();
    app.catalog_misses_left = 1;
    app.model_cache_loading = false;

    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, (&app).agent(), "") == .done);

    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
    try std.testing.expectEqualStrings(
        "» effort: levels for openai/gpt-6-astra are still loading; try /effort again in a moment\n",
        app.text(),
    );
}

test "session_commands /fast on says still loading from the read it refused on" {
    const alloc = std.testing.allocator;
    // The refused read found the catalog still loading, so fx says so instead of calling the model unable to take fast mode.
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer app.deinit();
    app.setGatewayControls("openai/gpt-6-astra", &.{}, true);
    app.catalog_misses_left = 1;
    app.model_cache_loading = false;

    try Commands(FakeApp).toggleFast(&app, (&app).agent());

    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqualStrings(
        "» fast: Fast mode availability for this model is still loading; try /fast again in a moment.\n",
        app.text(),
    );
}

test "session_commands /fast on decides and applies from one capability read" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer app.deinit();
    app.setGatewayControls("openai/gpt-6-astra", &.{}, true);

    try Commands(FakeApp).toggleFast(&app, (&app).agent());

    try std.testing.expect(app.fast_mode);
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "session_commands applyFastChange refuses fast mode on an unlisted Gateway model once its catalog has settled" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer app.deinit();
    app.model_cache_loading = false;

    try Commands(FakeApp).applyFastChange(&app, (&app).agent(), true);

    try std.testing.expect(!app.fast_mode);
    try std.testing.expect(!app.agent().worker.ultrafast_mode);
    try std.testing.expect(app.agent().worker.synced_fast_mode == null);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
    try expectTranscriptContains(&app, "» fast: fx cannot confirm that this model has a fast mode, so fast mode stays off.");
}

test "session_commands /fast on a Token Pass model reads capabilities once" {
    const alloc = std.testing.allocator;
    const model_catalog = @import("../gateway/model_catalog.zig");
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    token_pass_team.clear();
    defer token_pass_team.clear();
    token_pass_team.publishCatalog(&entries);
    var app = try FakeApp.init(alloc, "/tmp/workspace", "zai/glm-5.3");
    defer app.deinit();
    app.setGatewayControls("zai/glm-5.3", &.{}, true);

    try Commands(FakeApp).toggleFast(&app, (&app).agent());

    try std.testing.expect(app.fast_mode);
    try expectTranscriptContains(&app, "Fast mode bills AI Gateway credits, not Token Pass.");
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "session_commands picker choice for a hidden subagent warns about Token Pass fast from the subagent's fast mode" {
    const alloc = std.testing.allocator;
    const model_catalog = @import("../gateway/model_catalog.zig");
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    token_pass_team.clear();
    defer token_pass_team.clear();
    token_pass_team.publishCatalog(&entries);
    var app = try FakeApp.init(alloc, "/tmp/workspace", "zai/glm-5.3");
    defer app.deinit();
    app.setGatewayControls("zai/glm-5.3", &.{}, true);
    // The screen is off fast mode and the hidden subagent is on it, so the warning must follow the subagent.
    app.fast_mode = false;
    app.hidden_fast_mode = true;
    var hidden: @FieldType(FakeApp, "main_agent") = .{};

    try Commands(FakeApp).finishPickerChoice(&app, &hidden, "zai/glm-5.3", .{ .effort = .auto, .fast_mode = true, .ultrafast_mode = false });

    try expectTranscriptContains(&app, "Fast mode bills AI Gateway credits, not Token Pass.");
}

test "session_commands picker choice for a hidden subagent does not warn from the screen's fast mode" {
    const alloc = std.testing.allocator;
    const model_catalog = @import("../gateway/model_catalog.zig");
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    token_pass_team.clear();
    defer token_pass_team.clear();
    token_pass_team.publishCatalog(&entries);
    var app = try FakeApp.init(alloc, "/tmp/workspace", "zai/glm-5.3");
    defer app.deinit();
    app.setGatewayControls("zai/glm-5.3", &.{}, true);
    // The screen is on fast mode and the hidden subagent is off it, so the warning must not follow the screen.
    app.fast_mode = true;
    app.hidden_fast_mode = false;
    var hidden: @FieldType(FakeApp, "main_agent") = .{};

    try Commands(FakeApp).finishPickerChoice(&app, &hidden, "zai/glm-5.3", .{ .effort = .auto, .fast_mode = false, .ultrafast_mode = false });

    try std.testing.expect(std.mem.find(u8, app.text(), "Fast mode bills AI Gateway credits, not Token Pass.") == null);
}

test "session_commands a Token Pass start model keeps the launch's speed flags, and /fast replaces them" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "zai/glm-5.3");
    defer app.deinit();
    app.setGatewayControls("zai/glm-5.3", &.{}, true);
    const persistence = &app.main_agent.session_persistence;
    // `fx --fast --no-ultrafast`.
    app.fast_mode = true;
    persistence.process_fast_override = true;
    persistence.process_ultrafast_override = false;
    persistence.launch_choices = .{ .fast_mode = true, .ultrafast_mode = false };

    // fx picks the start model for the person at standard speed.
    try Commands(FakeApp).adoptStartModel(&app, &app.main_agent, "zai/glm-5.3", .{ .fast_mode = false, .ultrafast_mode = false });
    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqual(@as(?bool, true), persistence.launch_choices.fast_mode);
    try std.testing.expectEqual(@as(?bool, true), persistence.process_fast_override);
    try std.testing.expectEqual(@as(?bool, false), persistence.process_ultrafast_override);

    // The person's `/fast on` replaces the launch's choice for the speed.
    try Commands(FakeApp).setFastMode(&app, &app.main_agent, true);
    try std.testing.expect(app.fast_mode);
    try std.testing.expect(persistence.launch_choices.fast_mode == null and persistence.process_fast_override == null);
    try std.testing.expect(persistence.launch_choices.ultrafast_mode == null and persistence.process_ultrafast_override == null);
}

test "session_commands adoptStartModel turns ultrafast mode off for the start model without a notice or a save" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "zai/glm-5.3");
    defer app.deinit();
    app.setGatewayControls("zai/glm-5.3", &.{}, true);
    // Ultrafast mode from the settings, which no flag set.
    app.main_agent.worker.syncQueuedPromptUltrafastMode(true);

    try Commands(FakeApp).adoptStartModel(&app, &app.main_agent, "zai/glm-5.3", .{ .fast_mode = false, .ultrafast_mode = false });

    try std.testing.expect(!app.main_agent.worker.ultrafastMode());
    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
    try std.testing.expect(std.mem.find(u8, app.text(), "ltrafast") == null);
}

test "session_commands adoptStartModel keeps a hidden subagent's fast mode when it already matches" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "zai/glm-5.3");
    defer app.deinit();
    app.setGatewayControls("zai/glm-5.3", &.{}, true);
    // The screen is off fast mode and the hidden subagent is on it, so asking for fast mode changes nothing.
    app.fast_mode = false;
    app.hidden_fast_mode = true;
    var hidden: @FieldType(FakeApp, "main_agent") = .{};

    try Commands(FakeApp).adoptStartModel(&app, &hidden, "zai/glm-5.3", .{ .fast_mode = true, .ultrafast_mode = false });

    try std.testing.expect(!app.fast_mode);
    try std.testing.expect(app.hidden_fast_mode);
    try std.testing.expectEqual(@as(usize, 0), app.capability_reads);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
    try std.testing.expect(std.mem.find(u8, app.text(), "Fast mode") == null);
}

test "session_commands adoptStartModel changes only the hidden subagent's fast mode when it differs" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "zai/glm-5.3");
    defer app.deinit();
    app.setGatewayControls("zai/glm-5.3", &.{}, true);
    // The screen is on fast mode and the hidden subagent is off it, so only the subagent's mode may change.
    app.fast_mode = true;
    app.hidden_fast_mode = false;
    var hidden: @FieldType(FakeApp, "main_agent") = .{};

    try Commands(FakeApp).adoptStartModel(&app, &hidden, "zai/glm-5.3", .{ .fast_mode = true, .ultrafast_mode = false });

    try std.testing.expect(app.fast_mode);
    try std.testing.expect(app.hidden_fast_mode);
}

test "session_commands selectModelFromPicker with a speed reads the picked model's capabilities once" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-4o");
    defer app.deinit();
    app.setGatewayControls("anthropic/claude-opus-4.6", &.{}, true);

    try Commands(FakeApp).selectModelFromPicker(&app, (&app).agent(), "anthropic/claude-opus-4.6", .auto, true, false);

    try std.testing.expect(app.fast_mode);
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "session_commands continuePickedModel reads the picked model's capabilities once when no hook asks" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-4o");
    defer app.deinit();
    app.setGatewayControls("anthropic/claude-opus-4.6", &.{}, true);

    const pick: setting_change.PickedModel = .{ .model = "anthropic/claude-opus-4.6", .fast_mode = true, .ultrafast_mode = false };
    try Commands(FakeApp).continuePickedModel(&app, (&app).agent(), pick, .auto, null);

    try std.testing.expect(app.fast_mode);
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "session_commands fast on for a hidden subagent warns about Token Pass fast from the subagent's fast mode" {
    const alloc = std.testing.allocator;
    const model_catalog = @import("../gateway/model_catalog.zig");
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    token_pass_team.clear();
    defer token_pass_team.clear();
    token_pass_team.publishCatalog(&entries);
    var app = try FakeApp.init(alloc, "/tmp/workspace", "zai/glm-5.3");
    defer app.deinit();
    app.setGatewayControls("zai/glm-5.3", &.{}, true);
    // The screen is off fast mode, and so is the hidden subagent until this turns it on.
    var hidden: @FieldType(FakeApp, "main_agent") = .{};

    try Commands(FakeApp).applyFastChange(&app, &hidden, true);

    try std.testing.expect(app.hidden_fast_mode);
    try std.testing.expect(!app.fast_mode);
    try expectTranscriptContains(&app, "Fast mode bills AI Gateway credits, not Token Pass.");
}

test "session_commands picker choice for fast mode and a Token Pass model reads capabilities once" {
    const alloc = std.testing.allocator;
    const model_catalog = @import("../gateway/model_catalog.zig");
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    token_pass_team.clear();
    defer token_pass_team.clear();
    token_pass_team.publishCatalog(&entries);
    var app = try FakeApp.init(alloc, "/tmp/workspace", "zai/glm-5.3");
    defer app.deinit();
    app.setGatewayControls("zai/glm-5.3", &.{}, true);

    try Commands(FakeApp).finishPickerChoice(&app, (&app).agent(), "zai/glm-5.3", .{ .effort = .auto, .fast_mode = true, .ultrafast_mode = false });

    try std.testing.expect(app.fast_mode);
    try expectTranscriptContains(&app, "Fast mode bills AI Gateway credits, not Token Pass.");
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "session_commands picker choice for Ultrafast reads capabilities once" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer app.deinit();
    app.setGatewayControls("openai/gpt-6-astra", &.{}, false);
    app.gateway_metadata.supports_ultrafast_mode = true;

    try Commands(FakeApp).finishPickerChoice(&app, (&app).agent(), "openai/gpt-6-astra", .{ .effort = .auto, .fast_mode = false, .ultrafast_mode = true });

    try std.testing.expect(app.agent().worker.ultrafast_mode);
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "session_commands toggleFast reports unsupported model and redraws footer" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-4o");
    defer app.deinit();
    // The catalog lists this model without fast mode, so the notice is the model's answer, not a missing catalog entry.
    app.setGatewayControls("openai/gpt-4o", &.{}, false);

    try Commands(FakeApp).toggleFast(&app, (&app).agent());

    try std.testing.expect(!app.fast_mode);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(app.agent().worker.synced_fast_mode == null);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.fast_sync_count);
    try expectTranscriptContains(&app, "» fast: This model does not come with a fast mode.");
}

test "session_commands toggleFast disables stale fast mode for unsupported model" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    var fast_outcome = try config_runtime.setUserPreferences(
        std.testing.allocator,
        .{ .fast_mode = true },
    );
    defer fast_outcome.deinit(std.testing.allocator);

    var app = try FakeApp.init(std.testing.allocator, workspace_root, "openai/gpt-4o");
    defer app.deinit();
    app.fast_mode = true;
    app.agent().worker.synced_fast_mode = true;

    try Commands(FakeApp).toggleFast(&app, (&app).agent());

    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqual(@as(?bool, false), app.agent().worker.synced_fast_mode);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.fast_sync_count);

    var settings = try config_runtime.loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?bool, false), settings.fast_mode);
}

test "session_commands toggleFast syncs queued fast mode for supported models" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    var app = try FakeApp.init(std.testing.allocator, workspace_root, "anthropic/claude-opus-4.6");
    defer app.deinit();
    app.setGatewayControls("anthropic/claude-opus-4.6", &.{}, true);

    try Commands(FakeApp).toggleFast(&app, (&app).agent());

    try std.testing.expect(app.fast_mode);
    try std.testing.expectEqual(@as(?bool, true), app.agent().worker.synced_fast_mode);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.fast_sync_count);
    try expectTranscriptContains(&app, "» fast: on");
}

test "session_commands selectModelFromPicker skips effort changes for models without reasoning support" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/claude-opus-4.6");
    defer app.deinit();
    app.agent().effort = types.ReasoningEffort.literal("high");

    try Commands(FakeApp).selectModelFromPicker(&app, (&app).agent(), "openai/gpt-4o", types.ReasoningEffort.literal("low"), true, false);

    try std.testing.expectEqualStrings("openai/gpt-4o", app.selected_model.items);
    try std.testing.expectEqualStrings("openai/gpt-4o", app.agent().worker.synced_model.?);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), app.agent().effort);
    try std.testing.expect(!app.fast_mode);
}

test "session_commands model picker accepts the current selected model slice" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/claude-opus-4.6");
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls("anthropic/claude-opus-4.6", &efforts, true);

    try Commands(FakeApp).selectModelFromPicker(
        &app,
        (&app).agent(),
        app.selected_model.items,
        types.ReasoningEffort.literal("high"),
        false,
        false,
    );

    try std.testing.expectEqualStrings("anthropic/claude-opus-4.6", app.selected_model.items);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.6", app.agent().worker.synced_model.?);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.6", app.last_preference_model.items);
    try std.testing.expectEqualStrings(
        "fx v" ++ build_options.app_version ++ " | workspace",
        app.terminalTitleLabelText(),
    );
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), app.agent().effort);
}

test "session_commands selectModelFromPicker persists portable Gateway reasoning effort" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/claude-opus-4.6");
    defer app.deinit();
    app.agent().effort = types.ReasoningEffort.literal("high");
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("low")};
    app.setGatewayControls("provider/new-reasoning-model", &efforts, false);

    try Commands(FakeApp).selectModelFromPicker(&app, (&app).agent(), "provider/new-reasoning-model", types.ReasoningEffort.literal("low"), true, false);

    try std.testing.expectEqualStrings("provider/new-reasoning-model", app.selected_model.items);
    try std.testing.expectEqualStrings("provider/new-reasoning-model", app.agent().worker.synced_model.?);
    try std.testing.expectEqual(types.ReasoningEffort.literal("low"), app.agent().effort);
    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, types.ReasoningEffort.literal("low")), app.agent().worker.synced_effort);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.effort_sync_count);
    try std.testing.expectEqual(types.ReasoningEffort.literal("low"), app.last_preference_effort.?);
    try std.testing.expectEqual(false, app.last_preference_fast_mode.?);
}

test "session_commands /effort and ctrl+t say why a model offers no levels" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "provider/plain");
    defer app.deinit();

    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, (&app).agent(), "") == .done);
    try std.testing.expectEqualStrings("» effort: provider/plain has no levels to choose from\n", app.text());
    app.clearTranscript();
    try Commands(FakeApp).cycleEffort(&app, (&app).agent());
    try std.testing.expectEqualStrings("» effort: provider/plain has no levels to choose from\n", app.text());

    // Until the catalog loads, each names what to try again.
    app.model_cache_loading = true;
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, (&app).agent(), "high") == .done);
    try std.testing.expectEqualStrings(
        "» effort: levels for provider/plain are still loading; try /effort again in a moment\n",
        app.text(),
    );
    app.clearTranscript();
    try Commands(FakeApp).cycleEffort(&app, (&app).agent());
    try std.testing.expectEqualStrings(
        "» effort: levels for provider/plain are still loading; try ctrl+t again in a moment\n",
        app.text(),
    );

    try std.testing.expectEqual(types.ReasoningEffort.auto, app.agent().effort);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.effort_sync_count);
    try std.testing.expectEqual(@as(usize, 0), app.preference_commit_count);
}

test "session_commands model and effort notices draw escapes in the model id as text" {
    const alloc = std.testing.allocator;
    const model = "acme/\x1b[31mred";
    var app = try FakeApp.init(alloc, "/tmp/workspace", model);
    defer app.deinit();

    // No levels, and levels still loading.
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, (&app).agent(), "") == .done);
    try std.testing.expectEqualStrings("» effort: acme/\\x1b[31mred has no levels to choose from\n", app.text());
    app.model_cache_loading = true;
    app.clearTranscript();
    try Commands(FakeApp).cycleEffort(&app, (&app).agent());
    try std.testing.expectEqualStrings("» effort: levels for acme/\\x1b[31mred are still loading; try ctrl+t again in a moment\n", app.text());
    app.model_cache_loading = false;

    // A level the model does not list, no level, and one it lists.
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls(model, &efforts, false);
    for ([_][]const u8{ "low", "?", "high" }) |level| {
        app.clearTranscript();
        try std.testing.expect(try Commands(FakeApp).handleEffort(&app, (&app).agent(), level) == .done);
        try std.testing.expect(std.mem.find(u8, app.text(), "acme/\\x1b[31mred") != null);
        try std.testing.expect(std.mem.find(u8, app.text(), "\x1b[31m") == null);
    }

    // `/model` with nothing after it names the model in use.
    app.clearTranscript();
    try Commands(FakeApp).handleModel(&app, (&app).agent(), "");
    try std.testing.expect(std.mem.find(u8, app.text(), "acme/\\x1b[31mred") != null);
    try std.testing.expect(std.mem.find(u8, app.text(), "\x1b[31m") == null);
}

test "session_commands /effort and ctrl+t say a listed model has no levels while its catalog reloads" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "provider/plain");
    defer app.deinit();
    // The catalog lists this model with no levels, and another catalog read is still in flight.
    app.setGatewayControls("provider/plain", &.{}, false);
    app.model_cache_loading = true;

    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, (&app).agent(), "") == .done);
    try std.testing.expectEqualStrings("» effort: provider/plain has no levels to choose from\n", app.text());
    app.clearTranscript();
    try Commands(FakeApp).cycleEffort(&app, (&app).agent());
    try std.testing.expectEqualStrings("» effort: provider/plain has no levels to choose from\n", app.text());
}

test "session_commands effort cycle via ctrl+t says still loading from the read it refused on" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer app.deinit();
    app.catalog_misses_left = 1;
    app.model_cache_loading = false;

    try Commands(FakeApp).cycleEffort(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
    try std.testing.expectEqualStrings(
        "» effort: levels for openai/gpt-6-astra are still loading; try ctrl+t again in a moment\n",
        app.text(),
    );
}

test "session_commands cycleEffort steps through default and the model's levels, syncs queued prompts, and saves each one" {
    const alloc = std.testing.allocator;
    const model = "provider/new-reasoning-model";
    var app = try FakeApp.init(alloc, "/tmp/workspace", model);
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{
        types.ReasoningEffort.literal("low"),
        types.ReasoningEffort.literal("high"),
    };
    app.setGatewayControls(model, &efforts, false);

    // `default` steps to the first level, and the last one back to `default`.
    for ([_]types.ReasoningEffort{ efforts[0], efforts[1], .auto, efforts[0] }, 1..) |effort, press| {
        try Commands(FakeApp).cycleEffort(&app, (&app).agent());

        try std.testing.expectEqual(effort, app.agent().effort);
        try std.testing.expectEqual(@as(?types.ReasoningEffort, effort), app.agent().worker.synced_effort);
        try std.testing.expectEqual(press, app.agent().worker.effort_sync_count);
        try std.testing.expectEqual(@as(?types.ReasoningEffort, effort), app.last_preference_effort);
        try std.testing.expectEqual(press, app.preference_commit_count);
    }
    // Only the effort is saved: the model stays the one in use.
    try std.testing.expectEqualStrings(model, app.selected_model.items);
    try std.testing.expectEqualStrings("", app.last_preference_model.items);
    try std.testing.expect(app.agent().worker.synced_model == null);
}

test "session_commands /effort appends cache-reset hint only when effective level changes with history on a model without effort updates" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const home = try SessionCommandTestHome.install(alloc, home_root);
    defer home.deinit();

    const model = "acme/thinker";
    var app = try FakeApp.init(alloc, workspace_root, model);
    defer app.deinit();
    const three = [_]types.ReasoningEffort{
        .literal("low"),
        .literal("medium"),
        .literal("high"),
    };
    app.setGatewayControls(model, &three, false);

    // Empty session: omit hint both idle and mid-turn.
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), "high") == .done);
    try std.testing.expectEqualStrings("» Reasoning effort set to high for acme/thinker\n", app.text());
    app.agent().stream.active = true;
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), "low") == .done);
    try std.testing.expectEqualStrings("» Next turn will use reasoning effort low for acme/thinker\n", app.text());

    // With history and effortUpdates == false: append hint on idle and active changes.
    app.agent().session.history_len = 1;
    app.agent().stream.active = false;
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), "high") == .done);
    try std.testing.expectEqualStrings("» Reasoning effort set to high for acme/thinker (may reset prompt cache)\n", app.text());
    app.agent().stream.active = true;
    app.clearTranscript();
    try Commands(FakeApp).selectEffort(&app, app.agent(), .literal("low"));
    try std.testing.expectEqualStrings("» Next turn will use reasoning effort low for acme/thinker (may reset prompt cache)\n", app.text());
    app.agent().stream.active = false;

    // Deferred hook approval preserves `.named` and appends the hint when changed.
    app.clearTranscript();
    try Commands(FakeApp).applyEffortChange(&app, app.agent(), .literal("high"), .named);
    try std.testing.expectEqualStrings("» Reasoning effort set to high for acme/thinker (may reset prompt cache)\n", app.text());

    // Same-level change and `.auto` aliases omit the hint.
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), "high") == .done);
    try std.testing.expectEqualStrings("» Reasoning effort set to high for acme/thinker\n", app.text());
    app.agent().effort = .auto;
    for ([_][]const u8{ "default", "auto", "adaptive" }) |alias| {
        app.clearTranscript();
        try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), alias) == .done);
        try std.testing.expectEqualStrings("» Reasoning effort set to default for acme/thinker\n", app.text());
    }

    // `.auto` <-> `medium` changes wire `reasoning` on non-effortUpdates models.
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), "medium") == .done);
    try std.testing.expectEqualStrings("» Reasoning effort set to medium for acme/thinker (may reset prompt cache)\n", app.text());
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), "default") == .done);
    try std.testing.expectEqualStrings("» Reasoning effort set to default for acme/thinker (may reset prompt cache)\n", app.text());

    // `effortUpdates == true`: omit hint both idle and active.
    app.effort_updates = true;
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), "high") == .done);
    try std.testing.expectEqualStrings("» Reasoning effort set to high for acme/thinker\n", app.text());
    app.agent().stream.active = true;
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), "low") == .done);
    try std.testing.expectEqualStrings("» Next turn will use reasoning effort low for acme/thinker\n", app.text());
    app.agent().stream.active = false;
    app.effort_updates = false;

    // Cross-model clamped levels: `max` -> `high` and `minimal` -> `low` are unchanged on `[low, high]`.
    const two = [_]types.ReasoningEffort{ .literal("low"), .literal("high") };
    app.setGatewayControls(model, &two, false);
    app.agent().effort = .literal("max");
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), "high") == .done);
    try std.testing.expectEqualStrings("» Reasoning effort set to high for acme/thinker\n", app.text());
    app.agent().effort = .literal("max");
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), "low") == .done);
    try std.testing.expectEqualStrings("» Reasoning effort set to low for acme/thinker (may reset prompt cache)\n", app.text());
    app.agent().effort = .literal("minimal");
    app.clearTranscript();
    try std.testing.expect(try Commands(FakeApp).handleEffort(&app, app.agent(), "low") == .done);
    try std.testing.expectEqualStrings("» Reasoning effort set to low for acme/thinker\n", app.text());

    // Excluded paths: Ctrl+T stays off-transcript, `/settings` emits only its saved notice.
    app.clearTranscript();
    try Commands(FakeApp).cycleEffort(&app, app.agent());
    try std.testing.expectEqualStrings("", app.text());
    app.clearTranscript();
    try Commands(FakeApp).selectEffortFromSettings(&app, app.agent(), .literal("low"));
    try std.testing.expectEqualStrings("» effort: saved to global settings (scope=global)\n", app.text());
}

test "session_commands model selection clears fast mode when the selected model has no fast control" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "anthropic/claude-opus-4.6");
    defer app.deinit();
    app.fast_mode = true;
    app.agent().worker.synced_fast_mode = true;
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("max")};
    app.setGatewayControls("zai/glm-5.3", &efforts, false);

    try Commands(FakeApp).selectModelFromPicker(
        &app,
        (&app).agent(),
        "zai/glm-5.3",
        types.ReasoningEffort.literal("max"),
        true,
        false,
    );

    try std.testing.expectEqualStrings("zai/glm-5.3", app.selected_model.items);
    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqual(@as(?bool, false), app.agent().worker.synced_fast_mode);
    try std.testing.expectEqual(false, app.last_preference_fast_mode.?);
}

test "session_commands selectModelFromPicker syncs queued fast mode and effort for supported models" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    var app = try FakeApp.init(std.testing.allocator, workspace_root, "anthropic/claude-opus-4.6");
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls("anthropic/claude-opus-4.6", &efforts, true);

    try Commands(FakeApp).selectModelFromPicker(&app, (&app).agent(), "anthropic/claude-opus-4.6", types.ReasoningEffort.literal("high"), true, false);

    try std.testing.expect(app.fast_mode);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), app.agent().effort);
    try std.testing.expectEqual(@as(?bool, true), app.agent().worker.synced_fast_mode);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.fast_sync_count);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, types.ReasoningEffort.literal("high")), app.agent().worker.synced_effort);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.effort_sync_count);
}

test "session_commands model picker follows mock catalog controls independent of provider" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "provider/model");
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("future-tier")};
    app.setGatewayControls("provider/model", &efforts, true);

    try Commands(FakeApp).selectModelFromPicker(&app, (&app).agent(), "provider/model", types.ReasoningEffort.literal("future-tier"), true, false);

    try std.testing.expect(app.fast_mode);
    try std.testing.expectEqualStrings("future-tier", app.agent().effort.label());
    try std.testing.expectEqual(@as(?bool, true), app.agent().worker.synced_fast_mode);
    try std.testing.expectEqualStrings("future-tier", app.agent().worker.synced_effort.?.label());
}

test "model switch notice reports the final chosen effort and Ultrafast speed" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-6-astra");
    defer app.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("xhigh")};
    app.setGatewayControls("openai/gpt-6-astra", &efforts, true);
    app.gateway_metadata.supports_ultrafast_mode = true;
    try Commands(FakeApp).selectModelFromPicker(&app, (&app).agent(), "openai/gpt-6-astra", types.ReasoningEffort.literal("xhigh"), false, true);
    try expectTranscriptContains(&app, "Switched to openai/gpt-6-astra (effort: xhigh, speed: ultrafast)");
    try std.testing.expect(std.mem.find(u8, app.text(), "effort: default") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.text(), "Switched to "));
    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
}

test "plain model switch notice does not report the previous model's speed" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "openai/gpt-4o");
    defer app.deinit();
    app.agent().worker.ultrafast_mode = true;
    app.fail_fetch = true;
    try Commands(FakeApp).handleModel(&app, (&app).agent(), "openai/gpt-6-astra");
    try expectTranscriptContains(&app, "Switched to openai/gpt-6-astra (effort: default, speed: normal)");
    try std.testing.expect(!app.agent().worker.ultrafast_mode);
}

test "session_commands model picker emits one combined preference transaction" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(
        alloc,
        "/tmp/workspace",
        "anthropic/claude-opus-4.7",
    );
    defer app.deinit();
    app.selected_provider = .codex;
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.setGatewayControls("anthropic/claude-opus-4.7", &efforts, true);

    try Commands(FakeApp).selectModelFromPicker(
        &app,
        (&app).agent(),
        "anthropic/claude-opus-4.7",
        types.ReasoningEffort.literal("high"),
        true,
        false,
    );

    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqual(model_provider.ProviderId.codex, app.last_preference_provider.?);
    try std.testing.expectEqualStrings(
        "anthropic/claude-opus-4.7",
        app.last_preference_model.items,
    );
    try std.testing.expectEqual(
        types.ReasoningEffort.literal("high"),
        app.last_preference_effort.?,
    );
    try std.testing.expectEqual(true, app.last_preference_fast_mode.?);
}

test "session_commands user save notice uses one post-commit load after legacy cleanup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const fixture = try std.testing.allocator.print(
        "{{\"model\":\"user/old\",\"workspaces\":{{\"{s}\":{{\"model\":\"legacy/local\"}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);
    try writeFixtureFile(tmp.dir, "workspace/.fx.json", "{\"model\":\"project/model\"}\n");

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    var app = try FakeApp.init(std.testing.allocator, workspace_root, "old/runtime");
    defer app.deinit();
    app.fail_fetch = true;

    try Commands(FakeApp).handleModel(&app, (&app).agent(), "user/new");

    try std.testing.expectEqual(@as(usize, 1), app.post_commit_resolution_count);
    try expectTranscriptContains(&app, "» model: saved to global settings (scope=global)");
    try std.testing.expect(std.mem.find(u8, app.text(), "model=project") == null);
    try expectTranscriptContains(&app, "normalized 1 legacy value across 1 workspace");
    try expectTranscriptContains(&app, "settings.json.preference-migration.model.");
}

test "session_commands durable user save survives post-commit resolver failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const fixture = try std.testing.allocator.print(
        "{{\"workspaces\":{{\"{s}\":{{\"model\":\"legacy/local\"}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.fx/settings.json", fixture);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    var app = try FakeApp.init(std.testing.allocator, workspace_root, "old/runtime");
    defer app.deinit();
    app.fail_fetch = true;
    app.post_commit_resolution_error = error.InjectedPostCommitResolutionFailure;

    try Commands(FakeApp).handleModel(&app, (&app).agent(), "user/new");

    try std.testing.expectEqual(@as(usize, 1), app.post_commit_resolution_count);
    try expectTranscriptContains(&app, "! model: saved to global settings (scope=global)");
    try expectTranscriptContains(&app, "next-startup source unknown");
    try expectTranscriptContains(&app, "normalized 1 legacy value across 1 workspace");
    try expectTranscriptContains(&app, "settings.json.preference-migration.model.");

    var settings = try config_runtime.loadMergedSettings(
        std.testing.allocator,
        workspace_root,
    );
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("user/new", settings.models.get(.gateway).?);
}

test "session_commands durable user save survives post-commit resolver diagnostic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    var app = try FakeApp.init(std.testing.allocator, workspace_root, "old/runtime");
    defer app.deinit();
    app.fail_fetch = true;
    app.post_commit_resolution_diagnostic = .durable_path_unsafe;

    try Commands(FakeApp).handleModel(&app, (&app).agent(), "user/new");

    try std.testing.expectEqual(@as(usize, 1), app.post_commit_resolution_count);
    try expectTranscriptContains(&app, "! model: saved to global settings (scope=global)");
    try expectTranscriptContains(&app, "next-startup source unknown (DurablePathUnsafe)");
}

test "session_commands allowlist refuses the removed user and local words with a usage line" {
    const home = try SessionCommandTestHome.install(std.testing.allocator, null);
    defer home.deinit();
    var app = try FakeApp.init(std.testing.allocator, "/tmp/workspace", "model");
    defer app.deinit();

    for ([_][]const u8{
        "user add command \"git status *\"",
        "local add command \"git status *\"",
        "user",
        "local remove command \"git status *\"",
    }) |rest| {
        app.clearTranscript();
        try Commands(FakeApp).handleAllowlist(&app, (&app).agent(), rest);
        try expectTranscriptContains(&app, "usage: /allowlist [view [effective|workspace|global]|[workspace|global] add|remove|reset ...]");
        try std.testing.expectEqual(types.NoticeTone.@"error", app.last_tone.?);
    }
}

test "session_commands allowlist failures retain explicit scope and error" {
    const home = try SessionCommandTestHome.install(std.testing.allocator, null);
    defer home.deinit();
    var app = try FakeApp.init(std.testing.allocator, "/tmp/workspace", "model");
    defer app.deinit();

    try Commands(FakeApp).handleAllowlist(
        &app,
        (&app).agent(),
        "global add command \"git status *\"",
    );

    try expectTranscriptContains(
        &app,
        "✗ allowlist: failed to add rule to settings (scope=global, error=HomeNotSet)",
    );
    try std.testing.expectEqual(types.NoticeTone.@"error", app.last_tone.?);
}

test "session_commands allowlist durable save survives post-commit resolver diagnostic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    var app = try FakeApp.init(std.testing.allocator, workspace_root, "model");
    defer app.deinit();
    app.post_commit_resolution_diagnostic = .durable_path_unsafe;

    try Commands(FakeApp).handleAllowlist(
        &app,
        (&app).agent(),
        "global add command \"git status *\"",
    );

    try expectTranscriptContains(&app, "! allowlist: added command");
    try expectTranscriptContains(&app, "(scope=global)");
    try expectTranscriptContains(
        &app,
        "saved but effective source unknown and runtime reload failed (DurablePathUnsafe)",
    );
    try std.testing.expectEqual(types.NoticeTone.warning, app.last_tone.?);
}

test "session_commands runtime-first model keeps runtime state when both durable targets fail" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "old/model");
    defer app.deinit();
    app.fail_fetch = true;
    app.preference_settings_error = error.SettingsWriteFailed;
    app.preference_session_error = error.SessionPersistenceDegraded;

    try Commands(FakeApp).handleModel(&app, (&app).agent(), "new/model");

    try std.testing.expectEqualStrings("new/model", app.selected_model.items);
    try std.testing.expectEqualStrings("new/model", app.agent().worker.synced_model.?);
    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try expectTranscriptContains(
        &app,
        "✗ model: active for this process but not saved to global settings",
    );
    try expectTranscriptContains(
        &app,
        "✗ model: failed to persist current session",
    );
}

test "session_commands report indeterminate settings and session failures independently" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "old/model");
    defer app.deinit();
    app.fail_fetch = true;
    app.preference_settings_error = error.SettingsCommitIndeterminate;
    app.preference_session_error = error.SessionPersistenceDegraded;
    const recovery_paths = try alloc.alloc([]const u8, 1);
    recovery_paths[0] = try alloc.dupe(u8, "/tmp/settings.json.preference-migration.model.json");
    app.preference_failure_cleanup = .{
        .fields_removed = 1,
        .workspaces_changed = 1,
        .recovery_paths = recovery_paths,
    };

    try Commands(FakeApp).handleModel(&app, (&app).agent(), "new/model");

    try expectTranscriptContains(&app, "global settings persistence uncertain");
    try expectTranscriptContains(&app, "normalized 1 legacy value across 1 workspace");
    try expectTranscriptContains(&app, "recovery=/tmp/settings.json.preference-migration.model.json");
    try expectTranscriptContains(&app, "✗ model: failed to persist current session");
}

test "session_commands no-op model still attempts its durable targets" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc, "/tmp/workspace", "same/model");
    defer app.deinit();
    app.fail_fetch = true;

    try Commands(FakeApp).handleModel(&app, (&app).agent(), "same/model");

    try std.testing.expectEqual(@as(usize, 1), app.preference_commit_count);
    try std.testing.expectEqualStrings(
        "same/model",
        app.last_preference_model.items,
    );
}

test "session_commands model controls remain catalog validated and clear unsupported fast state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try SessionCommandTestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    var app = try FakeApp.init(std.testing.allocator, workspace_root, "anthropic/claude-opus-4.6");
    defer app.deinit();
    app.fast_mode = true;
    app.agent().worker.synced_fast_mode = true;

    try Commands(FakeApp).selectModelFromPicker(&app, (&app).agent(), "openai/gpt-4o", types.ReasoningEffort.literal("low"), false, false);

    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.fast_sync_count);
    try std.testing.expectEqual(@as(?bool, false), app.agent().worker.synced_fast_mode);
    const unsupported_options = model_capabilities.resolveProviderOptionsForCapabilities(
        app.resolvedModelCapabilities(app.selected_model.items),
        app.agent().effort,
        app.agent().worker.synced_fast_mode.?,
    );
    try std.testing.expect(unsupported_options.reasoning == null);
    try std.testing.expect(!unsupported_options.fast);

    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    app.gateway_metadata_model = "anthropic/claude-opus-4.6";
    app.gateway_metadata = .{
        .reasoning_efforts = .fromSlice(&efforts),
        .supports_fast_mode = true,
    };

    try Commands(FakeApp).selectModelFromPicker(&app, (&app).agent(), "anthropic/claude-opus-4.6", types.ReasoningEffort.literal("high"), true, false);

    try std.testing.expectEqual(@as(?bool, true), app.agent().worker.synced_fast_mode);
    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.fast_sync_count);
    const supported_options = model_capabilities.resolveProviderOptionsForCapabilities(
        app.resolvedModelCapabilities(app.selected_model.items),
        app.agent().effort,
        app.agent().worker.synced_fast_mode.?,
    );
    try std.testing.expectEqualStrings("high", supported_options.reasoning.?.label());
    try std.testing.expect(supported_options.fast);
}

test "session_commands startsWithWord matches word boundary" {
    try std.testing.expect(startsWithWord("add bash gh", "add"));
    try std.testing.expect(startsWithWord("remove bash gh", "remove"));
    try std.testing.expect(startsWithWord("add\tbash", "add"));
    try std.testing.expect(!startsWithWord("addition", "add"));
    try std.testing.expect(!startsWithWord("ad", "add"));
    try std.testing.expect(startsWithWord("add", "add"));
    try std.testing.expect(startsWithWord("Add bash", "add"));
}

/// Just what dropping a waiting `/model <name>` reads: the agent on screen.
const HeldQueryFakeApp = struct {
    main_agent: agents.Agent = .{},
    drops: usize = 0,

    pub fn agent(self: *HeldQueryFakeApp) *agents.Agent {
        return &self.main_agent;
    }

    pub fn dropHeldModelQuery(self: *HeldQueryFakeApp, reason: []const u8) void {
        std.debug.assert(std.mem.eql(u8, reason, "model_chosen"));
        self.drops += 1;
    }
};

test "a model choice drops the waiting /model <name> only for the agent on screen" {
    var app = HeldQueryFakeApp{};
    var child: agents.Agent = .{};
    // A subagent's pick from its wait card leaves the screen's waiting name.
    Commands(HeldQueryFakeApp).dropHeldModelQueryFor(&app, &child);
    try std.testing.expectEqual(@as(usize, 0), app.drops);
    Commands(HeldQueryFakeApp).dropHeldModelQueryFor(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 1), app.drops);
}

/// Just what the picker's target needs: the screen's agent and the agent a
/// view opened the picker for.
const ModelTargetFakeApp = struct {
    main_agent: agents.Agent = .{},
    model_choice_target: ?*agents.Agent = null,
};

test "wait card: the picker's target holds while it is open, and the choice clears it" {
    var app = ModelTargetFakeApp{};
    var child: agents.Agent = .{};
    try std.testing.expect(Commands(ModelTargetFakeApp).modelChoiceTarget(&app) == null);
    app.model_choice_target = &child;
    // The picker stays open after its first stage, so its target stays with
    // it: the card waits behind the picker for as long as it shows.
    try std.testing.expect(Commands(ModelTargetFakeApp).modelChoiceTarget(&app).? == &child);
    try std.testing.expect(app.model_choice_target == &child);
    Commands(ModelTargetFakeApp).clearModelChoiceTarget(&app);
    try std.testing.expect(Commands(ModelTargetFakeApp).modelChoiceTarget(&app) == null);
}

/// Just what a fast or ultrafast change reads and writes, with a real worker.
const SpeedChangeFakeApp = struct {
    alloc: std.mem.Allocator,
    shell: struct {
        render_requests: render_request.RenderRequestState = .{},
    } = .{},
    selected_model: std.ArrayList(u8) = .empty,
    fast_mode: bool = false,
    main_agent: agents.Agent = .{},

    pub fn agent(self: *SpeedChangeFakeApp) *agents.Agent {
        return &self.main_agent;
    }

    pub fn writeDomainNotice(_: *SpeedChangeFakeApp, _: types.SemanticNotice, _: bool) !void {}

    // The test neither saves a change nor reports a failure to save one.
    pub fn persistRuntimePreferences(_: *SpeedChangeFakeApp, _: anytype, _: app_session_runtime.SessionPreferencePatch) app_session_runtime.PreferenceCommitResult {
        return .{};
    }

    pub fn loadDetailedSettingsForNotice(_: *SpeedChangeFakeApp) !config_runtime.DetailedSettings {
        return error.TestUnexpectedResult;
    }
};

test "a fast or ultrafast change writes the worker's settings under its lock while its thread reads them" {
    // A worker thread reads its settings under `worker_mutex` while a turn
    // runs; under -Dsanitize-thread a change made without the lock is a
    // reported race.
    const Turns = struct {
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This(), worker: *worker_runtime.WorkerRuntime) void {
            while (!self.stop.load(.acquire)) {
                _ = worker.effectiveAgentTurnSettings();
                worker.settleLaunchEffort(.auto);
            }
        }
    };
    var app = SpeedChangeFakeApp{ .alloc = std.testing.allocator };
    const agent = &app.main_agent;
    var turns: Turns = .{};
    const thread = try std.Thread.spawn(.{}, Turns.run, .{ &turns, &agent.worker });
    defer thread.join();
    defer turns.stop.store(true, .release);

    const C = Commands(SpeedChangeFakeApp);
    for (0..200) |_| {
        try C.applyUltrafastModeFrom(&app, agent, true, .available, false, false);
        const ultrafast = agent.worker.effectiveAgentTurnSettings();
        try std.testing.expect(ultrafast.ultrafast_mode and !ultrafast.fast_mode);
        try C.applyFastModeFrom(&app, agent, true, .available, false, false);
        // Fast mode on turns ultrafast off.
        const fast = agent.worker.effectiveAgentTurnSettings();
        try std.testing.expect(fast.fast_mode and !fast.ultrafast_mode);
    }
}

/// Just what a model change's line needs: the agent on screen, a subagent
/// whose own speed differs from the screen's, and the app's name for it.
const ModelNoticeFakeApp = struct {
    alloc: std.mem.Allocator,
    main_agent: agents.Agent = .{},
    child_agent: agents.Agent = .{},
    fast_mode: bool = false,
    child_fast: bool = true,

    pub fn agent(self: *ModelNoticeFakeApp) *agents.Agent {
        return &self.main_agent;
    }

    pub fn fastModeOf(self: *ModelNoticeFakeApp, who: *const agents.Agent) bool {
        return if (who == &self.main_agent) self.fast_mode else self.child_fast;
    }

    pub fn agentNameOf(self: *ModelNoticeFakeApp, who: *const agents.Agent, _: []u8) []const u8 {
        return if (who == &self.main_agent) "main" else if (who.role == .subagent) "payer" else "fx 2";
    }
};

test "wait card: a model change for a subagent is told in its name and its own speed" {
    const alloc = std.testing.allocator;
    var app = ModelNoticeFakeApp{ .alloc = alloc };
    app.child_agent.role = .subagent;
    const model = "openai/gpt-5-mini";

    // The subagent's choice is not the screen's: the line names it, and the
    // speed is the subagent's, not the screen's.
    const line = try Commands(ModelNoticeFakeApp).modelChangeLine(&app, &app.child_agent, model, model_capabilities.resolveForApp(ModelNoticeFakeApp, &app, model), false, false);
    defer alloc.free(line);
    try std.testing.expectEqualStrings("payer continues with openai/gpt-5-mini (effort: default, speed: fast)", line);

    // The screen's own notice keeps its wording and its speed.
    app.fast_mode = true;
    const screen_line = try Commands(ModelNoticeFakeApp).modelChangeLine(&app, &app.main_agent, model, model_capabilities.resolveForApp(ModelNoticeFakeApp, &app, model), false, false);
    defer alloc.free(screen_line);
    try std.testing.expectEqualStrings("Switched to openai/gpt-5-mini (effort: default, speed: fast)", screen_line);

    app.main_agent.stream.active = true;
    const resuming_line = try Commands(ModelNoticeFakeApp).modelChangeLine(&app, &app.main_agent, model, model_capabilities.resolveForApp(ModelNoticeFakeApp, &app, model), false, true);
    defer alloc.free(resuming_line);
    try std.testing.expectEqualStrings("Continuing with openai/gpt-5-mini (effort: default, speed: fast)", resuming_line);
}

test "continueMissingModelWait reads queuedPromptCredential when current gatewayTeam is null for a refresh-due login" {
    const FakeCred = struct {
        source: types.CredentialSource,
        account: ?[]const u8,
        gateway_team: ?[]const u8,
    };
    const FakeAuth = struct {
        queued: ?FakeCred,
        pub fn queuedPromptCredential(self: *const @This()) ?FakeCred {
            return self.queued;
        }
        pub fn gatewayTeam(_: *const @This()) ?[]const u8 {
            return null;
        }
        pub fn accountId(_: *const @This()) ?[]const u8 {
            return null;
        }
    };
    const FakeCache = struct {
        pub fn metadataForModel(_: *@This(), id: []const u8) ?model_capabilities.GatewayMetadata {
            return if (std.mem.eql(u8, id, "beta-provider/model-beta")) .{} else null;
        }
    };
    const FakeSelection = struct {
        pub fn selection(_: *const @This()) struct { provider: model_provider.ProviderId } {
            return .{ .provider = .gateway };
        }
    };
    const DueLoginApp = struct {
        alloc: std.mem.Allocator,
        main_agent: agents.Agent = .{},
        auth: FakeAuth,
        model_cache: FakeCache = .{},
        provider_selection: FakeSelection = .{},
        pub fn agent(self: *@This()) *agents.Agent {
            return &self.main_agent;
        }
    };
    var app = DueLoginApp{
        .alloc = std.testing.allocator,
        .auth = .{ .queued = .{ .source = .fx_login, .account = "acct_x1", .gateway_team = "team_a" } },
    };
    app.main_agent.worker.active_turn_id = 11;
    const gen = app.main_agent.worker.beginMissingModelWait(.{
        .turn_id = 11,
        .provider = .gateway,
        .credential_source = .fx_login,
        .model = "alpha-provider/model-alpha",
        .account_id = "acct_x1",
        .gateway_team = "team_a",
    });
    try std.testing.expect(gen > 0);
    // Refresh-due login still resumes when queuedPromptCredential reports matching authority.
    try std.testing.expect(try Commands(DueLoginApp).continueMissingModelWait(&app, &app.main_agent, "beta-provider/model-beta", gen));
    try std.testing.expect(app.main_agent.worker.missingModelPickPending());

    // Null queuedPromptCredential (e.g. non-refreshable expired or signed out) fails closed.
    app.main_agent.worker.clearMissingModelWait(gen);
    app.auth.queued = null;
    const gen2 = app.main_agent.worker.beginMissingModelWait(.{
        .turn_id = 11,
        .provider = .gateway,
        .credential_source = .fx_login,
        .model = "alpha-provider/model-alpha",
        .account_id = "acct_x1",
        .gateway_team = "team_a",
    });
    try std.testing.expect(!try Commands(DueLoginApp).continueMissingModelWait(&app, &app.main_agent, "beta-provider/model-beta", gen2));
    try std.testing.expect(!app.main_agent.worker.missingModelPickPending());
}

test "a model change for another instance names it and says it switched, or that its next turn will use the model" {
    const alloc = std.testing.allocator;
    var app = ModelNoticeFakeApp{ .alloc = alloc };
    const model = "openai/gpt-5-mini";
    const C = Commands(ModelNoticeFakeApp);

    // An instance's request ended, so it does not continue: it switched.
    const idle_line = try C.modelChangeLine(&app, &app.child_agent, model, model_capabilities.resolveForApp(ModelNoticeFakeApp, &app, model), false, false);
    defer alloc.free(idle_line);
    try std.testing.expectEqualStrings("fx 2 switched to openai/gpt-5-mini (effort: default, speed: fast)", idle_line);

    app.child_agent.stream.active = true;
    const running_line = try C.modelChangeLine(&app, &app.child_agent, model, model_capabilities.resolveForApp(ModelNoticeFakeApp, &app, model), false, false);
    defer alloc.free(running_line);
    try std.testing.expectEqualStrings("fx 2's next turn will use openai/gpt-5-mini (effort: default, speed: fast)", running_line);
}

test "a model change's line draws escapes in the model id and the subagent's name as text" {
    const alloc = std.testing.allocator;
    const HostileApp = struct {
        alloc: std.mem.Allocator,
        main_agent: agents.Agent = .{},
        child_agent: agents.Agent = .{},

        pub fn agent(self: *@This()) *agents.Agent {
            return &self.main_agent;
        }

        pub fn fastModeOf(_: *@This(), _: *const agents.Agent) bool {
            return false;
        }

        pub fn agentNameOf(_: *@This(), _: *const agents.Agent, _: []u8) []const u8 {
            return "pay\x1b[2Jer";
        }
    };
    var app = HostileApp{ .alloc = alloc };
    app.child_agent.role = .subagent;
    const model = "acme/\x1b[31mred\x1b]0;owned\x07";

    const screen_line = try Commands(HostileApp).modelChangeLine(&app, &app.main_agent, model, model_capabilities.resolveForApp(HostileApp, &app, model), false, false);
    defer alloc.free(screen_line);
    try std.testing.expectEqualStrings("Switched to acme/\\x1b[31mred\\x1b]0;owned\\x07 (effort: default, speed: normal)", screen_line);

    const child_line = try Commands(HostileApp).modelChangeLine(&app, &app.child_agent, model, model_capabilities.resolveForApp(HostileApp, &app, model), false, false);
    defer alloc.free(child_line);
    try std.testing.expectEqualStrings("pay\\x1b[2Jer continues with acme/\\x1b[31mred\\x1b]0;owned\\x07 (effort: default, speed: normal)", child_line);
}

test "a model choice for another instance or a subagent leaves the first instance's start model to the Token Pass check" {
    const SettleFakeApp = struct {
        main_agent: agents.Agent = .{},
        token_pass_check: @import("../gateway/token_pass_check.zig").State = .{},
    };
    var app: SettleFakeApp = .{};
    defer app.token_pass_check.deinit();
    var other: agents.Agent = .{};

    Commands(SettleFakeApp).settleStartModel(&app, &other);
    try std.testing.expect(!app.token_pass_check.start_settled);
    Commands(SettleFakeApp).settleStartModel(&app, &app.main_agent);
    try std.testing.expect(app.token_pass_check.start_settled);
}

test "cache warming stop: session commands invalidate warming only on actual change" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(ws);
    var app = try FakeApp.init(alloc, ws, "anthropic/claude-opus-5.5");
    defer app.deinit();
    const C = Commands(FakeApp);
    const agent = &app.main_agent;

    try C.applyResolvedModel(&app, agent, "anthropic/claude-opus-5.5");
    try std.testing.expectEqual(@as(usize, 0), agent.session.warming_invalidations);
    try C.applyResolvedModel(&app, agent, "anthropic/claude-sonnet-5.5");
    try std.testing.expectEqual(@as(usize, 1), agent.session.warming_invalidations);

    try C.applyEffort(&app, agent, .auto, .none, false);
    try std.testing.expectEqual(@as(usize, 1), agent.session.warming_invalidations);
    try C.applyEffort(&app, agent, .literal("high"), .none, false);
    try std.testing.expectEqual(@as(usize, 2), agent.session.warming_invalidations);

    try C.changeFastModeFrom(&app, agent, false, .available, false, false);
    try std.testing.expectEqual(@as(usize, 2), agent.session.warming_invalidations);
    try C.changeFastModeFrom(&app, agent, true, .available, false, false);
    try std.testing.expectEqual(@as(usize, 3), agent.session.warming_invalidations);
    try C.changeFastModeFrom(&app, agent, false, .available, false, false);
    try std.testing.expectEqual(@as(usize, 4), agent.session.warming_invalidations);

    try C.applyUltrafastModeFrom(&app, agent, false, .available, false, false);
    try std.testing.expectEqual(@as(usize, 4), agent.session.warming_invalidations);
    try C.applyUltrafastModeFrom(&app, agent, true, .available, false, false);
    try std.testing.expectEqual(@as(usize, 5), agent.session.warming_invalidations);
    try C.applyUltrafastModeFrom(&app, agent, false, .available, false, false);
    try std.testing.expectEqual(@as(usize, 6), agent.session.warming_invalidations);

    // Same-model picker follow-up: unchanged model does not bump, effort/fast do.
    try C.applyResolvedModel(&app, agent, "anthropic/claude-sonnet-5.5");
    try C.applyEffort(&app, agent, .literal("low"), .none, false);
    try C.changeFastModeFrom(&app, agent, true, .available, false, false);
    try std.testing.expectEqual(@as(usize, 8), agent.session.warming_invalidations);

    // Turning ultrafast on clears fast with a single invalidation.
    try C.applyUltrafastModeFrom(&app, agent, true, .available, false, false);
    try std.testing.expectEqual(@as(usize, 9), agent.session.warming_invalidations);
    try std.testing.expect(!app.fast_mode);

    // adoptStartModel ultrafast branch invalidates when changing ultrafast off.
    try C.adoptStartModel(&app, agent, "anthropic/claude-sonnet-5.5", .{ .fast_mode = false, .ultrafast_mode = false });
    try std.testing.expectEqual(@as(usize, 10), agent.session.warming_invalidations);
    try std.testing.expectEqual(@as(usize, 0), agent.session.warming_cancels);
}

const allowlist_view_forms = [_][]const u8{
    "",
    "view",
    "view effective",
    "view workspace",
    "view global",
};

const AllowlistTestFixture = struct {
    tmp: std.testing.TmpDir,
    home_root: []u8,
    workspace_root: []u8,
    env: *SessionCommandTestHome,
    app: FakeApp,

    fn init(alloc: std.mem.Allocator) !AllowlistTestFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = io_mod.getIo();
        try tmp.dir.createDirPath(io, "home/.fx");
        try tmp.dir.createDirPath(io, "workspace");
        try tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o700), .{});

        const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home_root);
        const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace_root);
        const env = try SessionCommandTestHome.install(alloc, home_root);
        errdefer env.deinit();
        var app = try FakeApp.init(alloc, workspace_root, "anthropic/claude-opus-4.6");
        errdefer app.deinit();

        var baseline = [_]types.PermissionRule{
            .{ .permission = @constCast("edit"), .pattern = @constCast("*"), .action = .deny },
            .{ .permission = @constCast("bash"), .pattern = @constCast("echo ok"), .action = .allow },
        };
        app.permission_engine.replaceRules(alloc, try types.dupePermissionRuleSet(alloc, .{ .rules = &baseline }));

        return .{
            .tmp = tmp,
            .home_root = home_root,
            .workspace_root = workspace_root,
            .env = env,
            .app = app,
        };
    }

    fn deinit(self: *AllowlistTestFixture, alloc: std.mem.Allocator) void {
        const io = io_mod.getIo();
        self.tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o700), .{}) catch {};
        self.tmp.dir.setFilePermissions(io, "home/.fx/settings.json", .fromMode(0o600), .{}) catch {};
        self.app.deinit();
        self.env.deinit();
        alloc.free(self.workspace_root);
        alloc.free(self.home_root);
        self.tmp.cleanup();
    }

    fn writeSettings(self: *AllowlistTestFixture, bytes: []const u8) !void {
        const io = io_mod.getIo();
        try self.tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o700), .{});
        self.tmp.dir.setFilePermissions(io, "home/.fx/settings.json", .fromMode(0o600), .{}) catch {};
        try writeFixtureFile(self.tmp.dir, "home/.fx/settings.json", bytes);
        try self.tmp.dir.setFilePermissions(io, "home/.fx/settings.json", .fromMode(0o600), .{});
    }
};

fn expectBaselineRules(app: *const FakeApp) !void {
    try std.testing.expectEqual(@as(usize, 2), app.permission_engine.rules.rules.len);
    try expectRule(app.permission_engine.rules.rules[0], "edit", "*", .deny);
    try expectRule(app.permission_engine.rules.rules[1], "bash", "echo ok", .allow);
}

fn expectAllowlistErrorNotice(app: *const FakeApp, file_label: []const u8, reason: []const u8) !void {
    const error_words = @import("../shared/error_words.zig");
    try std.testing.expectEqual(@as(?types.NoticeTone, .@"error"), app.last_tone);
    const rendered = std.mem.trimEnd(u8, app.text(), "\n");
    const prefix = "✗ allowlist: ";
    try std.testing.expect(std.mem.startsWith(u8, rendered, prefix));
    const body = rendered[prefix.len..];
    try std.testing.expect(std.mem.startsWith(u8, body, file_label));
    try std.testing.expect(std.mem.find(u8, body, reason) != null);
    try std.testing.expect(std.mem.find(u8, body, "(none)") == null);
    try error_words.expectNoErrorName(body);
}

fn paddedSettingsAlloc(alloc: std.mem.Allocator, prefix_json: []const u8, total_bytes: usize) ![]u8 {
    try std.testing.expect(total_bytes > prefix_json.len);
    const buf = try alloc.alloc(u8, total_bytes);
    @memcpy(buf[0..prefix_json.len], prefix_json);
    @memset(buf[prefix_json.len .. total_bytes - 1], ' ');
    buf[total_bytes - 1] = '\n';
    return buf;
}

test "allowlist view rejects unreadable, invalid, and oversized settings without mutating rules" {
    const alloc = std.testing.allocator;
    var fx = try AllowlistTestFixture.init(alloc);
    defer fx.deinit(alloc);

    const exact_limit = try paddedSettingsAlloc(alloc, "{\"permission\":{\"bash\":{\"echo ok\":\"allow\"}}}", config_runtime.max_settings_bytes);
    defer alloc.free(exact_limit);
    try fx.writeSettings(exact_limit);
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view");
    try std.testing.expectEqual(@as(?types.NoticeTone, .neutral), fx.app.last_tone);
    try expectTranscriptContains(&fx.app, "» allowlist: effective persistent allow rules:");
    try expectTranscriptContains(&fx.app, "echo ok");
    try expectBaselineRules(&fx.app);

    const over_limit = try paddedSettingsAlloc(alloc, "{\"permission\":{}}", config_runtime.max_settings_bytes + 1);
    defer alloc.free(over_limit);
    try fx.writeSettings(over_limit);
    for (allowlist_view_forms) |form| {
        fx.app.clearTranscript();
        try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), form);
        try expectAllowlistErrorNotice(&fx.app, "~/.fx/settings.json", "too large");
        try expectBaselineRules(&fx.app);
    }

    const cases = [_]struct { payload: []const u8, reason: []const u8 }{
        .{ .payload = "{\"permission\":{\"edit\":\"deny\"", .reason = "can't read it as settings" },
        .{ .payload = "[]", .reason = "can't read it as settings" },
        .{ .payload = "{\"permission\":123}", .reason = "can't read it as settings" },
        .{ .payload = "{\"provider\":123}", .reason = "can't read it as settings" },
        .{ .payload = "{\"models\":\"bad\"}", .reason = "can't read it as settings" },
        .{ .payload = "{\"provider\":\"no-such-provider\"}", .reason = "can't read it as settings" },
        .{ .payload = "{\"model\":\"\"}", .reason = "not a model id" },
    };
    for (cases) |case| {
        try fx.writeSettings(case.payload);
        fx.app.clearTranscript();
        try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view");
        try expectAllowlistErrorNotice(&fx.app, "~/.fx/settings.json", case.reason);
        try expectBaselineRules(&fx.app);
    }
}

test "allowlist view rejects unreadable file permissions without mutating rules" {
    const testing_permissions = @import("testing_permissions");
    try testing_permissions.skipIfReadPermissionsBypassed();

    const alloc = std.testing.allocator;
    var fx = try AllowlistTestFixture.init(alloc);
    defer fx.deinit(alloc);

    try fx.writeSettings("{\"permission\":{\"bash\":{\"echo ok\":\"allow\"}}}");
    fx.tmp.dir.setFilePermissions(io_mod.getIo(), "home/.fx/settings.json", .fromMode(0o000), .{}) catch return error.SkipZigTest;
    defer fx.tmp.dir.setFilePermissions(io_mod.getIo(), "home/.fx/settings.json", .fromMode(0o600), .{}) catch {};

    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view");
    try expectAllowlistErrorNotice(&fx.app, "~/.fx/settings.json", "can't read it as settings");
    try expectBaselineRules(&fx.app);
}

test "allowlist view rejects broken workspaces entries across all views without falling back" {
    const alloc = std.testing.allocator;
    var fx = try AllowlistTestFixture.init(alloc);
    defer fx.deinit(alloc);

    const bad_root = "{\"permission\":{\"bash\":{\"echo global\":\"allow\"}},\"workspaces\":\"bad\"}";
    const bad_entry = try alloc.print(
        "{{\"permission\":{{\"bash\":{{\"echo global\":\"allow\"}}}},\"workspaces\":{{\"{s}\":\"bad\"}}}}",
        .{fx.workspace_root},
    );
    defer alloc.free(bad_entry);
    const bad_field = try alloc.print(
        "{{\"permission\":{{\"bash\":{{\"echo global\":\"allow\"}}}},\"workspaces\":{{\"{s}\":{{\"max_agent_steps\":\"bad\"}}}}}}",
        .{fx.workspace_root},
    );
    defer alloc.free(bad_field);

    for ([_][]const u8{ bad_root, bad_entry, bad_field }) |payload| {
        try fx.writeSettings(payload);
        for (allowlist_view_forms) |form| {
            fx.app.clearTranscript();
            try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), form);
            try expectAllowlistErrorNotice(&fx.app, "~/.fx/settings.json", "can't read it as settings");
            try std.testing.expect(std.mem.find(u8, fx.app.text(), "echo global") == null);
            try expectBaselineRules(&fx.app);
        }
    }
}

test "allowlist view ignores symlink project file and uses FX_HOME label" {
    const alloc = std.testing.allocator;
    var fx = try AllowlistTestFixture.init(alloc);
    defer fx.deinit(alloc);

    try fx.writeSettings("{\"permission\":{\"edit\":\"deny\",\"bash\":{\"echo ok\":\"allow\"}}}");
    fx.tmp.dir.symLink(io_mod.getIo(), "../home/.fx/settings.json", "workspace/.fx.json", .{}) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view");
    try std.testing.expectEqual(@as(?types.NoticeTone, .neutral), fx.app.last_tone);
    try expectTranscriptContains(&fx.app, "echo ok");
    try std.testing.expect(std.mem.find(u8, fx.app.text(), allowlist_drift_notice) == null);
    try expectBaselineRules(&fx.app);

    try fx.tmp.dir.createDirPath(io_mod.getIo(), "custom-profile");
    try fx.tmp.dir.setFilePermissions(io_mod.getIo(), "custom-profile", .fromMode(0o700), .{});
    const custom_dir = try io_mod.dirRealpathAlloc(alloc, fx.tmp.dir, "custom-profile");
    defer alloc.free(custom_dir);
    try writeFixtureFile(fx.tmp.dir, "custom-profile/settings.json", "{broken");
    try fx.tmp.dir.setFilePermissions(io_mod.getIo(), "custom-profile/settings.json", .fromMode(0o600), .{});

    try profile_paths.useFxHome(custom_dir, fx.home_root);
    defer profile_paths.resetFxHomeForTest();
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view");
    try expectAllowlistErrorNotice(&fx.app, "$FX_HOME/settings.json", "can't read it as settings");
    try expectBaselineRules(&fx.app);
}

test "allowlist view refuses loose permissions without stripping write bits" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fx = try AllowlistTestFixture.init(alloc);
    defer fx.deinit(alloc);

    try fx.writeSettings("{\"permission\":{\"bash\":{\"echo loose\":\"allow\"}}}");
    try fx.tmp.dir.setFilePermissions(io, "home/.fx/settings.json", .fromMode(0o664), .{});
    const file_mode_before = (try fx.tmp.dir.statFile(io, "home/.fx/settings.json", .{})).permissions.toMode() & 0o777;
    if (file_mode_before & 0o022 == 0) return error.SkipZigTest;

    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view");
    try expectAllowlistErrorNotice(&fx.app, "~/.fx/settings.json", "other users can change it or its folder; restart fx to repair it");
    try std.testing.expect(std.mem.find(u8, fx.app.text(), "file system") == null);
    const file_mode_after = (try fx.tmp.dir.statFile(io, "home/.fx/settings.json", .{})).permissions.toMode() & 0o777;
    try std.testing.expectEqual(file_mode_before, file_mode_after);
    try expectBaselineRules(&fx.app);

    try fx.tmp.dir.setFilePermissions(io, "home/.fx/settings.json", .fromMode(0o600), .{});
    try fx.tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o775), .{});
    const dir_mode_before = (try fx.tmp.dir.statFile(io, "home/.fx", .{})).permissions.toMode() & 0o777;
    if (dir_mode_before & 0o022 == 0) return error.SkipZigTest;

    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view");
    try expectAllowlistErrorNotice(&fx.app, "~/.fx/settings.json", "other users can change it or its folder; restart fx to repair it");
    try std.testing.expect(std.mem.find(u8, fx.app.text(), "file system") == null);
    const dir_mode_after = (try fx.tmp.dir.statFile(io, "home/.fx", .{})).permissions.toMode() & 0o777;
    try std.testing.expectEqual(dir_mode_before, dir_mode_after);
    try expectBaselineRules(&fx.app);
}

test "allowlist status render distinguishes unsupported file system permissions and honors FX_HOME" {
    const alloc = std.testing.allocator;
    const unsupported: config_runtime.ProfilePermissionLoad = .{ .rejected = .private_state_permissions_unsupported };
    const writable: config_runtime.ProfilePermissionLoad = .writable_by_others;

    for ([_]AllowlistView{ .effective, .local, .user }) |view| {
        const notice = try renderAllowlistStatus(alloc, view, &unsupported, false);
        defer alloc.free(notice.body);
        try std.testing.expectEqual(types.NoticeTone.@"error", notice.tone);
        try std.testing.expectEqualStrings(
            "~/.fx/settings.json is ignored: fx can't keep it private to you on this file system",
            notice.body,
        );
    }

    try profile_paths.useFxHome("/Users/example/custom-fx", "/Users/example");
    defer profile_paths.resetFxHomeForTest();
    for ([_]AllowlistView{ .effective, .local, .user }) |view| {
        const notice = try renderAllowlistStatus(alloc, view, &unsupported, false);
        defer alloc.free(notice.body);
        try std.testing.expectEqual(types.NoticeTone.@"error", notice.tone);
        try std.testing.expectEqualStrings(
            "$FX_HOME/settings.json is ignored: fx can't keep it private to you on this file system",
            notice.body,
        );

        const loose_notice = try renderAllowlistStatus(alloc, view, &writable, false);
        defer alloc.free(loose_notice.body);
        try std.testing.expectEqual(types.NoticeTone.@"error", loose_notice.tone);
        try std.testing.expectEqualStrings(
            "$FX_HOME/settings.json is ignored: other users can change it or its folder; restart fx to repair it",
            loose_notice.body,
        );
    }
}

test "allowlist view emits drift line only when saved effective rules differ" {
    const alloc = std.testing.allocator;
    var fx = try AllowlistTestFixture.init(alloc);
    defer fx.deinit(alloc);

    const matching = "{\"permission\":{\"edit\":\"deny\",\"bash\":{\"echo ok\":\"allow\"}}}";
    try fx.writeSettings(matching);
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "");
    try std.testing.expect(std.mem.find(u8, fx.app.text(), allowlist_drift_notice) == null);
    try expectBaselineRules(&fx.app);

    const drifted = [_][]const u8{
        "{\"permission\":{\"edit\":\"deny\",\"bash\":{\"echo ok\":\"allow\",\"echo new\":\"allow\"}}}",
        "{\"permission\":{\"edit\":\"deny\",\"bash\":{\"echo ok\":\"allow\",\"rm *\":\"deny\"}}}",
        "{\"permission\":{\"edit\":\"deny\",\"bash\":{\"echo ok\":\"allow\",\"ls\":\"ask\"}}}",
        "{\"permission\":{\"bash\":{\"echo ok\":\"allow\"},\"edit\":\"deny\"}}",
    };
    for (drifted) |payload| {
        try fx.writeSettings(payload);
        fx.app.clearTranscript();
        try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view effective");
        try std.testing.expectEqual(@as(?types.NoticeTone, .neutral), fx.app.last_tone);
        try expectTranscriptContains(&fx.app, allowlist_drift_notice);
        try expectBaselineRules(&fx.app);
    }

    try fx.tmp.dir.deleteFile(io_mod.getIo(), "home/.fx/settings.json");
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view");
    try expectTranscriptContains(&fx.app, "(none)");
    try expectTranscriptContains(&fx.app, allowlist_drift_notice);
    try expectBaselineRules(&fx.app);

    try fx.writeSettings("{broken");
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view");
    try expectAllowlistErrorNotice(&fx.app, "~/.fx/settings.json", "can't read it as settings");

    try fx.writeSettings(drifted[0]);
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view");
    try expectTranscriptContains(&fx.app, allowlist_drift_notice);

    try fx.writeSettings(matching);
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view");
    try std.testing.expect(std.mem.find(u8, fx.app.text(), allowlist_drift_notice) == null);
    try expectBaselineRules(&fx.app);
}

test "allowlist view preserves unchanged reset and duplicate add without reloading" {
    const alloc = std.testing.allocator;
    var fx = try AllowlistTestFixture.init(alloc);
    defer fx.deinit(alloc);

    fx.tmp.dir.deleteFile(io_mod.getIo(), "home/.fx/settings.json") catch {};
    fx.app.post_commit_resolution_count = 0;
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "reset all");
    try std.testing.expectEqual(@as(usize, 0), fx.app.post_commit_resolution_count);
    try std.testing.expectEqual(@as(?types.NoticeTone, .neutral), fx.app.last_tone);
    try expectTranscriptContains(&fx.app, "reset all: removed 0 rules (scope=workspace)");
    try std.testing.expect(std.mem.find(u8, fx.app.text(), "saved") == null);
    try expectBaselineRules(&fx.app);

    for ([_][]const u8{
        "{\"permission\":{\"bash\":{\"echo ok\":\"allow\"}}}",
        "{\"skill_match_fuzzy\":true,\"permission\":{\"bash\":{\"echo ok\":\"allow\"}}}",
    }) |payload| {
        try fx.writeSettings(payload);
        fx.app.post_commit_resolution_count = 0;
        fx.app.clearTranscript();
        try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "global add command \"echo ok\"");
        try std.testing.expectEqual(@as(usize, 0), fx.app.post_commit_resolution_count);
        try std.testing.expectEqual(@as(?types.NoticeTone, .neutral), fx.app.last_tone);
        try expectTranscriptContains(&fx.app, "already allowed command: \"echo ok\" (scope=global)");
        try std.testing.expect(std.mem.find(u8, fx.app.text(), "saved") == null);
        try expectBaselineRules(&fx.app);
    }
}

test "allowlist view change leaves settings status error text intact" {
    const alloc = std.testing.allocator;
    var fx = try AllowlistTestFixture.init(alloc);
    defer fx.deinit(alloc);

    try fx.writeSettings("{\"provider\":123}");
    fx.app.clearTranscript();
    try Commands(FakeApp).handleSettings(&fx.app, "");
    try std.testing.expectEqual(@as(?types.NoticeTone, .@"error"), fx.app.last_tone);
    try expectTranscriptContains(&fx.app, "✗ settings: Failed to load settings: InvalidProviderType");
}

const allowlist_view_fuzz_max_bytes = config_runtime.max_settings_bytes + 1;

fn fuzzAllowlistViewSettings(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    const error_words = @import("../shared/error_words.zig");
    const buf = try alloc.alloc(u8, allowlist_view_fuzz_max_bytes);
    defer alloc.free(buf);
    const input = buf[0..smith.slice(buf)];

    var sentinel_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("*"), .action = .deny },
    };
    const sentinel: types.PermissionRuleSet = .{ .rules = &sentinel_rules };
    var active = try types.dupePermissionRuleSet(alloc, sentinel);
    defer active.deinit(alloc);

    var loaded = try config_runtime.parseProfilePermissions(alloc, input, "/workspace", .resolve, null);
    defer loaded.deinit(alloc);
    const has_drift = switch (loaded) {
        .ok => |snap| !snap.effective.eql(active),
        .rejected, .writable_by_others => false,
    };
    for ([_]AllowlistView{ .effective, .local, .user }) |view| {
        const notice = try renderAllowlistStatus(alloc, view, &loaded, has_drift);
        defer alloc.free(notice.body);
        switch (loaded) {
            .rejected, .writable_by_others => {
                try std.testing.expectEqual(types.NoticeTone.@"error", notice.tone);
                try std.testing.expect(std.mem.find(u8, notice.body, "settings.json") != null);
                try std.testing.expect(std.mem.find(u8, notice.body, "(none)") == null);
                try error_words.expectNoErrorName(notice.body);
            },
            .ok => {
                const ends_with_drift = std.mem.endsWith(u8, notice.body, "\n" ++ allowlist_drift_notice);
                try std.testing.expectEqual(has_drift, ends_with_drift);
            },
        }
    }
    try std.testing.expect(active.eql(sentinel));
}

test "fuzz allowlist view settings" {
    try std.testing.fuzz({}, fuzzAllowlistViewSettings, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{}",
            "{\"permission\":\"allow\"}",
            "{\"permission\":{\"edit\":\"deny\"}}",
            "{broken",
        }) ++ @import("fuzz_corpus").allowlist_view.*),
    });
}

test "every saved input of the allowlist_view fuzz target fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").allowlist_view, allowlist_view_fuzz_max_bytes);
}

test "allowlist keeps global deny and ask rules active and refuses non-allow changes" {
    const alloc = std.testing.allocator;
    var fx = try AllowlistTestFixture.init(alloc);
    defer fx.deinit(alloc);

    try fx.writeSettings(
        "{\"permission\":{\"bash\":{\"git push *\":\"deny\",\"curl *\":\"ask\"},\"edit\":{\".env\":\"deny\"}}}\n",
    );

    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "add command \"git *\"");
    try expectTranscriptContains(&fx.app, "(scope=workspace)");
    try std.testing.expectEqual(
        types.RuleDecision.allow,
        permissions.ruleDecisionForPermissionPattern(fx.app.permission_engine.rules, "bash", "git status", .none),
    );
    try std.testing.expectEqual(
        types.RuleDecision.deny,
        permissions.ruleDecisionForPermissionPattern(fx.app.permission_engine.rules, "bash", "git push origin main", .none),
    );
    try std.testing.expectEqual(
        types.RuleDecision.ask,
        permissions.ruleDecisionForPermissionPattern(fx.app.permission_engine.rules, "bash", "curl https://example.com", .none),
    );

    // No global allow rules exist, so view does not claim global rules are shadowed.
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "view global");
    try std.testing.expect(std.mem.find(u8, fx.app.text(), "shadowed") == null);

    // Removing or overwriting global deny/ask rules leaves them unchanged.
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "global remove command \"git push *\"");
    try expectTranscriptContains(&fx.app, "no matching rule");
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "global remove command \"curl *\"");
    try expectTranscriptContains(&fx.app, "no matching rule");
    fx.app.clearTranscript();
    try Commands(FakeApp).handleAllowlist(&fx.app, fx.app.agent(), "global add command \"git push *\"");
    try std.testing.expectEqual(@as(?types.NoticeTone, .@"error"), fx.app.last_tone);

    // Workspace deny is not weakened by a broader global ask rule.
    const ws_deny_raw = try alloc.print(
        "{{\"permission\":{{\"*\":\"ask\"}},\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":{{\"rm *\":\"deny\"}}}}}}}}}}\n",
        .{fx.workspace_root},
    );
    defer alloc.free(ws_deny_raw);
    var loaded = try config_runtime.parseProfilePermissions(alloc, ws_deny_raw, fx.workspace_root, .resolve, null);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(
        types.RuleDecision.deny,
        permissions.ruleDecisionForPermissionPattern(loaded.ok.effective, "bash", "rm file", .none),
    );
    try std.testing.expectEqual(
        types.RuleDecision.ask,
        permissions.ruleDecisionForPermissionPattern(loaded.ok.effective, "bash", "ls", .none),
    );
}

test "fixed-seed permission evaluation matches stricter of workspace and global restrictions" {
    const alloc = std.testing.allocator;
    const tools = [_][]const u8{ "*", "bash", "edit", "web_fetch", "mcp_files_read" };
    const patterns = [_][]const u8{ "*", "git *", "git push *", "docs/*", "domain:a.example" };
    const actions = [_][]const u8{ "allow", "ask", "deny" };
    const probes = [_]struct { []const u8, []const u8 }{
        .{ "bash", "git status" },
        .{ "bash", "git push main" },
        .{ "edit", "docs/a" },
        .{ "edit", "src/a" },
        .{ "web_fetch", "domain:a.example" },
    };
    const rank = struct {
        fn of(d: types.RuleDecision) u2 {
            return switch (d) {
                .none => 0,
                .allow => 1,
                .ask => 2,
                .deny => 3,
            };
        }
    }.of;
    const writePermJson = struct {
        fn write(w: *std.Io.Writer, only_non_allow: bool, entries: []const [3]usize) !void {
            try w.writeByte('{');
            var first = true;
            for (entries) |e| {
                if (only_non_allow and e[2] == 0) continue;
                if (!first) try w.writeByte(',');
                first = false;
                try w.print("\"{s}\":{{\"{s}\":\"{s}\"}}", .{ tools[e[0]], patterns[e[1]], actions[e[2]] });
            }
            try w.writeByte('}');
        }
    }.write;

    var prng: std.Random.DefaultPrng = .init(0x7A14_0703);
    const rng = prng.random();
    const mcp_names: permissions.McpNames = .{ .alias = "mcp_files_read", .permission = "mcp_files_read" };

    for (0..400) |_| {
        var g_buf: [5][3]usize = undefined;
        var w_buf: [5][3]usize = undefined;
        const g_len = rng.uintLessThan(usize, 6);
        const w_len = rng.uintLessThan(usize, 6);
        var g_used: [5]bool = @splat(false);
        var g_n: usize = 0;
        for (0..g_len) |_| {
            const t = rng.uintLessThan(usize, tools.len);
            if (g_used[t]) continue;
            g_used[t] = true;
            g_buf[g_n] = .{ t, rng.uintLessThan(usize, patterns.len), rng.uintLessThan(usize, actions.len) };
            g_n += 1;
        }
        var w_used: [5]bool = @splat(false);
        var w_n: usize = 0;
        for (0..w_len) |_| {
            const t = rng.uintLessThan(usize, tools.len);
            if (w_used[t]) continue;
            w_used[t] = true;
            w_buf[w_n] = .{ t, rng.uintLessThan(usize, patterns.len), rng.uintLessThan(usize, actions.len) };
            w_n += 1;
        }
        var combined_buf: std.Io.Writer.Allocating = .init(alloc);
        defer combined_buf.deinit();
        try combined_buf.writer.writeAll("{\"permission\":");
        try writePermJson(&combined_buf.writer, false, g_buf[0..g_n]);
        try combined_buf.writer.writeAll(",\"workspaces\":{\"/w\":{\"permission\":");
        try writePermJson(&combined_buf.writer, false, w_buf[0..w_n]);
        try combined_buf.writer.writeAll("}}}");

        var g_only_buf: std.Io.Writer.Allocating = .init(alloc);
        defer g_only_buf.deinit();
        try g_only_buf.writer.writeAll("{\"permission\":");
        try writePermJson(&g_only_buf.writer, true, g_buf[0..g_n]);
        try g_only_buf.writer.writeByte('}');

        var w_only_buf: std.Io.Writer.Allocating = .init(alloc);
        defer w_only_buf.deinit();
        try w_only_buf.writer.writeAll("{\"permission\":");
        try writePermJson(&w_only_buf.writer, false, w_buf[0..w_n]);
        try w_only_buf.writer.writeByte('}');

        var c_res = try config_runtime.parseProfilePermissions(alloc, combined_buf.written(), "/w", .resolve, null);
        defer c_res.deinit(alloc);
        var g_res = try config_runtime.parseProfilePermissions(alloc, g_only_buf.written(), "/w", .resolve, null);
        defer g_res.deinit(alloc);
        var w_res = try config_runtime.parseProfilePermissions(alloc, w_only_buf.written(), "/w", .resolve, null);
        defer w_res.deinit(alloc);

        for (probes) |p| {
            const gd = permissions.ruleDecisionForPermissionPattern(g_res.ok.effective, p[0], p[1], .none);
            const wd = permissions.ruleDecisionForPermissionPattern(w_res.ok.effective, p[0], p[1], .none);
            const expected = if (rank(gd) > rank(wd)) gd else wd;
            try std.testing.expectEqual(expected, permissions.ruleDecisionForPermissionPattern(c_res.ok.effective, p[0], p[1], .none));
        }
        const gm = permissions.mcpRuleDecision(g_res.ok.effective, null, mcp_names);
        const wm = permissions.mcpRuleDecision(w_res.ok.effective, null, mcp_names);
        const expected_m = if (rank(gm) > rank(wm)) gm else wm;
        try std.testing.expectEqual(expected_m, permissions.mcpRuleDecision(c_res.ok.effective, null, mcp_names));
        try std.testing.expectEqual(
            permissions.mcpRulesHide(g_res.ok.effective, mcp_names) or permissions.mcpRulesHide(w_res.ok.effective, mcp_names),
            permissions.mcpRulesHide(c_res.ok.effective, mcp_names),
        );
        try std.testing.expectEqual(
            permissions.rulesHideTool(g_res.ok.effective, "edit_file") or permissions.rulesHideTool(w_res.ok.effective, "edit_file"),
            permissions.rulesHideTool(c_res.ok.effective, "edit_file"),
        );
    }
}
