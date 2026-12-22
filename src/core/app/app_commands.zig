const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const build_options = @import("build_options");
const agents = @import("../agents/agents.zig");
const composer_menu = @import("composer_menu.zig");
const composer_clipboard = @import("composer_clipboard.zig");
const ComposerMenu = composer_menu.ComposerMenu;
const activity_status = @import("../output/activity_status.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_agent_runtime = @import("app_agent_runtime.zig");
const app_hook_gate_runtime = @import("app_hook_gate_runtime.zig");
const app_hook_job_runtime = if (experiment_build.included) @import("app_hook_job_runtime.zig") else struct {};
const app_monitor_runtime = if (experiment_build.included) @import("app_monitor_runtime.zig") else struct {};
const app_trace_job_runtime = @import("app_trace_job_runtime.zig");
const app_host_calls = @import("app_host_calls.zig");
const app_theme_runtime = @import("app_theme_runtime.zig");
const app_skills_install_job_runtime = @import("app_skills_install_job_runtime.zig");
const monitor = if (experiment_build.included) @import("../monitor/monitor.zig") else struct {};
const session_display_metadata = @import("../session/session_display_metadata.zig");
const app_bootstrap_runtime = @import("app_bootstrap_runtime.zig");
const io_mod = @import("../shared/io.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const credentials = @import("../auth/credentials.zig");
const credits_lookup = @import("../gateway/credits_lookup.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const token_pass_runtime = @import("token_pass_runtime.zig");
const update_target = @import("../upgrade/update_target.zig");
const host = @import("../hosts/host.zig");
const change_tracker_mod = @import("../workspace/change_tracker.zig");
const command_router = @import("../slash_commands/command_router.zig");
const shared_theme = @import("../shared/theme.zig");
const themes = @import("../themes/themes.zig");
const copy_targets = @import("copy_targets.zig");
const picker_state = @import("../input/picker_state.zig");
const config_runtime = @import("../config/config_runtime.zig");
const runner = if (experiment_build.included) @import("../runner/runner.zig") else struct {};
const host_target = @import("../hosts/target.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const core_input_runtime = @import("../input/runtime.zig");
const settings_catalog = @import("../config/settings_catalog.zig");
const setting_change = @import("../config/setting_change.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const pasted_blocks = @import("../input/pasted_blocks.zig");
const feedback_runtime = @import("../feedback/runtime.zig");
const output_contracts = @import("../output/output_contracts.zig");
const workspace_commands = @import("../workspace/workspace_commands.zig");
const image_commands = @import("../images/image_commands.zig");
const app_mcp_runtime = @import("app_mcp_runtime.zig");
const app_folder_trust_runtime = @import("app_folder_trust_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const skill_commands = @import("../skills/skill_commands.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const text_utils = @import("../shared/text_utils.zig");
const terminal_env = @import("../shared/terminal_env.zig");
const trace_report = @import("trace_report.zig");
const session_commands = @import("../session/session_commands.zig");
// The on/off helpers the settings menu, the statusline, and the typed commands share
// (setting_change.zig, and app_agent_runtime.zig for holding a setting).
const onOffText = setting_change.onOffText;
const previousOnOff = setting_change.previousOnOff;
const holdOnOffSetting = app_agent_runtime.holdOnOffSetting;
const info_panel = @import("../input/info_panel.zig");
const usage = @import("../../usage/usage.zig");
const usage_host = @import("usage_host.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const ui_render = @import("../../ui/render.zig");
const app_render_runtime = @import("app_render_runtime.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const status_note = @import("../output/status_note.zig");
const test_builtin_skills = if (@import("builtin").is_test)
    @import("../../builtins/skills.zig")
else
    struct {};
const test_mcp_contract = if (@import("builtin").is_test)
    @import("../mcp/mcp_contract.zig")
else
    struct {};
const test_mcp_config = if (@import("builtin").is_test)
    @import("../mcp_host/config.zig")
else
    struct {};
const test_mcp_host = if (@import("builtin").is_test)
    @import("../mcp_host/host.zig")
else
    struct {};
const test_tool_dispatch = if (@import("builtin").is_test)
    @import("../tooling/tool_dispatch.zig")
else
    struct {};

const mcp_unavailable_notice = "MCP servers are unavailable in this host; the embedding app provides MCP tools.";

/// Shows how `/trace` went in the status line, where "Preparing trace…" showed while it ran, so the flow starts
/// and ends in one place.
fn write_trace_notice(app: anytype, tone: types.NoticeTone, body: []const u8) !void {
    try status_note.showOn(app, .{ .topic = "trace", .tone = tone, .body = body });
}

/// Where a finished `/trace` job left the trace, as its notice says it.
fn traceDisposition(outcome: app_trace_job_runtime.Outcome) ?TraceReportDisposition {
    return switch (outcome) {
        .cancelled, .build_failed => null,
        .write_failed => |failed| .{ .unavailable = failed },
        .written => |written| if (written.copied)
            .{ .copied_file = written.path }
        else if (@import("builtin").target.os.tag == .macos)
            .{ .copy_failed = written.path }
        else
            .{ .saved = written.path },
    };
}

const TraceReportDisposition = union(enum) {
    copied_file: []const u8,
    copy_failed: []const u8,
    saved: []const u8,
    unavailable: app_trace_job_runtime.WriteFailed,
};

/// Returns an owned trace notice whose bytes belong to the caller. When the
/// trace includes a saved crash report, the notice says so, with its time.
fn format_trace_notice(
    alloc: std.mem.Allocator,
    disposition: TraceReportDisposition,
    crash: ?trace_report.IncludedCrash,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    switch (disposition) {
        .copied_file => try out.writer.writeAll("Trace copied to clipboard. Review and redact it before sharing."),
        // The path is in the transcript (`tracePathLine`): a status line can be too short for it, and it goes.
        .copy_failed => try out.writer.writeAll("Clipboard copy failed. Trace saved. Review and redact it before sharing."),
        .saved => try out.writer.writeAll("Trace saved. Review and redact it before sharing."),
        .unavailable => |failed| try writeTraceFailure(&out.writer, failed),
    }
    // A trace that was not written contains no crash report to name.
    if (crash) |included| if (disposition != .unavailable) try writeIncludedCrash(&out.writer, included);
    return out.toOwnedSlice();
}

/// The transcript line that names a saved trace's file, or the folder it could not be written in, its cause, and
/// the fix; null when the trace was copied. The person may need these after the status line's note has gone, so
/// the transcript keeps them. The path comes from `TMPDIR` or `HOME`, outside text, so it is drawn terminal-safe
/// (R4.6). The caller owns the returned bytes.
fn tracePathLine(alloc: std.mem.Allocator, disposition: TraceReportDisposition) !?[]u8 {
    return switch (disposition) {
        .copy_failed, .saved => |path| try alloc.print("Trace saved at {f}.", .{text_utils.terminalSafe(path)}),
        .copied_file => null,
        .unavailable => |failed| try alloc.print(
            "Could not create trace in {f}: {s}. {s}",
            .{ text_utils.terminalSafe(trace_report.traceFolder()), failureDetail(failed), failureFix(failed.reason) },
        ),
    };
}

/// The status line's words for a trace that could not be written: the short cause. The transcript line from
/// `tracePathLine` names the folder and the fix, since the status line is short and goes.
fn writeTraceFailure(writer: *std.Io.Writer, failed: app_trace_job_runtime.WriteFailed) !void {
    switch (failed.reason) {
        .missing_folder => try writer.writeAll("Could not create trace: the temp folder does not exist."),
        .not_folder => try writer.writeAll("Could not create trace: the temp path is not a folder."),
        .no_permission => try writer.writeAll("Could not create trace: fx cannot write to the temp folder."),
        .disk_full => try writer.writeAll("Could not create trace: the disk is full."),
        .other => try writer.print("Could not create trace (error: {s}).", .{failed.error_name}),
    }
}

/// Why the write failed, for the transcript line: the cause in words, or the error's name.
fn failureDetail(failed: app_trace_job_runtime.WriteFailed) []const u8 {
    return switch (failed.reason) {
        .missing_folder => "the folder does not exist",
        .not_folder => "it is not a folder",
        .no_permission => "fx cannot write to it",
        .disk_full => "the disk is full",
        .other => failed.error_name,
    };
}

/// The step that lets the next `/trace` write its file.
fn failureFix(reason: trace_report.WriteFailure) []const u8 {
    return switch (reason) {
        .disk_full => "Free some disk space, then run /trace again.",
        .other => "Run /trace again. If it fails again, set TMPDIR to another folder.",
        else => "Set TMPDIR to a folder that you can write to, then run /trace again.",
    };
}

fn writeIncludedCrash(writer: *std.Io.Writer, included: trace_report.IncludedCrash) !void {
    var time_buf: [32]u8 = undefined;
    try writer.print(" Includes the crash report from {s}.", .{try trace_report.formatUtcMinute(&time_buf, included.at_ms)});
}

fn persistUserPreferences(
    app: anytype,
    label: []const u8,
    patch: config_runtime.UserSettingsPatch,
    runtime_changed: bool,
) !void {
    var attempt = config_runtime.attemptUserPreferences(app.alloc, patch);
    defer attempt.deinit(app.alloc);
    switch (attempt) {
        .failure => |failure| try session_commands.reportUserSettingsFailure(
            app,
            label,
            failure.err,
            failure.cleanup,
            runtime_changed,
        ),
        .outcome => |outcome| _ = try session_commands.reportUserSettingsCommit(
            app,
            label,
            patch,
            outcome,
            null,
            true,
        ),
    }
}

fn clearSessionForClearCommand(app: anytype) !void {
    try app.clearSession(agents.screenAgentOf(app));
}

noinline fn parseWorkspaceCommand(rest: []const u8) !?workspace_commands.Action {
    const trimmed = std.mem.trim(u8, rest, " \t");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "list")) return null;
    if (std.mem.eql(u8, trimmed, "clear")) return .clear;
    if (std.mem.startsWith(u8, trimmed, "add") and trimmed.len > "add".len and
        std.ascii.isWhitespace(trimmed["add".len]))
    {
        const path = std.mem.trim(u8, trimmed["add".len..], " \t");
        if (path.len == 0) return error.InvalidWorkspaceCommand;
        return .{ .add = path };
    }
    if (std.mem.startsWith(u8, trimmed, "remove") and trimmed.len > "remove".len and
        std.ascii.isWhitespace(trimmed["remove".len]))
    {
        const path = std.mem.trim(u8, trimmed["remove".len..], " \t");
        if (path.len == 0) return error.InvalidWorkspaceCommand;
        return .{ .remove = path };
    }
    return error.InvalidWorkspaceCommand;
}

noinline fn tryBeginWorkspaceMutation(app: anytype) bool {
    if (agents.screenAgentOf(app).stream.active) return false;
    return agents.screenAgentOf(app).worker.tryHoldTurnStart();
}

fn refreshWorkspaceAvailabilityForList(app: anytype) !void {
    if (!tryBeginWorkspaceMutation(app)) return;
    defer agents.screenAgentOf(app).worker.releaseTurnStartHold();
    if (comptime @hasDecl(@TypeOf(app.*), "refreshWorkspaceAccess")) {
        _ = try app.refreshWorkspaceAccess();
    }
}

fn handleShellCommand(app: anytype, rest: []const u8) !void {
    if (!std.mem.eql(u8, std.mem.trim(u8, rest, " \t"), "reload")) {
        try app.writeDomainNotice(.{ .topic = "", .tone = .@"error", .body = "usage: /shell reload" }, true);
        return;
    }
    shell_snapshot.processOwner().markDirty(.user_reload);
    try app.writeDomainNotice(.{
        .topic = "shell",
        .tone = .neutral,
        .body = "The next command reloads your shell startup files. Remembered command approvals were reset.",
    }, true);
}

fn handleSandboxCommand(app: anytype, rest: []const u8) !void {
    if (!std.mem.eql(u8, std.mem.trim(u8, rest, " \t"), "setup")) {
        try app.writeDomainNotice(.{ .topic = "", .tone = .@"error", .body = "usage: /sandbox setup" }, true);
        return;
    }
    // fx in WebAssembly has no remote runner, so it carries none of the setup code.
    if (comptime host_target.is_wasm) {
        try app.writeDomainNotice(.{ .topic = "sandbox", .tone = .neutral, .body = "Remote commands are not available in this build of fx." }, true);
        return;
    }
    const App = @TypeOf(app.*);
    // The profile is read now, not at startup, so `fx config set` takes effect without a restart.
    var settings = (if (comptime @hasField(App, "home_dir"))
        config_runtime.loadProfileSettingsFromHome(app.alloc, app.home_dir, app.workspace_root)
    else
        config_runtime.loadProfileSettings(app.alloc, app.workspace_root)) catch {
        try app.writeDomainNotice(.{
            .topic = "sandbox",
            .tone = .@"error",
            .body = "fx could not read its settings, so /sandbox setup did not run.",
        }, true);
        return;
    };
    defer settings.deinit(app.alloc);
    if (!(settings.experimental_sandbox_execution orelse false)) {
        try app.writeDomainNotice(.{
            .topic = "sandbox",
            .tone = .neutral,
            .body = "Remote commands are off. Turn them on with `fx config set experimental.sandbox_execution true`.",
        }, true);
        return;
    }
    var arena = std.heap.ArenaAllocator.init(app.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const home = if (comptime @hasField(App, "home_dir")) app.home_dir else (io_mod.homeDir() orelse "");
    const fx_home: ?[]const u8 = if (comptime @hasField(App, "sandbox_policy"))
        (if (app.sandbox_policy) |p| p.fx_home else try profile_paths.activeRoot(a, if (home.len > 0) home else null))
    else if (comptime @hasField(App, "home_dir"))
        try std.Io.Dir.path.join(a, &.{ app.home_dir, profile_paths.root_dir_name })
    else
        try profile_paths.activeRoot(a, io_mod.homeDir());
    const last_destination = if (fx_home) |dir|
        try runner.readLastRemote(a, dir, home)
    else
        null;
    const fx_bin = if (comptime @hasField(App, "fx_bin")) app.fx_bin else runner.runningBinaryPath(a);
    const prompt = try runner.setupPrompt(a, .{
        .fx_bin = fx_bin,
        .sandbox_team = settings.sandbox_team,
        .sandbox_project = settings.sandbox_project,
        .last_destination = last_destination,
    });
    try app.submitUserPrompt(prompt);
}

fn handleWorkspaceCommand(app: anytype, rest: []const u8) !void {
    const maybe_action = parseWorkspaceCommand(rest) catch {
        try app.writeDomainNotice(.{
            .topic = "",
            .tone = .@"error",
            .body = "usage: /workspace [add PATH|remove PATH|clear]",
        }, true);
        return;
    };
    const action = maybe_action orelse {
        refreshWorkspaceAvailabilityForList(app) catch |err| {
            const reason = output_contracts.workspaceErrorMessage(err) orelse "workspace refresh failed";
            const message = try app.alloc.print("Workspace refresh rejected: {s}", .{reason});
            defer app.alloc.free(message);
            try app.writeDomainNotice(.{
                .topic = "workspace",
                .tone = .@"error",
                .body = message,
            }, true);
            return;
        };
        return writeWorkspaceSnapshot(app, null);
    };

    if (!tryBeginWorkspaceMutation(app)) {
        try status_note.showOn(app, .{
            .topic = "workspace",
            .tone = .neutral,
            .body = "Workspace changes are unavailable until the active and queued work finishes.",
        });
        return;
    }
    defer agents.screenAgentOf(app).worker.releaseTurnStartHold();

    var failure_phase: workspace_commands.FailurePhase = .stage;
    var result = workspace_commands.execute(
        app.alloc,
        app.workspace_root,
        app.workspaceAccess(),
        action,
        &failure_phase,
    ) catch |err| {
        const reason = output_contracts.workspaceErrorMessage(err) orelse "workspace update failed";
        const prefix: []const u8 = switch (failure_phase) {
            .stage => "Workspace update rejected",
            .commit => "Workspace settings were not changed",
            .reconcile => "Workspace settings are uncertain and could not be reloaded",
        };
        const message = try app.alloc.print("{s}: {s}", .{ prefix, reason });
        defer app.alloc.free(message);
        try app.writeDomainNotice(.{
            .topic = "workspace",
            .tone = .@"error",
            .body = message,
        }, true);
        return;
    };
    defer result.deinit(app.alloc);

    switch (result) {
        .updated => |*updated| {
            _ = app.installWorkspaceAccess(&updated.access);
            try writeWorkspaceSnapshot(app, updated.mutation);
        },
        .indeterminate => |*reconciliation| {
            const message: []const u8 = switch (reconciliation.*) {
                .intended => |*reconciled| blk: {
                    _ = app.installWorkspaceAccess(reconciled);
                    break :blk "Workspace settings durability is uncertain; reloaded settings match the requested update.";
                },
                .previous => |*reconciled| blk: {
                    _ = app.installWorkspaceAccess(reconciled);
                    break :blk "Workspace settings durability is uncertain; reloaded settings match the previous state, so the update is not active.";
                },
                .unconfirmed => "Workspace settings durability is uncertain; reloaded settings match neither the requested nor previous state, so runtime access is unchanged.",
            };
            try app.writeDomainNotice(.{
                .topic = "workspace",
                .tone = .warning,
                .body = message,
            }, true);
        },
    }
}

fn writeWorkspaceSnapshot(
    app: anytype,
    mutation: ?workspace_commands.Mutation,
) !void {
    var snapshot = output_contracts.WorkspaceSnapshot.fromAccess(app.workspace_root, app.workspaceAccess());
    snapshot.mutation = mutation;
    const body = try snapshot.renderInteractiveBody(app.alloc);
    defer app.alloc.free(body);
    try app.writeDomainNotice(.{
        .topic = "workspace",
        .tone = .neutral,
        .body = body,
    }, true);
}

fn requestResumeExit(app: anytype) void {
    const App = @TypeOf(app.*);
    app_agents_runtime.Runtime(App).decideExit(app, agents.screenAgentOf(app));
}

pub fn Handlers(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        pub fn route(app: *App, cmd: []const u8) !void {
            const handlers = commandHandlers(app);
            try command_router.route(app.slashRegistry(), &handlers, cmd);
        }

        pub fn commandHandlers(app: *App) command_router.CommandHandlers {
            return .{
                .ctx = @ptrCast(app),
                .quit = commandQuit,
                .clear_screen = commandClearScreen,
                .new_session = commandNewSession,
                .launch_instance = commandLaunchInstance,
                .close_instance = commandCloseInstance,
                .show_agents = commandShowAgents,
                .reset_session = commandResetSession,
                .resume_session = commandResumeSession,
                .fork_session = commandForkSession,

                .show_help = commandShowHelp,
                .login = commandLogin,
                .logout = commandLogout,
                .provider = commandProvider,
                .show_status = commandShowStatus,
                .attach_image = commandAttachImage,
                .manage_images = commandManageImages,
                .handle_model = commandHandleModel,
                .handle_effort = commandHandleEffort,
                .handle_permissions = commandHandlePermissions,
                .handle_allowlist = commandHandleAllowlist,
                .show_stats = commandShowStats,
                .show_usage = commandShowUsage,
                .undo_last = commandUndoLast,
                .handle_mcp = commandHandleMcp,
                .handle_hook = if (comptime experiment_build.included) commandHandleHook else commandUnknown,
                .trust = commandTrustFolder,
                .handle_mods = if (comptime experiment_build.included) commandHandleMods else commandUnknown,
                .handle_skills = commandHandleSkills,
                .copy_last = commandCopyLast,
                .submit_feedback = commandSubmitFeedback,
                .create_trace = commandCreateTrace,
                .compact_history = commandCompactHistory,
                .handle_settings = commandHandleSettings,
                .show_credits = commandShowCredits,
                .paste_clipboard = commandPasteClipboard,
                .handle_fast = commandHandleFast,
                .handle_ultrafast = commandHandleUltrafast,
                .handle_statusline = commandHandleStatusline,
                .rename_session = commandRenameSession,
                .handle_notifications = commandHandleNotifications,
                .handle_theme = commandHandleTheme,
                .handle_workspace = commandHandleWorkspace,
                .handle_shell = commandHandleShell,
                .handle_sandbox = if (comptime experiment_build.included) commandHandleSandbox else commandUnknown,
                .handle_monitor = if (comptime experiment_build.included) commandHandleMonitor else commandUnknown,
                .show_version = commandShowVersion,
                .unknown = commandUnknown,
            };
        }

        /// Applies or shows a finished hook check (R2.1). Each kind finishes where its change is applied. The tick calls it,
        /// after the `/hook` job.
        pub fn collectHookGateFacts(app: *App) !void {
            if (comptime !experiment_build.included or !@hasField(App, "hook_gate")) return;
            var taken = app.hook_gate.take() orelse return;
            defer taken.deinit();
            switch (taken.change) {
                .permission_mode => try app_permission_runtime.Runtime(App).finishGatedChange(app, &taken),
                .setting => try finishGatedSetting(app, &taken),
                .model => try session_commands.Commands(App).finishGatedModelChange(app, &taken),
                .model_switched => session_commands.Commands(App).finishObservedSwitch(app, &taken),
            }
            app.shell.render_requests.request(.footer);
        }

        /// Shows what a finished `/hook` job printed, as the verbs always printed it in the transcript. The tick calls it.
        pub fn collectHookVerbFacts(app: *App) !void {
            if (comptime !experiment_build.included or !@hasField(App, "hook_job")) return;
            const output = app.hook_job.finished() orelse return;
            defer {
                const finished_wait = input_loop_guard.beginFinishedWait(app.hook_job.finished() != null);
                app.hook_job.finish();
                finished_wait.end();
            }
            // A cancelled run has no result, so its output is not shown. Its errors and the cancel notice still are.
            if (!output.cancelled) try writeHookNotices(app, output.out, .neutral);
            try writeHookNotices(app, output.err, .warning);
            if (output.cancelled) {
                try app.writeDomainNotice(.{ .topic = "hook", .tone = .warning, .body = "/hook test was cancelled. Its hooks were stopped." }, true);
            }
            app.shell.render_requests.request(.footer);
        }

        /// Shows what a finished `/trust` step found. The tick calls it.
        pub fn collectFolderTrustFacts(app: *App) !void {
            if (comptime !@hasField(App, "folder_trust")) return;
            if (try app_folder_trust_runtime.collect(app, &app.folder_trust)) app.shell.render_requests.request(.footer);
        }

        pub fn collectMcpHostFacts(app: *App, agent: *AppAgent) !void {
            if (comptime !@hasDecl(App, "takeMcpHostNotices")) return;
            // A reload that fails leaves its warning among the notices.
            app.applyMcpHostReload(agent);
            if (comptime runtime_profile.allows(App, .mcp) and @hasDecl(App, "takeStartupTrustNotice")) {
                if (try app.takeStartupTrustNotice()) |notice| {
                    try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = notice }, true);
                }
            }
            const notices = app.takeMcpHostNotices();
            defer {
                for (notices) |n| std.heap.c_allocator.free(n.text);
                std.heap.c_allocator.free(notices);
            }
            for (notices) |n| try app.writeDomainNotice(.{ .topic = "mcp", .tone = if (n.warning) .warning else .neutral, .body = n.text }, true);
            app.refreshMcpHostViews();
        }

        pub fn collectModFacts(app: *App) !void {
            if (comptime !experiment_build.included or !@hasDecl(App, "takeModNotices")) return;
            const notices = app.takeModNotices();
            defer {
                for (notices) |n| std.heap.c_allocator.free(n.text);
                std.heap.c_allocator.free(notices);
            }
            for (notices) |n| try app.writeDomainNotice(.{ .topic = "mods", .tone = if (n.warning) .warning else .neutral, .body = n.text }, true);
            if (comptime @hasDecl(App, "takeModSkillsRefresh") and @hasDecl(App, "requestSkillsRefresh")) {
                if (app.takeModSkillsRefresh()) {
                    _ = app.requestSkillsRefresh() catch |err| {
                        debug_trace.logf("mods", "skills_refresh_failed err={s}", .{@errorName(err)});
                    };
                }
            }
            if (comptime @hasDecl(App, "takeModMcpReload") and @hasDecl(App, "requestMcpHostReload")) {
                if (app.takeModMcpReload()) {
                    app.requestMcpHostReload();
                }
            }
        }

        pub fn collectShellSnapshotFacts(app: *App) !void {
            var buffer: [shell_snapshot.max_notice_bytes]u8 = undefined;
            const notice = shell_snapshot.processOwner().takeUiNotice(&buffer) orelse return;
            try app.writeDomainNotice(.{ .topic = "shell", .tone = .warning, .body = notice }, true);
        }

        /// `/feedback` opens https://fx.sh/feedback off the input loop
        /// (`app_host_calls.zig`), and the tick says how it went once it
        /// ended (`collectFeedbackFacts`). While an open still runs, another
        /// starts nothing. A test app with no jobs opens in place.
        fn handleFeedback(app: *App) !void {
            if (comptime !@hasDecl(App, "urlOpener")) return writeFeedbackNotice(app, false);
            if (comptime @hasField(App, "host_calls")) {
                var call = try app_host_calls.OpenUrl.init(app.urlOpener(), feedback_runtime.url);
                app.host_calls.feedback_open.begin(app.alloc, call) catch |err| {
                    call.deinit();
                    debug_trace.logf("core", "feedback open not started err={s}", .{@errorName(err)});
                    if (err != error.JobBusy) try writeFeedbackNotice(app, false);
                };
                return;
            }
            try writeFeedbackNotice(app, app.urlOpener().open(app.alloc, feedback_runtime.url) catch false);
        }

        /// Says how `/feedback`'s open went, once it ended.
        pub fn collectFeedbackFacts(app: *App) !void {
            if (comptime !@hasField(App, "host_calls")) return;
            var call = app.host_calls.feedback_open.take() orelse return;
            defer call.deinit();
            try writeFeedbackNotice(app, call.opened);
        }

        fn writeFeedbackNotice(app: *App, opened: bool) !void {
            if (opened) {
                try status_note.showOn(app, .{
                    .topic = "",
                    .tone = .neutral,
                    .body = "Opened https://fx.sh/feedback.",
                });
                return;
            }
            try status_note.showOn(app, .{
                .topic = "",
                .tone = .@"error",
                .body = "Could not open https://fx.sh/feedback. Open it manually.",
            });
        }

        /// Takes the trace's snapshot here, with reads that never wait, and
        /// starts the job that runs git and `ps`, writes the file, and copies
        /// it, off the terminal's thread (app_trace_job_runtime.zig, R2.1).
        /// The tick shows its result (`collectTraceFacts`).
        fn handleTraceReport(app: *App) !void {
            if (comptime !@hasField(App, "trace_job")) return;
            if (app.trace_job.running()) {
                try write_trace_notice(app, .warning, "/trace is still running. Wait for it to finish.");
                return;
            }
            // The job frees the snapshot on its own thread, so both use an allocator any thread may use.
            const alloc = std.heap.c_allocator;
            var taken = trace_report.snapshot(alloc, app) catch {
                try write_trace_notice(app, .@"error", "Failed to build trace.");
                return;
            };
            const clipboard = if (comptime @hasDecl(App, "clipboard")) app.clipboard() else host.unavailable_clipboard;
            app.trace_job.start(alloc, taken, app_trace_job_runtime.traceSteps(clipboard)) catch |err| {
                taken.deinit(alloc);
                debug_trace.logf("core", "trace job could not start err={s}", .{@errorName(err)});
                try write_trace_notice(app, .@"error", "Failed to build trace.");
                return;
            };
            if (comptime @hasField(App, "status_note")) app.status_note.clear();
            app.shell.render_requests.request(.footer);
        }

        /// Shows how a finished `/trace` job ended. The tick calls it.
        pub fn collectTraceFacts(app: *App) !void {
            if (comptime !@hasField(App, "trace_job")) return;
            const result = app.trace_job.finished() orelse return;
            defer {
                const finished_wait = input_loop_guard.beginFinishedWait(app.trace_job.finished() != null);
                app.trace_job.finish();
                finished_wait.end();
            }
            app.shell.render_requests.request(.footer);
            if (result.outcome == .build_failed) return write_trace_notice(app, .@"error", "Failed to build trace.");
            const disposition = traceDisposition(result.outcome) orelse return;
            if (try tracePathLine(app.alloc, disposition)) |line| {
                defer app.alloc.free(line);
                try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = line }, true);
            }
            const body = try format_trace_notice(app.alloc, disposition, result.crash);
            defer app.alloc.free(body);
            const tone: types.NoticeTone = switch (disposition) {
                .copied_file, .saved => .neutral,
                .copy_failed, .unavailable => .@"error",
            };
            try write_trace_notice(app, tone, body);
        }

        fn commandQuit(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            requestResumeExit(app);
        }

        fn commandClearScreen(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try clearSessionForClearCommand(app);
        }

        fn commandResetSession(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try app.resetSession(agents.screenAgentOf(app));
        }

        fn commandNewSession(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try app.newSession(agents.screenAgentOf(app));
        }

        /// `/launch [profile]` starts another instance on the host with a
        /// fresh session, in `profile` or the launch profile, and shows it.
        fn commandLaunchInstance(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !@hasDecl(App, "launchInstance")) return;
            const name = std.mem.trim(u8, rest, " \t\r\n");
            try app.launchInstance(if (name.len == 0) null else name);
        }

        /// `/close` closes the instance on screen; closing the last one ends
        /// fx.
        fn commandCloseInstance(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !@hasDecl(App, "closeInstanceOnScreen")) return;
            try app.closeInstanceOnScreen();
        }

        /// `/agents` lists the open instances to switch to one; with one
        /// open it says how to start another.
        fn commandShowAgents(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !@hasDecl(App, "openAgentsMenu")) return;
            try app.openAgentsMenu();
        }

        fn commandResumeSession(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .durable_sessions)) {
                try app.writeDomainNotice(.{
                    .topic = "session",
                    .tone = .warning,
                    .body = "Session resume is owned by the embedding SDK for this host.",
                }, true);
                return;
            }
            // A picker that does not open, such as while a response streams,
            // gives the draft back at once.
            try openQueryMenuOverDraft(app, openSessionPickerOnScreen, .{});
        }

        fn openSessionPickerOnScreen(app: *App) !void {
            try app_session_runtime.Runtime(App).openSessionPicker(app, agents.screenAgentOf(app));
        }

        fn commandForkSession(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .durable_sessions)) {
                try app.writeDomainNotice(.{
                    .topic = "session",
                    .tone = .warning,
                    .body = "Session forking is owned by the embedding SDK for this host.",
                }, true);
                return;
            }
            closeFooterMenus(app);
            try app_session_runtime.Runtime(App).openForkMenu(app, agents.screenAgentOf(app));
        }

        fn commandRenameSession(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleRenameCommand(app, rest);
        }

        fn commandShowHelp(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            closeFooterMenus(app);
            // A shortcut bound to `/help` runs it over the draft; the menu
            // sets that draft aside and gives it back when it closes.
            if (comptime @hasDecl(@TypeOf(app.input_runtime), "openHelpMenu")) {
                app.input_runtime.openHelpMenu();
            } else {
                app.input_runtime.help_menu.open();
            }
            app.shell.render_requests.request(.footer);
        }

        fn commandLogin(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime @hasDecl(App, "runLoginCommand")) {
                try app.runLoginCommand(agents.screenAgentOf(app));
            } else {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "login is not available in this runtime",
                }, true);
            }
        }

        fn commandLogout(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime @hasDecl(App, "runLogoutCommand")) {
                try app.runLogoutCommand(agents.screenAgentOf(app), rest);
            } else {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "logout is not available in this runtime",
                }, true);
            }
        }

        fn commandProvider(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime @hasDecl(App, "runProviderCommand")) {
                try app.runProviderCommand(agents.screenAgentOf(app));
            } else {
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .@"error",
                    .body = "provider selection is not available in this runtime",
                }, true);
            }
        }

        /// `/status` opens its panel in the footer, like `/usage`, and
        /// writes nothing to the transcript.
        fn commandShowStatus(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            openInfoPanel(app, try session_commands.Commands(App).openStatusSnapshot(app, agents.screenAgentOf(app)));
        }

        /// Shows `snapshot` in place of any other footer menu. Takes ownership.
        fn openInfoPanel(app: *App, snapshot: info_panel.Snapshot) void {
            closeFooterMenus(app);
            app.input_runtime.info_panel.open(snapshot);
            app.shell.render_requests.request(.footer);
        }

        /// Finishes a typed `/model <name>` that waited for the catalog, once
        /// no load runs: the list loaded, failed, or could not start. A name
        /// whose catalog was reset or replaced, or whose chat closed, is
        /// dropped with a notice instead. Returns whether it did either, so
        /// the footer repaints.
        pub fn collectHeldModelQueryFacts(app: *App, agent: *AppAgent) !bool {
            if (!app.model_cache.holdsModelQuery()) return false;
            if (app.model_cache.heldModelQueryIsStale()) {
                const query = app.model_cache.takeHeldModelQuery() orelse return false;
                defer app.alloc.free(query);
                try session_commands.Commands(App).dropStaleHeldModelQuery(app, query);
                return true;
            }
            if (app.isModelCacheLoading()) return false;
            const wait_gen = app.model_cache.heldModelQueryWaitGen();
            const query = app.model_cache.takeHeldModelQuery() orelse return false;
            defer app.alloc.free(query);
            try session_commands.Commands(App).applyHeldModelQuery(app, agent, query, wait_gen);
            return true;
        }

        /// Rebuilds the open `/status` or `/permissions` panel when a running
        /// turn changed what it shows. Returns whether it did, so the footer
        /// repaints.
        pub fn collectInfoPanelFacts(app: *App) !bool {
            const panel = &app.input_runtime.info_panel;
            if (!panel.active) return false;
            const shown = if (panel.snapshot) |*snapshot| snapshot else return false;
            // The panel shows the agent on screen, so it refreshes from it.
            const agent = agents.screenAgentOf(app);
            const next = (switch (shown.kind()) {
                .status => try session_commands.Commands(App).refreshedStatusSnapshot(app, agent, shown),
                .permissions => try session_commands.Commands(App).refreshedPermissionsSnapshot(app, agent, shown),
            }) orelse return false;
            panel.replace(next);
            return true;
        }

        fn commandAttachImage(ctx: *anyopaque, path: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try image_commands.Commands(App).attachPath(app, path);
        }

        fn commandManageImages(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try image_commands.Commands(App).managePending(app, agents.screenAgentOf(app), rest);
        }

        fn commandHandleModel(ctx: *anyopaque, query: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try session_commands.Commands(App).handleModel(app, agents.screenAgentOf(app), query);
        }

        /// Bare `/effort` opens the menu of the current model's reasoning
        /// effort levels; `/effort <level>` applies one.
        fn commandHandleEffort(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            // `/effort` sets the agent on screen's effort, as `/model` sets its model.
            const agent = agents.screenAgentOf(app);
            switch (try session_commands.Commands(App).handleEffort(app, agent, rest)) {
                .done => {},
                .open_menu => |capabilities| {
                    closeFooterMenus(app);
                    try app.input_runtime.openEffortMenu(app.alloc, provider_runtime.modelOf(app, agent), capabilities, agent.effort);
                    app.shell.render_requests.request(.footer);
                },
            }
        }

        /// Bare `/permissions` opens its panel and writes nothing to the
        /// transcript; a subcommand changes the mode or a saved-session rule.
        fn commandHandlePermissions(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            const agent = agents.screenAgentOf(app);
            if (std.mem.trim(u8, rest, " \t").len == 0) {
                openInfoPanel(app, try session_commands.Commands(App).openPermissionsSnapshot(app, agent));
                return;
            }
            if (try handlePermissionRuleManagement(app, agent, rest)) return;
            try session_commands.Commands(App).handlePermissions(app, agent, rest);
        }

        fn handlePermissionRuleManagement(app: *App, agent: *AppAgent, rest: []const u8) !bool {
            if (comptime !agents.hasAgentField(App, "approval_prompt") or
                !agents.hasAgentField(App, "session_persistence") or
                !@hasDecl(App, "preparePermissionStateAction"))
            {
                return false;
            } else {
                const trimmed = std.mem.trim(u8, rest, " \t");
                const action = splitPermissionWord(trimmed) orelse return false;
                const remember = std.ascii.eqlIgnoreCase(action.word, "remember");
                const revoke = std.ascii.eqlIgnoreCase(action.word, "revoke");
                if (!remember and !revoke) return false;
                debug_trace.logf("permission", "event=rule_management_begin action={s}", .{action.word});
                if (app_session_runtime.Runtime(App).activeSessionId(agent) == null) {
                    try writePermissionManagementNotice(
                        app,
                        .@"error",
                        "saved-session permission rules require an active saved session",
                    );
                    return true;
                }
                debug_trace.logf("permission", "event=rule_management_session_ready", .{});
                if (agent.approval_prompt.isActive()) {
                    try writePermissionManagementNotice(
                        app,
                        .warning,
                        "finish the active permission prompt before managing saved-session rules",
                    );
                    return true;
                }

                debug_trace.logf("permission", "event=rule_management_snapshot_start", .{});
                var snapshot = try agent.session.snapshotPermissionState(app.alloc);
                defer snapshot.deinit(app.alloc);
                debug_trace.logf("permission", "event=rule_management_snapshot_done rules={d}", .{snapshot.rules.items.len});
                if (remember) {
                    const decision_word = splitPermissionWord(action.rest) orelse {
                        try writePermissionManagementUsage(app);
                        return true;
                    };
                    const decision: session_permission_state.Decision =
                        if (std.ascii.eqlIgnoreCase(decision_word.word, "allow"))
                            .allow
                        else if (std.ascii.eqlIgnoreCase(decision_word.word, "deny"))
                            .deny
                        else {
                            try writePermissionManagementUsage(app);
                            return true;
                        };
                    const tool_word = splitPermissionWord(decision_word.rest) orelse {
                        try writePermissionManagementUsage(app);
                        return true;
                    };
                    if (tool_word.rest.len == 0) {
                        try writePermissionManagementUsage(app);
                        return true;
                    }
                    var arena_state = std.heap.ArenaAllocator.init(app.alloc);
                    defer arena_state.deinit();
                    debug_trace.logf("permission", "event=rule_management_prepare_start tool={s}", .{tool_word.word});
                    const prepared = app.preparePermissionStateAction(
                        agent,
                        arena_state.allocator(),
                        .{
                            .id = "permission-rule-management",
                            .name = tool_word.word,
                            .arguments_json = tool_word.rest,
                        },
                    ) catch {
                        try writePermissionManagementNotice(
                            app,
                            .@"error",
                            "could not prepare that exact permission action without executing it",
                        );
                        return true;
                    };
                    debug_trace.logf("permission", "event=rule_management_prepare_done kind={s}", .{@tagName(prepared.key.kind)});
                    const key = prepared.keyFor(decision);
                    if (decision == .allow) {
                        if (try overridingDenyNotice(arena_state.allocator(), snapshot, prepared, key)) |notice| {
                            try writePermissionManagementNotice(app, .warning, notice);
                            return true;
                        }
                    }
                    const existing = session_permission_state.ruleForKey(
                        snapshot,
                        key,
                    );
                    try agent.approval_prompt.syncRuleManagement(
                        app.alloc,
                        .{
                            .id = debug_trace.nextStepId(),
                            .label = if (decision == .allow)
                                "Remember allow for this saved session"
                            else
                                "Remember deny for this saved session",
                            .explanation = if (existing == null)
                                "Confirm this exact saved-session permission rule. The action will not run."
                            else
                                "Confirm replacement of the existing exact saved-session rule. The action will not run.",
                            .command = prepared.display_identity,
                            .amendment_allowed = false,
                            .confirmation_only = true,
                        },
                        .{ .set = .{
                            .key = key,
                            .display_identity = prepared.display_identity,
                            .decision = decision,
                            .expected_generation = if (existing) |rule|
                                rule.generation
                            else
                                null,
                        } },
                    );
                    debug_trace.logf("permission", "event=rule_management_prompt_published", .{});
                    showNewApprovalPrompt(app);
                    return true;
                }

                const id_word = splitPermissionWord(action.rest) orelse {
                    try writePermissionManagementUsage(app);
                    return true;
                };
                if (id_word.rest.len != 0) {
                    try writePermissionManagementUsage(app);
                    return true;
                }
                const raw_id = std.fmt.parseUnsigned(u64, id_word.word, 10) catch {
                    try writePermissionManagementUsage(app);
                    return true;
                };
                const rule = session_permission_state.ruleForId(
                    snapshot,
                    .{ .value = raw_id },
                ) orelse {
                    try writePermissionManagementNotice(
                        app,
                        .warning,
                        "saved-session permission rule not found",
                    );
                    return true;
                };
                try agent.approval_prompt.syncRuleManagement(
                    app.alloc,
                    .{
                        .id = debug_trace.nextStepId(),
                        .label = "Revoke saved-session permission rule",
                        .explanation = "Confirm revocation of this stored rule. No current action will be prepared or run.",
                        .command = rule.display_identity,
                        .amendment_allowed = false,
                        .confirmation_only = true,
                    },
                    .{ .revoke = .{
                        .id = rule.id,
                        .expected_generation = rule.generation,
                    } },
                );
                showNewApprovalPrompt(app);
                return true;
            }
        }

        /// A rule prompt is a new approval: what a frame showed of an
        /// earlier one, whose id can be the same number, says nothing about
        /// it, and its Confirm waits for its own frame
        /// (`render_request.reasonsAffectApproval`).
        fn showNewApprovalPrompt(app: *App) void {
            if (comptime @hasField(App, "approval_screen")) app.approval_screen.clear();
            app.shell.render_requests.request(.modal);
        }

        const PermissionWord = struct {
            word: []const u8,
            rest: []const u8,
        };

        fn splitPermissionWord(value: []const u8) ?PermissionWord {
            const trimmed = std.mem.trim(u8, value, " \t");
            if (trimmed.len == 0) return null;
            const end = std.mem.findAny(u8, trimmed, " \t") orelse trimmed.len;
            return .{
                .word = trimmed[0..end],
                .rest = std.mem.trim(u8, trimmed[end..], " \t"),
            };
        }

        fn writePermissionManagementUsage(app: *App) !void {
            // Usage lines name the command; a topic tag would repeat it.
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /permissions remember <allow|deny> <tool-name> <arguments-json>\n       /permissions revoke <rule-id>",
            }, true);
        }

        /// Why fx refuses to remember an allow for `prepared`, or null: a saved
        /// deny under another key it is checked under (`deny_keys`), such as
        /// a deny remembered for every shell, refuses it first, so the allow
        /// would never apply, and would apply with no new question once the
        /// deny is revoked. A deny under the allow's own `key` is replaced as
        /// any rule under that key is, after its own confirmation.
        fn overridingDenyNotice(
            arena: std.mem.Allocator,
            snapshot: session_permission_state.State,
            prepared: anytype,
            key: session_permission_state.RuleKey,
        ) !?[]const u8 {
            var ids: std.ArrayList(u64) = .empty;
            for (prepared.deny_keys) |deny_key| {
                if (deny_key.eql(key)) continue;
                const rule = session_permission_state.ruleForKey(snapshot, deny_key) orelse continue;
                if (rule.decision != .deny) continue;
                if (std.mem.findScalar(u64, ids.items, rule.id.value) != null) continue;
                try ids.append(arena, rule.id.value);
            }
            if (ids.items.len == 0) return null;
            var text: std.Io.Writer.Allocating = .init(arena);
            const out = &text.writer;
            try out.writeAll("fx did not save this allow. Saved ");
            try out.writeAll(if (ids.items.len == 1) "rule " else "rules ");
            for (ids.items, 0..) |id, index| {
                if (index > 0) try out.writeAll(" and ");
                try out.print("{d}", .{id});
            }
            try out.writeAll(if (ids.items.len == 1) " denies" else " deny");
            try out.writeAll(" this action, and a saved deny wins over a saved allow. To allow it, run ");
            for (ids.items, 0..) |id, index| {
                if (index > 0) try out.writeAll(" and ");
                try out.print("/permissions revoke {d}", .{id});
            }
            try out.writeAll(", then remember the allow again.");
            return text.written();
        }

        fn writePermissionManagementNotice(
            app: *App,
            tone: types.NoticeTone,
            body: []const u8,
        ) !void {
            try app.writeDomainNotice(.{
                .topic = "permissions",
                .tone = tone,
                .body = body,
            }, true);
        }

        fn commandHandleAllowlist(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try session_commands.Commands(App).handleAllowlist(app, agents.screenAgentOf(app), rest);
        }

        fn commandShowStats(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            var buf: [256]u8 = undefined;
            const body = try std.mem.print(
                &buf,
                "ansi_bytes={d}, redraws={d}, debounced_resizes={d}, footer_updates={d}, stream_chunks={d}",
                .{ app.metrics.ansi_bytes, app.metrics.full_redraws, app.metrics.debounced_resizes, app.metrics.footer_line_updates, app.metrics.stream_chunks },
            );
            try app.writeDomainNotice(.{
                .topic = "stats",
                .tone = .neutral,
                .body = body,
            }, true);
        }

        pub fn commandShowUsage(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !@hasField(App, "usage_dashboard")) {
                try app.writeDomainNotice(.{
                    .topic = "usage",
                    .tone = .neutral,
                    .body = "Usage is not available in this host.",
                }, true);
                return;
            }
            const had_active_usage = app.input_runtime.usage_menu.active;
            if (had_active_usage) {
                app.shell.render_requests.request(.footer);
                return;
            }
            closeFooterMenus(app);
            if (comptime @hasDecl(@TypeOf(app.input_runtime), "stashUsageDraft")) {
                app.input_runtime.stashUsageDraft();
            }
            errdefer if (comptime @hasDecl(@TypeOf(app.input_runtime), "restoreUsageDraft")) {
                _ = app.input_runtime.restoreUsageDraft(app.alloc);
            };
            var label_buf: usage_host.LabelBuffer = undefined;
            if (usage_host.credential(&app.auth, &label_buf)) |credential| {
                app.usage_dashboard.open(credential);
            } else {
                app.usage_dashboard.openUnavailable(usage_host.missingReason(&app.auth));
            }
            try installUsageSnapshot(app);
        }

        /// Tab and ←→: lists `period` in the model table; never fetches.
        pub fn refreshUsageMenu(app: *App, period: usage.Period) !void {
            if (comptime !@hasField(App, "usage_dashboard")) return;
            if (app.input_runtime.usage_menu.setPeriod(period)) app.shell.render_requests.request(.footer);
        }

        /// `ctrl+r`: fetches unless a fetch is already running, then redraws.
        pub fn reloadUsageMenu(app: *App, period: usage.Period) !void {
            if (comptime !@hasField(App, "usage_dashboard")) return;
            _ = period;
            _ = app.usage_dashboard.refresh();
            try installUsageSnapshot(app);
        }

        /// Runs on every event-loop pass while `/usage` is open: starts the
        /// periodic refresh when due, and redraws when the dashboard changed
        /// or the minute turned ("updated 2m ago", and today at midnight).
        pub fn collectUsageDashboardFacts(app: *App) !bool {
            if (comptime !@hasField(App, "usage_dashboard")) return false;
            const menu = &app.input_runtime.usage_menu;
            if (!menu.active) return false;
            app.usage_dashboard.tick();
            const changed = app.usage_dashboard.generationCount() != menu.generation;
            const shown_minute = if (menu.snapshot) |*s| @divFloor(s.now_ms, std.time.ms_per_min) else 0;
            const minute_turned = @divFloor(app.usage_dashboard.nowMs(), std.time.ms_per_min) != shown_minute;
            if (!changed and !minute_turned) return false;
            try installUsageSnapshot(app);
            return true;
        }

        pub fn closeUsageMenu(app: *App, reason: []const u8) void {
            const closed = if (comptime @hasDecl(@TypeOf(app.input_runtime), "closeUsageMenuClearingQuery"))
                app.input_runtime.closeUsageMenuClearingQuery(app.alloc, reason)
            else blk: {
                const was_active = app.input_runtime.usage_menu.active;
                app.input_runtime.usage_menu.close();
                break :blk was_active;
            };
            if (!closed) return;
            if (comptime @hasField(App, "usage_dashboard")) app.usage_dashboard.close();
            app.shell.render_requests.request(.footer);
        }

        fn installUsageSnapshot(app: *App) !void {
            // Read the generation first, so a fetch finishing in between
            // still triggers a redraw.
            const generation = app.usage_dashboard.generationCount();
            const snapshot = try app.usage_dashboard.snapshot(app.alloc);
            const menu = &app.input_runtime.usage_menu;
            const query = if (comptime @hasField(@TypeOf(app.input_runtime), "edit_state"))
                app.input_runtime.edit_state.input.items
            else
                "";
            if (menu.active) menu.replace(snapshot, generation, query) else menu.open(snapshot, generation);
            app.shell.render_requests.request(.footer);
        }

        fn commandUndoLast(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            const result = agents.screenAgentOf(app).change_tracker.undoLast(std.heap.c_allocator);
            const msg = switch (result) {
                .restored => |path| blk: {
                    var display_path = try text_utils.encodeTerminalSafe(
                        app.alloc,
                        path,
                        std.Io.Dir.max_path_bytes,
                    );
                    defer display_path.deinit(app.alloc);
                    break :blk try app.alloc.print("Restored {s}", .{display_path.bytes});
                },
                .deleted => |path| blk: {
                    var display_path = try text_utils.encodeTerminalSafe(
                        app.alloc,
                        path,
                        std.Io.Dir.max_path_bytes,
                    );
                    defer display_path.deinit(app.alloc);
                    break :blk try app.alloc.print("Deleted {s} (was newly created)", .{display_path.bytes});
                },
                .unavailable => |path| blk: {
                    var display_path = try text_utils.encodeTerminalSafe(
                        app.alloc,
                        path,
                        std.Io.Dir.max_path_bytes,
                    );
                    defer display_path.deinit(app.alloc);
                    break :blk try app.alloc.print(
                        "Could not undo {s}",
                        .{display_path.bytes},
                    );
                },
                .empty => try app.alloc.dupe(u8, "Nothing to undo."),
            };
            defer app.alloc.free(msg);
            switch (result) {
                .restored => |path| std.heap.c_allocator.free(path),
                .deleted => |path| std.heap.c_allocator.free(path),
                .unavailable => |path| std.heap.c_allocator.free(path),
                .empty => {},
            }
            try app.writeDomainNotice(.{
                .topic = "undo",
                .tone = .neutral,
                .body = msg,
            }, true);
        }

        fn commandHandleMonitor(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            const enabled = if (comptime monitor.supported and @hasField(App, "monitor_enabled")) app.monitor_enabled else false;
            if (!enabled) {
                try app.writeDomainNotice(.{
                    .topic = "monitor",
                    .tone = .neutral,
                    .body = "Monitors are off. Turn them on with `fx config set experimental.monitor true`.",
                }, true);
                return;
            }
            const shown = agents.screenAgentOf(app);
            if (comptime !@hasField(@TypeOf(shown.*), "monitors")) {
                try app.writeDomainNotice(.{
                    .topic = "monitor",
                    .tone = .neutral,
                    .body = "Monitors are only available in terminal UI instances.",
                }, true);
                return;
            }
            switch (monitor.schedule.parseSlashCommand(rest)) {
                .list => {
                    try openQueryMenuOverDraft(app, openMonitorMenu, .{});
                },
                .stop => |id| {
                    try app_monitor_runtime.Runtime(App).stopFromSlash(app, shown, id);
                },
                .invalid => {
                    try app.writeDomainNotice(.{
                        .topic = "monitor",
                        .tone = .warning,
                        .body = "Usage: /monitor [list|stop <id>]",
                    }, true);
                },
            }
        }

        fn commandHandleHook(ctx: *anyopaque, rest: []const u8) !void {
            if (comptime !@hasField(App, "user_hooks")) return;
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .hooks)) {
                try app.writeDomainNotice(.{
                    .topic = "hook",
                    .tone = .warning,
                    .body = "Hooks are unavailable in this host.",
                }, true);
                return;
            }
            try runHookVerbs(app, rest);
        }

        /// Runs the `fx hook` verbs, the same code the CLI runs, and shows what they print in the transcript:
        /// each stdout line as a neutral notice, each stderr line as a warning. `/hook` alone lists the hooks.
        fn runHookVerbs(app: *App, rest: []const u8) !void {
            const alloc = app.alloc;
            var argv = command_lex.tokenize_argv(alloc, rest) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    try app.writeDomainNotice(.{
                        .topic = "hook",
                        .tone = .warning,
                        .body = "/hook: that command line has an unmatched quote or a character fx doesn't take here.",
                    }, true);
                    return;
                },
            };
            defer argv.deinit(alloc);
            const words = try alloc.alloc([:0]const u8, argv.tokens.len);
            defer alloc.free(words);
            var copied: usize = 0;
            defer for (words[0..copied]) |word| alloc.free(word);
            for (argv.tokens, words) |token, *word| {
                const copy = try alloc.allocSentinel(u8, token.value.len, 0);
                @memcpy(copy, token.value);
                word.* = copy;
                copied += 1;
            }
            const list_words = [_][:0]const u8{"list"};
            const run_words: []const [:0]const u8 = if (words.len == 0) &list_words else words;

            // The verbs run on their own thread, and the tick shows what they print (collectHookVerbFacts).
            if (app.hook_job.running()) {
                const body = if (app.hook_job.cancelable())
                    "/hook test is still running. Press Esc twice to stop it."
                else
                    "A /hook command is still running. Wait for it to finish.";
                try app.writeDomainNotice(.{ .topic = "hook", .tone = .warning, .body = body }, true);
                return;
            }
            try app.hook_job.start(std.heap.c_allocator, io_mod.homeDir(), app.workspace_root, hooksEnabled(app), run_words);
            app.shell.render_requests.request(.footer);
        }

        /// Whether this app runs hooks: the `experimental.hooks` setting that `fx hook list` reads.
        fn hooksEnabled(app: *App) bool {
            if (app.user_hooks) |*hooks_runtime| return hooks_runtime.enabled;
            return false;
        }

        /// Shows each non-empty line of a `/hook` result as one notice in the transcript.
        fn writeHookNotices(app: *App, text: []const u8, tone: types.NoticeTone) !void {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                try app.writeDomainNotice(.{ .topic = "hook", .tone = tone, .body = line }, true);
            }
        }

        fn commandHandleMcp(ctx: *anyopaque, rest: []const u8) !void {
            if (comptime !@hasDecl(App, "runMcpVerbs")) return;
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .mcp)) {
                try app.writeDomainNotice(.{
                    .topic = "mcp",
                    .tone = .warning,
                    .body = mcp_unavailable_notice,
                }, true);
                return;
            }
            // `/mcp` alone opens the menu, and `/mcp VERB` runs the verbs
            // `fx mcp` has. The router trimmed `rest` and kept a blank after
            // a `\`, which is part of the last word.
            if (rest.len > 0) return app.runMcpVerbs(rest);
            try openQueryMenuOverDraft(app, openMcpMenu, .{});
        }

        fn openMcpMenu(app: *App) !void {
            app.openMcpHostMenu();
        }

        fn openMonitorMenu(app: *App) !void {
            try app_monitor_runtime.Runtime(App).openMenu(app);
        }

        fn commandTrustFolder(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .mcp)) {
                try app.writeDomainNotice(.{
                    .topic = "mcp",
                    .tone = .warning,
                    .body = mcp_unavailable_notice,
                }, true);
                return;
            }
            if (comptime !@hasField(App, "mcp")) return;
            // Every app with MCP has the /trust state; /trust grants trust only through it, after its check that the
            // person, not fx's own agent, asks.
            if (comptime !@hasField(App, "folder_trust")) return;
            // The hook part runs on its own thread, and the tick shows what it found (collectFolderTrustFacts).
            try app_folder_trust_runtime.run(app, &app.folder_trust, std.heap.c_allocator, rest, if (comptime experiment_build.included) hooksEnabled(app) else false);
            app.shell.render_requests.request(.footer);
        }

        fn commandHandleMods(ctx: *anyopaque, rest: []const u8) !void {
            if (comptime !@hasDecl(App, "runModVerbs")) return;
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .mods)) {
                try app.writeDomainNotice(.{
                    .topic = "mods",
                    .tone = .warning,
                    .body = "Mods are unavailable in this host because filesystem access is not provided.",
                }, true);
                return;
            }
            return app.runModVerbs(rest);
        }

        noinline fn commandHandleSkills(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .skills)) {
                try app.writeDomainNotice(.{
                    .topic = "skills",
                    .tone = .warning,
                    .body = "Skills are unavailable in this host because filesystem access is not provided.",
                }, true);
                return;
            }
            const provider = app.skillsCommandProvider();
            const command = provider.parseCommand(rest);

            // An install that may clone runs as a job, so the composer stays
            // live while it runs (R2.1).
            if (comptime @hasField(App, "skills_install_job")) switch (command) {
                .install => |install| if (provider.install_fn) |install_fn| {
                    return startSkillsInstall(app, agents.screenAgentOf(app), install_fn, install);
                },
                else => {},
            };

            if (comptime @hasDecl(App, "requestSkillsRefresh")) switch (command) {
                .list => {
                    const generation = try app.requestSkillsRefresh();
                    try app.skills.queueRefreshAction(app.alloc, generation, .list);
                    try collectSkillsRefreshFacts(app, agents.screenAgentOf(app));
                    return;
                },
                .show => |name| {
                    const generation = try app.requestSkillsRefresh();
                    try app.skills.queueRefreshAction(
                        app.alloc,
                        generation,
                        .{ .show = name },
                    );
                    try collectSkillsRefreshFacts(app, agents.screenAgentOf(app));
                    return;
                },
                .install, .create, .remove, .path, .usage => {},
            };
            try executeSkillsCommand(app, agents.screenAgentOf(app), provider, command);
            try collectSkillsRefreshFacts(app, agents.screenAgentOf(app));
        }

        /// Says the install started and starts its job (app_skills_install_job_runtime.zig). The tick shows its
        /// result (`collectSkillsInstallFacts`).
        fn startSkillsInstall(
            app: *App,
            agent: *AppAgent,
            install_fn: skill_commands.InstallFn,
            install: skill_commands.InstallCommand,
        ) !void {
            try writeSkillDiagnosticNotice(app, agent);
            const install_notice = try app.alloc.print("Installing from {s}...", .{install.source});
            defer app.alloc.free(install_notice);
            try app.writeDomainNotice(.{ .topic = "skills", .tone = .neutral, .body = install_notice }, true);
            app.skills_install_job.start(app.alloc, install_fn, app.skills.dir, install) catch |err| {
                debug_trace.logf("skills", "skill install not started err={s}", .{@errorName(err)});
                try app.writeDomainNotice(.{
                    .topic = "skills",
                    .tone = .@"error",
                    .body = "Failed to install. fx could not start the install.",
                }, true);
            };
        }

        /// Shows the result of the install job that ended, and frees retired jobs, whose results are dropped.
        pub fn collectSkillsInstallFacts(app: *App) !void {
            // A host without skills starts no install (`commandHandleSkills`).
            if (comptime !@hasField(App, "skills_install_job") or !runtime_profile.allows(App, .skills)) return;
            const job = &app.skills_install_job;
            job.reapRetired();
            const outcome = job.finished() orelse return;
            defer job.finish();
            switch (outcome.*) {
                .running => unreachable,
                .done => |*result| try applySkillsCommandResult(app, result),
                .failed => |err| {
                    debug_trace.logf("skills", "skill install failed err={s}", .{@errorName(err)});
                    try app.writeDomainNotice(.{
                        .topic = "skills",
                        .tone = .@"error",
                        .body = "Failed to install. Check the source path or URL and try again.",
                    }, true);
                },
            }
            try collectSkillsRefreshFacts(app, agents.screenAgentOf(app));
        }

        pub fn collectSkillsRefreshFacts(app: *App, agent: *AppAgent) !void {
            var ready = app.skills.takeReadyRefreshAction() orelse return;
            defer ready.deinit(app.alloc);
            if (!ready.succeeded) {
                try app.writeDomainNotice(.{
                    .topic = "skills",
                    .tone = .@"error",
                    .body = if (ready.action == .startup_notice)
                        "Skills could not be loaded. Run /skills to try again."
                    else
                        "Skills could not be refreshed. The previous catalog was not shown as current.",
                }, true);
                return;
            }
            switch (ready.action) {
                .startup_notice => try app_bootstrap_runtime.Runtime(App).writeSkillDiagnosticsNotice(app, agent),
                .list => try executeSkillsCommand(
                    app,
                    agent,
                    app.skillsCommandProvider(),
                    .list,
                ),
                .show => |name| try executeSkillsCommand(
                    app,
                    agent,
                    app.skillsCommandProvider(),
                    .{ .show = name },
                ),
                .notice => |body| try app.writeDomainNotice(.{
                    .topic = noticeTopicForBody("skills", body),
                    .tone = .neutral,
                    .body = body,
                }, true),
            }
        }

        fn executeSkillsCommand(
            app: *App,
            agent: *AppAgent,
            provider: skill_commands.Provider,
            command: skill_commands.Command,
        ) !void {
            try writeSkillDiagnosticNotice(app, agent);

            switch (command) {
                .install => |install| {
                    const install_notice = try app.alloc.print("Installing from {s}...", .{install.source});
                    defer app.alloc.free(install_notice);
                    try app.writeDomainNotice(.{
                        .topic = "skills",
                        .tone = .neutral,
                        .body = install_notice,
                    }, true);
                },
                .show => |name| switch (skill_runtime.resolveSkill(app.skills.items, name, null)) {
                    .ambiguous_name => {
                        // The name is the menu's query, so the draft is set
                        // aside first and comes back when the menu closes, or
                        // at once when the menu does not open.
                        return openQueryMenuOverDraft(app, openSkillsMenuOn, .{name});
                    },
                    .found, .not_found, .name_location_mismatch => {},
                },
                else => {},
            }

            var result = try provider.executeCommand(app.alloc, command, .{
                .skills_dir = app.skills.dir,
                .find_ctx = @ptrCast(app),
                .find_skill = findSkillForProvider,
            });
            defer result.deinit(app.alloc);

            try applySkillsCommandResult(app, &result);
        }

        /// Usage lines name the command; a topic tag would repeat it.
        fn noticeTopicForBody(comptime default: []const u8, body: []const u8) []const u8 {
            return if (std.mem.startsWith(u8, body, "usage:")) "" else default;
        }

        fn findSkillForProvider(ctx: *anyopaque, name: []const u8) ?skill_commands.SkillInfo {
            const app: *App = @ptrCast(@alignCast(ctx));
            var fallback: ?skill_runtime.Skill = null;
            for (app.skills.items) |skill| {
                if (!std.mem.eql(u8, skill.name, name)) continue;
                if (skill_runtime.isManagedInstallSkill(skill)) return skillInfoForProvider(skill);
                if (fallback == null) fallback = skill;
            }
            const skill = fallback orelse return null;
            return skillInfoForProvider(skill);
        }

        fn skillInfoForProvider(skill: skill_runtime.Skill) skill_commands.SkillInfo {
            return .{
                .path = skill.path,
                .source_label = skill.mod_label orelse skill_runtime.skillSourceLabel(skill.source),
                .managed_install = skill_runtime.isManagedInstallSkill(skill),
            };
        }

        fn writeSkillDiagnosticNotice(app: *App, agent: *AppAgent) !void {
            if (app.skills.diagnostics.len == 0) return;

            var out: std.Io.Writer.Allocating = .init(app.alloc);
            defer out.deinit();
            try skill_runtime.writeDiagnosticSummary(app.alloc, &out.writer, app.skills.diagnostics);
            const body = try out.toOwnedSlice();
            defer app.alloc.free(body);
            const claimed = if (comptime agents.hasAgentField(App, "session") and @hasDecl(@TypeOf(agent.session), "claimContextNotice"))
                try agent.session.claimContextNotice(app.alloc, body)
            else
                true;
            const inline_notice = claimed and skill_runtime.hasUnreadableDiagnostic(app.skills.diagnostics);
            try app.writeDomainNotice(.{
                .topic = "skills",
                .tone = .warning,
                .body = body,
                .visibility = if (inline_notice) .compact_and_full else .full_only,
            }, true);
        }

        fn openSkillsMenu(app: *App) !void {
            app.skills.openMenu(app.input_runtime.edit_state.input.items);
        }

        /// Opens the skills menu with `query`, such as a name two skills share.
        fn openSkillsMenuOn(app: *App, query: []const u8) !void {
            try app.input_runtime.textReplacementState().replace(app.alloc, query);
            app.skills.openMenuAt(.command, null, app.input_runtime.edit_state.input.items);
        }

        fn openSkillsMenuFocusedOn(app: *App, name: []const u8) !void {
            _ = app.skills.openMenuFocusedByName(name, app.input_runtime.edit_state.input.items);
        }

        fn applySkillsCommandResult(app: *App, result: *const skill_commands.CommandResult) !void {
            switch (result.*) {
                .open_menu => try openQueryMenuOverDraft(app, openSkillsMenu, .{}),
                .focus_menu => |name| try openQueryMenuOverDraft(app, openSkillsMenuFocusedOn, .{name}),
                .notice => |notice| {
                    if (notice.reload and comptime @hasDecl(App, "requestSkillsRefresh")) {
                        try queueSkillsNoticeAfterRefresh(app, notice.text);
                    } else {
                        try app.writeDomainNotice(.{
                            .topic = noticeTopicForBody("skills", notice.text),
                            .tone = .neutral,
                            .body = notice.text,
                        }, true);
                    }
                },
                .installed => |install_result| {
                    var installed_notice: std.Io.Writer.Allocating = .init(app.alloc);
                    defer installed_notice.deinit();

                    for (install_result.installed.items) |name| {
                        try installed_notice.writer.print("Installed: {s}\n", .{name});
                    }

                    const msg = try installed_notice.toOwnedSlice();
                    defer app.alloc.free(msg);
                    if (comptime @hasDecl(App, "requestSkillsRefresh")) {
                        try queueSkillsNoticeAfterRefresh(
                            app,
                            std.mem.trimEnd(u8, msg, "\n"),
                        );
                    } else {
                        try app.writeDomainNotice(.{
                            .topic = "skills",
                            .tone = .neutral,
                            .body = std.mem.trimEnd(u8, msg, "\n"),
                        }, true);
                    }
                },
            }
        }

        fn queueSkillsNoticeAfterRefresh(app: *App, body: []const u8) !void {
            const generation = try app.requestSkillsRefresh();
            try app.skills.queueRefreshAction(
                app.alloc,
                generation,
                .{ .notice = body },
            );
        }

        /// Closes every footer menu and panel so another one can take the
        /// footer: every menu that holds the composer (`closeComposerMenus`),
        /// a `$` skill list, and the panels a typed command opens.
        pub fn closeFooterMenus(app: *App) void {
            const agent = if (comptime agents.hasAgentField(App, "session_persistence")) agents.screenAgentOf(app) else {};
            _ = closeComposerMenus(app, agent, "menu_replaced", .{});
            // A `$` skill list reads its query from the draft, so the text stays.
            if (comptime @hasField(App, "skills")) app.skills.closeMenu();
            closePanelsIfPresent(app);
        }

        /// Closes the panels a typed command opens. They set nothing aside
        /// and hold no query, so the composer keeps its text.
        pub fn closePanelsIfPresent(app: *App) void {
            if (comptime !@hasField(App, "input_runtime")) return;
            const InputRuntime = @TypeOf(app.input_runtime);
            if (comptime @hasField(InputRuntime, "statusline_menu")) app.input_runtime.statusline_menu.close();
            if (comptime @hasField(InputRuntime, "info_panel")) app.input_runtime.info_panel.close();
            if (comptime @hasField(InputRuntime, "workspace_menu")) app.input_runtime.workspace_menu.close();
        }

        /// Closes the model picker that set the person's draft aside, because
        /// another surface takes the composer (`closeComposerMenus`), and gives
        /// the draft back (`giveBackModelPickerDraftOf`). What the composer
        /// still holds is the picker's query, or a Ctrl+P stage once its
        /// catalog closed, so it is dropped, with a trace when there is any.
        /// A worker's Gemini API key prompt closes only once its field takes
        /// no more keys; a field that still takes them is the sign-in
        /// picker's, and closes with it
        /// (`provider_picker_runtime.closeKeyColumnPastEntry`). False when no
        /// picker gave a draft back.
        pub fn giveBackModelPickerDraft(app: *App, reason: []const u8) bool {
            if (comptime !inputRuntimeHas("model_picker_draft")) return false;
            const picker = app.input_runtime.modelPickerHoldingDraft() orelse return false;
            if (picker == .google_api_key) return provider_picker_runtime.Runtime(App).closeKeyColumnPastEntry(app);
            const query_bytes = app.input_runtime.edit_state.input.items.len;
            if (query_bytes > 0) {
                debug_trace.logf("input", "model picker closed and its query cleared reason={s} picker={t} query_bytes={d}", .{ reason, picker, query_bytes });
            }
            return giveBackModelPickerDraftOf(app, picker);
        }

        /// Gives back the draft that `picker` set aside, or that any model
        /// picker set aside when `picker` is null, drops what the picker left
        /// in the composer, and paints the footer with the draft. A picker
        /// opened for an agent's model lets go of that agent first, so its
        /// card comes back: a draft that itself reads `/model ...` would keep
        /// the target. A draft a newer picker set aside stays, since it would
        /// land in that picker's query box. False when no such draft waits.
        /// Every model picker's draft comes back through here.
        pub fn giveBackModelPickerDraftOf(app: *App, picker: ?core_input_runtime.ModelPicker) bool {
            if (comptime !inputRuntimeHas("model_picker_draft")) return false;
            const holder = app.input_runtime.modelPickerHoldingDraft() orelse return false;
            if (picker != null and picker.? != holder) return false;
            if (comptime @hasField(App, "model_choice_target")) {
                if (holder == .agent_choice) app.model_choice_target = null;
            }
            const given_back = app.input_runtime.giveBackModelPickerDraft(app.alloc);
            std.debug.assert(given_back);
            requestFooterPaint(app);
            return true;
        }

        /// Opens a model picker that borrows the composer as its query box:
        /// sets the person's draft aside for `picker`, then calls `open` with
        /// `app` and `args`. When `open` fails, the draft comes back
        /// (`giveBackModelPickerDraftOf`), and a picker for an agent's model
        /// lets go of the agent the caller named, so no draft is left aside
        /// with no picker open. Every model picker opens through here.
        pub fn openModelPickerOverDraft(app: *App, picker: core_input_runtime.ModelPicker, comptime open: anytype, args: anytype) !void {
            app.input_runtime.setDraftAsideForModelPicker(picker);
            errdefer _ = giveBackModelPickerDraftOf(app, picker);
            try @call(.auto, open, .{app} ++ args);
        }

        fn requestFooterPaint(app: *App) void {
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        /// Closes `menu`, which holds the composer, so the surface that
        /// replaces it never keeps its query as the draft, and gives back the
        /// draft it set aside. Help, `/effort`, `/usage`, and the agent list
        /// clear their own search as their draft comes back. The others clear
        /// their query once (`clearClosedMenuQuery`) and give back the draft
        /// they set aside (`giveBackQueryMenuDraft`): `/settings`, with a
        /// `/model` list open inside it, `/model` and the Ctrl+P catalog,
        /// `/mcp`, a typed `/skills`, and `agent`'s session picker, whose
        /// row's open is dropped too (`tests/tla/session_picker/SessionOpen.tla`
        /// SwitchAway). True when it closed.
        pub fn closeComposerMenu(app: *App, agent: anytype, menu: ComposerMenu, reason: []const u8) bool {
            switch (menu) {
                .agents => {
                    if (comptime !@hasDecl(App, "closeAgentsMenu")) return false;
                    app.closeAgentsMenu();
                },
                .help => {
                    if (comptime !inputRuntimeHas("help_menu")) return false;
                    if (comptime @hasDecl(@TypeOf(app.input_runtime), "closeHelpMenu")) {
                        _ = app.input_runtime.closeHelpMenu(app.alloc, reason);
                    } else {
                        app.input_runtime.help_menu.close();
                    }
                },
                .effort => {
                    if (comptime !inputRuntimeHas("effort_menu") or !@hasDecl(@FieldType(App, "input_runtime"), "cancelEffortMenu")) return false;
                    _ = app.input_runtime.cancelEffortMenu(app.alloc, reason);
                },
                .usage => {
                    if (comptime !inputRuntimeHas("usage_menu")) return false;
                    closeUsageMenu(app, reason);
                },
                .settings => {
                    if (comptime !inputRuntimeHas("settings_menu")) return false;
                    app.input_runtime.settings_menu.close();
                    const model_list = if (comptime @hasField(App, "model_cache")) app.model_cache.menu.active else false;
                    if (comptime @hasField(App, "model_cache")) {
                        if (model_list) app.model_cache.closeMenu();
                    }
                    clearQueryAndGiveBackDraft(app, reason, if (model_list) "settings,model" else "settings");
                },
                .model => {
                    if (comptime !@hasField(App, "model_cache")) return false;
                    app.model_cache.closeMenu();
                    clearQueryAndGiveBackDraft(app, reason, "model");
                    // The Ctrl+P catalog set the draft aside as a model picker.
                    _ = giveBackModelPickerDraft(app, reason);
                },
                .mcp => {
                    if (comptime !(@hasField(App, "mcp") and @hasDecl(@TypeOf(app.mcp), "closeHostMenu"))) return false;
                    app.mcp.closeHostMenu();
                    clearQueryAndGiveBackDraft(app, reason, "mcp");
                },
                .monitors => {
                    if (comptime !experiment_build.included or !@hasField(App, "monitor_menu")) return false;
                    app_monitor_runtime.Runtime(App).closeMenu(app);
                    clearQueryAndGiveBackDraft(app, reason, "monitors");
                },
                .skills => {
                    if (comptime !@hasField(App, "skills")) return false;
                    app.skills.closeMenu();
                    clearQueryAndGiveBackDraft(app, reason, "skills");
                },
                .sessions => {
                    if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
                    app_session_runtime.Runtime(App).cancelSessionPickerToComposer(app, agent);
                    clearQueryAndGiveBackDraft(app, reason, "sessions");
                },
            }
            return true;
        }

        /// Closes the menus that hold `agent`'s composer but those that keep
        /// their own draft (`composer_menu.own_draft_menus`), and the panels
        /// a typed command opens, as the sign-in picker opening does: a panel
        /// left open would draw over the picker and take its Esc.
        pub fn closeComposerMenusOf(app: *App, agent: anytype, reason: []const u8) void {
            _ = closeComposerMenus(app, agent, reason, composer_menu.own_draft_menus);
            closePanelsIfPresent(app);
        }

        /// Closes what the footer shows for `agent` before it leaves the
        /// screen, the one list of what an agent switch closes (R1.8): every
        /// menu that holds its composer but the agent list, so each gives the
        /// draft it set aside back to `agent`
        /// (`composer_menu.agent_switch_keeps`), and the panels, which showed
        /// that agent's screen, as the agent list's open closes them
        /// (`closeFooterMenus`). A `$` skill list follows the draft instead.
        pub fn closeFooterMenusForSwitch(app: *App, agent: anytype) void {
            _ = closeComposerMenus(app, agent, "agent_switched", composer_menu.agent_switch_keeps);
            closePanelsIfPresent(app);
        }

        fn inputRuntimeHas(comptime field: []const u8) bool {
            return @hasField(App, "input_runtime") and @hasField(@FieldType(App, "input_runtime"), field);
        }

        fn clearQueryAndGiveBackDraft(app: *App, reason: []const u8, menu: []const u8) void {
            clearClosedMenuQuery(app, reason, menu);
            _ = giveBackQueryMenuDraft(app, reason);
        }

        /// Closes every menu that holds `agent`'s composer but those in
        /// `keep`, in `ComposerMenu`'s order, and the agent list last, so the
        /// draft it set aside comes back after the other queries are cleared.
        /// A model picker that set the person's draft aside, Ctrl+P or the
        /// picker opened for an agent's model, gives it back too, so no menu
        /// closed here leaves state behind: left set aside, the next key or
        /// paste would be dropped to bring it back (`settleModelPickerDraft`),
        /// and Ctrl+C would back out of a picker that is no longer open. The
        /// `/provider ... api-key` key column closes too, with its line, once
        /// its field takes no more keys, as while its key saves
        /// (`provider_picker_runtime.closeKeyColumnPastEntry`). Every path that
        /// replaces such a menu, sets the composer aside, or switches agents
        /// closes it here. True when one closed, the key column closed, or a
        /// picker gave its draft back. `agent` is the agent whose
        /// session picker counts, of any runtime's agent type; an app without
        /// session pickers passes `{}`.
        pub fn closeComposerMenus(app: *App, agent: anytype, reason: []const u8, keep: composer_menu.ComposerMenuSet) bool {
            const Menus = composer_menu.Menus(App);
            var closed = false;
            for (std.enums.values(ComposerMenu)) |menu| {
                if (menu == .agents or keep.contains(menu)) continue;
                if (Menus.isOpen(app, agent, menu) and closeComposerMenu(app, agent, menu, reason)) closed = true;
            }
            // The key column's line is the column's, never the person's draft:
            // it goes now, before the surface that takes the composer sets
            // the composer aside, and a key that saves goes on.
            if (provider_picker_runtime.Runtime(App).closeKeyColumnPastEntry(app)) closed = true;
            if (giveBackModelPickerDraft(app, reason)) closed = true;
            if (!keep.contains(.agents) and Menus.isOpen(app, agent, .agents) and closeComposerMenu(app, agent, .agents, reason)) closed = true;
            // Before the surface that replaces them acts, such as
            // `closeFooterMenus` closing the `$` list for a panel.
            if (comptime @hasDecl(App, "syncSkillListToGivenBackDraft")) app.syncSkillListToGivenBackDraft();
            return closed;
        }

        /// Clears the composer that a closed menu searched with, so its query
        /// is never kept as the draft. A draft the menu set aside when it
        /// opened comes back after it (`giveBackQueryMenuDraft`); no
        /// shortcut opens these menus over a draft
        /// (`command_router.chordCommandRoute`).
        fn clearClosedMenuQuery(app: *App, reason: []const u8, menu: []const u8) void {
            debug_trace.logf("input", "menu closed and its query cleared reason={s} menu={s} query_bytes={d}", .{ reason, menu, app.input_runtime.edit_state.input.items.len });
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            pasted_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
        }

        /// Opens a menu that searches with the composer. It never takes the
        /// person's draft as its query: the footer's menus close, and a
        /// draft, such as the images a command typed after them keeps, is set
        /// aside, as `/help`, `/effort`, and `/usage` do. Then `open` runs
        /// with `app` and `args`. When no menu holds the composer after it,
        /// because `open` failed or did not open one, the draft comes back at
        /// once (`giveBackQueryMenuDraft`); otherwise it comes back when the
        /// menu closes. The images stay staged meanwhile. Every query menu
        /// opens through here.
        fn openQueryMenuOverDraft(app: *App, comptime open: anytype, args: anytype) !void {
            closeFooterMenus(app);
            if (comptime @hasField(App, "input_runtime") and @hasDecl(@FieldType(App, "input_runtime"), "setDraftAsideForQueryMenu")) {
                app.input_runtime.setDraftAsideForQueryMenu();
            }
            defer if (!queryMenuOpen(app)) {
                _ = giveBackQueryMenuDraft(app, "menu_not_opened");
            };
            try @call(.auto, open, .{app} ++ args);
            requestFooterPaint(app);
        }

        fn queryMenuOpen(app: *App) bool {
            const agent = if (comptime agents.hasAgentField(App, "session_persistence")) agents.screenAgentOf(app) else {};
            return composer_menu.Menus(App).active(app, agent) != null;
        }

        /// Gives back the draft a closed query menu set aside, drops the
        /// query the menu left in the composer, and paints the footer with
        /// the draft, with a trace. False when none waits. Every query menu's
        /// draft comes back through here.
        pub fn giveBackQueryMenuDraft(app: *App, reason: []const u8) bool {
            if (comptime !@hasField(App, "input_runtime") or
                !@hasDecl(@TypeOf(app.input_runtime), "giveBackQueryMenuDraft")) return false;
            if (!app.input_runtime.giveBackQueryMenuDraft(app.alloc)) return false;
            debug_trace.logf("input", "query menu draft given back reason={s} bytes={d} image_tokens={d}", .{
                reason,
                app.input_runtime.edit_state.input.items.len,
                app.input_runtime.entities.image_tokens.items.len,
            });
            requestFooterPaint(app);
            return true;
        }

        /// Copies one reply for `/copy` off the input loop
        /// (`app_host_calls.zig`), and the tick says whether the clipboard
        /// took it (`collectCopyFacts`). A test app with no jobs copies in
        /// place.
        fn copyReply(app: *App, text: []const u8) !void {
            if (comptime @hasField(App, "host_calls")) {
                var call = try app_host_calls.CopyText.init(app.clipboard(), text);
                app.host_calls.copy.begin(app.alloc, call) catch |err| {
                    call.deinit();
                    debug_trace.logf("core", "copy not started err={s}", .{@errorName(err)});
                    if (err == error.JobBusy) {
                        return status_note.showOn(app, .{ .topic = "clipboard", .tone = .warning, .body = "/copy is still running. Wait for it to finish." });
                    }
                    return writeCopyNotice(app, false);
                };
                return;
            }
            try writeCopyNotice(app, app.clipboard().copy(text) catch false);
        }

        /// Says whether `/copy`'s clipboard took the reply, once it ended.
        pub fn collectCopyFacts(app: *App) !void {
            if (comptime !@hasField(App, "host_calls")) return;
            var call = app.host_calls.copy.take() orelse return;
            defer call.deinit();
            try writeCopyNotice(app, call.copied);
        }

        fn writeCopyNotice(app: *App, copied: bool) !void {
            if (!copied) {
                try status_note.showOn(app, .{
                    .topic = "clipboard",
                    .tone = .@"error",
                    .body = composer_clipboard.copy_failed_note,
                });
                return;
            }
            try status_note.showOn(app, .{
                .topic = "clipboard",
                .tone = .neutral,
                .body = "Copied to clipboard.",
            });
        }

        fn commandCopyLast(ctx: *anyopaque, target: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            var buffer: [picker_state.max_copy_replies][]const u8 = undefined;
            const replies = agents.screenAgentOf(app).session.copyReplies(&buffer);
            if (replies.len == 0) {
                try status_note.showOn(app, .{
                    .topic = "clipboard",
                    .tone = .neutral,
                    .body = "No assistant reply to copy.",
                });
                return;
            }
            if (target.len == 0 or std.mem.eql(u8, target, "all")) return copyReply(app, replies[0]);
            const targets = try copy_targets.collect(app.alloc, replies);
            defer copy_targets.free(app.alloc, targets);
            for (targets) |candidate| {
                if (std.mem.eql(u8, candidate.name, target)) return copyReply(app, candidate.text);
            }
            try status_note.showOn(app, .{
                .topic = "clipboard",
                .tone = .@"error",
                .body = "Copy target not found. Type /copy followed by a space to see targets.",
            });
        }

        fn commandSubmitFeedback(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleFeedback(app);
        }

        fn commandCreateTrace(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleTraceReport(app);
        }

        fn commandCompactHistory(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime @hasDecl(App, "request_context_compaction")) {
                return app.request_context_compaction(agents.screenAgentOf(app));
            }
            try app.writeDomainNotice(.{
                .topic = "context",
                .tone = .neutral,
                .body = activity_status.compactionFeedbackLabel(.{ .outcome = .no_op }),
            }, true);
        }

        fn commandHandleSettings(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (std.mem.trim(u8, rest, " \t").len == 0) {
                // A settings file that does not load gets the text status, which names the error.
                var settings = config_runtime.loadMergedSettings(app.alloc, app.workspace_root) catch {
                    try session_commands.Commands(App).handleSettings(app, rest);
                    return;
                };
                settings.deinit(app.alloc);
                return openQueryMenuOverDraft(app, openSettingsMenu, .{});
            }
            try session_commands.Commands(App).handleSettings(app, rest);
        }

        fn openSettingsMenu(app: *App) !void {
            app.input_runtime.settings_menu.open();
        }

        fn commandShowCredits(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            // The lookup runs in a `std.Io` task so a slow Gateway or issuer
            // never holds the input loop; `collectCreditsFacts` writes its result.
            if (comptime @hasField(App, "credits_lookup") and !@import("builtin").single_threaded) {
                return startCreditsLookup(app);
            }
            const input: gateway_provider.CreditsLookupInput = .{
                .credential = app.auth.apiKey(),
                .credential_source = if (comptime @hasDecl(@TypeOf(app.auth), "credentialSource"))
                    app.auth.credentialSource()
                else
                    null,
                .tenant = app.auth.gatewayTeam(),
            };
            var snapshot = app.creditsProvider().fetch(app.alloc, input);
            defer snapshot.deinit(app.alloc);
            try writeCreditsNotice(app, snapshot, .current_credential);
        }

        const CreditsLookupArgs = struct {
            input: gateway_provider.CreditsLookupInput,
            renewal: ?credits_lookup.Renewal,
        };

        fn creditsLookupArgs(app: *App) CreditsLookupArgs {
            // A due token still names the session; the task renews it before
            // asking for credits.
            const queued = app.auth.queuedPromptCredential();
            const source = app.auth.credentialSource();
            const renewal: ?credits_lookup.Renewal = if (source) |active|
                if (credentials.sourceRefreshable(active) and app.auth.credentialNeedsRefresh())
                    .{ .transport = app.auth.oauthTransport(), .source = active, .account_id = app.auth.accountId() }
                else
                    null
            else
                null;
            return .{
                .input = .{
                    .credential = if (queued) |credential| credential.api_key else null,
                    .credential_source = source,
                    .tenant = if (queued) |credential| credential.gateway_team else null,
                },
                .renewal = renewal,
            };
        }

        fn startCreditsLookup(app: *App) !void {
            const args = creditsLookupArgs(app);
            const started = app.credits_lookup.start(app.creditsProvider(), args.input, args.renewal, tokenPassEpoch(app)) catch |err| {
                if (err == error.OutOfMemory) return err;
                debug_trace.logf("credits", "lookup start failed err={s}", .{@errorName(err)});
                return app.writeDomainNotice(.{
                    .topic = "credits",
                    .tone = .@"error",
                    .body = "fx could not start a background task to check credits. Try again.",
                }, true);
            };
            try app.writeDomainNotice(.{
                .topic = "credits",
                .tone = .neutral,
                .body = switch (started) {
                    .started => "Checking credits…",
                    .busy => "Credits are still loading.",
                },
            }, true);
        }

        /// Writes the `/credits` result once its background lookup finishes,
        /// after adopting a credential the lookup renewed.
        pub fn collectCreditsFacts(app: *App) !void {
            if (comptime !@hasField(App, "credits_lookup")) return;
            var result = app.credits_lookup.take() orelse return;
            defer result.deinit();
            if (result.renewed) |*renewed| try app.adoptRenewedCredential(renewed);
            // A reply that started before the credential changed says
            // nothing about the current team's Token Pass.
            const current = result.epoch == tokenPassEpoch(app);
            if (!current) debug_trace.logf("credits", "token pass reply ignored reason=credential_changed", .{});
            try writeCreditsNotice(app, result.snapshot, if (current) .current_credential else .earlier_credential);
        }

        fn tokenPassEpoch(app: *App) u32 {
            if (comptime !@hasField(App, "model_cache")) return 0;
            return app.model_cache.token_pass_epoch;
        }

        /// Which credential a credits reply belongs to.
        const ReplyFor = enum {
            /// The credential fx uses now: the reply may update Token Pass state.
            current_credential,
            /// An earlier credential: show the reply, but it says nothing
            /// about the current team.
            earlier_credential,
        };

        /// Writes the credits notice, and records what it says about Token
        /// Pass when it belongs to the current credential.
        fn writeCreditsNotice(app: *App, snapshot: output_contracts.CreditsSnapshot, reply_for: ReplyFor) !void {
            const text = snapshot.renderInteractiveBody(app.alloc) catch {
                try app.writeDomainNotice(.{
                    .topic = "credits",
                    .tone = .@"error",
                    .body = "Failed to render credits.",
                }, true);
                return;
            };
            defer app.alloc.free(text);
            try app.writeDomainNotice(.{
                .topic = "credits",
                .tone = if (snapshot.err_message == null) .neutral else .@"error",
                .body = text,
            }, true);
            if (reply_for == .earlier_credential) return;
            if (comptime @hasField(App, "model_cache")) {
                if (snapshot.err_message == null) {
                    if (token_pass_check.answerOf(snapshot)) |answer| {
                        token_pass_runtime.Runtime(App).record(app, answer, "credits");
                    } else if (app.model_cache.tokenPassStatus() == .active) {
                        // The team uses Token Pass, but this reply does not
                        // mention Token Pass: point at the tab that has it.
                        try app.writeDomainNotice(.{
                            .topic = "credits",
                            .tone = .neutral,
                            .body = "Token Pass credit is a separate balance. See it in the Token Pass tab: " ++ token_pass.dashboard_url,
                        }, true);
                    }
                }
            }
        }

        fn commandPasteClipboard(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try image_commands.Commands(App).attachClipboard(app);
        }

        fn commandHandleFast(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try session_commands.Commands(App).handleFast(app, agents.screenAgentOf(app), rest);
        }

        fn commandHandleUltrafast(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try session_commands.Commands(App).handleUltrafast(app, agents.screenAgentOf(app), rest);
        }

        fn commandHandleStatusline(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (std.mem.trim(u8, rest, " \t").len == 0) {
                closeFooterMenus(app);
                app.input_runtime.statusline_menu.open();
                app.shell.render_requests.request(.footer);
                return;
            }
            try handleStatuslineCommand(app, rest);
        }

        fn commandHandleNotifications(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleNotificationsCommand(app, rest);
        }

        fn commandHandleTheme(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleThemeCommand(app, rest);
        }

        fn commandHandleShell(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleShellCommand(app, rest);
        }

        fn commandHandleSandbox(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleSandboxCommand(app, rest);
        }

        fn commandHandleWorkspace(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !@hasDecl(App, "workspaceAccess")) {
                try app.writeDomainNotice(.{
                    .topic = "workspace",
                    .tone = .@"error",
                    .body = "Workspace access is unavailable in this runtime.",
                }, true);
                return;
            }
            if (std.mem.trim(u8, rest, " \t").len == 0) {
                refreshWorkspaceAvailabilityForList(app) catch |err| {
                    const reason = output_contracts.workspaceErrorMessage(err) orelse "workspace refresh failed";
                    const message = try app.alloc.print("Workspace refresh rejected: {s}", .{reason});
                    defer app.alloc.free(message);
                    try app.writeDomainNotice(.{
                        .topic = "workspace",
                        .tone = .@"error",
                        .body = message,
                    }, true);
                    return;
                };
                closeFooterMenus(app);
                app.input_runtime.workspace_menu.open();
                app.shell.render_requests.request(.footer);
                return;
            }
            try handleWorkspaceCommand(app, rest);
        }

        fn commandShowVersion(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            var label_buf: [update_target.max_version_label_bytes]u8 = undefined;
            const build: update_target.CurrentBuild = .{
                .channel = if (@hasDecl(App, "build_update_channel")) App.build_update_channel else .stable,
                .version = App.app_version,
                .revision = if (@hasDecl(App, "build_revision")) App.build_revision else "",
            };
            const label = try build.writeVersionLabel(&label_buf);
            try app.writeDomainNotice(.{
                .topic = "version",
                .tone = .neutral,
                .body = label,
            }, true);
        }

        fn commandUnknown(ctx: *anyopaque, cmd: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try app.writeDomainNotice(.{
                .topic = "command",
                .tone = .@"error",
                .body = command_router.removedSlashNotice(cmd) orelse "Unknown command. Try /help.",
            }, true);
        }
    };
}

test "workspace slash parser preserves paths with spaces and rejects incomplete actions" {
    try std.testing.expect((try parseWorkspaceCommand("")) == null);
    try std.testing.expect((try parseWorkspaceCommand(" list ")) == null);
    switch ((try parseWorkspaceCommand("clear")).?) {
        .clear => {},
        else => return error.TestExpectedEqual,
    }
    switch ((try parseWorkspaceCommand(" add /tmp/shared project ")).?) {
        .add => |path| try std.testing.expectEqualStrings("/tmp/shared project", path),
        else => return error.TestExpectedEqual,
    }
    switch ((try parseWorkspaceCommand("remove\t/tmp/shared project")).?) {
        .remove => |path| try std.testing.expectEqualStrings("/tmp/shared project", path),
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectError(error.InvalidWorkspaceCommand, parseWorkspaceCommand("add"));
    try std.testing.expectError(error.InvalidWorkspaceCommand, parseWorkspaceCommand("remove"));
    try std.testing.expectError(error.InvalidWorkspaceCommand, parseWorkspaceCommand("unknown"));
}

test "workspace mutation admission rejects queue-zero processing gap" {
    const alloc = std.testing.allocator;
    var app = struct {
        main_agent: struct {
            stream: struct { active: bool = false } = .{},
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    }{};
    defer app.agent().worker.deinit(alloc);

    try app.agent().worker.enqueuePrompt(alloc, .{
        .author = .user,
        .prompt = try alloc.dupe(u8, "active turn"),
        .images = &.{},
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    });
    const active = (try app.agent().worker.waitAndTakeNextPrompt(alloc)).?;
    defer worker_runtime.freeQueuedPrompt(alloc, active);

    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.queuedPromptCount());
    try std.testing.expect(!tryBeginWorkspaceMutation(&app));

    app.agent().worker.finishProcessing();
    try std.testing.expect(tryBeginWorkspaceMutation(&app));
    app.agent().worker.releaseTurnStartHold();
}

test "workspace list refresh waits for an idle turn" {
    const alloc = std.testing.allocator;
    const TestApp = struct {
        main_agent: struct {
            stream: struct { active: bool = false } = .{},
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},
        available: bool = true,
        active: bool = true,
        index_refresh_count: usize = 0,

        pub fn refreshWorkspaceAccess(self: *@This()) !bool {
            self.available = false;
            self.active = false;
            self.index_refresh_count += 1;
            return true;
        }

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app = TestApp{};
    defer app.agent().worker.deinit(alloc);

    app.agent().stream.active = true;
    try refreshWorkspaceAvailabilityForList(&app);
    try std.testing.expect(app.available);
    try std.testing.expect(app.active);
    try std.testing.expectEqual(@as(usize, 0), app.index_refresh_count);

    app.agent().stream.active = false;
    try app.agent().worker.enqueuePrompt(alloc, .{
        .author = .user,
        .prompt = try alloc.dupe(u8, "active turn"),
        .images = &.{},
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    });
    const queued = (try app.agent().worker.waitAndTakeNextPrompt(alloc)).?;
    defer worker_runtime.freeQueuedPrompt(alloc, queued);

    try refreshWorkspaceAvailabilityForList(&app);
    try std.testing.expect(app.available);
    try std.testing.expect(app.active);
    try std.testing.expectEqual(@as(usize, 0), app.index_refresh_count);

    app.agent().worker.finishProcessing();
    try refreshWorkspaceAvailabilityForList(&app);
    try std.testing.expect(!app.available);
    try std.testing.expect(!app.active);
    try std.testing.expectEqual(@as(usize, 1), app.index_refresh_count);
}

test "workspace list reports refresh rejection without replacing access" {
    const alloc = std.testing.allocator;
    const Access = @import("../workspace/workspace_access.zig").WorkspaceAccess;
    const TestApp = struct {
        alloc: std.mem.Allocator,
        workspace_root: []const u8 = "/tmp/workspace",
        main_agent: struct {
            stream: struct { active: bool = false } = .{},
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},
        access: Access = .{},
        transcript: std.ArrayList(u8) = .empty,
        last_tone: ?types.NoticeTone = null,

        fn deinit(self: *@This()) void {
            self.agent().worker.deinit(self.alloc);
            self.transcript.deinit(self.alloc);
        }

        pub fn refreshWorkspaceAccess(_: *@This()) !bool {
            return error.TooManyDirectories;
        }

        pub fn workspaceAccess(self: *@This()) *const Access {
            return &self.access;
        }

        fn installWorkspaceAccess(_: *@This(), _: *Access) bool {
            return false;
        }

        pub noinline fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            self.last_tone = notice.tone;
            try self.transcript.appendSlice(self.alloc, notice.body);
        }

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };

    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    try handleWorkspaceCommand(&app, "");
    try std.testing.expectEqual(types.NoticeTone.@"error", app.last_tone.?);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Workspace refresh rejected: additional directory limit reached") != null);
    try std.testing.expectEqual(@as(usize, 0), app.access.entries.len);
}

fn handleRenameCommand(app: anytype, rest: []const u8) !void {
    const App = @TypeOf(app.*);
    const SessionRuntime = app_session_runtime.Runtime(App);
    const agent = agents.screenAgentOf(app);
    if (std.mem.trim(u8, rest, " \t\r\n").len == 0) {
        const start = try SessionRuntime.startTitleRename(app, agent);
        try SessionRuntime.announceTitleRenameStart(app, agent, start);
        return;
    }
    // A rename to the current title is still saved, so it pins the title;
    // only the notice changes.
    const previous_title: ?[]u8 = if (SessionRuntime.cachedSessionTitle(agent)) |title|
        try app.alloc.dupe(u8, title)
    else
        null;
    defer if (previous_title) |title| app.alloc.free(title);
    SessionRuntime.renameActiveSession(app, agent, rest) catch |err| {
        if (err == error.EmptyTitle) {
            // Usage lines name the command; a topic tag would repeat it.
            try app.writeDomainNotice(
                .{ .topic = "", .tone = .@"error", .body = "usage: /rename [title]" },
                true,
            );
            return;
        }
        const body: []const u8 = switch (err) {
            error.EmptyTitle => unreachable,
            error.TitleTooLong => std.fmt.comptimePrint(
                "title is too long (at most {d} bytes)",
                .{session_display_metadata.max_title_bytes},
            ),
            error.MultilineTitle => "title must be one line",
            error.InvalidTitle => "title must be printable text",
            error.NoActiveSession => "no active session to rename",
            else => {
                const notice = try app.alloc.print(
                    "renamed for this process but not saved ({s})",
                    .{@errorName(err)},
                );
                defer app.alloc.free(notice);
                try app.writeDomainNotice(
                    .{ .topic = "session", .tone = .warning, .body = notice },
                    true,
                );
                app.shell.render_requests.request(.footer);
                return;
            },
        };
        try app.writeDomainNotice(
            .{ .topic = "session", .tone = .@"error", .body = body },
            true,
        );
        return;
    };

    app.shell.render_requests.request(.footer);
    const title = SessionRuntime.cachedSessionTitle(agent) orelse "";
    const unchanged = if (previous_title) |previous| std.mem.eql(u8, previous, title) else false;
    const msg = if (unchanged)
        try app.alloc.print("already named \"{s}\"", .{title})
    else
        try app.alloc.print("renamed to \"{s}\"", .{title});
    defer app.alloc.free(msg);
    try app.writeDomainNotice(.{ .topic = "session", .tone = .neutral, .body = msg }, true);
}

const StatuslineFeedback = enum { announce, silent };

fn parseStatuslineItem(raw: []const u8) ?config_runtime.StatuslineItem {
    const trimmed = std.mem.trim(u8, raw, " \t");
    const statusline_item_info = @typeInfo(config_runtime.StatuslineItem).@"enum";
    inline for (statusline_item_info.field_names, statusline_item_info.field_values) |field_name, field_value| {
        if (std.mem.eql(u8, trimmed, field_name)) return @fromBackingInt(@intCast(field_value));
    }
    return null;
}

fn statuslineItemForSetting(setting: settings_catalog.SettingId) ?config_runtime.StatuslineItem {
    return switch (setting) {
        .statusline_context => .context,
        .statusline_session => .session,
        .statusline_workspace => .workspace,
        else => null,
    };
}

/// The setting a statusline item is.
fn statuslineSetting(item: config_runtime.StatuslineItem) settings_catalog.SettingId {
    return switch (item) {
        .context => .statusline_context,
        .session => .statusline_session,
        .workspace => .statusline_workspace,
    };
}

fn statuslineItemEnabled(app: anytype, item: config_runtime.StatuslineItem) bool {
    const App = @TypeOf(app.*);
    return switch (item) {
        .context => app.statusline_context,
        .session => app.statusline_session,
        .workspace => if (comptime @hasField(App, "workspace_identity"))
            app.workspace_identity.enabled
        else
            false,
    };
}

fn assignStatuslineItem(app: anytype, item: config_runtime.StatuslineItem, enabled: bool) bool {
    const App = @TypeOf(app.*);
    const current = statuslineItemEnabled(app, item);
    switch (item) {
        .context => app.statusline_context = enabled,
        .session => app.statusline_session = enabled,
        .workspace => if (comptime @hasField(App, "workspace_identity")) {
            app.workspace_identity.enabled = enabled;
        },
    }
    return current != enabled;
}

fn applyStatuslineItem(
    app: anytype,
    item: config_runtime.StatuslineItem,
    enabled: bool,
    feedback: StatuslineFeedback,
) !void {
    // Every statusline write passes here, so one check covers the settings menu and the command.
    if (enabled != statuslineItemEnabled(app, item)) {
        const text = onOffText(enabled);
        if (try app_agent_runtime.holdScreenConfigChange(app, .{
            .setting = statuslineSetting(item),
            .source = "settings",
            .old_value = previousOnOff(enabled),
            .new_value = text,
            .value = text,
            .feedback = if (feedback == .silent) .silent else .announce,
        })) return;
    }
    try applyStatuslineItemNow(app, item, enabled, feedback);
}

/// The statusline write itself, once no hook holds it: sets the item, saves it, and reports it as `feedback` says.
fn applyStatuslineItemNow(app: anytype, item: config_runtime.StatuslineItem, enabled: bool, feedback: StatuslineFeedback) !void {
    const runtime_changed = assignStatuslineItem(app, item, enabled);
    const patch: config_runtime.UserSettingsPatch = .{
        .statusline_item = .{ .item = item, .enabled = enabled },
    };
    switch (feedback) {
        .announce => {
            try persistUserPreferences(app, "statusline", patch, runtime_changed);
            const message = try app.alloc.print(
                "{s}: {s}",
                .{ @tagName(item), if (enabled) "on" else "off" },
            );
            defer app.alloc.free(message);
            try status_note.showNamedOn(app, .{ .topic = "statusline", .tone = .neutral, .body = message });
        },
        .silent => try persistUserPreferencesSilently(app, "statusline", patch, runtime_changed),
    }
    app.shell.render_requests.request(.footer);
}

fn handleStatuslineCommand(app: anytype, rest: []const u8) !void {
    const item = parseStatuslineItem(rest) orelse {
        try app.writeDomainNotice(.{
            .topic = "",
            .tone = .@"error",
            .body = "usage: /statusline [context|session|workspace]",
        }, true);
        return;
    };
    try applyStatuslineItem(app, item, !statuslineItemEnabled(app, item), .announce);
}

const SoundLevel = enum {
    off,
    on,
    max,

    fn label(self: SoundLevel) []const u8 {
        return @tagName(self);
    }
};

const ParsedSoundCommand = union(enum) {
    toggle,
    set: SoundLevel,
    invalid,
};

noinline fn parseSoundCommand(rest: []const u8) ParsedSoundCommand {
    var tokens = std.mem.tokenizeAny(u8, rest, " \t");
    const first = tokens.next() orelse return .toggle;
    const level = parseSoundLevel(first) orelse return .invalid;
    if (tokens.next() != null) return .invalid;
    return .{ .set = level };
}

fn parseSoundLevel(value: []const u8) ?SoundLevel {
    if (std.mem.eql(u8, value, "off")) return .off;
    if (std.mem.eql(u8, value, "on")) return .on;
    if (std.mem.eql(u8, value, "max")) return .max;
    return null;
}

fn handleNotificationsCommand(app: anytype, rest: []const u8) !void {
    const current = app.notificationPreferences();
    const level: SoundLevel = switch (parseSoundCommand(rest)) {
        // Bare /sound toggles sound on/off; max is only ever explicit.
        .toggle => if (current.turn_end) .off else .on,
        .set => |value| value,
        .invalid => {
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /sound [on|off|max]",
            }, true);
            return;
        },
    };

    const sound_on = level != .off;
    const max = level == .max;
    const runtime_changed = sound_on != current.turn_end or
        sound_on != current.attention_required or
        max != current.max;
    // Only a change to the sound levels asks the hooks. The old level is the one the preferences show.
    const previous: SoundLevel = if (!current.turn_end) .off else if (current.max) .max else .on;
    if (runtime_changed and try app_agent_runtime.holdScreenConfigChange(app, .{
        .setting = .sound_level,
        .source = "settings",
        .old_value = @tagName(previous),
        .new_value = @tagName(level),
        .value = @tagName(level),
    })) return;
    try applySoundLevelNow(app, level);
}

/// The sound level itself, once no hook holds it: sets the notification preferences, saves them, and names the level.
fn applySoundLevelNow(app: anytype, level: SoundLevel) !void {
    const sound_on = level != .off;
    const max = level == .max;
    const current = app.notificationPreferences();
    const runtime_changed = sound_on != current.turn_end or sound_on != current.attention_required or max != current.max;
    app.setNotificationPreferences(sound_on, sound_on, max);

    const patch: config_runtime.UserSettingsPatch = .{
        .notification_turn_end = sound_on,
        .notification_attention_required = sound_on,
        .notification_max = max,
    };
    var attempt = config_runtime.attemptUserPreferences(app.alloc, patch);
    defer attempt.deinit(app.alloc);
    switch (attempt) {
        .failure => |failure| try session_commands.reportUserSettingsFailure(
            app,
            "sound",
            failure.err,
            failure.cleanup,
            runtime_changed,
        ),
        // announce_commit=false drops the routine "saved" line (the state
        // notice below covers it, matching /fast) but keeps warnings.
        .outcome => |outcome| _ = try session_commands.reportUserSettingsCommit(
            app,
            "sound",
            patch,
            outcome,
            null,
            false,
        ),
    }

    try status_note.showNamedOn(app, .{
        .topic = "sound",
        .tone = .neutral,
        .body = level.label(),
    });
}

/// The theme list `/theme` reads: the app's live catalog, or, for an app
/// without one, the themes that need no file, kept in `held`.
fn themeCatalog(app: anytype, held: *?themes.Catalog) !*const themes.Catalog {
    if (comptime @hasField(@TypeOf(app.*), "theme_catalog")) return app.theme_catalog.current(app.alloc);
    held.* = try themes.builtinCatalog(app.alloc);
    return &held.*.?;
}

/// `/theme <name>` applies a theme now, or once no finalize reads the theme,
/// and saves it as the `theme` setting, as `fx config set theme <name>` does.
/// Bare `/theme` names the current theme and the choices. A theme file that
/// does not load says why, and the current theme stays.
fn handleThemeCommand(app: anytype, rest: []const u8) !void {
    const App = @TypeOf(app.*);
    const value = std.mem.trim(u8, rest, " \t");
    const parsed = themes.parseValue(value) orelse {
        var held: ?themes.Catalog = null;
        defer if (held) |*list| list.deinit();
        var body: std.Io.Writer.Allocating = .init(app.alloc);
        defer body.deinit();
        const active = themes.activeValue();
        if (try themes.shownValue(app.alloc, ui_render.themeModeLight()) == null) {
            try body.writer.print("{f} does not load, so fx uses its own colors · choose ", .{text_utils.terminalSafe(active)});
        } else {
            try body.writer.print("{f}{s} · choose ", .{ text_utils.terminalSafe(active), if (std.mem.eql(u8, active, "fx")) " (follows the terminal)" else "" });
        }
        try themes.writeChoices(&body.writer, try themeCatalog(app, &held));
        if (terminal_env.noColor()) try body.writer.writeAll(" · NO_COLOR is set, so fx shows no colors");
        // The list of themes is an answer the person reads, so it stays in the transcript.
        try app.writeDomainNotice(.{ .topic = "theme", .tone = .neutral, .body = body.written() }, true);
        return;
    };
    if (parsed == .named and !try namedThemeLoads(app, parsed.named)) return;
    if (comptime !@hasDecl(App, "applyThemeSetting")) return;

    if (comptime @hasDecl(App, "sessionPickerOpenHoldsTheme")) {
        if (app.sessionPickerOpenHoldsTheme()) {
            // A finalize reads the theme on its worker, so the switch waits
            // for it, as the terminal's and another surface's do
            // (`tests/tla/session_picker/SessionOpen.tla` ThemeChange).
            app.theme_sync.holdChoice(parsed.text());
            debug_trace.logf("theme", "event=theme_choice_held reason=session_picker_open", .{});
            try saveThemeChoice(app, parsed);
            const held_body = try app.alloc.print("{f} · applies once the session open ends", .{text_utils.terminalSafe(parsed.text())});
            defer app.alloc.free(held_body);
            try status_note.showNamedOn(app, .{ .topic = "theme", .tone = .neutral, .body = held_body });
            return;
        }
    }
    const named_applied = try app.applyThemeSetting(parsed.text());
    try saveThemeChoice(app, parsed);
    try reportThemeApplied(app, parsed, named_applied);
}

/// Applies the theme `/theme` chose while a finalize held the theme, once
/// the hold ended (`main.zig` `collectThemeFacts`).
pub fn applyHeldThemeChoice(app: anytype) !void {
    const App = @TypeOf(app.*);
    const choice = app.theme_sync.takeHeldChoice() orelse return;
    const parsed = themes.parseValue(choice.text()) orelse return;
    // The note that the choice waits ends with the hold, whatever comes of it.
    if (comptime @hasField(App, "status_note")) {
        app.status_note.clear();
        app.shell.render_requests.request(.footer);
    }
    // A theme file can change while the choice waits.
    if (parsed == .named and !try namedThemeLoads(app, parsed.named)) {
        debug_trace.logf("theme", "event=theme_choice_refused reason=does_not_load", .{});
        app_theme_runtime.Runtime(App).noteSettingsNaming(app, parsed.text()) catch |err| {
            // The next settings check may say it again; nothing else depends on it.
            debug_trace.logf("theme", "theme_settings_note_failed err={s}", .{@errorName(err)});
        };
        return;
    }
    debug_trace.logf("theme", "event=theme_choice_applied", .{});
    const named_applied = try app.applyThemeSetting(parsed.text());
    try reportThemeApplied(app, parsed, named_applied);
}

/// Whether the named theme `name` loads. When it does not, says why, and the
/// current theme stays.
fn namedThemeLoads(app: anytype, name: []const u8) !bool {
    const result = try themes.check(app.alloc, name, ui_render.themeModeLight());
    if (result == .loads) return true;
    var held: ?themes.Catalog = null;
    defer if (held) |*list| list.deinit();
    const list = try themeCatalog(app, &held);
    // The list also holds files whose name /theme cannot take.
    const broken: ?themes.Broken = switch (result) {
        .broken => |found| found,
        else => broken: {
            // The list keeps such a name escaped.
            const escaped = try app.alloc.print("{f}", .{text_utils.terminalSafe(name)});
            defer app.alloc.free(escaped);
            break :broken if (list.find(escaped)) |entry| themes.brokenOf(entry) else null;
        },
    };
    var body: std.Io.Writer.Allocating = .init(app.alloc);
    defer body.deinit();
    if (broken) |*found| {
        try themes.writeBroken(&body.writer, found);
        try body.writer.writeAll(", so ");
        try themes.writeOutcome(&body.writer, try themes.shownValue(app.alloc, ui_render.themeModeLight()));
        try body.writer.writeAll(" · fix the file, or pick another with /theme");
    } else {
        try body.writer.print("no theme named {f}; choose ", .{text_utils.terminalSafe(name)});
        try themes.writeChoices(&body.writer, list);
    }
    try app.writeDomainNotice(.{ .topic = "", .tone = .@"error", .body = body.written() }, true);
    return false;
}

/// Saves `/theme`'s choice as the `theme` setting, and says what keeps it
/// from showing now or at the next start.
fn saveThemeChoice(app: anytype, parsed: themes.Value) !void {
    const App = @TypeOf(app.*);
    // A host that owns configuration, such as a browser, has no settings
    // file, so the theme lasts for this session there.
    if (comptime !runtime_profile.allows(App, .js_host_config)) {
        const patch: config_runtime.UserSettingsPatch = .{ .theme = parsed.text() };
        var attempt = config_runtime.attemptUserPreferences(app.alloc, patch);
        defer attempt.deinit(app.alloc);
        switch (attempt) {
            .failure => |failure| try session_commands.reportUserSettingsFailure(app, "theme", failure.err, failure.cleanup, true),
            .outcome => |outcome| _ = try session_commands.reportUserSettingsCommit(app, "theme", patch, outcome, null, false),
        }
    }

    if (terminal_env.noColor()) {
        try app.writeDomainNotice(.{ .topic = "theme", .tone = .warning, .body = "NO_COLOR is set, so fx shows no colors until it is unset" }, true);
    }

    // FX_THEME wins over the setting at startup; say so, or the next launch
    // would contradict what this command just reported.
    if (themes.envOverride()) |env_theme| {
        const env_body = try app.alloc.print("FX_THEME={f} is set, so fx starts with it instead of this setting", .{text_utils.terminalSafe(env_theme)});
        defer app.alloc.free(env_body);
        try app.writeDomainNotice(.{ .topic = "theme", .tone = .warning, .body = env_body }, true);
    }
}

/// Says which theme `/theme`'s choice shows now.
fn reportThemeApplied(app: anytype, parsed: themes.Value, named_applied: bool) !void {
    if (parsed == .named and !named_applied) {
        // fx applies a named theme only in a terminal of its own mode.
        const mode = if (shared_theme.current().light) "light" else "dark";
        const body = try app.alloc.print("{f} · not a {s} theme, so fx shows its own colors in this {s} terminal", .{ text_utils.terminalSafe(parsed.named), mode, mode });
        defer app.alloc.free(body);
        try app.writeDomainNotice(.{ .topic = "theme", .tone = .warning, .body = body }, true);
        return;
    }
    const applied_body = try app.alloc.print("{f}", .{text_utils.terminalSafe(parsed.text())});
    defer app.alloc.free(applied_body);
    try status_note.showNamedOn(app, .{ .topic = "theme", .tone = .neutral, .body = applied_body });
}

pub fn settingsCatalogSnapshot(app: anytype) settings_catalog.Snapshot {
    return settingsCatalogSnapshotFrom(app, null);
}

/// The settings snapshot. `screen_capabilities` is the screen model's capabilities when the caller already read them, or
/// null to read them here.
pub fn settingsCatalogSnapshotFrom(app: anytype, screen_capabilities: ?model_capabilities.Capabilities) settings_catalog.Snapshot {
    const App = @TypeOf(app.*);
    var snapshot: settings_catalog.Snapshot = .{};
    if (comptime provider_runtime.supported(App)) snapshot.model = provider_runtime.model(app);
    if (comptime @hasField(App, "fast_mode")) snapshot.fast_mode = session_commands.Commands(App).fastModeOf(app, agents.screenAgentOf(app));
    if (comptime agents.hasAgentField(App, "worker") and
        @hasDecl(@TypeOf(agents.screenAgentOf(app).worker), "ultrafastMode"))
    {
        snapshot.ultrafast_mode = agents.screenAgentOf(app).worker.ultrafastMode();
    }
    if (comptime @hasDecl(App, "resolvedModelCapabilities") and provider_runtime.supported(App)) {
        const capabilities = screen_capabilities orelse app.resolvedModelCapabilities(provider_runtime.model(app));
        snapshot.reasoning_efforts = capabilities.reasoning_efforts;
        // The level the model runs at, as Ctrl+T and the status line show it,
        // so the row selects it and Right steps on from it.
        if (comptime agents.hasAgentField(App, "effort")) {
            const runs_at = model_capabilities.effectiveEffortLabel(capabilities, &agents.screenAgentOf(app).effort);
            snapshot.effort = if (runs_at.len == 0) "default" else runs_at;
        }
        snapshot.supports_fast_mode = capabilities.supports_fast_mode;
        snapshot.supports_ultrafast_mode = capabilities.supports_ultrafast_mode;
    }
    if (comptime @hasField(App, "permission_engine")) snapshot.permission_mode = @tagName(app_permission_runtime.Runtime(App).viewOf(app, agents.screenAgentOf(app)).mode);
    if (comptime @hasField(App, "input_runtime")) {
        if (comptime @hasField(@TypeOf(app.input_runtime), "slash_menu_categories")) {
            snapshot.slash_menu_categories = app.input_runtime.slash_menu_categories;
        }
    }
    if (comptime @hasField(App, "shell") and @hasField(@TypeOf(app.shell), "collapse_tool_calls")) {
        snapshot.collapse_tool_calls = app.shell.collapse_tool_calls;
    }
    snapshot.message_background = ui_render.messageBackgroundEnabled();
    if (comptime @hasField(App, "statusline_context")) snapshot.statusline_context = app.statusline_context;
    if (comptime @hasField(App, "statusline_session")) snapshot.statusline_session = app.statusline_session;
    if (comptime @hasField(App, "session_title_generation")) snapshot.session_titles = app.session_title_generation;
    if (comptime @hasField(App, "rex_session_rename_enabled")) snapshot.rex_session_rename = app.rex_session_rename_enabled;
    if (comptime @hasField(App, "workspace_identity")) snapshot.statusline_workspace = app.workspace_identity.enabled;
    if (comptime @hasField(App, "prompt_history")) snapshot.prompt_history = app.prompt_history.enabled;
    if (comptime @hasDecl(App, "notificationPreferences")) {
        const notifications = app.notificationPreferences();
        snapshot.sound_level = settings_catalog.notificationLevel(
            notifications.turn_end,
            notifications.attention_required,
            notifications.max,
        );
    }
    return snapshot;
}

pub fn applySettingsCatalogMenuChange(app: anytype, change: settings_catalog.Change) !void {
    switch (change.setting) {
        .statusline_context, .statusline_session, .statusline_workspace => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            try applyStatuslineItem(
                app,
                statuslineItemForSetting(change.setting).?,
                enabled,
                .silent,
            );
        },
        else => try applySettingsCatalogChange(app, change),
    }
    app.shell.render_requests.request(.footer);
}

fn persistUserPreferencesSilently(
    app: anytype,
    label: []const u8,
    patch: config_runtime.UserSettingsPatch,
    runtime_changed: bool,
) !void {
    var attempt = config_runtime.attemptUserPreferences(app.alloc, patch);
    defer attempt.deinit(app.alloc);
    switch (attempt) {
        .failure => |failure| try session_commands.reportUserSettingsFailure(
            app,
            label,
            failure.err,
            failure.cleanup,
            runtime_changed,
        ),
        .outcome => {},
    }
}

/// The notice for a level `model` does not offer. A catalog's model id is
/// outside text, so its escapes show as text (R4.6). Caller owns the result.
fn effortUnavailableText(alloc: std.mem.Allocator, effort: types.ReasoningEffort, model: []const u8) ![]u8 {
    return alloc.print("{s} is not available for {f}", .{ effort.displayLabel(), text_utils.terminalSafe(model) });
}

test "the /settings effort notice draws escapes in the model id as text" {
    const text = try effortUnavailableText(std.testing.allocator, types.ReasoningEffort.literal("xhigh"), "acme/\x1b[31mred");
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("xhigh is not available for acme/\\x1b[31mred", text);
}

pub fn applySettingsCatalogChange(app: anytype, change: settings_catalog.Change) !void {
    switch (change.setting) {
        .model => unreachable,
        .statusline_context, .statusline_session, .statusline_workspace => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            const item = statuslineItemForSetting(change.setting).?;
            if (enabled != statuslineItemEnabled(app, item)) {
                try applyStatuslineItem(app, item, enabled, .announce);
            }
        },
        .collapse_tool_calls => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            if (enabled != app.shell.collapse_tool_calls and try holdOnOffSetting(app, change.setting, enabled)) return;
            try applyCollapseToolCallsNow(app, enabled);
        },
        .message_background => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            if (enabled != ui_render.messageBackgroundEnabled() and try holdOnOffSetting(app, change.setting, enabled)) return;
            try applyMessageBackgroundNow(app, enabled);
        },
        .slash_menu_categories => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            if (enabled != app.input_runtime.slash_menu_categories and try holdOnOffSetting(app, change.setting, enabled)) return;
            try applySlashMenuCategoriesNow(app, enabled);
        },
        .session_titles => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            if (enabled != sessionTitlesEnabled(app) and try holdOnOffSetting(app, change.setting, enabled)) return;
            try applySessionTitlesNow(app, enabled);
        },
        .effort => {
            const effort = types.ReasoningEffort.parseDisplayLabel(change.value) orelse
                return error.InvalidSettingsCatalogValue;
            const capabilities = app.resolvedModelCapabilities(provider_runtime.model(app));
            if (!model_capabilities.reasoningEffortSupported(capabilities, effort)) {
                const message = try effortUnavailableText(app.alloc, effort, provider_runtime.model(app));
                defer app.alloc.free(message);
                try status_note.showNamedOn(app, .{ .topic = "effort", .tone = .neutral, .body = message });
                return;
            }
            try session_commands.Commands(@TypeOf(app.*)).selectEffortFromSettings(app, agents.screenAgentOf(app), effort);
        },
        .fast_mode => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            try session_commands.Commands(@TypeOf(app.*)).setFastMode(app, agents.screenAgentOf(app), enabled);
        },
        .ultrafast_mode => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            try session_commands.Commands(@TypeOf(app.*)).setUltrafastMode(app, agents.screenAgentOf(app), enabled);
        },
        .permission_mode => try session_commands.Commands(@TypeOf(app.*)).handlePermissions(app, agents.screenAgentOf(app), change.value),
        .sound_level => try handleNotificationsCommand(app, change.value),
        .prompt_history => try session_commands.Commands(@TypeOf(app.*)).handleHistory(app, change.value),
        .rex_session_rename => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            if (enabled != rexSessionRenameEnabled(app) and try holdOnOffSetting(app, change.setting, enabled)) return;
            try applyRexSessionRenameNow(app, enabled);
        },
    }
}

fn rexSessionRenameEnabled(app: anytype) bool {
    if (comptime @hasField(@TypeOf(app.*), "rex_session_rename_enabled")) return app.rex_session_rename_enabled;
    return true;
}

fn applyRexSessionRenameNow(app: anytype, enabled: bool) !void {
    const runtime_changed = enabled != rexSessionRenameEnabled(app);
    if (comptime @hasField(@TypeOf(app.*), "rex_session_rename_enabled")) {
        if (runtime_changed) app.rex_session_rename_enabled = enabled;
    }
    try persistUserPreferences(app, "Rex session names", .{ .rex_session_rename = enabled }, runtime_changed);
}

fn onOffValue(value: []const u8) !bool {
    return parseOnOff(value) orelse error.InvalidSettingsCatalogValue;
}

// The apply step of each on/off setting, once no hook holds it. The synchronous path and the gate's finish both call these.

fn applyCollapseToolCallsNow(app: anytype, enabled: bool) !void {
    const runtime_changed = enabled != app.shell.collapse_tool_calls;
    if (runtime_changed) {
        app.shell.collapse_tool_calls = enabled;
        app.shell.markTranscriptStructureDirty();
        app.shell.render_requests.request(.transcript);
    }
    try persistUserPreferences(app, "collapse tool calls", .{ .collapse_tool_calls = enabled }, runtime_changed);
}

fn applyMessageBackgroundNow(app: anytype, enabled: bool) !void {
    const runtime_changed = enabled != ui_render.messageBackgroundEnabled();
    if (runtime_changed) {
        ui_render.setMessageBackground(enabled);
        try app_render_runtime.Runtime(@TypeOf(app.*)).redrawTranscriptsInNewStyles(app, "message_background_changed");
    }
    try persistUserPreferences(app, "message background", .{ .message_background = enabled }, runtime_changed);
}

fn applySlashMenuCategoriesNow(app: anytype, enabled: bool) !void {
    const runtime_changed = enabled != app.input_runtime.slash_menu_categories;
    if (runtime_changed) {
        app.input_runtime.slash_menu_categories = enabled;
        app.shell.render_requests.request(.footer);
    }
    try persistUserPreferences(app, "slash menu categories", .{ .slash_menu_categories = enabled }, runtime_changed);
}

/// Whether session titles are on. An App without that setting always titles its sessions.
fn sessionTitlesEnabled(app: anytype) bool {
    if (comptime @hasField(@TypeOf(app.*), "session_title_generation")) return app.session_title_generation;
    return true;
}

fn applySessionTitlesNow(app: anytype, enabled: bool) !void {
    const runtime_changed = enabled != sessionTitlesEnabled(app);
    if (comptime @hasField(@TypeOf(app.*), "session_title_generation")) {
        if (runtime_changed) app.session_title_generation = enabled;
    }
    try persistUserPreferences(app, "session titles", .{ .session_titles = enabled }, runtime_changed);
}

fn applyFastSettingNow(app: anytype, enabled: bool) !void {
    if (enabled != session_commands.Commands(@TypeOf(app.*)).fastModeOf(app, agents.screenAgentOf(app))) try session_commands.Commands(@TypeOf(app.*)).applyFastChange(app, agents.screenAgentOf(app), enabled);
}

fn applyUltrafastSettingNow(app: anytype, enabled: bool) !void {
    if (enabled != agents.screenAgentOf(app).worker.ultrafastMode()) {
        try session_commands.Commands(@TypeOf(app.*)).applyUltrafastChange(app, agents.screenAgentOf(app), enabled);
    }
}

/// Applies or shows a finished ConfigChange check for a setting (R2.1). The setting applies only when the change still
/// reaches the agent it was made for (`gatedTarget`) and no hook refused it; a drop names its cause. A model pick's
/// effort, once allowed, changes its model too.
fn finishGatedSetting(app: anytype, taken: *app_hook_gate_runtime.Taken) !void {
    const Notices = app_permission_runtime.Runtime(@TypeOf(app.*));
    const target = switch (app_agent_runtime.gatedTarget(app, taken)) {
        .agent => |agent| agent,
        .dropped => |reach| {
            debug_trace.logf("hooks", "dropped the setting change: reason={t}", .{reach});
            Notices.writeChangeNotice(app, reach.droppedNotice("setting change"));
            return;
        },
    };
    switch (taken.result.outcome) {
        .allowed => {},
        .refused => Notices.writeChangeNotice(app, taken.result.refusal orelse "A hook refused this setting change."),
        .cancelled => Notices.writeChangeNotice(app, "The setting change was cancelled. Its hooks were stopped."),
    }
    app_agent_runtime.showHookNotices(app, taken.result.notices, "ConfigChange");
    // A refused or stopped pick changes nothing: its picker ended when it was submitted.
    if (taken.result.outcome != .allowed) return;
    const change = taken.change.setting;
    if (change.picked) |pick| {
        // An effort check continues the pick to its speed check and then the model. A speed check goes straight to the model.
        const effort = change.effort orelse return error.MissingPickedEffort;
        // The pick carries its own target, the agent its check started for.
        if (change.setting == .effort) {
            return session_commands.Commands(@TypeOf(app.*)).continuePickedModel(app, target, pick, effort, null);
        }
        return session_commands.Commands(@TypeOf(app.*)).startPickedModel(app, target, pick, effort, null);
    }
    try applySettingFromGate(app, change);
}

/// The apply step of a setting after its hooks allowed it: the same steps the synchronous path takes.
fn applySettingFromGate(app: anytype, change: setting_change.SettingChange) !void {
    switch (change.setting) {
        .statusline_context, .statusline_session, .statusline_workspace => try applyStatuslineItemNow(
            app,
            statuslineItemForSetting(change.setting).?,
            try onOffValue(change.value),
            if (change.feedback == .silent) .silent else .announce,
        ),
        .sound_level => try applySoundLevelNow(app, parseSoundLevel(change.value) orelse return error.InvalidSettingsCatalogValue),
        .collapse_tool_calls => try applyCollapseToolCallsNow(app, try onOffValue(change.value)),
        .message_background => try applyMessageBackgroundNow(app, try onOffValue(change.value)),
        .slash_menu_categories => try applySlashMenuCategoriesNow(app, try onOffValue(change.value)),
        .session_titles => try applySessionTitlesNow(app, try onOffValue(change.value)),
        .rex_session_rename => try applyRexSessionRenameNow(app, try onOffValue(change.value)),
        .fast_mode => try applyFastSettingNow(app, try onOffValue(change.value)),
        .ultrafast_mode => try applyUltrafastSettingNow(app, try onOffValue(change.value)),
        .prompt_history => try session_commands.Commands(@TypeOf(app.*)).applyHistoryNow(app, try onOffValue(change.value)),
        .effort => try session_commands.Commands(@TypeOf(app.*)).applyEffortChange(
            app,
            agents.screenAgentOf(app),
            change.effort orelse return error.MissingEffort,
            change.feedback,
        ),
        .permission_mode, .model => unreachable,
    }
}

fn parseOnOff(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "on")) return true;
    if (std.mem.eql(u8, value, "off")) return false;
    return null;
}

const SurfaceOnlyApp = struct {};

const CreditsCommandFakeApp = struct {
    const FakeAuth = struct {
        fn apiKey(_: *const FakeAuth) ?[]const u8 {
            return "credential";
        }

        fn gatewayTeam(_: *const FakeAuth) ?[]const u8 {
            return "tenant";
        }
    };

    alloc: std.mem.Allocator,
    auth: FakeAuth = .{},
    calls: usize = 0,
    saw_expected_input: bool = false,
    notice_body: std.ArrayList(u8) = .empty,
    notice_topic: ?[]const u8 = null,
    notice_tone: ?types.NoticeTone = null,

    fn deinit(self: *CreditsCommandFakeApp) void {
        self.notice_body.deinit(self.alloc);
    }

    fn creditsProvider(self: *CreditsCommandFakeApp) gateway_provider.CreditsProvider {
        return .{
            .context = self,
            .fetch_fn = fetchCredits,
        };
    }

    fn fetchCredits(
        raw: ?*anyopaque,
        alloc: std.mem.Allocator,
        input: gateway_provider.CreditsLookupInput,
    ) output_contracts.CreditsSnapshot {
        const self: *CreditsCommandFakeApp = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        self.saw_expected_input =
            std.mem.eql(u8, input.credential orelse "", "credential") and
            std.mem.eql(u8, input.tenant orelse "", "tenant");
        return .{ .balance = alloc.dupe(u8, "10") catch null };
    }

    pub noinline fn writeDomainNotice(
        self: *CreditsCommandFakeApp,
        notice: types.SemanticNotice,
        _: bool,
    ) !void {
        self.notice_topic = notice.topic;
        self.notice_tone = notice.tone;
        try self.notice_body.appendSlice(self.alloc, notice.body);
    }
};

test "sound command parses toggle and off/on/max levels" {
    try std.testing.expectEqual(ParsedSoundCommand.toggle, parseSoundCommand("  \t"));
    try std.testing.expectEqual(ParsedSoundCommand{ .set = .on }, parseSoundCommand("on"));
    try std.testing.expectEqual(ParsedSoundCommand{ .set = .off }, parseSoundCommand("off"));
    try std.testing.expectEqual(ParsedSoundCommand{ .set = .max }, parseSoundCommand("max"));
    try std.testing.expectEqual(ParsedSoundCommand.invalid, parseSoundCommand("turn-end"));
    try std.testing.expectEqual(ParsedSoundCommand.invalid, parseSoundCommand("max extra"));
}

const ClearCommandFakeApp = struct {
    main_agent: struct {} = .{},
    clear_count: usize = 0,
    new_count: usize = 0,
    reset_count: usize = 0,

    fn clearSession(self: *ClearCommandFakeApp, _: anytype) !void {
        self.clear_count += 1;
    }

    fn newSession(self: *ClearCommandFakeApp) !void {
        self.new_count += 1;
    }

    fn resetSession(self: *ClearCommandFakeApp) !void {
        self.reset_count += 1;
    }
    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const QuitCommandFakeApp = struct {
    should_exit: bool = false,
    main_agent: struct {
        session_persistence: app_session_runtime.Persistence = .{},
    } = .{},

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "quit command requests resume handoff before exit" {
    var app = QuitCommandFakeApp{};
    defer app.agent().session_persistence.deinit(std.testing.allocator);

    requestResumeExit(&app);

    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(
        app_session_runtime.ResumeHandoffIntent.requested,
        app.agent().session_persistence.resume_handoff_intent,
    );
}

/// The parts of the App that `collectHookVerbFacts` reads and writes. `shown` joins every notice body with a newline.
const HookJobFakeApp = struct {
    alloc: std.mem.Allocator,
    hook_job: app_hook_job_runtime.State = .{},
    shell: struct { render_requests: RenderRequestsFake = .{} } = .{},
    shown: std.ArrayList(u8) = .empty,

    const RenderRequestsFake = struct {
        fn request(_: *RenderRequestsFake, _: anytype) void {}
    };

    pub noinline fn writeDomainNotice(self: *HookJobFakeApp, notice: types.SemanticNotice, _: bool) !void {
        try self.shown.appendSlice(self.alloc, notice.body);
        try self.shown.append(self.alloc, '\n');
    }

    fn deinit(self: *HookJobFakeApp) void {
        self.hook_job.deinit();
        self.shown.deinit(self.alloc);
    }
};

test "a /hook test whose cancel flag lands after its last check shows the cancel notice, not its result" {
    const alloc = std.testing.allocator;
    const waitFor = @import("../shared/testing_listener.zig").waitFor;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var app = HookJobFakeApp{ .alloc = alloc };
    defer app.deinit();
    const test_words = [_][:0]const u8{ "test", "PreToolUse", "--match", "shell" };
    try app.hook_job.start(alloc, home, home, true, &test_words);
    const job = app.hook_job.job.?;
    if (!waitFor(&job.done, 5000)) return error.JobDidNotFinish;
    // The run printed its result, and Esc's flag arrives before the tick takes the job: the window the fix closes.
    job.cancel.store(true, .seq_cst);
    try std.testing.expect(std.mem.find(u8, app.hook_job.finished().?.out, "No hook matched") != null);

    try Handlers(HookJobFakeApp).collectHookVerbFacts(&app);
    try std.testing.expect(std.mem.find(u8, app.shown.items, "No hook matched") == null);
    try std.testing.expect(std.mem.find(u8, app.shown.items, "/hook test was cancelled. Its hooks were stopped.") != null);
}

const ClipboardCommandFakeApp = struct {
    const CopyOutcome = enum {
        copied,
        unavailable,
        failed,
    };

    const Session = struct {
        replies: []const []const u8 = &.{},

        fn copyReplies(self: *const Session, buffer: [][]const u8) []const []const u8 {
            var count: usize = 0;
            var i = self.replies.len;
            while (i > 0 and count < buffer.len) {
                i -= 1;
                if (self.replies[i].len == 0) continue;
                buffer[count] = self.replies[i];
                count += 1;
            }
            return buffer[0..count];
        }
    };

    alloc: std.mem.Allocator = std.testing.allocator,
    main_agent: struct {
        session: Session = .{},
    } = .{},
    copy_outcome: CopyOutcome = .copied,
    copy_calls: usize = 0,
    copied_text: ?[]u8 = null,
    last_topic: ?[]const u8 = null,
    last_tone: ?types.NoticeTone = null,
    last_body: ?[]const u8 = null,

    pub fn clipboard(self: *ClipboardCommandFakeApp) host.Clipboard {
        return .{
            .context = self,
            .copy_fn = copy,
        };
    }

    fn copy(raw_context: ?*anyopaque, text: []const u8) host.ClipboardError!bool {
        const self: *ClipboardCommandFakeApp = @ptrCast(@alignCast(raw_context.?));
        self.copy_calls += 1;
        switch (self.copy_outcome) {
            .copied => {
                const copied = self.alloc.dupe(u8, text) catch return error.CopyFailed;
                if (self.copied_text) |previous| self.alloc.free(previous);
                self.copied_text = copied;
                return true;
            },
            .unavailable => return false,
            .failed => return error.CopyFailed,
        }
    }

    fn deinit(self: *ClipboardCommandFakeApp) void {
        if (self.copied_text) |text| self.alloc.free(text);
    }

    pub noinline fn writeDomainNotice(
        self: *ClipboardCommandFakeApp,
        notice: types.SemanticNotice,
        _: bool,
    ) !void {
        self.last_topic = notice.topic;
        self.last_tone = notice.tone;
        self.last_body = notice.body;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const SkillsInstallReplayApp = struct {
    main_agent: struct {
        session: @FieldType(agents.Agent, "session") = @FieldType(agents.Agent, "session").init(0),
    } = .{},
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    skills: skill_runtime.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{},
    write_count: usize = 0,
    reload_count: usize = 0,
    last_tone: ?types.NoticeTone = null,

    fn skillsCommandProvider(_: *const SkillsInstallReplayApp) skill_commands.Provider {
        return test_builtin_skills.command_provider;
    }

    fn deinit(self: *SkillsInstallReplayApp) void {
        self.main_agent.session.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
    }

    pub fn requestSkillsRefresh(self: *SkillsInstallReplayApp) !u64 {
        self.reload_count += 1;
        self.skills.fresh_through_generation = self.reload_count;
        return self.reload_count;
    }

    pub noinline fn writeDomainNotice(self: *SkillsInstallReplayApp, notice: types.SemanticNotice, _: bool) !void {
        self.write_count += 1;
        self.last_tone = notice.tone;
        _ = try self.shell.appendSemanticNotice(self.alloc, notice);
    }
    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

/// A `/skills install` whose clone holds until it is released or cancelled, as a clone from a remote that stalls does.
const HeldSkillInstall = struct {
    var calls: std.atomic.Value(usize) = .init(0);
    var released: std.atomic.Value(bool) = .init(false);
    /// The thread that runs the command, set before it runs. An install that runs there, as one on the input loop
    /// does, returns at once and says so in `ran_on_command_thread`, so a test of it fails instead of hanging.
    var command_thread: ?std.Thread.Id = null;
    var ran_on_command_thread: std.atomic.Value(bool) = .init(false);

    const provider = skill_commands.Provider{
        .parse_command_fn = test_builtin_skills.command_provider.parse_command_fn,
        .execute_command_fn = execute,
        .install_fn = install,
    };

    fn reset() void {
        calls.store(0, .seq_cst);
        released.store(false, .seq_cst);
        command_thread = null;
        ran_on_command_thread.store(false, .seq_cst);
    }

    fn install(
        alloc: std.mem.Allocator,
        _: []const u8,
        command: skill_commands.InstallCommand,
        stop: skill_commands.InstallStop,
    ) anyerror!skill_commands.CommandResult {
        _ = calls.fetchAdd(1, .seq_cst);
        if (command_thread) |thread| if (std.Thread.getCurrentId() == thread) {
            ran_on_command_thread.store(true, .seq_cst);
            return .{ .notice = .{ .text = try alloc.print("Installed: {s}", .{command.source}), .reload = true } };
        };
        while (!released.load(.seq_cst)) {
            if (stop.cancel) |cancel| if (cancel.load(.seq_cst)) {
                return .{ .notice = .{ .text = try alloc.print("Stopped installing from {s}.", .{command.source}) } };
            };
            // A failed yield only spins once more.
            std.Thread.yield() catch {};
        }
        return .{ .notice = .{ .text = try alloc.print("Installed: {s}", .{command.source}), .reload = true } };
    }

    /// The install where the command runs, as `/skills install` ran on the input loop.
    fn execute(
        alloc: std.mem.Allocator,
        command: skill_commands.Command,
        request: skill_commands.CommandRequest,
    ) anyerror!skill_commands.CommandResult {
        return switch (command) {
            .install => |value| install(alloc, request.skills_dir, value, .{}),
            else => test_builtin_skills.command_provider.executeCommand(alloc, command, request),
        };
    }

    fn waitCalls(target: usize) !void {
        const until = io_mod.awakeMilliTimestamp() + 5_000;
        while (calls.load(.seq_cst) < target) {
            if (io_mod.awakeMilliTimestamp() >= until) return error.TestInstallNeverStarted;
            // A failed yield only spins once more.
            std.Thread.yield() catch {};
        }
    }
};

/// `SkillsInstallReplayApp` with the `/skills install` job the terminal app has.
const SkillsInstallJobApp = struct {
    main_agent: struct {} = .{},
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    skills: skill_runtime.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{},
    skills_install_job: app_skills_install_job_runtime.State = .{},
    reload_count: usize = 0,

    fn skillsCommandProvider(_: *const SkillsInstallJobApp) skill_commands.Provider {
        return HeldSkillInstall.provider;
    }

    fn deinit(self: *SkillsInstallJobApp) void {
        self.skills_install_job.deinit();
        self.input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
    }

    pub fn requestSkillsRefresh(self: *SkillsInstallJobApp) !u64 {
        self.reload_count += 1;
        self.skills.fresh_through_generation = self.reload_count;
        return self.reload_count;
    }

    pub noinline fn writeDomainNotice(self: *SkillsInstallJobApp, notice: types.SemanticNotice, _: bool) !void {
        _ = try self.shell.appendSemanticNotice(self.alloc, notice);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    fn shows(self: *const SkillsInstallJobApp, body: []const u8) bool {
        for (self.shell.notebook.entries.items) |entry| switch (entry) {
            .semantic_notice => |notice| if (std.mem.eql(u8, notice.body, body)) return true,
            else => {},
        };
        return false;
    }

    /// One tick of the input loop, as the terminal's thread runs it.
    fn tick(self: *SkillsInstallJobApp) !void {
        input_loop_guard.enter();
        defer input_loop_guard.leave();
        try Handlers(SkillsInstallJobApp).collectSkillsInstallFacts(self);
    }
};

const ChangeCommandFakeApp = struct {
    alloc: std.mem.Allocator,
    main_agent: struct {
        change_tracker: change_tracker_mod.ChangeTracker = .{},
    } = .{},
    transcript: std.ArrayList(u8) = .empty,

    fn deinit(self: *ChangeCommandFakeApp) void {
        self.change_tracker.deinit(std.heap.c_allocator);
        self.transcript.deinit(self.alloc);
    }

    pub noinline fn writeDomainNotice(
        self: *ChangeCommandFakeApp,
        notice: types.SemanticNotice,
        _: bool,
    ) !void {
        try self.transcript.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn writeTempSkillFile(tmp: *std.testing.TmpDir, sub_path: []const u8, content: []const u8) !void {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| {
        try tmp.dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try tmp.dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

test {
    _ = trace_report;
}

test "trace notice distinguishes file outcomes without a feedback CTA" {
    const report_path = "/tmp/trace.jsonl";
    const cases = [_]struct {
        disposition: TraceReportDisposition,
        expected: []const u8,
    }{
        .{
            .disposition = .{ .copied_file = report_path },
            .expected = "Trace copied to clipboard. Review and redact it before sharing.",
        },
        .{
            .disposition = .{ .copy_failed = report_path },
            .expected = "Clipboard copy failed. Trace saved. Review and redact it before sharing.",
        },
        .{
            .disposition = .{ .saved = report_path },
            .expected = "Trace saved. Review and redact it before sharing.",
        },
        .{
            .disposition = .{ .unavailable = .{ .reason = .missing_folder, .error_name = "FileNotFound" } },
            .expected = "Could not create trace: the temp folder does not exist.",
        },
    };

    for (cases) |case| {
        const body = try format_trace_notice(std.testing.allocator, case.disposition, null);
        defer std.testing.allocator.free(body);
        try std.testing.expectEqualStrings(case.expected, body);
        try std.testing.expect(std.mem.find(u8, body, "feedback") == null);
        try std.testing.expect(std.mem.find(u8, body, "Report issue") == null);
    }
}

test "only a saved trace gets a transcript line, which names its whole path" {
    const report_path = "/Users/example/.fx/traces/fx-trace-2026-12-12-185952-cb5dae1b0061.jsonl";
    for ([_]TraceReportDisposition{ .{ .saved = report_path }, .{ .copy_failed = report_path } }) |disposition| {
        const line = (try tracePathLine(std.testing.allocator, disposition)).?;
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings("Trace saved at " ++ report_path ++ ".", line);
    }
    try std.testing.expect(try tracePathLine(std.testing.allocator, .{ .copied_file = report_path }) == null);
}

test "a trace that could not be written names its cause in the status line and its folder and fix in the transcript" {
    const folder = trace_report.traceFolder();
    const set_tmpdir = "Set TMPDIR to a folder that you can write to, then run /trace again.";
    const cases = [_]struct {
        failed: app_trace_job_runtime.WriteFailed,
        status: []const u8,
        detail: []const u8,
        fix: []const u8,
    }{
        .{ .failed = .{ .reason = .missing_folder, .error_name = "FileNotFound" }, .status = "Could not create trace: the temp folder does not exist.", .detail = "the folder does not exist", .fix = set_tmpdir },
        .{ .failed = .{ .reason = .not_folder, .error_name = "NotDir" }, .status = "Could not create trace: the temp path is not a folder.", .detail = "it is not a folder", .fix = set_tmpdir },
        .{ .failed = .{ .reason = .no_permission, .error_name = "AccessDenied" }, .status = "Could not create trace: fx cannot write to the temp folder.", .detail = "fx cannot write to it", .fix = set_tmpdir },
        .{ .failed = .{ .reason = .disk_full, .error_name = "NoSpaceLeft" }, .status = "Could not create trace: the disk is full.", .detail = "the disk is full", .fix = "Free some disk space, then run /trace again." },
        .{ .failed = .{ .reason = .other, .error_name = "InputOutput" }, .status = "Could not create trace (error: InputOutput).", .detail = "InputOutput", .fix = "Run /trace again. If it fails again, set TMPDIR to another folder." },
    };
    for (cases) |case| {
        const body = try format_trace_notice(std.testing.allocator, .{ .unavailable = case.failed }, null);
        defer std.testing.allocator.free(body);
        try std.testing.expectEqualStrings(case.status, body);
        const line = (try tracePathLine(std.testing.allocator, .{ .unavailable = case.failed })).?;
        defer std.testing.allocator.free(line);
        const expected = try std.testing.allocator.print("Could not create trace in {s}: {s}. {s}", .{ folder, case.detail, case.fix });
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, line);
    }
}

test "a trace's path and folder reach the transcript with their terminal escapes shown, not sent" {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();
    try environ.put("TMPDIR", "/tmp/\x1b[31mred");

    const saved = (try tracePathLine(std.testing.allocator, .{ .saved = "/tmp/\x1b[31mred/fx-trace.jsonl" })).?;
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqualStrings("Trace saved at /tmp/\\x1b[31mred/fx-trace.jsonl.", saved);

    const failed = (try tracePathLine(std.testing.allocator, .{ .unavailable = .{ .reason = .missing_folder, .error_name = "FileNotFound" } })).?;
    defer std.testing.allocator.free(failed);
    try std.testing.expectEqualStrings(
        "Could not create trace in /tmp/\\x1b[31mred: the folder does not exist. Set TMPDIR to a folder that you can write to, then run /trace again.",
        failed,
    );
}

test "trace notice says when the trace includes a crash report and when it was saved" {
    const report_path = "/tmp/trace.jsonl";
    const timed: trace_report.IncludedCrash = .{ .at_ms = 1_794_966_120_000 };
    const saved = try format_trace_notice(std.testing.allocator, .{ .saved = report_path }, timed);
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqualStrings(
        "Trace saved. Review and redact it before sharing. Includes the crash report from 2026-11-18 01:42 UTC.",
        saved,
    );

    const unavailable = try format_trace_notice(std.testing.allocator, .{ .unavailable = .{ .reason = .not_folder, .error_name = "NotDir" } }, timed);
    defer std.testing.allocator.free(unavailable);
    try std.testing.expectEqualStrings("Could not create trace: the temp path is not a folder.", unavailable);

    const copied = try format_trace_notice(std.testing.allocator, .{ .copied_file = report_path }, timed);
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualStrings(
        "Trace copied to clipboard. Review and redact it before sharing. Includes the crash report from 2026-11-18 01:42 UTC.",
        copied,
    );
}

test "app_commands exposes active handler API surface" {
    const HandlerSurface = Handlers(SurfaceOnlyApp);

    const route_info = @typeInfo(@TypeOf(HandlerSurface.route)).@"fn";
    try std.testing.expectEqual(@as(usize, 2), route_info.param_types.len);
    try std.testing.expect(route_info.param_types[0].? == *SurfaceOnlyApp);
    try std.testing.expect(route_info.param_types[1].? == []const u8);

    const handlers_info = @typeInfo(@TypeOf(HandlerSurface.commandHandlers)).@"fn";
    try std.testing.expectEqual(@as(usize, 1), handlers_info.param_types.len);
    try std.testing.expect(handlers_info.param_types[0].? == *SurfaceOnlyApp);
    try std.testing.expect(handlers_info.return_type.? == command_router.CommandHandlers);
}

test "credits command renders through the composed provider" {
    var app = CreditsCommandFakeApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    try Handlers(CreditsCommandFakeApp).commandShowCredits(@ptrCast(&app));

    try std.testing.expectEqual(@as(usize, 1), app.calls);
    try std.testing.expect(app.saw_expected_input);
    try std.testing.expectEqualStrings("credits", app.notice_topic.?);
    try std.testing.expectEqual(types.NoticeTone.neutral, app.notice_tone.?);
    try std.testing.expectEqualStrings("balance=10", app.notice_body.items);
}

/// An app whose `/credits` lookup answers that the team has Token Pass, for
/// the credential epoch in `collectCreditsFacts`.
const TokenPassReplyFakeApp = struct {
    const FakeModelCache = struct {
        token_pass_epoch: u32 = 0,
        status: token_pass.Status = .unknown,

        fn tokenPassStatus(self: *const FakeModelCache) token_pass.Status {
            return self.status;
        }

        pub fn observeTokenPassAnswer(self: *FakeModelCache, answer: token_pass.Answer, _: []const u8) void {
            self.status = if (answer == .has_pass) .active else .unknown;
        }
    };

    alloc: std.mem.Allocator,
    credits_lookup: credits_lookup.Lookup = .{},
    model_cache: FakeModelCache = .{},
    fetches: std.atomic.Value(usize) = .init(0),
    notices: usize = 0,

    fn deinit(self: *TokenPassReplyFakeApp) void {
        self.credits_lookup.deinit();
    }

    fn creditsProvider(self: *TokenPassReplyFakeApp) gateway_provider.CreditsProvider {
        return .{ .context = self, .fetch_fn = fetchCredits };
    }

    fn fetchCredits(
        raw: ?*anyopaque,
        alloc: std.mem.Allocator,
        _: gateway_provider.CreditsLookupInput,
    ) output_contracts.CreditsSnapshot {
        const self: *TokenPassReplyFakeApp = @ptrCast(@alignCast(raw.?));
        _ = self.fetches.fetchAdd(1, .seq_cst);
        return .{
            .balance = alloc.dupe(u8, "10") catch null,
            .token_pass = .{ .remaining = alloc.dupe(u8, "79.9") catch "" },
        };
    }

    fn adoptRenewedCredential(_: *TokenPassReplyFakeApp, _: *const credentials.Credential) !void {}

    pub fn writeDomainNotice(self: *TokenPassReplyFakeApp, _: types.SemanticNotice, _: bool) !void {
        self.notices += 1;
    }

    /// Starts a `/credits` lookup for the current credential.
    fn startLookup(self: *TokenPassReplyFakeApp) !void {
        try std.testing.expectEqual(credits_lookup.Start.started, try self.credits_lookup.start(
            self.creditsProvider(),
            .{ .credential = null, .tenant = null },
            null,
            self.model_cache.token_pass_epoch,
        ));
    }

    /// Runs the event loop's credits step until the lookup's reply is taken.
    fn collectReply(self: *TokenPassReplyFakeApp) !void {
        while (self.credits_lookup.task != null) {
            try Handlers(TokenPassReplyFakeApp).collectCreditsFacts(self);
            std.Thread.yield() catch {};
        }
    }
};

test "a Token Pass reply for an earlier credential does not speak for the current one" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var app = TokenPassReplyFakeApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    try app.startLookup();
    // A login or team change while the lookup runs moves to a new epoch.
    app.model_cache.token_pass_epoch += 1;
    try app.collectReply();

    // The reply still shows, but it records nothing for the new team.
    try std.testing.expectEqual(token_pass.Status.unknown, app.model_cache.tokenPassStatus());
    try std.testing.expect(app.notices >= 1);
    try std.testing.expectEqual(@as(usize, 1), app.fetches.load(.seq_cst));
}

test "a Token Pass reply for the current credential records that the team has Token Pass" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var app = TokenPassReplyFakeApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    try app.startLookup();
    try app.collectReply();

    try std.testing.expectEqual(token_pass.Status.active, app.model_cache.tokenPassStatus());
    try std.testing.expectEqual(@as(usize, 1), app.fetches.load(.seq_cst));
}

test "app_commands routes clear through carry-forward session reset" {
    var app = ClearCommandFakeApp{};

    try clearSessionForClearCommand(&app);

    try std.testing.expectEqual(@as(usize, 1), app.clear_count);
    try std.testing.expectEqual(@as(usize, 0), app.reset_count);
}

test "copy command routes exact reply bytes through the host clipboard" {
    var app = ClipboardCommandFakeApp{
        .main_agent = .{ .session = .{ .replies = &.{ "older", "reply\nwith exact bytes", "" } } },
    };
    defer app.deinit();

    for ([_][]const u8{ "", "all" }) |target| {
        try Handlers(ClipboardCommandFakeApp).commandCopyLast(@ptrCast(&app), target);
        try std.testing.expectEqualStrings("reply\nwith exact bytes", app.copied_text.?);
        try std.testing.expectEqualStrings("clipboard", app.last_topic.?);
        try std.testing.expectEqual(types.NoticeTone.neutral, app.last_tone.?);
        try std.testing.expectEqualStrings("Copied to clipboard.", app.last_body.?);
    }
    try std.testing.expectEqual(@as(usize, 2), app.copy_calls);
}

test "copy command selects scanner targets from the three latest nonempty replies" {
    var app = ClipboardCommandFakeApp{
        .main_agent = .{ .session = .{ .replies = &.{
            "```\nexcluded\n```\n",
            "```\nrepeated\nthird\n```\n",
            "```\nrepeated\nsecond\n```\n",
            "",
            "```\nrepeated\nfirst\n```\n",
        } } },
    };
    defer app.deinit();
    for ([_][]const u8{ "code_repeated", "code_repeated_2", "code_repeated_3" }, [_][]const u8{ "repeated\nfirst\n", "repeated\nsecond\n", "repeated\nthird\n" }) |target, expected| {
        try Handlers(ClipboardCommandFakeApp).commandCopyLast(@ptrCast(&app), target);
        try std.testing.expectEqualStrings(expected, app.copied_text.?);
    }
    try std.testing.expectEqual(@as(usize, 3), app.copy_calls);
    for ([_][]const u8{ "code_excluded", "missing" }) |target| {
        try Handlers(ClipboardCommandFakeApp).commandCopyLast(@ptrCast(&app), target);
        try std.testing.expectEqual(types.NoticeTone.@"error", app.last_tone.?);
        try std.testing.expectEqualStrings("Copy target not found. Type /copy followed by a space to see targets.", app.last_body.?);
    }
    try std.testing.expectEqual(@as(usize, 3), app.copy_calls);
}

test "copy command copies deindented nested python" {
    var app = ClipboardCommandFakeApp{
        .main_agent = .{ .session = .{ .replies = &.{
            "- Parent\n  - nested\n    > ```python\n    > if True:\n    >     print(2)\n    > ```\n",
        } } },
    };
    defer app.deinit();

    try Handlers(ClipboardCommandFakeApp).commandCopyLast(@ptrCast(&app), "code_if_true");
    try std.testing.expectEqual(@as(usize, 1), app.copy_calls);
    try std.testing.expectEqualStrings("if True:\n    print(2)\n", app.copied_text.?);
    try std.testing.expectEqual(types.NoticeTone.neutral, app.last_tone.?);
}

test "copy command reports missing replies and host failures" {
    var app = ClipboardCommandFakeApp{};
    defer app.deinit();

    for ([_][]const u8{ "", "all", "missing" }) |target| {
        try Handlers(ClipboardCommandFakeApp).commandCopyLast(@ptrCast(&app), target);
        try std.testing.expectEqual(@as(usize, 0), app.copy_calls);
        try std.testing.expectEqual(types.NoticeTone.neutral, app.last_tone.?);
        try std.testing.expectEqualStrings("No assistant reply to copy.", app.last_body.?);
    }

    app.agent().session.replies = &.{"reply"};
    for ([_]ClipboardCommandFakeApp.CopyOutcome{ .unavailable, .failed }) |outcome| {
        app.copy_outcome = outcome;
        app.last_tone = null;
        app.last_body = null;

        try Handlers(ClipboardCommandFakeApp).commandCopyLast(@ptrCast(&app), "");

        try std.testing.expectEqual(types.NoticeTone.@"error", app.last_tone.?);
        try std.testing.expectEqualStrings("Failed to copy to clipboard.", app.last_body.?);
    }
    try std.testing.expectEqual(@as(usize, 2), app.copy_calls);
}

test "skills install groups command notice fragments for entry replay" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempSkillFile(&tmp, "pack/SKILL.md", "---\nname: root-skill\ndescription: root\n---\n\nbody\n");
    try writeTempSkillFile(&tmp, "pack/nested/SKILL.md", "---\nname: nested-skill\ndescription: nested\n---\n\nbody\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "dest");

    const pack_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "pack");
    defer alloc.free(pack_dir);
    const dest_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "dest");
    defer alloc.free(dest_dir);

    var app = SkillsInstallReplayApp{ .alloc = alloc, .skills = .{ .dir = dest_dir } };
    defer app.deinit();

    const args = try alloc.print("install {s}", .{pack_dir});
    defer alloc.free(args);
    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), args);

    try std.testing.expectEqual(@as(usize, 2), app.shell.notebook.entries.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.write_count);
    try std.testing.expectEqual(@as(usize, 1), app.reload_count);
    try std.testing.expectEqual(types.NoticeTone.neutral, app.last_tone.?);
    try std.testing.expect(app.shell.notebook.entries.items[0] == .semantic_notice);
    try std.testing.expect(app.shell.notebook.entries.items[1] == .semantic_notice);
    try std.testing.expectEqualStrings("skills", app.shell.notebook.entries.items[0].semantic_notice.topic);
    const installing_body = try alloc.print("Installing from {s}...", .{pack_dir});
    defer alloc.free(installing_body);
    try std.testing.expectEqualStrings(installing_body, app.shell.notebook.entries.items[0].semantic_notice.body);
    try std.testing.expectEqualStrings(
        "Installed: root-skill\nInstalled: nested-skill",
        app.shell.notebook.entries.items[1].semantic_notice.body,
    );

    const rendered = try transcript_runtime.renderEntriesToBytes(alloc, app.shell.notebook.entries.items, 80, .{});
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.startsWith(u8, rendered, "» skills: Installing from "));
    try std.testing.expect(std.mem.find(u8, rendered, "\n\n» skills: Installed: root-skill") != null);
    try std.testing.expect(std.mem.endsWith(u8, rendered, "  Installed: nested-skill"));
}

test "skills install: the input loop never waits for a held clone, and the tick shows its result" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    HeldSkillInstall.reset();
    var app = SkillsInstallJobApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    // On a failed check, before the App's end, so no held install outlives the test.
    errdefer HeldSkillInstall.released.store(true, .seq_cst);

    const reports = input_loop_guard.reportCountForTest();
    HeldSkillInstall.command_thread = std.Thread.getCurrentId();
    input_loop_guard.enter();
    try Handlers(SkillsInstallJobApp).commandHandleSkills(@ptrCast(&app), "install held/pack");
    input_loop_guard.leave();
    // The install runs on a task of its own, so the loop did not wait for it.
    try std.testing.expect(!HeldSkillInstall.ran_on_command_thread.load(.seq_cst));
    try std.testing.expect(app.shows("Installing from held/pack..."));
    try HeldSkillInstall.waitCalls(1);
    try app.tick();
    try std.testing.expect(!app.shows("Installed: held/pack"));

    HeldSkillInstall.released.store(true, .seq_cst);
    const waitFor = @import("../shared/testing_listener.zig").waitFor;
    try std.testing.expect(waitFor(&app.skills_install_job.job.?.done, 5_000));
    try app.tick();
    try std.testing.expect(app.shows("Installed: held/pack"));
    try std.testing.expect(!app.skills_install_job.running());
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

test "skills install: a newer install drops the older result, and an interrupt stops the running clone" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const waitFor = @import("../shared/testing_listener.zig").waitFor;
    HeldSkillInstall.reset();
    var app = SkillsInstallJobApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    // On a failed check, before the App's end: it can leave a job that nothing cancels, such as an older job that was
    // never retired, and that job must end so that the test ends. A passing run ends with a held clone that the
    // App's end cancels.
    errdefer HeldSkillInstall.released.store(true, .seq_cst);

    try Handlers(SkillsInstallJobApp).commandHandleSkills(@ptrCast(&app), "install old/pack");
    try HeldSkillInstall.waitCalls(1);
    const older = app.skills_install_job.job.?;
    try Handlers(SkillsInstallJobApp).commandHandleSkills(@ptrCast(&app), "install new/pack");
    try HeldSkillInstall.waitCalls(2);
    // The newer install stopped the older clone; its result never shows.
    try std.testing.expect(waitFor(&older.done, 5_000));
    try app.tick();
    try std.testing.expect(app.skills_install_job.retired == null);
    try std.testing.expect(!app.shows("Stopped installing from old/pack."));
    try std.testing.expect(app.skills_install_job.running());

    // Esc twice stops the newer clone, and the tick says so.
    try std.testing.expect(app.skills_install_job.cancelable());
    try std.testing.expect(app.skills_install_job.cancel());
    try std.testing.expect(!app.skills_install_job.cancelable());
    try std.testing.expect(waitFor(&app.skills_install_job.job.?.done, 5_000));
    try app.tick();
    try std.testing.expect(app.shows("Stopped installing from new/pack."));
    try std.testing.expect(!app.shows("Installed: new/pack"));
    try std.testing.expect(!app.skills_install_job.cancel());

    // The App's end stops a clone that still holds, and waits for it.
    try Handlers(SkillsInstallJobApp).commandHandleSkills(@ptrCast(&app), "install last/pack");
    try HeldSkillInstall.waitCalls(3);
}

test "help command opens the catalog without writing transcript output" {
    const alloc = std.testing.allocator;
    var app = SkillsInstallReplayApp{ .alloc = alloc };
    defer app.deinit();
    app.skills.openMenu(app.input_runtime.edit_state.input.items);

    try Handlers(SkillsInstallReplayApp).commandShowHelp(@ptrCast(&app));

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expect(app.input_runtime.help_menu.active);
    try std.testing.expectEqual(@as(usize, 0), app.write_count);
    try std.testing.expectEqual(@as(usize, 0), app.shell.notebook.entries.items.len);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "skills list opens menu without transcript inventory" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{
        .{
            .name = "managed",
            .description = "managed skill",
            .path = "/tmp/managed/SKILL.md",
            .source = .global_fx,
        },
        .{
            .name = "workspace",
            .description = "workspace skill",
            .path = "/tmp/workspace/skills/workspace/SKILL.md",
            .source = .workspace_fx,
        },
    };
    var app = SkillsInstallReplayApp{ .alloc = alloc, .skills = .{ .items = @constCast(&skills) } };
    defer app.deinit();

    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "list");

    try std.testing.expectEqual(@as(usize, 1), app.reload_count);
    try std.testing.expectEqual(@as(usize, 0), app.write_count);
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqual(@as(usize, 0), app.skills.menu.selected_index);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    const rendered = try transcript_runtime.renderEntriesToBytes(alloc, app.shell.notebook.entries.items, 80, .{});
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "Visible skills (") == null);
}

test "skills list keeps a bounded discovery warning in the full transcript only" {
    const alloc = std.testing.allocator;
    const skill_diagnostics = [_]skill_runtime.SkillDiagnostic{.{
        .path = "/tmp/hostile\npath/body-sentinel",
        .source = .workspace_fx,
        .scope = .candidate,
        .cause = .{ .invalid_metadata = .missing_name },
    }};
    var app = SkillsInstallReplayApp{
        .alloc = alloc,
        .skills = .{ .diagnostics = @constCast(&skill_diagnostics) },
    };
    defer app.deinit();

    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "list");

    try std.testing.expectEqual(@as(usize, 1), app.write_count);
    try std.testing.expectEqual(@as(usize, 1), app.shell.notebook.entries.items.len);
    try std.testing.expect(app.shell.notebook.entries.items[0] == .semantic_notice);
    const notice = app.shell.notebook.entries.items[0].semantic_notice;
    try std.testing.expectEqualStrings("skills", notice.topic);
    try std.testing.expectEqual(types.NoticeTone.warning, notice.tone);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, notice.visibility);
    try std.testing.expect(std.mem.find(u8, notice.body, "skill discovery warning:") != null);
    try std.testing.expect(std.mem.find(u8, notice.body, "hostile&#x0a;path/body-sentinel") != null);
    try std.testing.expect(std.mem.find(u8, notice.body, "metadata is invalid (missing_name)") != null);
    const rendered = try transcript_runtime.renderEntriesToBytes(alloc, app.shell.notebook.entries.items, 80, .{});
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "skill discovery warning:") == null);
}

test "skills list shows an unreadable root warning inline once per session and keeps repeats full-only" {
    const alloc = std.testing.allocator;
    const skill_diagnostics = [_]skill_runtime.SkillDiagnostic{.{
        .path = "/Users/example/.fx/skills",
        .source = .global_fx,
        .scope = .root,
        .cause = .unreadable,
        .reason = "permission denied",
    }};
    var app = SkillsInstallReplayApp{
        .alloc = alloc,
        .skills = .{ .diagnostics = @constCast(&skill_diagnostics) },
    };
    defer app.deinit();

    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "list");
    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "list");
    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "list");

    try std.testing.expectEqual(@as(usize, 3), app.write_count);
    try std.testing.expectEqual(@as(usize, 3), app.shell.notebook.entries.items.len);
    try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, app.shell.notebook.entries.items[0].semantic_notice.visibility);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, app.shell.notebook.entries.items[1].semantic_notice.visibility);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, app.shell.notebook.entries.items[2].semantic_notice.visibility);

    const rendered = try transcript_runtime.renderEntriesToBytes(alloc, app.shell.notebook.entries.items, 120, .{});
    defer alloc.free(rendered);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "skill discovery warning:"));
}

test "skills list keeps an already-claimed unreadable root warning full-only after startup or refresh" {
    const alloc = std.testing.allocator;
    const skill_diagnostics = [_]skill_runtime.SkillDiagnostic{.{
        .path = "/Users/example/.fx/skills",
        .source = .global_fx,
        .scope = .root,
        .cause = .unreadable,
        .reason = "permission denied",
    }};
    var app = SkillsInstallReplayApp{
        .alloc = alloc,
        .skills = .{ .diagnostics = @constCast(&skill_diagnostics) },
    };
    defer app.deinit();

    try app_bootstrap_runtime.Runtime(SkillsInstallReplayApp).writeSkillDiagnosticsNotice(&app, app.agent());
    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "list");
    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "list");

    try std.testing.expectEqual(@as(usize, 3), app.write_count);
    try std.testing.expectEqual(@as(usize, 3), app.shell.notebook.entries.items.len);
    try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, app.shell.notebook.entries.items[0].semantic_notice.visibility);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, app.shell.notebook.entries.items[1].semantic_notice.visibility);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, app.shell.notebook.entries.items[2].semantic_notice.visibility);

    const rendered = try transcript_runtime.renderEntriesToBytes(alloc, app.shell.notebook.entries.items, 120, .{});
    defer alloc.free(rendered);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "skill discovery warning:"));
}

test "skills show focuses matching menu row without transcript body" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{
        .{
            .name = "managed",
            .description = "managed skill",
            .path = "/tmp/managed/SKILL.md",
            .source = .global_fx,
        },
        .{
            .name = "workspace",
            .description = "workspace skill",
            .path = "/tmp/workspace/.agents/skills/workspace/SKILL.md",
            .source = .workspace_agents,
        },
    };
    var app = SkillsInstallReplayApp{ .alloc = alloc, .skills = .{ .items = @constCast(&skills) } };
    defer app.deinit();

    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "show workspace");

    try std.testing.expectEqual(@as(usize, 1), app.reload_count);
    try std.testing.expectEqual(@as(usize, 0), app.write_count);
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqual(skill_runtime.SkillMenuSourceFilter.agents, app.skills.menu.source_filter);
    try std.testing.expectEqual(@as(usize, 0), app.skills.menu.selected_index);
    try std.testing.expectEqualStrings("workspace", app.skills.selectedMenuSkill(app.input_runtime.edit_state.input.items).?.name);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "skills show exposes duplicate rows without focusing a precedence winner" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{
        .{
            .name = "review",
            .description = "managed review",
            .path = "/tmp/managed/review",
            .source = .global_fx,
        },
        .{
            .name = "review",
            .description = "workspace review",
            .path = "/tmp/workspace/skills/review",
            .source = .workspace_fx,
        },
    };
    var app = SkillsInstallReplayApp{ .alloc = alloc, .skills = .{ .items = @constCast(&skills) } };
    defer app.deinit();

    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "show review");

    try std.testing.expectEqual(@as(usize, 1), app.reload_count);
    try std.testing.expectEqual(@as(usize, 0), app.write_count);
    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqualStrings("review", app.skills.menu.query(app.input_runtime.edit_state.input.items));
    try std.testing.expectEqualStrings("review", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(
        @as(usize, 2),
        app.skills.menu.filteredItemCount(app.skills.items, app.input_runtime.edit_state.input.items),
    );
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "a typed /skills over the images a command kept searches with its own query and gives the images back when it closes" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{
        .{ .name = "review", .description = "managed review", .path = "/tmp/managed/review", .source = .global_fx },
        .{ .name = "review", .description = "workspace review", .path = "/tmp/workspace/skills/review", .source = .workspace_fx },
    };
    // `show review` names two skills, so the menu opens with the name as its query.
    for ([_][]const u8{ "list", "show review" }) |rest| {
        var app = SkillsInstallReplayApp{ .alloc = alloc, .skills = .{ .items = @constCast(&skills) } };
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, "[Image #1] ");
        try app.input_runtime.entities.image_tokens.append(alloc, .{ .id = 1, .span = .{ .raw_start = 0, .raw_end = "[Image #1]".len } });

        try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), rest);

        const query = if (std.mem.eql(u8, rest, "list")) "" else "review";
        try std.testing.expect(app.skills.menu.active);
        try std.testing.expectEqualStrings(query, app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.image_tokens.items.len);
        try std.testing.expectEqualStrings("[Image #1] ", app.input_runtime.query_menu_draft.?.edit.input.items);

        try std.testing.expect(Handlers(SkillsInstallReplayApp).closeComposerMenus(&app, {}, "escape", .{}));
        try std.testing.expect(!app.skills.menu.active);
        try std.testing.expectEqualStrings("[Image #1] ", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
        try std.testing.expect(app.input_runtime.query_menu_draft == null);
    }
}

test "a skills menu that does not open for the skill it was asked to show gives back the draft at once, and paints it" {
    const alloc = std.testing.allocator;
    var app = SkillsInstallReplayApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "[Image #1] ");
    try app.input_runtime.entities.image_tokens.append(alloc, .{ .id = 1, .span = .{ .raw_start = 0, .raw_end = "[Image #1]".len } });
    var name = "missing".*;
    const result: skill_commands.CommandResult = .{ .focus_menu = &name };

    try Handlers(SkillsInstallReplayApp).applySkillsCommandResult(&app, &result);

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expect(app.input_runtime.query_menu_draft == null);
    try std.testing.expectEqualStrings("[Image #1] ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "a model picker's draft comes back only to the picker that set it aside, and the footer paints it" {
    const alloc = std.testing.allocator;
    var app = SkillsInstallReplayApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
    try app.input_runtime.textReplacementState().replace(alloc, "/model ");

    // A draft that Ctrl+P set aside stays when a picker for an agent's model ends.
    try std.testing.expect(!Handlers(SkillsInstallReplayApp).giveBackModelPickerDraftOf(&app, .agent_choice));
    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .ctrl_p);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));

    try std.testing.expect(Handlers(SkillsInstallReplayApp).giveBackModelPickerDraftOf(&app, .ctrl_p));
    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == null);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "an ambiguous /skills show that runs out of memory gives back the draft it set aside" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const skills = [_]skill_runtime.Skill{
        .{ .name = "review", .description = "managed review", .path = "/tmp/managed/review", .source = .global_fx },
        .{ .name = "review", .description = "workspace review", .path = "/tmp/workspace/skills/review", .source = .workspace_fx },
    };
    // Each allocation the command makes is refused once, in turn.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var once: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = std.math.maxInt(usize) };
        const alloc = once.allocator();
        var app = SkillsInstallReplayApp{ .alloc = alloc, .skills = .{ .items = @constCast(&skills) } };
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, "[Image #1] ");
        try app.input_runtime.entities.image_tokens.append(alloc, .{ .id = 1, .span = .{ .raw_start = 0, .raw_end = "[Image #1]".len } });
        once.fail_index = once.index + fail_index;

        const result = Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "show review");
        if (result) |_| {} else |err| try std.testing.expectEqual(error.OutOfMemory, err);

        // The draft is never lost: it waits aside while the menu is open, and is in the composer otherwise.
        if (app.skills.menu.active) {
            try std.testing.expectEqualStrings("[Image #1] ", app.input_runtime.query_menu_draft.?.edit.input.items);
        } else {
            try std.testing.expect(app.input_runtime.query_menu_draft == null);
            try std.testing.expectEqualStrings("[Image #1] ", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
        }
        if (!once.induced) {
            try std.testing.expect(app.skills.menu.active);
            break;
        }
    }
}

test "skills remove prefers a managed match after a workspace duplicate" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempSkillFile(&tmp, "home/.fx/skills/review/SKILL.md", "---\nname: review\n---\nmanaged body\n");
    try writeTempSkillFile(&tmp, "home/workspace/.agents/skills/review/SKILL.md", "---\nname: review\n---\nworkspace body\n");

    const managed_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/skills");
    defer alloc.free(managed_root);
    const managed_skill = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/skills/review");
    defer alloc.free(managed_skill);
    const workspace_skill = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace/.agents/skills/review");
    defer alloc.free(workspace_skill);
    const skills = [_]skill_runtime.Skill{
        .{
            .name = "review",
            .description = "workspace review",
            .path = workspace_skill,
            .source = .workspace_agents,
        },
        .{
            .name = "review",
            .description = "managed review",
            .path = managed_skill,
            .source = .global_fx,
        },
    };
    var app = SkillsInstallReplayApp{
        .alloc = alloc,
        .skills = .{ .dir = managed_root, .items = @constCast(&skills) },
    };
    defer app.deinit();

    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "remove review");

    const rendered = try transcript_runtime.renderEntriesToBytes(alloc, app.shell.notebook.entries.items, 80, .{});
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "Removed skill 'review'.") != null);
    try std.testing.expectEqual(@as(usize, 1), app.reload_count);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io_mod.getIo(), "home/.fx/skills/review", .{}),
    );
    try tmp.dir.access(io_mod.getIo(), "home/workspace/.agents/skills/review/SKILL.md", .{});
}

test "skills show missing name keeps not found notice" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed",
        .description = "managed skill",
        .path = "/tmp/managed/SKILL.md",
        .source = .global_fx,
    }};
    var app = SkillsInstallReplayApp{ .alloc = alloc, .skills = .{ .items = @constCast(&skills) } };
    defer app.deinit();

    try Handlers(SkillsInstallReplayApp).commandHandleSkills(@ptrCast(&app), "show missing");

    try std.testing.expectEqual(@as(usize, 1), app.reload_count);
    try std.testing.expectEqual(@as(usize, 1), app.write_count);
    try std.testing.expect(!app.skills.menu.active);
    const rendered = try transcript_runtime.renderEntriesToBytes(alloc, app.shell.notebook.entries.items, 80, .{});
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "Skill 'missing' not found.") != null);
}

fn VersionTestApp(comptime channel: update_target.Channel, comptime revision: []const u8) type {
    return struct {
        pub const app_version = "0.0.17";
        pub const build_update_channel = channel;
        pub const build_revision = revision;

        alloc: std.mem.Allocator,
        notice_topic: ?[]const u8 = null,
        notice_tone: ?types.NoticeTone = null,
        notice_body: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            self.notice_body.deinit(self.alloc);
        }

        pub noinline fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            self.notice_topic = notice.topic;
            self.notice_tone = notice.tone;
            try self.notice_body.appendSlice(self.alloc, notice.body);
        }
    };
}

fn expectVersionCommandBody(comptime channel: update_target.Channel, comptime revision: []const u8, expected: []const u8) !void {
    const App = VersionTestApp(channel, revision);
    var app = App{ .alloc = std.testing.allocator };
    defer app.deinit();

    try Handlers(App).commandShowVersion(@ptrCast(&app));

    try std.testing.expectEqualStrings("version", app.notice_topic.?);
    try std.testing.expectEqual(types.NoticeTone.neutral, app.notice_tone.?);
    try std.testing.expectEqualStrings(expected, app.notice_body.items);
}

test "/version command writes dev build label and omits unresolved revision" {
    try expectVersionCommandBody(.stable, "f1862c5061f5", "0.0.17");
    try expectVersionCommandBody(.dev, "f1862c5061f5", "0.0.17-f1862c5 (dev)");
    try expectVersionCommandBody(.dev, "unknown", "0.0.17 (dev)");
    try expectVersionCommandBody(.dev, "", "0.0.17 (dev)");
}

test "/trust writes unavailable warning notice when MCP capability is disabled" {
    const WasmTrustApp = struct {
        pub const host_profile = runtime_profile.wasm;

        alloc: std.mem.Allocator,
        notice_topic: ?[]const u8 = null,
        notice_tone: ?types.NoticeTone = null,
        notice_body: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            self.notice_body.deinit(self.alloc);
        }

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            self.notice_topic = notice.topic;
            self.notice_tone = notice.tone;
            try self.notice_body.appendSlice(self.alloc, notice.body);
        }
    };

    var app = WasmTrustApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    try Handlers(WasmTrustApp).commandTrustFolder(@ptrCast(&app), "");

    try std.testing.expectEqualStrings("mcp", app.notice_topic.?);
    try std.testing.expectEqual(types.NoticeTone.warning, app.notice_tone.?);
    try std.testing.expectEqualStrings(
        "MCP servers are unavailable in this host; the embedding app provides MCP tools.",
        app.notice_body.items,
    );
}

test "collectMcpHostFacts emits startup trust notice once with empty topic when MCP is allowed" {
    const FakeApp = struct {
        alloc: std.mem.Allocator,
        main_agent: struct {} = .{},
        pending_trust: ?[]const u8 = app_mcp_runtime.startup_trust_notice,
        notices_written: usize = 0,
        last_topic: ?[]const u8 = null,
        last_tone: ?types.NoticeTone = null,
        last_body: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            self.last_body.deinit(self.alloc);
        }

        pub fn takeMcpHostNotices(_: *@This()) []app_mcp_runtime.State.HostNotice {
            return &.{};
        }

        pub fn applyMcpHostReload(_: *@This(), _: anytype) void {}

        pub fn takeStartupTrustNotice(self: *@This()) std.mem.Allocator.Error!?[]const u8 {
            const out = self.pending_trust;
            self.pending_trust = null;
            return out;
        }

        pub fn refreshMcpHostViews(_: *@This()) void {}

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            self.notices_written += 1;
            self.last_topic = notice.topic;
            self.last_tone = notice.tone;
            self.last_body.clearRetainingCapacity();
            try self.last_body.appendSlice(self.alloc, notice.body);
        }
    };

    var app = FakeApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    try Handlers(FakeApp).collectMcpHostFacts(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 1), app.notices_written);
    try std.testing.expectEqualStrings("", app.last_topic.?);
    try std.testing.expectEqual(types.NoticeTone.neutral, app.last_tone.?);
    try std.testing.expectEqualStrings(
        "This repo contains .mcp.json – it's ignored until you trust this folder. Run /trust.",
        app.last_body.items,
    );

    try Handlers(FakeApp).collectMcpHostFacts(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 1), app.notices_written);
}

test "trustFolder reloads host and writes neutral notice on success, and warning notice on failure" {
    const FakeApp = struct {
        alloc: std.mem.Allocator,
        workspace_root: []const u8 = "/tmp/workspace",
        mcp: app_mcp_runtime.State = .{},
        reloaded: usize = 0,
        notice_topic: ?[]const u8 = null,
        notice_tone: ?types.NoticeTone = null,
        notice_body: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            self.mcp.deinit();
            self.notice_body.deinit(self.alloc);
        }

        pub fn screenAgent(self: *@This()) *@This() {
            return self;
        }

        pub fn applyMcpHostReload(self: *@This(), _: *@This()) void {
            if (self.mcp.takeHostReload()) self.reloaded += 1;
        }

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            self.notice_topic = notice.topic;
            self.notice_tone = notice.tone;
            self.notice_body.clearRetainingCapacity();
            try self.notice_body.appendSlice(self.alloc, notice.body);
        }
    };

    var app = FakeApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    try app_mcp_runtime.trustFolderWithAttempt(&app, .{ .outcome = .unchanged });
    try std.testing.expectEqual(@as(usize, 1), app.reloaded);
    try std.testing.expectEqualStrings("mcp", app.notice_topic.?);
    try std.testing.expectEqual(types.NoticeTone.neutral, app.notice_tone.?);
    try std.testing.expectEqualStrings(
        "Trusted this folder. fx starts the servers in its .mcp.json now, and servers added later when fx next starts.",
        app.notice_body.items,
    );

    try app_mcp_runtime.trustFolderWithAttempt(&app, .{ .failure = .{ .err = error.AccessDenied } });
    try std.testing.expectEqual(@as(usize, 1), app.reloaded);
    try std.testing.expectEqualStrings("mcp", app.notice_topic.?);
    try std.testing.expectEqual(types.NoticeTone.warning, app.notice_tone.?);
    try std.testing.expectEqualStrings(
        "Couldn't trust this folder: permission denied. Check that ~/.fx/settings.json is writable, then run /trust again.",
        app.notice_body.items,
    );

    try app_mcp_runtime.writeTrustRefusal(&app, .special_folder);
    try std.testing.expectEqual(@as(usize, 1), app.reloaded);
    try std.testing.expectEqualStrings("mcp", app.notice_topic.?);
    try std.testing.expectEqual(types.NoticeTone.neutral, app.notice_tone.?);
    try std.testing.expectEqualStrings(
        "fx doesn't trust this folder as a whole. Approve one server with /mcp approve NAME.",
        app.notice_body.items,
    );

    try app_mcp_runtime.writeTrustRefusal(&app, .no_servers);
    try std.testing.expectEqual(@as(usize, 1), app.reloaded);
    try std.testing.expectEqualStrings("mcp", app.notice_topic.?);
    try std.testing.expectEqual(types.NoticeTone.neutral, app.notice_tone.?);
    try std.testing.expectEqualStrings(
        "This folder's .mcp.json has no servers to trust.",
        app.notice_body.items,
    );
}

test "trustRefusal blocks root, home parents, and profile folders, and requires a workspace server" {
    const ws_only = [_]test_mcp_config.Server{testServer(.workspace, .waiting_for_approval)};
    const profile_only = [_]test_mcp_config.Server{testServer(.profile, null)};
    const home = "/Users/example";
    const profile = "/Users/example/.fx";

    try std.testing.expectEqual(app_mcp_runtime.TrustRefusal.special_folder, app_mcp_runtime.trustRefusal("/", home, profile, &ws_only).?);
    try std.testing.expectEqual(app_mcp_runtime.TrustRefusal.special_folder, app_mcp_runtime.trustRefusal("///", home, profile, &ws_only).?);
    try std.testing.expectEqual(app_mcp_runtime.TrustRefusal.special_folder, app_mcp_runtime.trustRefusal("/Users", home, profile, &ws_only).?);
    try std.testing.expectEqual(app_mcp_runtime.TrustRefusal.special_folder, app_mcp_runtime.trustRefusal("/Users/", "/Users/example/", profile, &ws_only).?);
    try std.testing.expectEqual(@as(?app_mcp_runtime.TrustRefusal, null), app_mcp_runtime.trustRefusal("/Users/example", home, profile, &ws_only));
    try std.testing.expectEqual(@as(?app_mcp_runtime.TrustRefusal, null), app_mcp_runtime.trustRefusal("/Users/example/", home, profile, &ws_only));
    try std.testing.expectEqual(app_mcp_runtime.TrustRefusal.special_folder, app_mcp_runtime.trustRefusal("/Users/example/.fx", home, profile, &ws_only).?);
    try std.testing.expectEqual(app_mcp_runtime.TrustRefusal.special_folder, app_mcp_runtime.trustRefusal("/Users/example/.fx/x", home, profile, &ws_only).?);
    try std.testing.expectEqual(@as(?app_mcp_runtime.TrustRefusal, null), app_mcp_runtime.trustRefusal("/Users/example2", home, profile, &ws_only));
    try std.testing.expectEqual(app_mcp_runtime.TrustRefusal.no_servers, app_mcp_runtime.trustRefusal("/Users/example/repo", home, profile, &profile_only).?);
    try std.testing.expectEqual(@as(?app_mcp_runtime.TrustRefusal, null), app_mcp_runtime.trustRefusal("/Users/example/repo", home, profile, &ws_only));
}

fn testServer(source: test_mcp_contract.ConfigSource, held: ?test_mcp_config.Held) test_mcp_config.Server {
    return .{
        .name = "s",
        .source = source,
        .scope = if (source == .workspace) .workspace else .profile,
        .transport = .stdio,
        .url = null,
        .command = "node",
        .callback_port = null,
        .held = held,
    };
}

test "needsTrustLine returns true only when a workspace server is waiting for approval" {
    const empty: []const test_mcp_config.Server = &.{};
    try std.testing.expect(!app_mcp_runtime.needsTrustLine(empty));

    const only_profile = [_]test_mcp_config.Server{
        testServer(.profile, null),
        testServer(.profile, .waiting_for_approval),
    };
    try std.testing.expect(!app_mcp_runtime.needsTrustLine(&only_profile));

    const approved_and_rejected = [_]test_mcp_config.Server{
        testServer(.workspace, null),
        testServer(.workspace, .rejected),
        testServer(.workspace, .disabled),
    };
    try std.testing.expect(!app_mcp_runtime.needsTrustLine(&approved_and_rejected));

    const one_pending = [_]test_mcp_config.Server{
        testServer(.profile, null),
        testServer(.workspace, .rejected),
        testServer(.workspace, .waiting_for_approval),
    };
    try std.testing.expect(app_mcp_runtime.needsTrustLine(&one_pending));
}

test "takeStartupTrustNotice emits once on first load and never repeats on reloads" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    const Loader = struct {
        fn load(a: std.mem.Allocator, ws: []const u8, builtins: test_tool_dispatch.Registry, extras: test_mcp_host.Extras) anyerror!?*test_mcp_host.Host {
            _ = extras;
            var env = std.process.Environ.Map.init(a);
            defer env.deinit();
            const configs = [_]test_mcp_contract.McpServerConfig{.{
                .name = "project",
                .source = .workspace,
                .scope = .workspace,
                .transport = .stdio,
                .command = "node",
                .workspace_admission = .pending,
            }};
            return try test_mcp_host.Host.create(a, io_mod.getIo(), &configs, &env, .{
                .client_version = "test",
                .credentials = .{ .detect = ws },
                .workspace_root = ws,
            }, builtins);
        }
    };

    const registry: test_tool_dispatch.Registry = .{ .tools = &.{} };
    var state: app_mcp_runtime.State = .{};
    defer state.deinit();

    try state.loadHost(Loader.load, alloc, home, root, registry, .{});
    const first = (try state.takeStartupTrustNotice(alloc, root)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(
        "This repo contains .mcp.json – it's ignored until you trust this folder. Run /trust.",
        first,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), try state.takeStartupTrustNotice(alloc, root));

    state.host_reload_requested.store(true, .release);
    try std.testing.expect(state.refreshHost(alloc, home, root, registry, .requested));
    state.host_reload.awaitForTest();
    try std.testing.expect(state.takeReload());
    try std.testing.expectEqual(@as(?[]const u8, null), try state.takeStartupTrustNotice(alloc, root));
}

test "takeStartupTrustNotice stays silent in a special folder" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    const Loader = struct {
        fn load(a: std.mem.Allocator, ws: []const u8, builtins: test_tool_dispatch.Registry, extras: test_mcp_host.Extras) anyerror!?*test_mcp_host.Host {
            _ = extras;
            var env = std.process.Environ.Map.init(a);
            defer env.deinit();
            const configs = [_]test_mcp_contract.McpServerConfig{.{
                .name = "project",
                .source = .workspace,
                .scope = .workspace,
                .transport = .stdio,
                .command = "node",
                .workspace_admission = .pending,
            }};
            return try test_mcp_host.Host.create(a, io_mod.getIo(), &configs, &env, .{
                .client_version = "test",
                .credentials = .{ .detect = ws },
                .workspace_root = ws,
            }, builtins);
        }
    };

    const registry: test_tool_dispatch.Registry = .{ .tools = &.{} };
    var state: app_mcp_runtime.State = .{};
    defer state.deinit();

    try state.loadHost(Loader.load, alloc, home, root, registry, .{});
    try std.testing.expectEqual(@as(?[]const u8, null), try state.takeStartupTrustNotice(alloc, "/"));
}

test "sandbox setup command builds prompt with live settings, last remote destination, and fx binary path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/sandbox");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "home/.fx/settings.json",
        .data = "{\"experimental\":{\"sandbox_execution\":true},\"sandbox_team\":\"acme\",\"sandbox_project\":\"web\"}",
    });
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "home/.fx/sandbox/config.json",
        .data = "{\"remote\":{\"backend\":\"vercel\",\"team_id\":\"team_1\",\"team_slug\":\"old-team\",\"project_id\":\"prj_1\",\"project_name\":\"fx-sandbox\",\"user_id\":\"usr_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}}",
    });
    const home_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_dir);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const SandboxSetupFakeApp = struct {
        alloc: std.mem.Allocator,
        home_dir: []const u8,
        workspace_root: []const u8,
        fx_bin: []const u8 = "/custom/fx",
        submitted: ?[]u8 = null,

        fn deinit(self: *@This()) void {
            if (self.submitted) |text| self.alloc.free(text);
        }

        pub fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}

        fn submitUserPrompt(self: *@This(), text: []const u8) !void {
            if (self.submitted) |old| self.alloc.free(old);
            self.submitted = try self.alloc.dupe(u8, text);
        }
    };

    var app = SandboxSetupFakeApp{
        .alloc = alloc,
        .home_dir = home_dir,
        .workspace_root = workspace_root,
    };
    defer app.deinit();

    try handleSandboxCommand(&app, "setup");
    const submitted = app.submitted orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, submitted, "sandbox_team: acme") != null);
    try std.testing.expect(std.mem.find(u8, submitted, "sandbox_project: web") != null);
    try std.testing.expect(std.mem.find(u8, submitted, "Last destination used: old-team / fx-sandbox") != null);
    try std.testing.expect(std.mem.find(u8, submitted, "/custom/fx config set sandbox_team <slug>") != null);
}

test "sandbox setup command ignores malformed workspace .fx.json" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/sandbox");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "home/.fx/settings.json",
        .data = "{\"experimental\":{\"sandbox_execution\":true},\"sandbox_team\":\"acme\"}",
    });
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/.fx.json",
        .data = "{not valid json}",
    });
    const home_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_dir);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const SandboxSetupFakeApp = struct {
        alloc: std.mem.Allocator,
        home_dir: []const u8,
        workspace_root: []const u8,
        fx_bin: []const u8 = "/custom/fx",
        submitted: ?[]u8 = null,

        fn deinit(self: *@This()) void {
            if (self.submitted) |text| self.alloc.free(text);
        }

        pub fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}

        fn submitUserPrompt(self: *@This(), text: []const u8) !void {
            if (self.submitted) |old| self.alloc.free(old);
            self.submitted = try self.alloc.dupe(u8, text);
        }
    };

    var app = SandboxSetupFakeApp{
        .alloc = alloc,
        .home_dir = home_dir,
        .workspace_root = workspace_root,
    };
    defer app.deinit();

    try handleSandboxCommand(&app, "setup");
    const submitted = app.submitted orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, submitted, "sandbox_team: acme") != null);
}

const ThemeCommandTestApp = struct {
    pub const host_profile = runtime_profile.wasm;

    alloc: std.mem.Allocator,
    notices: std.ArrayList(u8) = .empty,

    fn deinit(self: *ThemeCommandTestApp) void {
        self.notices.deinit(self.alloc);
    }

    pub fn applyThemeSetting(_: *ThemeCommandTestApp, _: ?[]const u8) !bool {
        return true;
    }

    pub fn writeDomainNotice(self: *ThemeCommandTestApp, notice: types.SemanticNotice, _: bool) !void {
        try self.notices.appendSlice(self.alloc, notice.body);
        try self.notices.append(self.alloc, '\n');
    }
};

test "/theme quotes the typed name, FX_THEME, and the saved theme as text" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("FX_THEME", "\x1b[31mINJECTED_ENV\x1b[0m");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer shared_theme.setSource(null, .none);

    var app = ThemeCommandTestApp{ .alloc = alloc };
    defer app.deinit();
    try handleThemeCommand(&app, "\x1b[31mtyped\x1b]0;owned\x07");
    try handleThemeCommand(&app, "geist");
    shared_theme.setSource("\x1b[2Jsaved", .none);
    try handleThemeCommand(&app, "");

    try std.testing.expect(text_utils.isTerminalSafeText(app.notices.items));
    try std.testing.expect(std.mem.find(u8, app.notices.items, "no theme named \\x1b[31mtyped") != null);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "FX_THEME=\\x1b[31mINJECTED_ENV") != null);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "\\x1b[2Jsaved does not load, so fx uses its own colors · choose") != null);
}

test "/theme on a light terminal refuses a dark theme whose light file is broken" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io, ".fx/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/pair-dark.json", .data = "{\"type\":\"dark\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/pair-light.json", .data = "{\"type\": \"light\", \"colors\": " });
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer shared_theme.setSource(null, .none);
    ui_render.noteTerminalMode(true);
    defer ui_render.resetTerminalModeForTest();

    var app = ThemeCommandTestApp{ .alloc = alloc };
    defer app.deinit();
    try handleThemeCommand(&app, "pair-dark");
    try std.testing.expect(std.mem.find(u8, app.notices.items, "~/.fx/themes/pair-light.json is not valid JSON") != null);
}

test "/theme says fx shows its own colors while the active name does not load" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io, ".fx/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/half.json", .data = "{ \"type\": \"dark\", \"colors\": " });
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer shared_theme.setSource(null, .none);

    // As after a startup whose settings name a theme this fx does not have.
    shared_theme.setSource("nope", .none);
    var app = ThemeCommandTestApp{ .alloc = alloc };
    defer app.deinit();
    try handleThemeCommand(&app, "half");
    try handleThemeCommand(&app, "");
    try std.testing.expect(std.mem.find(u8, app.notices.items, "~/.fx/themes/half.json is not valid JSON, so fx uses its own colors · fix the file") != null);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "nope does not load, so fx uses its own colors · choose") != null);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "fx keeps nope") == null);
}

test "/theme accepts a theme from an enabled mod" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const mods = @import("../mods/mods.zig");
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const home = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    try tmp.dir.createDirPath(io, "src-ocean/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "src-ocean/mod.json", .data = "{\"name\":\"oceanpack\",\"version\":\"1.0.0\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src-ocean/themes/modocean.json", .data = "{\"type\":\"dark\",\"colors\":{\"hint\":\"#202020\"}}" });
    const mods_dir = try profile_paths.modsDir(arena, home);
    try std.testing.expect((try mods.add(arena, mods_dir, "oceanpack", try io_mod.dirRealpathAlloc(arena, tmp.dir, "src-ocean"))) == .ok);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer shared_theme.setSource(null, .none);
    var app = ThemeCommandTestApp{ .alloc = alloc };
    defer app.deinit();
    try handleThemeCommand(&app, "modocean");
    try std.testing.expect(std.mem.find(u8, app.notices.items, "no theme named") == null);
}
